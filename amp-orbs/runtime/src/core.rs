use std::{
    os::unix::fs::MetadataExt as _,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use nix::libc;
use reqwest::{Client, StatusCode, Url, header::RETRY_AFTER, redirect::Policy};
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    io::AsyncReadExt,
    sync::{Mutex, Semaphore},
    time::{Instant, sleep, sleep_until, timeout},
};

const IDENTITY: &str = "/run/ghostrack/identity";
const DEFAULT_ORIGIN: &str = "https://api.ghostrack.io";
const GUEST_PATH: &str = "/api/mut/v1/apps/amp_orbs/guest";
const POLL_TIMEOUT: Duration = Duration::from_secs(40);
const SHORT_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_REQUEST: usize = 128 * 1024;

/// The current UTC time as `YYYY-MM-DDTHH:MM:SSZ`.
pub fn timestamp() -> String {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_secs());
    format_timestamp(seconds)
}

fn format_timestamp(seconds: u64) -> String {
    let (days, time) = (seconds / 86_400, seconds % 86_400);
    // Days since 1970 to a civil date (Howard Hinnant's algorithm).
    let shifted = days + 719_468;
    let era = shifted / 146_097;
    let day_of_era = shifted % 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let march_month = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * march_month + 2) / 5 + 1;
    let month = if march_month < 10 {
        march_month + 3
    } else {
        march_month - 9
    };
    let year = era * 400 + year_of_era + u64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        time / 3600,
        time / 60 % 60,
        time % 60
    )
}

#[derive(Clone, Copy)]
pub enum Failure {
    Status(StatusCode, Option<Duration>),
    Unavailable,
    Invalid,
}

impl Failure {
    pub fn transient(self) -> bool {
        match self {
            Self::Unavailable => true,
            Self::Status(status, _) => {
                status.is_server_error()
                    || matches!(
                        status,
                        StatusCode::UNAUTHORIZED
                            | StatusCode::TOO_MANY_REQUESTS
                            | StatusCode::REQUEST_TIMEOUT
                    )
            }
            Self::Invalid => false,
        }
    }

    pub fn backoff(self, backoff: &mut Backoff) -> Duration {
        let delay = backoff.take();
        if let Self::Status(_, Some(retry)) = self {
            return delay.max(retry);
        }
        delay
    }

    pub fn log(self, operation: &str) {
        match self {
            Self::Status(status, _) => log!("{operation} returned HTTP {}", status.as_u16()),
            Self::Unavailable => log!("{operation} unavailable"),
            Self::Invalid => log!("invalid {operation} response"),
        }
    }
}

pub struct Backoff {
    next: Duration,
    limit: Duration,
}

impl Default for Backoff {
    fn default() -> Self {
        Self::new(Duration::from_millis(250), Duration::from_secs(15))
    }
}

impl Backoff {
    /// Waits `first`, then doubles each time up to `limit`.
    pub fn new(first: Duration, limit: Duration) -> Self {
        Self { next: first, limit }
    }

    pub fn take(&mut self) -> Duration {
        let wait = self.next;
        self.next = (wait * 2).min(self.limit);
        wait
    }
}

struct Bearer {
    token: String,
    renew: Instant,
}

pub struct Core {
    client: Client,
    origin: Url,
    identity: PathBuf,
    identity_owner: u32,
    bearer: Mutex<Option<Arc<Bearer>>>,
    pacing: Mutex<Instant>,
    slots: Semaphore,
}

fn origin(raw: &str) -> Result<Url, &'static str> {
    let invalid = "invalid GhostRack core HTTPS origin";
    let host = raw.strip_prefix("https://").ok_or(invalid)?;
    let authority = host.strip_suffix('/').unwrap_or(host);
    if authority.is_empty()
        || authority
            .bytes()
            .any(|byte| b"/\\@?#%".contains(&byte) || !byte.is_ascii_graphic())
    {
        return Err(invalid);
    }
    let url = Url::parse(raw).map_err(|_| invalid)?;
    if url.host_str().is_none() || url.path() != "/" {
        return Err(invalid);
    }
    Ok(url)
}

