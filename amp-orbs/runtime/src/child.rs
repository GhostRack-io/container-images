use std::{
    collections::{BTreeSet, HashSet},
    fs::{DirBuilder, File, OpenOptions},
    io,
    os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, lchown},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use nix::{
    errno::Errno,
    sys::{
        signal::{Signal, killpg},
        wait::{WaitPidFlag, WaitStatus, waitpid},
    },
    unistd::{Gid, Pid, Uid, chown},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::{Child, Command},
    time::{Instant, sleep, timeout},
};
use uuid::Uuid;

const AMP: &str = "/usr/local/bin/amp";
const DISPATCH: &str = "/usr/local/bin/ghostrack-amp-dispatch";
const PATH: &str = "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin";
const ORB_HOME: &str = "/home/user";
const ORB_UID: u32 = 1000;

/// Where an Amp process's standard output and error go.
pub enum Output {
    Discard,
    /// Read for the provider's state lines.
    Watch,
    /// Appended to this file.
    File(File),
}

pub struct Group {
    child: Child,
    pgid: Pid,
    ready: Arc<AtomicBool>,
    armed: bool,
}

impl Group {
    pub(super) fn spawn(mut command: Command, output: Output) -> io::Result<Self> {
        command
            .process_group(0)
            .kill_on_drop(true)
            .stdin(Stdio::null());
        match output {
            Output::Discard => command.stdout(Stdio::null()).stderr(Stdio::null()),
            Output::Watch => command.stdout(Stdio::piped()).stderr(Stdio::piped()),
            Output::File(file) => command
                .stdout(Stdio::from(file.try_clone()?))
                .stderr(Stdio::from(file)),
        };
        let mut child = command.spawn()?;
        let pid = child
            .id()
            .and_then(|id| i32::try_from(id).ok())
            .ok_or_else(|| io::Error::other("invalid Amp process ID"))?;
        let ready = Arc::new(AtomicBool::new(false));
        if let Some(stdout) = child.stdout.take() {
            tokio::spawn(watch_output(stdout, ready.clone()));
        }
        if let Some(stderr) = child.stderr.take() {
            tokio::spawn(watch_output(stderr, ready.clone()));
        }
        Ok(Self {
            child,
            pgid: Pid::from_raw(pid),
            ready,
            armed: true,
        })
    }

    #[cfg(test)]
    pub fn test_pid(&self) -> Pid {
        self.pgid
    }

    pub fn ready(&self) -> bool {
        self.ready.load(Ordering::Acquire)
    }

    pub fn exited(&mut self) -> io::Result<bool> {
        Ok(self.child.try_wait()?.is_some())
    }

