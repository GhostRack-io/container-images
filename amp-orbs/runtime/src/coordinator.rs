use std::{
    collections::{BTreeMap, HashSet},
    future::Future,
    os::unix::fs::{DirBuilderExt as _, PermissionsExt as _},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

use reqwest::StatusCode;
use tokio::{
    signal::unix::{SignalKind, signal},
    sync::{Notify, watch},
    task::JoinSet,
    time::{Instant, interval, sleep, timeout},
};
use uuid::Uuid;

use crate::{
    child::{self, Group, ProviderIdentity, ProviderIds},
    core::{Backoff, Core},
    dispatch::{self, Keys, Socket},
    wire::{
        Assignment, Connection, Connections, CoordinatorState, ProviderState, Report, amp_origin,
    },
};

const INSTALLER: &str = "/usr/local/sbin/ghostrack-amp-install";
const SSHD: &str = "/usr/sbin/sshd";
const AUTHORIZED_KEYS: &str = "/root/.ssh/authorized_keys";
const HOST_KEY: &str = "/etc/ssh/ssh_host_ed25519_key";
const PRIVSEP: &str = "/run/sshd";
const FAILED: Option<&str> = Some("Amp provider exited");
const SPAWN_FAILED: Option<&str> = Some("could not start the Amp provider");

#[derive(Default)]
struct Reports {
    pending: Mutex<BTreeMap<Assignment, Report>>,
    changed: Notify,
}

impl Reports {
    fn push(
        &self,
        assignment: Assignment,
        provider_state: ProviderState,
        message: Option<&'static str>,
    ) {
        let report = Report {
            assignment,
            provider_state,
            message,
        };
        self.pending
            .lock()
            .expect("reports mutex intact")
            .insert(assignment, report);
        self.changed.notify_one();
    }

    async fn send(&self, core: &Core) {
        let mut backoff = Backoff::default();
        loop {
            let batch: Vec<_> = self
                .pending
                .lock()
                .expect("reports mutex intact")
                .values()
                .take(256)
                .copied()
                .collect();
            if batch.is_empty() {
                self.changed.notified().await;
                continue;
            }
            match core
                .post::<serde_json::Value>(
                    "/coordinator/reports",
                    &[],
                    Some(&batch),
                    false,
                    StatusCode::OK,
                    4096,
                )
                .await
            {
                Ok(Some(_)) => {
                    let mut pending = self.pending.lock().expect("reports mutex intact");
                    for report in batch {
                        if pending.get(&report.assignment) == Some(&report) {
                            pending.remove(&report.assignment);
                        }
                    }
                    backoff = Backoff::default();
                }
                Ok(None) => sleep(backoff.take()).await,
                Err(error) => {
                    error.log("coordinator report");
                    sleep(error.backoff(&mut backoff)).await;
                }
            }
        }
    }
}

struct Provider {
    connection: Connection,
    child: Option<RunningProvider>,
    restart: Instant,
    backoff: Backoff,
    state: ProviderState,
}

struct RunningProvider {
    identity: ProviderIdentity,
    group: Group,
    started: Instant,
}

impl Provider {
    fn new(connection: Connection, reports: &Reports) -> Self {
        reports.push(connection.assignment, ProviderState::Starting, None);
        Self {
            connection,
            child: None,
            restart: Instant::now(),
            backoff: Backoff::default(),
            state: ProviderState::Starting,
        }
    }

    fn report(&mut self, reports: &Reports, state: ProviderState, message: Option<&'static str>) {
        if self.state != state {
            reports.push(self.connection.assignment, state, message);
            self.state = state;
        }
    }

    fn start(
        &mut self,
        socket: &Socket,
        ids: &mut ProviderIds,
        keys: &Keys,
        reports: &Reports,
    ) -> Result<(), &'static str> {
        if self.child.is_some() || self.restart > Instant::now() {
            return Ok(());
        }
        let identity = ids
            .allocate(&socket.directory)
            .map_err(|_| "could not allocate provider identity")?;
        let key = Uuid::new_v4();
        keys.add(identity.uid, key, self.connection.assignment);
        if let Ok(group) = child::provider(
            &self.connection.amp_token,
            self.connection.amp_url.as_deref(),
            key,
            &socket.path,
            &identity,
        ) {
            self.child = Some(RunningProvider {
                identity,
                group,
                started: Instant::now(),
            });
            self.report(reports, ProviderState::Starting, None);
        } else {
            keys.remove(identity.uid);
            ids.recycle(vec![identity])
                .map_err(|_| "could not release provider identity")?;
            self.report(reports, ProviderState::Failed, SPAWN_FAILED);
            self.restart = Instant::now() + self.backoff.take();
        }
        Ok(())
    }
}

