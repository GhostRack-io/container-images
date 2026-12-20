use std::{
    collections::{BTreeMap, HashSet},
    future::Future,
    sync::{Arc, Mutex},
    time::Duration,
};

use reqwest::StatusCode;
use tokio::{
    sync::Notify,
    task::JoinSet,
    time::{Instant, interval, sleep},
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
            if group.exited().map_err(|_| "could not check Amp provider")? {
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

pub async fn run(core: Arc<Core>, shutdown: impl Future<Output = ()>) -> Result<(), &'static str> {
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
    use serde_json::json;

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
