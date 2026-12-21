use std::{future::Future, time::Duration};

use reqwest::StatusCode;
use tokio::time::{interval, sleep};

use crate::{
    child,
    core::{Backoff, Core},
    wire::{Bootstrap, amp_origin},
};

pub async fn run(core: &Core, shutdown: impl Future<Output = ()>) -> Result<(), &'static str> {
    supervise(core, shutdown, child::orb).await
}

async fn supervise(
    core: &Core,
    shutdown: impl Future<Output = ()>,
    launch: impl Fn(&str, Option<&str>) -> std::io::Result<child::Group>,
) -> Result<(), &'static str> {
    let mut group: Option<child::Group> = None;
    let mut generation = 0;
    let mut backoff = Backoff::default();
    let mut health = interval(Duration::from_secs(1));
    tokio::pin!(shutdown);
    'running: loop {
        let after = generation.to_string();
        let query = [("after", after.as_str()), ("wait", "25")];
        let poll = core.post::<Bootstrap>(
            "/orb/bootstrap",
            &query,
            None::<&()>,
            true,
            StatusCode::OK,
            16 * 1024,
        );
        tokio::pin!(poll);
        let answer = loop {
            tokio::select! {
                () = &mut shutdown => break 'running,
                result = &mut poll => break result,
                _ = health.tick(), if group.is_some() => {
                    if let Some(status) = group.as_mut().expect("group present").exited().map_err(|_| "could not check Amp bootstrap")? {
                        stop(&mut group).await?;
                        eprintln!("Amp bootstrap exited ({status})");
                    }
                }
            }
        };
        let delay = match answer {
            Ok(None) => {
                backoff = Backoff::default();
                continue;
            }
            Ok(Some(bootstrap)) => {
                if let Ok(url) = amp_origin(bootstrap.amp_url.as_deref())
                    && bootstrap.generation > generation
                    && (1..=4096).contains(&bootstrap.orb_token.len())
                    && bootstrap
                        .orb_token
                        .bytes()
                        .all(|byte| byte.is_ascii_graphic())
                {
                    stop(&mut group).await?;
                    if let Ok(launched) = launch(&bootstrap.orb_token, url.as_deref()) {
                        generation = bootstrap.generation;
                        group = Some(launched);
                        backoff = Backoff::default();
                        continue;
                    }
                    eprintln!("could not start Amp bootstrap");
                } else {
                    eprintln!("invalid orb bootstrap response");
                }
                backoff.take()
            }
            Err(error) => {
                error.log("orb bootstrap");
                error.backoff(&mut backoff)
            }
        };
        tokio::select! {
            () = &mut shutdown => break,
            () = sleep(delay) => (),
        }
    }
    stop(&mut group).await
}

async fn stop(group: &mut Option<child::Group>) -> Result<(), &'static str> {
    if let Some(group) = group.take() {
        group
            .stop()
            .await
            .map_err(|_| "could not stop Amp bootstrap")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        Json, Router,
        extract::{Query, State},
        response::IntoResponse,
        routing::post,
    };
    use nix::{errno::Errno, sys::signal::kill, unistd::Pid};
    use serde_json::json;
    use std::{
        collections::HashMap,
        sync::atomic::{AtomicUsize, Ordering},
        sync::{Arc, Mutex},
    };
    use tokio::{process::Command, sync::Notify, time::timeout};

    use crate::core::tests::{Directory, FIRST_IDENTITY, mock_token, server};

    #[derive(Default)]
    struct Script {
        after_first: AtomicUsize,
        started_second: Notify,
    }

    async fn bootstrap(
        State(script): State<Arc<Script>>,
        Query(query): Query<HashMap<String, String>>,
    ) -> axum::response::Response {
        assert_eq!(query["wait"], "25");
        match query["after"].as_str() {
            "0" => Json(json!({"generation":1,"orb_token":"first-fixture","amp_url":"https://ampcode.com"})).into_response(),
            "1" if script.after_first.fetch_add(1, Ordering::SeqCst) == 0 => StatusCode::SERVICE_UNAVAILABLE.into_response(),
            "1" => Json(json!({"generation":2,"orb_token":"second-fixture","amp_url":"https://tenant.ampcode.com"})).into_response(),
            "2" => {
                script.started_second.notify_one();
                std::future::pending::<axum::response::Response>().await
            }
            _ => panic!("unexpected test bootstrap generation"),
        }
    }

    #[tokio::test]
    async fn bootstrap_retries_a_spawn_failure_and_reaps_old_groups_before_advancing() {
        let directory = Directory::new();
        directory.write_identity(FIRST_IDENTITY, 0o600);
        let script = Arc::new(Script::default());
        let router = Router::new()
            .route("/v1/instance-identity/token", post(mock_token))
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/orb/bootstrap",
                post(bootstrap),
            )
            .with_state(script.clone());
        let (core, http) = server(router, &directory).await;
        let pids = Mutex::new(Vec::<Pid>::new());
        let invocations = AtomicUsize::new(0);
        let launch = |token: &str, url: Option<&str>| {
            let attempt = invocations.fetch_add(1, Ordering::SeqCst);
            if attempt == 0 {
                return Err(std::io::Error::other("fixture exec failure"));
            }
            let mut pids = pids.lock().unwrap();
            if let Some(&old) = pids.last() {
                assert_eq!(kill(old, None), Err(Errno::ESRCH));
                assert_eq!(url, Some("https://tenant.ampcode.com"));
                assert_eq!(token, "second-fixture");
            } else {
                assert_eq!(token, "first-fixture");
                assert!(url.is_none());
            }
            let mut command = Command::new("/usr/bin/sleep");
            command.arg("120").env_clear().env("ORB_TOKEN", token);
            let group = child::Group::spawn(command, child::Output::Discard)?;
            let pid = group.test_pid();
            let args = std::fs::read(format!("/proc/{}/cmdline", pid.as_raw())).unwrap();
            assert!(
                !args
                    .windows(token.len())
                    .any(|window| window == token.as_bytes())
            );
            pids.push(pid);
            Ok(group)
        };
        timeout(
            Duration::from_secs(7),
            supervise(
                &core,
                async { script.started_second.notified().await },
                launch,
            ),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(invocations.load(Ordering::SeqCst), 3);
        for &pid in &*pids.lock().unwrap() {
            assert_eq!(kill(pid, None), Err(Errno::ESRCH));
        }
        http.abort();
    }
}