struct Supervisor {
    socket: Socket,
    keys: Arc<Keys>,
    ids: ProviderIds,
    reports: Arc<Reports>,
    providers: BTreeMap<Assignment, Provider>,
}

impl Supervisor {
    async fn check_children(&mut self) -> Result<(), &'static str> {
        let mut exited = JoinSet::new();
        let mut retired = Vec::new();
        for provider in self.providers.values_mut() {
            let Some(RunningProvider { group, started, .. }) = &mut provider.child else {
                continue;
            };
            if group
                .exited()
                .map_err(|_| "could not check Amp provider")?
                .is_some()
            {
                if child::age(*started) >= Duration::from_mins(1) {
                    provider.backoff = Backoff::default();
                }
                let RunningProvider {
                    identity, group, ..
                } = provider.child.take().expect("provider group present");
                self.keys.remove(identity.uid);
                exited.spawn(group.stop());
                retired.push(identity);
                provider.report(&self.reports, ProviderState::Failed, FAILED);
                provider.restart = Instant::now() + provider.backoff.take();
            } else {
                let state = if group.ready() {
                    ProviderState::Running
                } else {
                    ProviderState::Starting
                };
                provider.report(&self.reports, state, None);
            }
        }
        finish(&mut exited).await?;
        self.ids
            .recycle(retired)
            .map_err(|_| "could not release provider identity")
    }

    fn reconcile(&mut self, connections: Vec<Connection>) -> Result<(), &'static str> {
        for connection in connections {
            self.providers
                .entry(connection.assignment)
                .or_insert_with(|| Provider::new(connection, &self.reports));
        }
        for provider in self.providers.values_mut() {
            provider.start(&self.socket, &mut self.ids, &self.keys, &self.reports)?;
        }
        Ok(())
    }

    async fn stop(
        &mut self,
        retired: impl IntoIterator<Item = Assignment>,
    ) -> Result<(), &'static str> {
        let mut stopped = JoinSet::new();
        let mut identities = Vec::new();
        let mut assignments = Vec::new();
        for assignment in retired {
            let Some(provider) = self.providers.remove(&assignment) else {
                continue;
            };
            if let Some(RunningProvider {
                identity, group, ..
            }) = provider.child
            {
                self.keys.remove(identity.uid);
                stopped.spawn(group.stop());
                identities.push(identity);
            }
            assignments.push(assignment);
        }
        finish(&mut stopped).await?;
        self.ids
            .recycle(identities)
            .map_err(|_| "could not release provider identity")?;
        for assignment in assignments {
            self.reports.push(assignment, ProviderState::Stopped, None);
        }
        Ok(())
    }

    async fn apply(&mut self, mut answer: Connections) -> Result<(), &'static str> {
        if !matches!(answer.state, CoordinatorState::Active) {
            answer.entries.clear();
        }
        let releases: HashSet<_> = answer.releases.into_iter().collect();
        answer
            .entries
            .retain(|entry| !releases.contains(&entry.assignment));
        let wanted: HashSet<_> = answer
            .entries
            .iter()
            .map(|entry| entry.assignment)
            .collect();
        let removed: Vec<_> = self
            .providers
            .keys()
            .filter(|assignment| !wanted.contains(assignment))
            .copied()
            .collect();
        self.stop(removed).await?;
        // The server can have release evidence for an assignment this process
        // never saw, including after a container restart.
        for assignment in releases {
            self.reports.push(assignment, ProviderState::Stopped, None);
        }
        self.reconcile(answer.entries)
    }

    async fn poll(
        &mut self,
        core: &Core,
        shutdown: impl Future<Output = ()>,
    ) -> Result<(), &'static str> {
        let mut version = String::new();
        let mut backoff = Backoff::default();
        let mut health = interval(Duration::from_millis(500));
        tokio::pin!(shutdown);
        'running: loop {
            // A pending retry can fetch the current answer again as soon as
            // its backoff ends, rather than waiting for its epoch to change.
            let retry_at = self
                .providers
                .values()
                .filter(|provider| provider.child.is_none())
                .map(|provider| provider.restart)
                .min();
            let requested_version = if retry_at.is_some_and(|restart| restart <= Instant::now()) {
                ""
            } else {
                &version
            };
            let requested_version = requested_version.to_owned();
            let query = [("version", requested_version.as_str()), ("wait", "25")];
            let request = core.post::<Connections>(
                "/coordinator/connections",
                &query,
                None::<&()>,
                true,
                StatusCode::OK,
                8 * 1024 * 1024,
            );
            tokio::pin!(request);
            let answer = loop {
                tokio::select! {
                    () = &mut shutdown => break 'running,
                    result = &mut request => break result,
                    _ = health.tick() => self.check_children().await?,
                }
            };
            let delay = match answer {
                Ok(Some(mut answer)) => {
                    if validate(&mut answer) {
                        backoff = Backoff::default();
                        version.clone_from(&answer.version);
                        self.apply(answer).await?;
                        continue;
                    }
                    eprintln!("invalid coordinator connections response");
                    backoff.take()
                }
                Ok(_) => backoff.take(),
                Err(error) => {
                    error.log("coordinator connections");
                    error.backoff(&mut backoff)
                }
            };
            let until = sleep(delay);
            tokio::pin!(until);
            loop {
                tokio::select! {
                    () = &mut shutdown => break 'running,
                    () = &mut until => break,
                    _ = health.tick() => self.check_children().await?,
                }
            }
        }
        Ok(())
    }
}

