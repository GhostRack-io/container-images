use std::{
    collections::{HashMap, HashSet},
    io,
    os::unix::fs::{
        DirBuilderExt as _, MetadataExt as _, OpenOptionsExt as _, PermissionsExt as _,
    },
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

use nix::{
    fcntl::{Flock, FlockArg},
    libc,
};
use reqwest::StatusCode;
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{UnixListener, UnixStream},
    sync::{Semaphore, mpsc},
    time::{Instant, sleep, timeout, timeout_at},
};
use uuid::Uuid;

use crate::{
    core::{Backoff, Core},
    wire::{
        Accepted, Assignment, Batch, DispatchRequest, JobRequest, JobState, Operation, Outcome,
        Update, Waited,
    },
};

const LIMIT: usize = 512;
const MAX_FRAME: usize = 64 * 1024;
const DEADLINE: Duration = Duration::from_secs(285);
const SOCKET_IO: Duration = Duration::from_secs(5);

#[derive(Default)]
pub struct Keys(Mutex<HashMap<u32, (Uuid, Assignment)>>);

impl Keys {
    fn get(&self, uid: u32, key: Uuid) -> Option<Assignment> {
        self.0
            .lock()
            .expect("keys mutex intact")
            .get(&uid)
            .filter(|(current, _)| *current == key)
            .map(|(_, assignment)| *assignment)
    }

    pub fn add(&self, uid: u32, key: Uuid, assignment: Assignment) {
        self.0
            .lock()
            .expect("keys mutex intact")
            .insert(uid, (key, assignment));
    }

    pub fn remove(&self, uid: u32) {
        self.0.lock().expect("keys mutex intact").remove(&uid);
    }
}

pub struct Socket {
    pub listener: Arc<UnixListener>,
    pub path: PathBuf,
    pub directory: PathBuf,
    _exclusive: Flock<std::fs::File>,
}

impl Socket {
    pub fn new() -> io::Result<Self> {
        Self::in_directory(Path::new("/run/ghostrack-amp"), 0)
    }

    #[cfg(test)]
    pub fn fixture(directory: &Path) -> io::Result<Self> {
        Self::in_directory(directory, nix::unistd::geteuid().as_raw())
    }

    fn in_directory(directory: &Path, owner: u32) -> io::Result<Self> {
        match std::fs::DirBuilder::new().mode(0o711).create(directory) {
            Ok(()) => std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o711))?,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
        let metadata = std::fs::symlink_metadata(directory)?;
        if !metadata.is_dir() || metadata.uid() != owner || metadata.mode() & 0o7777 != 0o711 {
            return Err(io::Error::other("unsafe dispatch directory"));
        }
        let lock = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(directory.join("supervisor.lock"))?;
        let exclusive = Flock::lock(lock, FlockArg::LockExclusiveNonblock)
            .map_err(|(_, error)| io::Error::from(error))?;
        let path = directory.join("dispatch.sock");
        if let Err(error) = std::fs::remove_file(&path)
            && error.kind() != io::ErrorKind::NotFound
        {
            return Err(error);
        }
        let listener = UnixListener::bind(&path)?;
        // Only root can replace the socket. The provider's kernel UID and
        // the child-specific key both have to match to authorize any work.
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o622))?;
        Ok(Self {
            listener: listener.into(),
            path,
            directory: directory.to_owned(),
            _exclusive: exclusive,
        })
    }
}