    fn signal(&self, signal: Signal) -> io::Result<()> {
        match killpg(self.pgid, signal) {
            Ok(()) | Err(Errno::ESRCH) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    async fn empty(&mut self) -> io::Result<()> {
        self.child.wait().await?;
        loop {
            // After the leader exits, reap group members reparented to our
            // init process. Do not reap the direct child behind Tokio.
            while matches!(
                waitpid(
                    Pid::from_raw(-self.pgid.as_raw()),
                    Some(WaitPidFlag::WNOHANG)
                ),
                Ok(WaitStatus::Exited(..) | WaitStatus::Signaled(..))
            ) {}
            match killpg(self.pgid, None) {
                Err(Errno::ESRCH) => return Ok(()),
                Ok(()) => sleep(Duration::from_millis(20)).await,
                Err(error) => return Err(error.into()),
            }
        }
    }

    pub async fn stop(mut self) -> io::Result<()> {
        self.signal(Signal::SIGTERM)?;
        if let Ok(result) = timeout(Duration::from_secs(2), self.empty()).await {
            result?;
        } else {
            self.signal(Signal::SIGKILL)?;
            timeout(Duration::from_secs(2), self.empty()).await??;
        }
        self.armed = false;
        Ok(())
    }
}

impl Drop for Group {
    fn drop(&mut self) {
        if self.armed {
            let _ = self.signal(Signal::SIGKILL);
        }
    }
}

fn command(program: &str, home: impl AsRef<Path>) -> Command {
    let home = home.as_ref();
    let mut command = Command::new(program);
    command
        .env_clear()
        .env("PATH", PATH)
        .env("HOME", home)
        .env("LANG", "C.UTF-8")
        .current_dir(home);
    command
}

pub fn orb(token: &str, amp_url: Option<&str>) -> io::Result<Group> {
    let mut command = command(AMP, ORB_HOME);
    // CommandExt drops supplementary groups when setting a UID.
    command
        .uid(ORB_UID)
        .gid(ORB_UID)
        .env("USER", "user")
        .env("LOGNAME", "user")
        .env("ORB_TOKEN", token)
        .args(["orb", "bootstrap", "--log-file"]);
    // Only this log says why the bootstrap could not start Amp's agent. An
    // orb whose log cannot be opened still starts, without one.
    let output = match orb_log(Path::new(ORB_HOME), ORB_UID) {
        Ok((path, file)) => {
            command.arg(path);
            Output::File(file)
        }
        Err(error) => {
            eprintln!("could not open the Amp bootstrap log: {error}");
            command.arg("/dev/null");
            Output::Discard
        }
    };
    if let Some(amp_url) = amp_url {
        command.env("AMP_URL", amp_url);
    }
    Group::spawn(command, output)
}

/// Opens `~/.cache/amp/logs/bootstrap.log` afresh for the orb's user, next
/// to Amp's own logs. Directories it creates belong to that user.
fn orb_log(home: &Path, uid: u32) -> io::Result<(PathBuf, File)> {
    let mut directory = home.to_path_buf();
    for part in [".cache", "amp", "logs"] {
        directory.push(part);
        match DirBuilder::new().mode(0o700).create(&directory) {
            Ok(()) => lchown(&directory, Some(uid), Some(uid))?,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    let path = directory.join("bootstrap.log");
    let file = OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(&path)?;
    file.set_len(0)?;
    lchown(&path, Some(uid), Some(uid))?;
    Ok((path, file))
}

/// Numeric IDs in this dedicated container's provider range. The settings
/// allow up to 10,000 distinct providers on one coordinator.
pub struct ProviderIds {
    free: BTreeSet<u32>,
}

pub struct ProviderIdentity {
    pub uid: u32,
    home: PathBuf,
}

impl ProviderIds {
    pub fn new() -> Self {
        Self {
            free: (20_000..30_000).collect(),
        }
    }

    pub fn allocate(&mut self, directory: &Path) -> io::Result<ProviderIdentity> {
        let uid = self
            .free
            .pop_first()
            .ok_or_else(|| io::Error::other("no free provider UID"))?;
        let identity = ProviderIdentity {
            uid,
            home: directory.join(uid.to_string()),
        };
        let prepared = (|| {
            identity.remove_home()?;
            std::fs::DirBuilder::new()
                .mode(0o700)
                .create(&identity.home)?;
            chown(
                &identity.home,
                Some(Uid::from_raw(uid)),
                Some(Gid::from_raw(uid)),
            )?;
            Ok(identity)
        })();
        if prepared.is_err() {
            self.free.insert(uid);
        }
        prepared
    }

    pub fn recycle(&mut self, identities: Vec<ProviderIdentity>) -> io::Result<()> {
        if identities.is_empty() {
            return Ok(());
        }
        let retired: HashSet<_> = identities.iter().map(|identity| identity.uid).collect();
        // A provider and all of its jobs normally stay in its process
        // group. If anything escaped it, fail the supervisor without
        // reusing its UID, clearing evidence, or starting a replacement.
        for entry in std::fs::read_dir("/proc")? {
            let entry = entry?;
            if !entry
                .file_name()
                .as_encoded_bytes()
                .iter()
                .all(u8::is_ascii_digit)
            {
                continue;
            }
            let status = match std::fs::read_to_string(entry.path().join("status")) {
                Ok(status) => status,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            };
            let Some(uids) = status.lines().find_map(|line| line.strip_prefix("Uid:")) else {
                return Err(io::Error::other("missing process UID"));
            };
            if uids
                .split_whitespace()
                .filter_map(|uid| uid.parse::<u32>().ok())
                .any(|uid| retired.contains(&uid))
            {
                return Err(io::Error::other("retired Amp provider still has a process"));
            }
        }
        for identity in identities {
            identity.remove_home()?;
            self.free.insert(identity.uid);
        }
        Ok(())
    }
}

impl ProviderIdentity {
    fn remove_home(&self) -> io::Result<()> {
        match std::fs::remove_dir_all(&self.home) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

pub fn provider(
    token: &str,
    amp_url: Option<&str>,
    key: Uuid,
    socket: &Path,
    identity: &ProviderIdentity,
) -> io::Result<Group> {
    let uid = identity.uid.to_string();
    let mut command = command("/usr/bin/setpriv", &identity.home);
    command
        .args([
            "--reuid",
            &uid,
            "--regid",
            &uid,
            "--clear-groups",
            "--no-new-privs",
            "--pdeathsig",
            "KILL",
            "--",
            AMP,
            "orb",
            "provider",
            DISPATCH,
            "--log-file",
            "/dev/null",
        ])
        .env("AMP_ORB_PROVIDER_TOKEN", token)
        .env("TMPDIR", &identity.home)
        .env("AMP_SKIP_UPDATE_CHECK", "1")
        .env("GHOSTRACK_DISPATCH_KEY", key.to_string())
        .env("GHOSTRACK_DISPATCH_SOCKET", socket);
    if let Some(amp_url) = amp_url {
        command.args(["--amp-url", amp_url]);
    }
    Group::spawn(command, Output::Watch)
}

pub fn age(since: Instant) -> Duration {
    Instant::now().saturating_duration_since(since)
}

async fn watch_output(mut reader: impl AsyncRead + Unpin, ready: Arc<AtomicBool>) {
    let mut buffer = [0; 2048];
    let mut line = Vec::with_capacity(2048);
    let mut oversized = false;
    while let Ok(count @ 1..) = reader.read(&mut buffer).await {
        for &byte in &buffer[..count] {
            if byte == b'\n' {
                if !oversized {
                    let line = String::from_utf8_lossy(&line);
                    if line.contains("Orb provider started") {
                        ready.store(true, Ordering::Release);
                    } else if line.contains("Claim lost") || line.contains("Orb provider stopped") {
                        ready.store(false, Ordering::Release);
                    }
                }
                line.clear();
                oversized = false;
            } else if line.len() < 2048 {
                line.push(byte);
            } else {
                oversized = true;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt as _;
    use tokio::io::AsyncWriteExt as _;

    #[tokio::test]
    async fn readiness_is_from_amp_output_and_disconnect_resets_it() {
        let (mut output, input) = tokio::io::duplex(4096);
        let flag = Arc::new(AtomicBool::new(false));
        let handler = tokio::spawn(watch_output(input, flag.clone()));
        output.write_all(&[b'x'; 2500]).await.unwrap();
        output.write_all(b"Orb provider started\n").await.unwrap();
        sleep(Duration::from_millis(10)).await;
        assert!(!flag.load(Ordering::Acquire));
        output.write_all(b"Orb provider started\n").await.unwrap();
        sleep(Duration::from_millis(10)).await;
        assert!(flag.load(Ordering::Acquire));
        output
            .write_all(b"Claim lost while the job ran; not completing it\n")
            .await
            .unwrap();
        drop(output);
        handler.await.unwrap();
        assert!(!flag.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn a_term_resistant_child_is_killed_and_reaped_by_the_group_deadline() {
        let mut command = command("/bin/sh", "/");
        command.args([
            "-c",
            "trap '' TERM; echo 'Orb provider started'; while :; do :; done",
        ]);
        let group = Group::spawn(command, Output::Watch).unwrap();
        timeout(Duration::from_secs(1), async {
            while !group.ready() {
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let pgid = group.pgid;
        let before = Instant::now();
        group.stop().await.unwrap();
        assert!(before.elapsed() >= Duration::from_secs(2));
        assert_eq!(killpg(pgid, None), Err(Errno::ESRCH));
    }

    #[tokio::test]
    async fn the_orb_log_starts_afresh_and_keeps_the_childs_output() {
        let home = std::env::temp_dir().join(format!("ghostrack-amp-orb-log-{}", Uuid::new_v4()));
        std::fs::create_dir(&home).unwrap();
        let uid = Uid::current().as_raw();
        let (path, file) = orb_log(&home, uid).unwrap();
        assert_eq!(path, home.join(".cache/amp/logs/bootstrap.log"));
        drop(file);
        std::fs::write(&path, "an earlier start\n").unwrap();
        let (path, file) = orb_log(&home, uid).unwrap();
        let mut command = command("/bin/sh", &home);
        command.args(["-c", "echo out; echo err >&2"]);
        let mut group = Group::spawn(command, Output::File(file)).unwrap();
        timeout(Duration::from_secs(2), async {
            while !group.exited().unwrap() {
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        group.stop().await.unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "out\nerr\n");
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        assert_eq!(
            std::fs::metadata(path.parent().unwrap()).unwrap().mode() & 0o777,
            0o700
        );
        std::fs::remove_dir_all(&home).unwrap();
    }
}