async fn finish(groups: &mut JoinSet<std::io::Result<()>>) -> Result<(), &'static str> {
    let mut stopped = true;
    while let Some(result) = groups.join_next().await {
        if !matches!(result, Ok(Ok(()))) {
            stopped = false;
        }
    }
    if stopped {
        Ok(())
    } else {
        Err("could not stop an Amp provider")
    }
}

fn validate(answer: &mut Connections) -> bool {
    if answer.version.len() > 128 || answer.entries.len() > 10_000 || answer.releases.len() > 10_000
    {
        return false;
    }
    let mut accounts = HashSet::new();
    for connection in &mut answer.entries {
        let Ok(url) = amp_origin(connection.amp_url.as_deref()) else {
            return false;
        };
        connection.amp_url = url;
        if !accounts.insert(connection.assignment.account_id)
            || connection.amp_token.is_empty()
            || connection.amp_token.len() > 265
            || !connection
                .amp_token
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"_-".contains(&byte))
        {
            return false;
        }
    }
    let mut tokens = HashSet::new();
    answer
        .entries
        .iter()
        .all(|connection| tokens.insert(connection.amp_token.as_str()))
}

/// Runs the coordinator: an operator's sshd when the platform wrote keys
/// and a host key, the Amp CLI install until it succeeds, then the
/// providers. sshd runs from the start, so a login works while the install
/// or the core fails. Nothing a login started outlives the runtime. The
/// caller made this process a child subreaper.
pub async fn start(shutdown: impl Future<Output = ()>) -> Result<(), &'static str> {
    let mut adopted = signal(SignalKind::child()).map_err(|_| "could not handle SIGCHLD")?;
    let (stop, stopping) = watch::channel(false);
    let login = Login::system();
    let sshd = async {
        if !login.wanted() {
            return Ok(());
        }
        let result = login.supervise(stopped(stopping.clone())).await;
        // An sshd that cannot be stopped ends the runtime, not its supervision.
        stop.send_replace(true);
        result
    };
    let work = async {
        let result = async {
            if !Installer::system().run(stopped(stopping.clone())).await? {
                return Ok(());
            }
            let core = Arc::new(Core::new()?);
            run(core, stopped(stopping.clone())).await
        }
        .await;
        stop.send_replace(true);
        result
    };
    let both = async {
        let (sshd, work) = tokio::join!(sshd, work);
        work.and(sshd)
    };
    tokio::pin!(both, shutdown);
    let mut signalled = false;
    let result = loop {
        tokio::select! {
            result = &mut both => break result,
            () = &mut shutdown, if !signalled => {
                signalled = true;
                stop.send_replace(true);
            }
            Some(()) = adopted.recv() => {
                if child::reap_orphans().is_err() {
                    eprintln!("could not reap orphaned processes");
                }
            }
        }
    };
    // sshd has stopped, but each login's session runs on in its own.
    let orphans = child::stop_orphans()
        .await
        .map_err(|_| "could not stop the processes logins left");
    result.and(orphans)
}