impl Drop for Socket {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

struct Tracked {
    id: Uuid,
    after: usize,
    send: mpsc::Sender<Update>,
}

pub async fn serve(listener: &UnixListener, core: Arc<Core>, keys: Arc<Keys>) -> io::Result<()> {
    let (track, incoming) = mpsc::channel(LIMIT);
    let submissions = Arc::new(Semaphore::new(1));
    let admitted = Arc::new(Semaphore::new(LIMIT));
    let mut tasks = tokio::task::JoinSet::new();
    let wait = wait_jobs(core.clone(), incoming);
    tokio::pin!(wait);
    loop {
        tokio::select! {
            () = &mut wait => return Err(io::Error::other("dispatch wait stopped")),
            result = listener.accept() => {
                let (stream, _) = result?;
                let Ok(permit) = admitted.clone().try_acquire_owned() else {
                    continue;
                };
                let core = core.clone();
                let keys = keys.clone();
                let submissions = submissions.clone();
                let track = track.clone();
                tasks.spawn(async move {
                    let _permit = permit;
                    let _ = timeout(DEADLINE, serve_one(stream, &core, &keys, &submissions, &track)).await;
                });
            }
            _ = tasks.join_next(), if !tasks.is_empty() => {}
        }
    }
}

async fn serve_one(
    stream: UnixStream,
    core: &Core,
    keys: &Keys,
    submissions: &Semaphore,
    track: &mpsc::Sender<Tracked>,
) -> io::Result<()> {
    let uid = stream.peer_cred()?.uid();
    let (mut reader, mut writer) = stream.into_split();
    let request: DispatchRequest = timeout(SOCKET_IO, read_frame(&mut reader)).await??;
    let work = async {
        let Some(id) = submit(core, keys, submissions, uid, &request).await else {
            return write_frame(
                &mut writer,
                &Update {
                    lines: Vec::new(),
                    result: Some(Outcome::Refused),
                },
            )
            .await;
        };
        let (send, mut updates) = mpsc::channel(4);
        track
            .send(Tracked { id, after: 0, send })
            .await
            .map_err(|_| io::Error::other("wait lane stopped"))?;
        while let Some(update) = updates.recv().await {
            timeout(SOCKET_IO, write_frame(&mut writer, &update)).await??;
            if update.result.is_some() {
                return Ok(());
            }
        }
        Err(io::Error::other("dispatch updates ended"))
    };
    tokio::select! {
        result = work => result,
        _ = reader.read_u8() => Ok(()),
    }
}

async fn submit(
    core: &Core,
    keys: &Keys,
    lane: &Semaphore,
    uid: u32,
    request: &DispatchRequest,
) -> Option<Uuid> {
    let assignment = keys.get(uid, request.key)?;
    if !request.operation.valid() {
        return None;
    }
    let body = JobRequest {
        request_id: request.request_id,
        assignment,
        operation: &request.operation,
    };
    let mut backoff = Backoff::default();
    loop {
        let permit = lane.acquire().await.ok()?;
        if keys.get(uid, request.key) != Some(assignment) {
            return None;
        }
        let result = core
            .post::<Accepted>(
                "/coordinator/jobs",
                &[],
                Some(&body),
                false,
                StatusCode::ACCEPTED,
                1024,
            )
            .await;
        drop(permit);
        match result {
            Ok(accepted) => return accepted.map(|answer| answer.job_id),
            Err(error) if error.transient() => sleep(error.backoff(&mut backoff)).await,
            Err(_) => return None,
        }
    }
}

async fn wait_jobs(core: Arc<Core>, mut incoming: mpsc::Receiver<Tracked>) {
    let mut tracked: Vec<Tracked> = Vec::new();
    let mut backoff = Backoff::default();
    loop {
        tracked.retain(|entry| !entry.send.is_closed());
        if tracked.is_empty() {
            let Some(next) = incoming.recv().await else {
                return;
            };
            tracked.push(next);
        }
        while let Ok(next) = incoming.try_recv() {
            if tracked.len() < LIMIT {
                tracked.push(next);
            }
        }
        let query: Vec<_> = tracked
            .iter()
            .map(|entry| Waited {
                job_id: entry.id,
                after: entry.after,
            })
            .collect();
        // Short batches keep newly accepted jobs moving without cancelling
        // an in-flight poll and racing the core's per-instance limit.
        match core
            .post::<Batch>(
                "/coordinator/jobs/wait",
                &[("wait", "2")],
                Some(&query),
                true,
                StatusCode::OK,
                8 * 1024 * 1024,
            )
            .await
        {
            Ok(Some(batch)) => {
                backoff = Backoff::default();
                apply_batch(&mut tracked, batch);
            }
            Ok(None) => sleep(backoff.take()).await,
            Err(error) => {
                error.log("orb job wait");
                sleep(error.backoff(&mut backoff)).await;
            }
        }
    }
}

fn apply_batch(tracked: &mut Vec<Tracked>, batch: Batch) {
    let results: HashMap<_, _> = batch
        .jobs
        .into_iter()
        .map(|job| (job.job_id, job))
        .collect();
    let unknown: HashSet<_> = batch.unknown.into_iter().collect();
    tracked.retain_mut(|entry| {
        if unknown.contains(&entry.id) {
            let _ = entry.send.try_send(Update {
                lines: Vec::new(),
                result: Some(Outcome::Unknown),
            });
            return false;
        }
        let Some(progress) = results.get(&entry.id) else {
            return true;
        };
        if progress.next != entry.after.saturating_add(progress.lines.len()) {
            let _ = entry.send.try_send(Update {
                lines: Vec::new(),
                result: Some(Outcome::Failed),
            });
            return false;
        }
        let result = match progress.state {
            JobState::Done => Some(Outcome::Done),
            JobState::Failed => Some(Outcome::Failed),
            JobState::Pending => None,
        };
        let queued = entry
            .send
            .try_send(Update {
                lines: progress
                    .lines
                    .iter()
                    .map(|line| line.line.clone())
                    .collect(),
                result,
            })
            .is_ok();
        entry.after = progress.next;
        queued && result.is_none()
    });
}

async fn read_frame<T: DeserializeOwned>(reader: &mut (impl AsyncRead + Unpin)) -> io::Result<T> {
    let length = reader.read_u32().await? as usize;
    if length > MAX_FRAME {
        return Err(io::Error::other("dispatch frame too large"));
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).await?;
    serde_json::from_slice(&body).map_err(|_| io::Error::other("invalid dispatch frame"))
}

async fn write_frame<T: Serialize>(
    writer: &mut (impl AsyncWrite + Unpin),
    body: &T,
) -> io::Result<()> {
    let data = serde_json::to_vec(body).map_err(|_| io::Error::other("invalid dispatch frame"))?;
    let length = u32::try_from(data.len())
        .ok()
        .filter(|_| data.len() <= MAX_FRAME)
        .ok_or_else(|| io::Error::other("dispatch frame too large"))?;
    writer.write_u32(length).await?;
    writer.write_all(&data).await
}

fn given(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}

pub async fn run() -> Result<(), &'static str> {
    let deadline = Instant::now() + DEADLINE;
    let key = given("GHOSTRACK_DISPATCH_KEY")
        .and_then(|key| key.parse().ok())
        .ok_or("missing dispatch key")?;
    let socket = given("GHOSTRACK_DISPATCH_SOCKET").ok_or("missing dispatch socket")?;
    let operation = given("ORB_OPERATION").ok_or("missing orb operation")?;
    let orb_token = (operation == "spawn").then(|| given("ORB_TOKEN")).flatten();
    let request = DispatchRequest {
        key,
        request_id: Uuid::new_v4(),
        operation: Operation {
            name: operation,
            orb_id: given("ORB_ID").ok_or("missing orb ID")?,
            orb_image: given("ORB_IMAGE"),
            orb_type: given("ORB_TYPE"),
            orb_token,
            amp_url: given("AMP_URL"),
            snapshot_id: given("ORB_SNAPSHOT_ID"),
        },
    };
    if !request.operation.valid() {
        return Err("invalid orb operation");
    }
    timeout_at(deadline, dispatch(&socket, &request))
        .await
        .map_err(|_| "orb job timed out")?
}

