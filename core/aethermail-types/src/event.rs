use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::extraction::ExtractionResult;

/// Sync execution phase for two-phase IMAP and incremental API sync.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncPhase {
    HeadersFast,
    BodiesBackfill,
    Incremental,
    IdlePush,
}

/// Realtime events pushed from Rust core to Swift via `aether_poll_events`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", content = "payload", rename_all = "snake_case")]
pub enum CoreEvent {
    SyncStarted {
        account_id: String,
        phase: SyncPhase,
    },
    SyncProgress {
        account_id: String,
        folder_id: Option<String>,
        fetched: u32,
        total_hint: Option<u32>,
        phase: SyncPhase,
    },
    SyncCompleted {
        account_id: String,
        new_messages: u32,
        updated_messages: u32,
        phase: SyncPhase,
    },
    SyncFailed {
        account_id: String,
        error: String,
        auth_expired: bool,
    },
    MessagesChanged {
        account_id: String,
        folder_id: Option<String>,
        message_ids: Vec<String>,
    },
    ExtractionDetected {
        message_id: String,
        extraction: ExtractionResult,
    },
    RuleBackfillProgress {
        rule_id: String,
        scanned: u64,
        matched: u64,
        done: bool,
    },
    SendCompleted {
        account_id: String,
        remote_id: Option<String>,
        local_ref: String,
    },
    SendFailed {
        account_id: String,
        local_ref: String,
        error: String,
    },
    #[serde(rename = "oauth_tokens_refreshed")]
    OAuthTokensRefreshed {
        account_id: String,
        access_token: String,
        refresh_token: Option<String>,
        expires_at: Option<DateTime<Utc>>,
        scope: Option<String>,
    },
    CoreLog {
        level: String,
        target: String,
        message: String,
    },
}