async fn stopped(mut stopping: watch::Receiver<bool>) {
    let _ = stopping.wait_for(|stop| *stop).await;
}

/// The operator's sshd. The platform writes root's authorized keys and the
/// host key at creation, or neither.
struct Login {
    program: PathBuf,
    authorized_keys: PathBuf,
    host_key: PathBuf,
    privsep: PathBuf,
}

impl Login {
    fn system() -> Self {
        Self {
            program: SSHD.into(),
            authorized_keys: AUTHORIZED_KEYS.into(),
            host_key: HOST_KEY.into(),
            privsep: PRIVSEP.into(),
        }
    }

    fn wanted(&self) -> bool {
        if !std::fs::metadata(&self.authorized_keys)
            .is_ok_and(|keys| keys.is_file() && keys.len() > 0)
        {
            return false;
        }
        if !self.host_key.exists() {
            eprintln!("SSH keys without a host key, sshd not started");
            return false;
        }
        true
    }

    fn spawn(&self) -> std::io::Result<Group> {
        match std::fs::DirBuilder::new().mode(0o755).create(&self.privsep) {
            Err(error) if error.kind() != std::io::ErrorKind::AlreadyExists => return Err(error),
            _ => std::fs::set_permissions(&self.privsep, std::fs::Permissions::from_mode(0o755))?,
        }
        child::sshd(&self.program)
    }

    /// Keeps sshd running until `stop`, restarting it after an exit.
    async fn supervise(&self, stop: impl Future<Output = ()>) -> Result<(), &'static str> {
        tokio::pin!(stop);
        let mut backoff = Backoff::default();
        loop {
            let started = Instant::now();
            if let Ok(mut group) = self.spawn() {
                let status = tokio::select! {
                    () = &mut stop => None,
                    status = group.wait() => Some(status),
                };
                group.stop().await.map_err(|_| "could not stop sshd")?;
                let Some(status) = status else {
                    return Ok(());
                };
                if child::age(started) >= Duration::from_mins(1) {
                    backoff = Backoff::default();
                }
                match status {
                    Ok(status) => eprintln!("sshd exited with {status}"),
                    Err(_) => eprintln!("sshd exited"),
                }
            } else {
                eprintln!("could not start sshd");
            }
            tokio::select! {
                () = &mut stop => return Ok(()),
                () = sleep(backoff.take()) => {}
            }
        }
    }
}

/// Installs the pinned Amp CLI, retrying until it succeeds.
struct Installer {
    program: PathBuf,
    deadline: Duration,
    backoff: Backoff,
}

impl Installer {
    fn system() -> Self {
        Self {
            program: INSTALLER.into(),
            deadline: Duration::from_secs(85),
            backoff: Backoff::new(Duration::from_secs(5), Duration::from_mins(5)),
        }
    }