async fn dispatch(socket: &str, request: &DispatchRequest) -> Result<(), &'static str> {
    let mut backoff = Backoff::default();
    let mut stream = loop {
        if let Ok(Ok(mut stream)) = timeout(SOCKET_IO, UnixStream::connect(socket)).await
            && matches!(
                timeout(SOCKET_IO, write_frame(&mut stream, request)).await,
                Ok(Ok(()))
            )
        {
            break stream;
        }
        sleep(backoff.take()).await;
    };
    let mut stdout = tokio::io::stdout();
    loop {
        let update: Update = read_frame(&mut stream)
            .await
            .map_err(|_| "orb job connection ended")?;
        for line in update.lines {
            let line = if let Some(token) = &request.operation.orb_token {
                line.replace(token, "[redacted]")
            } else {
                line
            };
            stdout
                .write_all(line.as_bytes())
                .await
                .map_err(|_| "orb job output closed")?;
            stdout
                .write_all(b"\n")
                .await
                .map_err(|_| "orb job output closed")?;
        }
        stdout.flush().await.map_err(|_| "orb job output closed")?;
        if let Some(outcome) = update.result {
            return outcome.result();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Json, Router, extract::State, response::IntoResponse, routing::post};
    use serde_json::{Value, json};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::Notify;

    use crate::core::tests::{Directory, FIRST_IDENTITY, mock_token, server};

    #[derive(Default)]
    struct Fixture {
        requests: Mutex<Vec<(Uuid, String)>>,
        waits: Mutex<Vec<Vec<(String, usize)>>>,
        waiting: AtomicUsize,
        concurrent: AtomicUsize,
        first_wait: Notify,
    }

    fn pause(key: Uuid, orb: &str) -> DispatchRequest {
        DispatchRequest {
            key,
            request_id: Uuid::new_v4(),
            operation: Operation {
                name: "pause".to_owned(),
                orb_id: orb.to_owned(),
                orb_image: None,
                orb_type: Some("fixture".to_owned()),
                orb_token: None,
                amp_url: None,
                snapshot_id: Some("optional-snapshot".to_owned()),
            },
        }
    }

    async fn admission(
        State(fixture): State<Arc<Fixture>>,
        Json(body): Json<Value>,
    ) -> impl IntoResponse {
        assert_eq!(body["assignment_epoch"], 7);
        assert_eq!(body["operation"], "pause");
        assert_eq!(body["snapshot_id"], "optional-snapshot");
        assert!(body.get("orb_token").is_none());
        assert!(body.get("key").is_none());
        let id: Uuid = serde_json::from_value(body["request_id"].clone()).unwrap();
        let orb = body["orb_id"].as_str().unwrap();
        let mut requests = fixture.requests.lock().unwrap();
        let first = !requests.iter().any(|(seen, _)| *seen == id);
        requests.push((id, orb.to_owned()));
        if first && orb == "one" {
            return StatusCode::SERVICE_UNAVAILABLE.into_response();
        }
        (StatusCode::ACCEPTED, Json(json!({"job_id":id}))).into_response()
    }

    async fn wait(State(fixture): State<Arc<Fixture>>, Json(body): Json<Value>) -> Json<Value> {
        let reading = fixture.waiting.fetch_add(1, Ordering::SeqCst) + 1;
        fixture.concurrent.fetch_max(reading, Ordering::SeqCst);
        let waited = body.as_array().unwrap();
        let set = waited
            .iter()
            .map(|job| {
                (
                    job["job_id"].as_str().unwrap().to_owned(),
                    job["after"].as_u64().unwrap().try_into().unwrap(),
                )
            })
            .collect();
        fixture.waits.lock().unwrap().push(set);
        fixture.first_wait.notify_one();
        sleep(Duration::from_millis(350)).await;
        let jobs = waited.iter().map(|job| {
            let after = job["after"].as_u64().unwrap();
            json!({"job_id":job["job_id"], "state": if after == 0 { "running" } else { "done" },
                "lines":[{"line": if after == 0 { "first log line" } else { "second log line" }}], "next":after+1})
        }).collect::<Vec<_>>();
        fixture.waiting.fetch_sub(1, Ordering::SeqCst);
        Json(json!({"jobs":jobs,"unknown":[]}))
    }

    #[tokio::test]
    async fn dispatched_jobs_share_a_wait_lane_resume_cursors_and_retry_with_one_request_id() {
        let directory = Directory::new();
        directory.write_identity(FIRST_IDENTITY, 0o600);
        let fixture = Arc::new(Fixture::default());
        let app = Router::new()
            .route("/v1/instance-identity/token", post(mock_token))
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/coordinator/jobs",
                post(admission),
            )
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/coordinator/jobs/wait",
                post(wait),
            )
            .with_state(fixture.clone());
        let (core, http) = server(app, &directory).await;

        let path = directory.0.join("test.sock");
        let listener = UnixListener::bind(&path).unwrap();
        let keys = Arc::new(Keys::default());
        let key = Uuid::new_v4();
        let uid = nix::unistd::geteuid().as_raw();
        keys.add(
            uid,
            key,
            Assignment {
                account_id: Uuid::new_v4(),
                assignment_epoch: 7,
            },
        );
        let (ready, server_keys) = (keys.clone(), keys.clone());
        let socket = tokio::spawn(async move {
            serve(&listener, core, server_keys).await.unwrap();
        });

        let first = pause(key, "one");
        let mut a = UnixStream::connect(&path).await.unwrap();
        write_frame(&mut a, &first).await.unwrap();
        timeout(Duration::from_secs(3), fixture.first_wait.notified())
            .await
            .unwrap();
        let second = pause(key, "two");
        let mut b = UnixStream::connect(&path).await.unwrap();
        write_frame(&mut b, &second).await.unwrap();

        let next = |mut stream: UnixStream| async move {
            let first: Update = read_frame(&mut stream).await.unwrap();
            let last: Update = read_frame(&mut stream).await.unwrap();
            assert_eq!(first.lines, ["first log line"]);
            assert!(first.result.is_none());
            assert_eq!(last.lines, ["second log line"]);
            assert!(matches!(last.result, Some(Outcome::Done)));
        };
        timeout(Duration::from_secs(5), async {
            tokio::join!(next(a), next(b));
        })
        .await
        .unwrap();
        ready.remove(uid);
        let mut closed = UnixStream::connect(&path).await.unwrap();
        write_frame(&mut closed, &pause(key, "stale"))
            .await
            .unwrap();
        assert!(matches!(
            read_frame::<Update>(&mut closed).await.unwrap().result,
            Some(Outcome::Refused)
        ));
        assert_eq!(fixture.concurrent.load(Ordering::SeqCst), 1);
        assert!(
            fixture
                .waits
                .lock()
                .unwrap()
                .iter()
                .any(|batch| { batch.len() == 2 && batch.iter().any(|(_, after)| *after > 0) })
        );
        let requests = fixture.requests.lock().unwrap();
        assert_eq!(
            requests
                .iter()
                .filter(|(id, orb)| *id == first.request_id && orb == "one")
                .count(),
            2
        );
        assert_eq!(requests.len(), 3);
        drop(requests);
        socket.abort();
        http.abort();
    }
}
