use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    fs::{DirBuilder, File, OpenOptions},
    io,
    os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, lchown},
    path::{Path, PathBuf},
    process::{ExitStatus, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use nix::{
    errno::Errno,
    sys::{
        signal::{Signal, kill, killpg},
        wait::{WaitPidFlag, WaitStatus, waitpid},
    },
    unistd::{Gid, Pid, Uid, chown, getpid},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::{Child, Command},
    signal::unix::{SignalKind, signal},
    time::{Instant, sleep, timeout, timeout_at},
};
use uuid::Uuid;

const AMP: &str = "/usr/local/bin/amp";
const DISPATCH: &str = "/usr/local/bin/ghostrack-amp-dispatch";
const PATH: &str = "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin";
const ORB_HOME: &str = "/home/user";
const ORB_UID: u32 = 1000;

/// Process IDs of the children spawned here, until Tokio has reaped them.
/// The orphan reaper never waits for one of these.
static SPAWNED: Mutex<BTreeSet<i32>> = Mutex::new(BTreeSet::new());

fn spawned() -> std::sync::MutexGuard<'static, BTreeSet<i32>> {
    SPAWNED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Where an Amp process's standard output and error go.
pub enum Output {
    Discard,
    /// The runtime's own standard output and error, the console.
    Inherit,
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
            Output::Inherit => command.stdout(Stdio::inherit()).stderr(Stdio::inherit()),
            Output::Watch => command.stdout(Stdio::piped()).stderr(Stdio::piped()),
            Output::File(file) => command
                .stdout(Stdio::from(file.try_clone()?))
                .stderr(Stdio::from(file)),
        };
        // Registered before the orphan reaper can see the new child.
        let mut spawned = spawned();
        let mut child = command.spawn()?;
        let pid = child
            .id()
            .and_then(|id| i32::try_from(id).ok())
            .ok_or_else(|| io::Error::other("invalid Amp process ID"))?;
        spawned.insert(pid);
        drop(spawned);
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

    /// The leader's exit status once it has exited.
    pub fn exited(&mut self) -> io::Result<Option<ExitStatus>> {
        let status = self.child.try_wait()?;
        if status.is_some() {
            self.reaped();
        }
        Ok(status)
    }

    /// Waits for the leader to exit. Members of its group may remain:
    /// `stop` ends them.
    pub async fn wait(&mut self) -> io::Result<ExitStatus> {
        let status = self.child.wait().await?;
        self.reaped();
        Ok(status)
    }

    /// Tokio has reaped the leader, so its PID may be reused.
    fn reaped(&self) {
        spawned().remove(&self.pgid.as_raw());
    }

    fn signal(&self, signal: Signal) -> io::Result<()> {
        match killpg(self.pgid, signal) {
            Ok(()) | Err(Errno::ESRCH) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    async fn empty(&mut self) -> io::Result<()> {
        self.wait().await?;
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
        // A leader Tokio has not reaped stays registered: Tokio reaps it in
        // the background.
        if self.armed {
            let _ = self.signal(Signal::SIGKILL);
        }
    }
}

/// Reaps the exited children this process adopted as a child subreaper,
/// such as the sessions of an sshd that exited and anything a login left
/// running. It never waits for a child spawned here, which Tokio reaps.
pub fn reap_orphans() -> io::Result<()> {
    let spawned = spawned();
    for pid in children()? {
        if !spawned.contains(&pid) {
            // Only reaps this one PID, and only once it has exited.
            let _ = waitpid(Pid::from_raw(pid), Some(WaitPidFlag::WNOHANG));
        }
    }
    Ok(())
}

/// Ends what this process adopted and everything those processes started,
/// once its own groups have stopped: a login's session and what it runs
/// outlive sshd, each in a session of its own. SIGTERM first, SIGKILL two
/// seconds later, and each exit reaped.
pub async fn stop_orphans() -> io::Result<()> {
    let mut exits = signal(SignalKind::child())?;
    for ending in [Signal::SIGTERM, Signal::SIGKILL] {
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut signalled = HashSet::new();
        loop {
            reap_orphans()?;
            let running = adopted()?;
            if running.is_empty() {
                // An exit hands its children to this process first, so
                // what remains has exited and is a child of this process.
                return reap_orphans();
            }
            for pid in running {
                if signalled.insert(pid) {
                    match kill(Pid::from_raw(pid), ending) {
                        Ok(()) | Err(Errno::ESRCH) => {}
                        Err(error) => return Err(error.into()),
                    }
                }
            }
            // Wakes when a child of this process exits.
            if !matches!(timeout_at(deadline, exits.recv()).await, Ok(Some(()))) {
                break;
            }
        }
    }
    Err(io::Error::other("orphaned processes outlived SIGKILL"))
}

/// This process's children: an adopted orphan may be listed under any of
/// its threads.
fn children() -> io::Result<Vec<i32>> {
    let mut children = Vec::new();
    for task in std::fs::read_dir("/proc/self/task")? {
        let path = task?.path().join("children");
        match std::fs::read_to_string(path) {
            Ok(list) => children.extend(
                list.split_whitespace()
                    .filter_map(|pid| pid.parse::<i32>().ok()),
            ),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return scan_children(),
            Err(error) => return Err(error),
        }
    }
    Ok(children)
}

/// The same from every process's parent, for a kernel without
/// `/proc/<pid>/task/<tid>/children`.
fn scan_children() -> io::Result<Vec<i32>> {
    let this = getpid().as_raw();
    Ok(processes()?
        .into_iter()
        .filter(|process| process.parent == this)
        .map(|process| process.pid)
        .collect())
}

/// The running processes descended from the children this process adopted
/// rather than spawned.
fn adopted() -> io::Result<Vec<i32>> {
    let this = getpid().as_raw();
    let mut children: BTreeMap<i32, Vec<i32>> = BTreeMap::new();
    let mut running = HashSet::new();
    for process in processes()? {
        children
            .entry(process.parent)
            .or_default()
            .push(process.pid);
        if !process.zombie {
            running.insert(process.pid);
        }
    }
    let mut found: Vec<i32> = {
        let spawned = spawned();
        children
            .get(&this)
            .into_iter()
            .flatten()
            .copied()
            .filter(|pid| !spawned.contains(pid))
            .collect()
    };
    // A scan races with exits and forks: visit each PID once.
    let mut seen: HashSet<i32> = found.iter().copied().collect();
    let mut next = 0;
    while let Some(&parent) = found.get(next) {
        for &pid in children.get(&parent).into_iter().flatten() {
            if seen.insert(pid) {
                found.push(pid);
            }
        }
        next += 1;
    }
    found.retain(|pid| running.contains(pid));
    Ok(found)
}

struct Process {
    pid: i32,
    parent: i32,
    zombie: bool,
}

/// Every process, from its `/proc/<pid>/stat`.
fn processes() -> io::Result<Vec<Process>> {
    let mut processes = Vec::new();
    for entry in std::fs::read_dir("/proc")? {
        let Ok(pid) = entry?.file_name().to_string_lossy().parse::<i32>() else {
            continue;
        };
        let stat = match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            Ok(stat) => stat,
            // It exited after the directory listed it.
            Err(error)
                if error.kind() == io::ErrorKind::NotFound
                    || error.raw_os_error() == Some(Errno::ESRCH as i32) =>
            {
                continue;
            }
            Err(error) => return Err(error),
        };
        // The command name may contain spaces and parentheses.
        let mut fields = stat
            .rsplit_once(')')
            .map(|(_, rest)| rest.split_whitespace())
            .into_iter()
            .flatten();
        let state = fields.next();
        let parent = fields.next().and_then(|ppid| ppid.parse::<i32>().ok());
        if let (Some(state), Some(parent)) = (state, parent) {
            processes.push(Process {
                pid,
                parent,
                zombie: state == "Z",
            });
        }
    }
    Ok(processes)
}

fn command(program: impl AsRef<std::ffi::OsStr>, home: impl AsRef<Path>) -> Command {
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
/// to Amp's own logs, and keeps the previous start's as `bootstrap.log.1`.
/// Directories it creates belong to that user.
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
    // The previous start's log stays beside the new one: it says why that
    // bootstrap stopped. Two starts' logs at most.
    if let Err(error) = std::fs::rename(&path, directory.join("bootstrap.log.1"))
        && error.kind() != io::ErrorKind::NotFound
    {
        eprintln!("could not keep the previous Amp bootstrap log: {error}");
    }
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

/// `sshd -D -e` in its own group, with nothing of the runtime's
/// environment. Its output is discarded: scanners' connections would
/// otherwise each leave lines in the console log.
pub fn sshd(program: &Path) -> io::Result<Group> {
    let mut command = Command::new(program);
    command.env_clear().current_dir("/").args(["-D", "-e"]);
    Group::spawn(command, Output::Discard)
}

/// The Amp CLI installer, with its output on the console.
pub fn installer(program: &Path) -> io::Result<Group> {
    let mut command = command(program, "/");
    command.env("HOME", "/root").arg("coordinator");
    Group::spawn(command, Output::Inherit)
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

    fn zombie(pid: i32) -> bool {
        std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|stat| {
            stat.rsplit_once(')')
                .is_some_and(|(_, rest)| rest.trim_start().starts_with('Z'))
        })
    }

    async fn until_zombie(pid: i32) {
        timeout(Duration::from_secs(3), async {
            while !zombie(pid) {
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    }

    /// The tests that reap or stop what this process adopted, one at a time.
    static ADOPTING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[tokio::test]
    async fn the_orphan_reaper_takes_adopted_children_and_leaves_spawned_ones() {
        let _adopting = ADOPTING.lock().await;
        nix::sys::prctl::set_child_subreaper(true).unwrap();
        let directory =
            std::env::temp_dir().join(format!("ghostrack-amp-reaper-{}", Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        let record = directory.join("orphan");
        let mut own = command("/bin/sh", "/");
        own.args(["-c", "exit 3"]);
        let mut own = Group::spawn(own, Output::Discard).unwrap();
        // An orphan in its own session, as an sshd session that outlives
        // its sshd.
        let mut parent = command("/bin/sh", "/");
        parent
            .args([
                "-c",
                "/usr/bin/setsid /bin/sh -c 'echo $$ > \"$1.new\"; /bin/mv \"$1.new\" \"$1\"; exec /bin/sleep 0.2' sh \"$1\" &
                while test ! -e \"$1\"; do /bin/sleep 0.01; done",
                "sh",
            ])
            .arg(&record);
        let mut parent = Group::spawn(parent, Output::Discard).unwrap();
        assert!(parent.wait().await.unwrap().success());
        parent.stop().await.unwrap();
        let orphan: i32 = std::fs::read_to_string(&record)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        until_zombie(orphan).await;
        let leader = own.test_pid().as_raw();
        until_zombie(leader).await;
        reap_orphans().unwrap();
        assert!(!Path::new(&format!("/proc/{orphan}")).exists());
        // Tokio still reaps its own child, with its status.
        assert!(zombie(leader));
        assert_eq!(own.wait().await.unwrap().code(), Some(3));
        own.stop().await.unwrap();
        std::fs::remove_dir_all(&directory).unwrap();
    }

    #[tokio::test]
    async fn stopping_orphans_ends_their_sessions_and_leaves_spawned_groups() {
        let _adopting = ADOPTING.lock().await;
        nix::sys::prctl::set_child_subreaper(true).unwrap();
        let directory =
            std::env::temp_dir().join(format!("ghostrack-amp-orphans-{}", Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        let record = directory.join("orphan");
        let mut own = command("/bin/sh", "/");
        own.args(["-c", "exec /bin/sleep 30"]);
        let own = Group::spawn(own, Output::Discard).unwrap();
        // A login's shell left by its sshd: in a session of its own, deaf to
        // SIGTERM, with a child in another session.
        let mut parent = command("/bin/sh", "/");
        parent
            .args([
                "-c",
                "/usr/bin/setsid /bin/sh -c 'trap \"\" TERM; /usr/bin/setsid /bin/sleep 30 & echo \"$$ $!\" > \"$1.new\"; /bin/mv \"$1.new\" \"$1\"; wait' sh \"$1\" &
                while test ! -e \"$1\"; do /bin/sleep 0.01; done",
                "sh",
            ])
            .arg(&record);
        let mut parent = Group::spawn(parent, Output::Discard).unwrap();
        assert!(parent.wait().await.unwrap().success());
        parent.stop().await.unwrap();
        let left: Vec<i32> = std::fs::read_to_string(&record)
            .unwrap()
            .split_whitespace()
            .map(|pid| pid.parse().unwrap())
            .collect();
        assert_eq!(left.len(), 2);
        for &pid in &left {
            assert_eq!(kill(Pid::from_raw(pid), None), Ok(()));
        }
        let before = Instant::now();
        timeout(Duration::from_secs(10), stop_orphans())
            .await
            .unwrap()
            .unwrap();
        assert!(before.elapsed() >= Duration::from_secs(2));
        for pid in left {
            assert!(!Path::new(&format!("/proc/{pid}")).exists());
        }
        assert_eq!(kill(own.test_pid(), None), Ok(()));
        own.stop().await.unwrap();
        std::fs::remove_dir_all(&directory).unwrap();
    }

    #[tokio::test]
    async fn the_orb_log_starts_afresh_keeps_the_last_one_and_the_childs_output() {
        let home = std::env::temp_dir().join(format!("ghostrack-amp-orb-log-{}", Uuid::new_v4()));
        std::fs::create_dir(&home).unwrap();
        let uid = Uid::current().as_raw();
        let (path, file) = orb_log(&home, uid).unwrap();
        assert_eq!(path, home.join(".cache/amp/logs/bootstrap.log"));
        drop(file);
        std::fs::write(&path, "an older start\n").unwrap();
        drop(orb_log(&home, uid).unwrap());
        std::fs::write(&path, "the last start\n").unwrap();
        let (path, file) = orb_log(&home, uid).unwrap();
        let mut command = command("/bin/sh", &home);
        command.args(["-c", "echo out; echo err >&2; exit 3"]);
        let mut group = Group::spawn(command, Output::File(file)).unwrap();
        let status = timeout(Duration::from_secs(2), async {
            loop {
                if let Some(status) = group.exited().unwrap() {
                    break status;
                }
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        assert_eq!(status.code(), Some(3));
        group.stop().await.unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "out\nerr\n");
        assert_eq!(
            std::fs::read_to_string(path.with_extension("log.1")).unwrap(),
            "the last start\n"
        );
        assert_eq!(
            std::fs::read_dir(path.parent().unwrap()).unwrap().count(),
            2
        );
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        assert_eq!(
            std::fs::metadata(path.parent().unwrap()).unwrap().mode() & 0o777,
            0o700
        );
        std::fs::remove_dir_all(&home).unwrap();
    }
}