fn client(https: bool) -> Result<Client, &'static str> {
    Client::builder()
        .no_proxy()
        .redirect(Policy::none())
        .https_only(https)
        .connect_timeout(Duration::from_secs(5))
        .build()
        .map_err(|_| "could not initialize the HTTPS client")
}

impl Core {
    pub fn new() -> Result<Self, &'static str> {
        let raw = match std::env::var("GHOSTRACK_CORE_ORIGIN") {
            Ok(raw) => raw,
            Err(std::env::VarError::NotPresent) => DEFAULT_ORIGIN.to_owned(),
            Err(std::env::VarError::NotUnicode(_)) => {
                return Err("invalid GhostRack core HTTPS origin");
            }
        };
        Ok(Self::with_config(
            client(true)?,
            origin(&raw)?,
            IDENTITY.into(),
            0,
        ))
    }

    fn with_config(client: Client, origin: Url, identity: PathBuf, identity_owner: u32) -> Self {
        Self {
            client,
            origin,
            identity,
            identity_owner,
            bearer: Mutex::new(None),
            pacing: Mutex::new(Instant::now()),
            slots: Semaphore::new(4),
        }
    }

    async fn exchange(&self) -> Result<Bearer, Failure> {
        #[derive(Serialize)]
        struct Identity {
            secret: String,
            app: &'static str,
        }
        #[derive(serde::Deserialize)]
        struct Token {
            token: String,
        }
        let renew = Instant::now() + Duration::from_mins(12);
        let secret = identity(&self.identity, self.identity_owner).await?;
        let request = self
            .client
            .post(self.url("/v1/instance-identity/token"))
            .timeout(SHORT_TIMEOUT)
            .json(&Identity {
                secret,
                app: "amp_orbs",
            });
        let token: Token = read(send(request).await?, 16 * 1024).await?;
        if token.token.is_empty() || !token.token.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(Failure::Invalid);
        }
        Ok(Bearer {
            token: token.token,
            renew,
        })
    }

    fn url(&self, path: &str) -> Url {
        self.origin.join(path).expect("fixed core path")
    }

    async fn bearer(&self) -> Result<Arc<Bearer>, Failure> {
        let mut cached = self.bearer.lock().await;
        if let Some(current) = &*cached
            && current.renew > Instant::now()
        {
            return Ok(current.clone());
        }
        // Only one exchange (including its backoff) can run per guest.
        let issue = async {
            let mut backoff = Backoff::default();
            loop {
                match self.exchange().await {
                    Err(error) if error.transient() => sleep(error.backoff(&mut backoff)).await,
                    result => return result,
                }
            }
        };
        let token = Arc::new(
            timeout(Duration::from_mins(1), issue)
                .await
                .map_err(|_| Failure::Unavailable)??,
        );
        *cached = Some(token.clone());
        Ok(token)
    }

    pub async fn post<T: DeserializeOwned>(
        &self,
        path: &'static str,
        query: &[(&str, &str)],
        body: Option<&impl Serialize>,
        poll: bool,
        expected: StatusCode,
        limit: usize,
    ) -> Result<Option<T>, Failure> {
        let token = self.bearer().await?;
        let body = body
            .map(serde_json::to_vec)
            .transpose()
            .map_err(|_| Failure::Invalid)?;
        if body.as_ref().is_some_and(|body| body.len() > MAX_REQUEST) {
            return Err(Failure::Invalid);
        }
        let _slot = self.slots.acquire().await.expect("request semaphore open");
        {
            let mut next = self.pacing.lock().await;
            sleep_until(*next).await;
            *next = Instant::now() + Duration::from_millis(125);
        }
        let mut request = self
            .client
            .post(self.url(&format!("{GUEST_PATH}{path}")))
            .query(query)
            .bearer_auth(&token.token)
            .timeout(if poll { POLL_TIMEOUT } else { SHORT_TIMEOUT });
        if let Some(body) = body {
            request = request
                .header(reqwest::header::CONTENT_TYPE, "application/json")
                .body(body);
        }
        match send(request).await {
            Err(error @ Failure::Status(StatusCode::UNAUTHORIZED, _)) => {
                let mut cached = self.bearer.lock().await;
                if cached
                    .as_ref()
                    .is_some_and(|cached| Arc::ptr_eq(cached, &token))
                {
                    *cached = None;
                }
                Err(error)
            }
            Err(error) => Err(error),
            Ok(response)
                if response.status() == StatusCode::NO_CONTENT && expected == StatusCode::OK =>
            {
                Ok(None)
            }
            Ok(response) if response.status() == expected => read(response, limit).await.map(Some),
            Ok(_) => Err(Failure::Invalid),
        }
    }
}

