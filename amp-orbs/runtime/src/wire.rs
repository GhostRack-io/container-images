use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub fn amp_origin(url: Option<&str>) -> Result<Option<String>, ()> {
    let Some(url) = url else { return Ok(None) };
    let rest = url.strip_prefix("https://").ok_or(())?;
    let host = rest.strip_suffix('/').unwrap_or(rest).to_ascii_lowercase();
    if host == "ampcode.com" {
        return Ok(None);
    }
    let sub = host.strip_suffix(".ampcode.com").ok_or(())?;
    if host.len() > 253
        || !sub.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        })
    {
        return Err(());
    }
    Ok(Some(format!("https://{host}")))
}

#[derive(Deserialize)]
pub struct Bootstrap {
    pub generation: i64,
    pub orb_token: String,
    pub amp_url: Option<String>,
}

#[derive(Clone, Copy, Eq, Hash, Ord, PartialEq, PartialOrd, Deserialize, Serialize)]
pub struct Assignment {
    pub account_id: Uuid,
    pub assignment_epoch: i64,
}

#[derive(Deserialize)]
pub struct Connection {
    #[serde(flatten)]
    pub assignment: Assignment,
    pub amp_token: String,
    pub amp_url: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CoordinatorState {
    Active,
    Draining,
    Retired,
}

#[derive(Deserialize)]
pub struct Connections {
    pub version: String,
    pub state: CoordinatorState,
    #[serde(rename = "connections")]
    pub entries: Vec<Connection>,
    #[serde(default)]
    pub releases: Vec<Assignment>,
}

#[derive(Clone, Copy, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderState {
    Starting,
    Running,
    Stopped,
    Failed,
}

#[derive(Clone, Copy, PartialEq, Serialize)]
pub struct Report {
    #[serde(flatten)]
    pub assignment: Assignment,
    pub provider_state: ProviderState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<&'static str>,
}

#[derive(Deserialize, Serialize)]
pub struct Operation {
    #[serde(rename = "operation")]
    pub name: String,
    pub orb_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orb_image: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orb_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orb_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub amp_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot_id: Option<String>,
}

impl Operation {
    pub fn valid(&self) -> bool {
        (1..=128).contains(&self.orb_id.len())
            && self.orb_id.bytes().all(|byte| byte.is_ascii_graphic())
            && match (self.name.as_str(), self.orb_token.as_deref()) {
                ("spawn", Some(token)) => {
                    (1..=4096).contains(&token.len())
                        && token.bytes().all(|byte| byte.is_ascii_graphic())
                }
                ("pause" | "delete", None) => true,
                _ => false,
            }
            && amp_origin(self.amp_url.as_deref()).is_ok()
    }
}

#[derive(Deserialize, Serialize)]
pub struct DispatchRequest {
    pub key: Uuid,
    pub request_id: Uuid,
    pub operation: Operation,
}

#[derive(Serialize)]
pub struct JobRequest<'a> {
    pub request_id: Uuid,
    #[serde(flatten)]
    pub assignment: Assignment,
    #[serde(flatten)]
    pub operation: &'a Operation,
}

#[derive(Deserialize)]
pub struct Accepted {
    pub job_id: Uuid,
}

#[derive(Serialize)]
pub struct Waited {
    pub job_id: Uuid,
    pub after: usize,
}

#[derive(Deserialize)]
pub struct Batch {
    pub jobs: Vec<Progress>,
    pub unknown: Vec<Uuid>,
}

#[derive(Deserialize)]
pub struct Progress {
    pub job_id: Uuid,
    pub state: JobState,
    pub lines: Vec<LogLine>,
    pub next: usize,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JobState {
    Done,
    Failed,
    #[serde(other)]
    Pending,
}

#[derive(Deserialize)]
pub struct LogLine {
    pub line: String,
}

#[derive(Deserialize, Serialize)]
pub struct Update {
    pub lines: Vec<String>,
    pub result: Option<Outcome>,
}

#[derive(Clone, Copy, Deserialize, Serialize)]
pub enum Outcome {
    Done,
    Failed,
    Refused,
    Unknown,
}

impl Outcome {
    pub fn result(self) -> Result<(), &'static str> {
        match self {
            Self::Done => Ok(()),
            Self::Failed => Err("the orb job failed"),
            Self::Refused => Err("the orb job was refused"),
            Self::Unknown => Err("the orb job was not found"),
        }
    }
}