    /// Whether the CLI is installed; false when stopped first.
    async fn run(mut self, stop: impl Future<Output = ()>) -> Result<bool, &'static str> {
        tokio::pin!(stop);
        loop {
            if let Ok(mut group) = child::installer(&self.program) {
                let outcome = tokio::select! {
                    () = &mut stop => None,
                    result = timeout(self.deadline, group.wait()) => Some(result),
                };
                // Ends a timed-out installer, as `timeout --kill-after=2s`.
                group
                    .stop()
                    .await
                    .map_err(|_| "could not stop the Amp CLI installer")?;
                match outcome {
                    None => return Ok(false),
                    Some(Ok(Ok(status))) if status.success() => return Ok(true),
                    Some(_) => {}
                }
            }
            let delay = self.backoff.take();
            eprintln!(
                "Amp CLI installation failed, retrying in {} s",
                delay.as_secs()
            );
            tokio::select! {
                () = &mut stop => return Ok(false),
                () = sleep(delay) => {}
            }
        }
    }
}

async fn run(core: Arc<Core>, shutdown: impl Future<Output = ()>) -> Result<(), &'static str> {
    let socket = Socket::new().map_err(|_| "could not open the private dispatch socket")?;
    let keys = Arc::new(Keys::default());
    let reports = Arc::new(Reports::default());
    // The socket stays bound by the lock until every provider has stopped.
    let listener = socket.listener.clone();
    let dispatch = dispatch::serve(&listener, core.clone(), keys.clone());
    let sender = reports.send(&core);
    let mut supervisor = Supervisor {
        socket,
        keys,
        ids: ProviderIds::new(),
        reports: reports.clone(),
        providers: BTreeMap::new(),
    };
    let result = tokio::select! {
        result = supervisor.poll(&core, shutdown) => result,
        _ = dispatch => Err("private dispatch socket stopped"),
        () = sender => Err("provider reports stopped"),
    };
    let remaining: Vec<_> = supervisor.providers.keys().copied().collect();
    let stopped = supervisor.stop(remaining).await;
    result.and(stopped)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::tests::Directory;
    use nix::{errno::Errno, sys::signal::kill, unistd::Pid};
    use serde_json::json;
    use std::os::unix::fs::MetadataExt as _;
    use tokio::time::timeout;

    fn script(path: &std::path::Path, body: &str) {
        std::fs::write(path, format!("#!/bin/sh\n{body}")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn lines(path: &std::path::Path) -> Vec<String> {
        std::fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    fn login(directory: &Directory) -> Login {
        Login {
            program: directory.0.join("sshd"),
            authorized_keys: directory.0.join("authorized_keys"),
            host_key: directory.0.join("host_key"),
            privsep: directory.0.join("privsep"),
        }
    }

    #[test]
    fn sshd_needs_authorized_keys_and_a_host_key() {
        let directory = Directory::new();
        let login = login(&directory);
        assert!(!login.wanted());
        std::fs::write(&login.host_key, "fixture").unwrap();
        std::fs::write(&login.authorized_keys, "").unwrap();
        assert!(!login.wanted());
        std::fs::remove_file(&login.authorized_keys).unwrap();
        std::fs::create_dir(&login.authorized_keys).unwrap();
        assert!(!login.wanted());
        std::fs::remove_dir(&login.authorized_keys).unwrap();
        std::fs::write(&login.authorized_keys, "ssh-ed25519 fixture\n").unwrap();
        assert!(login.wanted());
        std::fs::remove_file(&login.host_key).unwrap();
        assert!(!login.wanted());
    }

    #[tokio::test]
    async fn sshd_is_restarted_after_an_exit_and_stopped_at_shutdown() {
        let directory = Directory::new();
        let login = login(&directory);
        let starts = directory.0.join("sshd.starts");
        script(
            &login.program,
            "echo \"$$ $*\" >> \"$0.starts\"\n\
             test \"$(/usr/bin/wc -l < \"$0.starts\")\" -ge 2 && exec /bin/sleep 30\n\
             exit 1\n",
        );
        let stop = Notify::new();
        let supervisor = login.supervise(stop.notified());
        tokio::pin!(supervisor);
        timeout(Duration::from_secs(5), async {
            while lines(&starts).len() < 2 {
                tokio::select! {
                    result = &mut supervisor => panic!("sshd supervision ended: {result:?}"),
                    () = sleep(Duration::from_millis(20)) => {}
                }
            }
        })
        .await
        .unwrap();
        let started = lines(&starts);
        let running: i32 = started[1]
            .split_whitespace()
            .next()
            .unwrap()
            .parse()
            .unwrap();
        assert!(started.iter().all(|line| line.ends_with(" -D -e")));
        assert_eq!(
            std::fs::metadata(&login.privsep).unwrap().mode() & 0o7777,
            0o755
        );
        stop.notify_one();
        timeout(Duration::from_secs(5), supervisor)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(kill(Pid::from_raw(running), None), Err(Errno::ESRCH));
        assert_eq!(lines(&starts).len(), 2);
    }

    #[tokio::test]
    async fn a_failing_or_hanging_install_is_retried_until_it_succeeds() {
        let directory = Directory::new();
        let program = directory.0.join("install");
        let runs = directory.0.join("install.runs");
        script(
            &program,
            "echo \"$*\" >> \"$0.runs\"\n\
             count=$(/usr/bin/wc -l < \"$0.runs\")\n\
             test \"$count\" = 1 && exec /bin/sleep 30\n\
             test \"$count\" -ge 3\n",
        );
        let installer = Installer {
            program,
            deadline: Duration::from_millis(300),
            backoff: Backoff::new(Duration::from_millis(10), Duration::from_millis(40)),
        };
        let outcome = timeout(
            Duration::from_secs(5),
            installer.run(std::future::pending()),
        )
        .await
        .unwrap();
        assert_eq!(outcome, Ok(true));
        assert_eq!(lines(&runs), ["coordinator"; 3]);
    }

    #[tokio::test]
    async fn shutdown_ends_a_running_install() {
        let directory = Directory::new();
        let program = directory.0.join("install");
        script(&program, "echo $$ > \"$0.pid\"\nexec /bin/sleep 30\n");
        let installer = Installer {
            program,
            deadline: Duration::from_mins(1),
            backoff: Backoff::default(),
        };
        let pid = directory.0.join("install.pid");
        let stop = async {
            while lines(&pid).is_empty() {
                sleep(Duration::from_millis(10)).await;
            }
        };
        let outcome = timeout(Duration::from_secs(5), installer.run(stop))
            .await
            .unwrap();
        assert_eq!(outcome, Ok(false));
        let pid: i32 = lines(&pid)[0].parse().unwrap();
        assert_eq!(kill(Pid::from_raw(pid), None), Err(Errno::ESRCH));
    }

    #[test]
    fn install_retries_wait_at_most_five_minutes() {
        let mut backoff = Installer::system().backoff;
        let waits: Vec<_> = (0..8).map(|_| backoff.take().as_secs()).collect();
        assert_eq!(waits, [5, 10, 20, 40, 80, 160, 300, 300]);
    }

    #[tokio::test]
    async fn a_fresh_supervisor_acknowledges_a_release_it_never_started() {
        let directory = Directory::new();
        let reports = Arc::new(Reports::default());
        let mut supervisor = Supervisor {
            socket: Socket::fixture(&directory.0.join("runtime")).unwrap(),
            keys: Arc::new(Keys::default()),
            ids: ProviderIds::new(),
            reports: reports.clone(),
            providers: BTreeMap::new(),
        };
        let assignment = Assignment {
            account_id: Uuid::new_v4(),
            assignment_epoch: 19,
        };
        let answer =
            serde_json::from_value(json!({"version":"old","state":"active","connections":[]}))
                .unwrap();
        supervisor.apply(answer).await.unwrap();
        assert!(reports.pending.lock().unwrap().is_empty());
        let answer = serde_json::from_value(json!({
            "version":"new", "state":"draining", "connections":[], "releases":[assignment],
        }))
        .unwrap();
        supervisor.apply(answer).await.unwrap();
        let pending = reports.pending.lock().unwrap();
        assert!(matches!(
            pending[&assignment].provider_state,
            ProviderState::Stopped
        ));
        assert!(supervisor.providers.is_empty());
    }
}