async fn identity(path: &Path, owner: u32) -> Result<String, Failure> {
    let mut options = tokio::fs::OpenOptions::new();
    options
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    let file = options.open(path).await.map_err(|_| Failure::Unavailable)?;
    let metadata = file.metadata().await.map_err(|_| Failure::Unavailable)?;
    if !metadata.is_file()
        || metadata.uid() != owner
        || !matches!(metadata.mode() & 0o7777, 0o400 | 0o600)
        || !matches!(metadata.len(), 64 | 65)
    {
        return Err(Failure::Invalid);
    }
    let mut data = Vec::with_capacity(65);
    file.take(65)
        .read_to_end(&mut data)
        .await
        .map_err(|_| Failure::Unavailable)?;
    let hex = data.strip_suffix(b"\n").unwrap_or(&data);
    if hex.len() != 64
        || !hex
            .iter()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(byte))
    {
        return Err(Failure::Invalid);
    }
    String::from_utf8(hex.to_vec()).map_err(|_| Failure::Invalid)
}

async fn send(request: reqwest::RequestBuilder) -> Result<reqwest::Response, Failure> {
    let response = request.send().await.map_err(|_| Failure::Unavailable)?;
    let status = response.status();
    if !status.is_success() {
        let retry = response
            .headers()
            .get(RETRY_AFTER)
            .and_then(|header| header.to_str().ok())
            .and_then(|value| value.parse::<u64>().ok())
            .map(Duration::from_secs);
        return Err(Failure::Status(status, retry));
    }
    Ok(response)
}

async fn read<T: DeserializeOwned>(
    mut response: reqwest::Response,
    limit: usize,
) -> Result<T, Failure> {
    if response
        .content_length()
        .is_some_and(|length| length > limit as u64)
    {
        return Err(Failure::Invalid);
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| Failure::Unavailable)? {
        if chunk.len() > limit - body.len() {
            return Err(Failure::Invalid);
        }
        body.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&body).map_err(|_| Failure::Invalid)
}

#[cfg(test)]
pub mod tests {
    use super::*;

    #[test]
    fn timestamps_are_utc_dates() {
        assert_eq!(format_timestamp(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_timestamp(951_782_400), "2000-02-29T00:00:00Z");
        assert_eq!(format_timestamp(1_797_956_102), "2026-12-22T16:15:02Z");
        assert_eq!(format_timestamp(4_107_542_399), "2100-02-28T23:59:59Z");
    }
    use axum::{
        Json, Router, extract::State, http::HeaderMap, response::IntoResponse, routing::post,
    };
    use serde_json::{Value, json};
    use std::{
        os::unix::fs::{DirBuilderExt as _, PermissionsExt as _},
        sync::atomic::{AtomicUsize, Ordering},
    };
    use tokio::{net::TcpListener, task::JoinHandle};
    use uuid::Uuid;

    pub const FIRST_IDENTITY: &str =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const SECOND_IDENTITY: &str =
        "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

    pub struct Directory(pub PathBuf);

    impl Directory {
        pub fn new() -> Self {
            let path = std::env::temp_dir().join(format!("amp-{}", Uuid::new_v4().simple()));
            std::fs::DirBuilder::new()
                .mode(0o700)
                .create(&path)
                .unwrap();
            Self(path)
        }

        pub fn write_identity(&self, secret: &str, mode: u32) {
            let path = self.0.join("identity");
            if path.exists() {
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
            std::fs::write(&path, secret).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
        }
    }

    impl Drop for Directory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    pub async fn server(app: Router, directory: &Directory) -> (Arc<Core>, JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let core = Core::with_config(
            client(false).unwrap(),
            Url::parse(&format!("http://{addr}")).unwrap(),
            directory.0.join("identity"),
            nix::unistd::geteuid().as_raw(),
        );
        let handle = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        (Arc::new(core), handle)
    }

    pub async fn mock_token(Json(body): Json<Value>) -> Json<Value> {
        assert_eq!(body, json!({"secret":FIRST_IDENTITY,"app":"amp_orbs"}));
        Json(json!({"token":"fixture-bearer"}))
    }

    #[test]
    fn only_absolute_https_origins() {
        for valid in [
            "https://api.ghostrack.io",
            "https://API.ghostrack.io/",
            "https://[::1]:8443",
        ] {
            assert!(origin(valid).is_ok(), "{valid}");
        }
        for invalid in [
            "http://api.ghostrack.io",
            "https:///api.ghostrack.io",
            "https://user@api.ghostrack.io",
            "https://api.ghostrack.io/..",
            "https://api.ghostrack.io?",
            "https://api.ghostrack.io#",
            "https://api.ghostrack.io/path",
            "https://api.ghostrack.io\\",
            "https://@api.ghostrack.io",
        ] {
            assert!(origin(invalid).is_err(), "{invalid}");
        }
    }

    #[tokio::test]
    async fn local_identity_checks_owner_mode_and_exact_file() {
        let dir = Directory::new();
        let path = dir.0.join("identity");
        let uid = nix::unistd::geteuid().as_raw();
        dir.write_identity(&format!("{FIRST_IDENTITY}\n"), 0o400);
        assert_eq!(
            identity(&path, uid).await.ok().as_deref(),
            Some(FIRST_IDENTITY)
        );
        assert!(matches!(
            identity(&path, uid ^ 1).await,
            Err(Failure::Invalid)
        ));
        dir.write_identity(FIRST_IDENTITY, 0o644);
        assert!(matches!(identity(&path, uid).await, Err(Failure::Invalid)));
        dir.write_identity(&format!("{FIRST_IDENTITY}xy"), 0o600);
        assert!(matches!(identity(&path, uid).await, Err(Failure::Invalid)));
        let symlink = dir.0.join("link");
        dir.write_identity(FIRST_IDENTITY, 0o600);
        std::os::unix::fs::symlink(&path, &symlink).unwrap();
        assert!(identity(&symlink, uid).await.is_err());
    }

    #[derive(Default)]
    struct RequestCount {
        exchanges: AtomicUsize,
        active: AtomicUsize,
        high: AtomicUsize,
        calls: std::sync::Mutex<Vec<Instant>>,
    }

    async fn exchange(
        State(state): State<Arc<RequestCount>>,
        Json(body): Json<Value>,
    ) -> impl IntoResponse {
        let count = state.exchanges.fetch_add(1, Ordering::SeqCst);
        assert_eq!(body["app"], "amp_orbs");
        if count < 3 {
            assert_eq!(body["secret"], FIRST_IDENTITY);
        } else {
            assert_eq!(body["secret"], SECOND_IDENTITY);
        }
        match count {
            0 => StatusCode::UNAUTHORIZED.into_response(),
            1 => (StatusCode::TOO_MANY_REQUESTS, [(RETRY_AFTER, "1")]).into_response(),
            2 => Json(json!({"token":"fixture-old"})).into_response(),
            _ => Json(json!({"token":"fixture-new"})).into_response(),
        }
    }

    async fn guest(
        State(state): State<Arc<RequestCount>>,
        headers: HeaderMap,
    ) -> impl IntoResponse {
        match headers[reqwest::header::AUTHORIZATION].to_str().unwrap() {
            "Bearer fixture-old" => return StatusCode::UNAUTHORIZED.into_response(),
            "Bearer fixture-new" => {}
            _ => panic!("test server must get its own bearer"),
        }
        let active = state.active.fetch_add(1, Ordering::SeqCst) + 1;
        state.high.fetch_max(active, Ordering::SeqCst);
        state.calls.lock().unwrap().push(Instant::now());
        sleep(Duration::from_millis(550)).await;
        state.active.fetch_sub(1, Ordering::SeqCst);
        Json(json!({"ok":true})).into_response()
    }

    #[tokio::test]
    async fn serializes_exchange_paces_bursts_and_invalidates_only_the_rejected_bearer() {
        let dir = Directory::new();
        dir.write_identity(FIRST_IDENTITY, 0o600);
        let state = Arc::new(RequestCount::default());
        let route = Router::new()
            .route("/v1/instance-identity/token", post(exchange))
            .route("/api/mut/v1/apps/amp_orbs/guest/test", post(guest))
            .with_state(state.clone());
        let (core, server) = server(route, &dir).await;
        let start = Instant::now();
        assert!(matches!(
            core.post::<Value>("/test", &[], None::<&()>, false, StatusCode::OK, 1024)
                .await,
            Err(Failure::Status(StatusCode::UNAUTHORIZED, _))
        ));
        assert!(start.elapsed() >= Duration::from_millis(1250));
        dir.write_identity(SECOND_IDENTITY, 0o600);

        let mut tasks = tokio::task::JoinSet::new();
        for _ in 0..10 {
            let core = core.clone();
            tasks.spawn(async move {
                assert!(matches!(
                    core.post::<Value>("/test", &[], None::<&()>, false, StatusCode::OK, 1024)
                        .await,
                    Ok(Some(_))
                ));
            });
        }
        while let Some(result) = tasks.join_next().await {
            result.unwrap();
        }
        assert_eq!(state.exchanges.load(Ordering::SeqCst), 4);
        assert_eq!(state.high.load(Ordering::SeqCst), 4);
        let calls = state.calls.lock().unwrap();
        assert_eq!(calls.len(), 10);
        for window in calls.windows(9) {
            assert!(window[8] - window[0] >= Duration::from_millis(975));
        }
        drop(calls);
        server.abort();
    }

    #[tokio::test]
    async fn a_cancelled_request_does_not_hold_request_capacity_and_redirects_are_refused() {
        let dir = Directory::new();
        dir.write_identity(FIRST_IDENTITY, 0o600);
        let route = Router::new()
            .route("/v1/instance-identity/token", post(mock_token))
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/slow",
                post(|| async { std::future::pending::<()>().await }),
            )
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/redirect",
                post(|| async {
                    (
                        StatusCode::TEMPORARY_REDIRECT,
                        [(
                            reqwest::header::LOCATION,
                            "/api/mut/v1/apps/amp_orbs/guest/slow",
                        )],
                    )
                }),
            )
            .route(
                "/api/mut/v1/apps/amp_orbs/guest/large",
                post(|| async { "x".repeat(2048) }),
            );
        let (core, server) = server(route, &dir).await;
        for _ in 0..4 {
            let request = core.post::<Value>("/slow", &[], None::<&()>, true, StatusCode::OK, 1024);
            assert!(timeout(Duration::from_millis(150), request).await.is_err());
        }
        assert!(matches!(
            core.post::<Value>("/redirect", &[], None::<&()>, false, StatusCode::OK, 1024)
                .await,
            Err(Failure::Status(StatusCode::TEMPORARY_REDIRECT, _))
        ));
        assert!(matches!(
            core.post::<Value>("/large", &[], None::<&()>, false, StatusCode::OK, 1024)
                .await,
            Err(Failure::Invalid)
        ));
        server.abort();
    }
}
