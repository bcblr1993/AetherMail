use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::account::{AccountConfig, CredentialPayload, ProviderKind};
use crate::error::{CoreError, ErrorCode};
use crate::extraction::ExtractionKind;
use crate::mail::{ComposeMessage, ListMessagesQuery, MessageMutation};
use crate::rule::{BackfillRequest, RuleDefinition};
use crate::search::SearchRequest;

/// Runtime configuration passed to `aether_create`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CoreConfig {
    pub data_dir: String,
    pub log_level: Option<String>,
    #[serde(default = "default_enable_search")]
    pub enable_search: bool,
}

fn default_enable_search() -> bool {
    true
}

/// Structured RPC error payload returned inside `RpcResponse`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RpcError {
    pub code: ErrorCode,
    pub message: String,
    pub retryable: bool,
}

impl From<&CoreError> for RpcError {
    fn from(err: &CoreError) -> Self {
        Self {
            code: err.code(),
            message: err.to_string(),
            retryable: err.is_retryable(),
        }
    }
}

/// Frozen RPC method set exposed by `aether_invoke`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "method", content = "params", rename_all = "snake_case")]
pub enum RpcCommand {
    Ping,
    ListAccounts,
    UpsertAccount {
        account: AccountConfig,
    },
    DeleteAccount {
        account_id: String,
    },
    ListFolders {
        account_id: String,
    },
    ListMessages {
        query: ListMessagesQuery,
    },
    ListThreadMessages {
        thread_id: String,
    },
    GetMessage {
        message_id: String,
    },
    MutateMessages {
        message_ids: Vec<String>,
        mutation: MessageMutation,
    },
    GetAttachmentBytes {
        attachment_id: String,
    },
    SearchMessages {
        request: SearchRequest,
    },
    ParseSearchQuery {
        query: String,
    },
    ListExtractions {
        account_id: Option<String>,
        kind: Option<ExtractionKind>,
        limit: u32,
        offset: u32,
    },
    ListRules,
    UpsertRule {
        rule: RuleDefinition,
    },
    DeleteRule {
        rule_id: String,
    },
    RunRuleBackfill {
        request: BackfillRequest,
    },
    SyncAccount {
        account_id: String,
        credentials: CredentialPayload,
        full_sync: bool,
    },
    SendMessage {
        message: ComposeMessage,
        credentials: CredentialPayload,
        local_ref: String,
    },
    BeginOAuth2Pkce {
        provider: ProviderKind,
        client_id: String,
        redirect_uri: String,
        auth_url_override: Option<String>,
    },
    CompleteOAuth2Pkce {
        provider: ProviderKind,
        client_id: String,
        code: String,
        code_verifier: String,
        redirect_uri: String,
        token_url_override: Option<String>,
    },
    FlushPendingMutations {
        account_id: String,
        credentials: CredentialPayload,
    },
    StartIdleWatch {
        account_id: String,
        credentials: CredentialPayload,
    },
    StopIdleWatch {
        account_id: String,
    },
    BackfillHistory {
        account_id: String,
        credentials: CredentialPayload,
        before_uid: Option<u32>,
        page_token: Option<String>,
        batch_limit: u32,
        history_days: Option<u32>,
    },
    GetStorageStats,
    CompactStorage {
        #[serde(default)]
        reextract_smart_data: bool,
    },
}

/// Top-level JSON request envelope passed to `aether_invoke`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcRequest {
    pub id: String,
    #[serde(flatten)]
    pub command: RpcCommand,
}

/// Top-level JSON response envelope returned by `aether_invoke`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcResponse<T = serde_json::Value> {
    pub id: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

impl<T: Serialize> RpcResponse<T> {
    pub fn success(id: impl Into<String>, value: T) -> Self {
        Self {
            id: id.into(),
            ok: true,
            result: Some(value),
            error: None,
        }
    }
}

impl RpcResponse<serde_json::Value> {
    pub fn err(id: impl Into<String>, error: RpcError) -> Self {
        Self {
            id: id.into(),
            ok: false,
            result: None,
            error: Some(error),
        }
    }

    pub fn from_core_error(id: impl Into<String>, error: &CoreError) -> Self {
        Self::err(id, RpcError::from(error))
    }
}

/// Health check response payload for `RpcCommand::Ping`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PingResult {
    pub version: String,
    pub protocol_version: u32,
    pub timestamp: DateTime<Utc>,
}

/// Base64 attachment payload returned by `RpcCommand::GetAttachmentBytes`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachmentBytesResult {
    pub attachment_id: String,
    pub filename: String,
    pub content_type: String,
    pub data_base64: String,
}

/// Response returned by `RpcCommand::BeginOAuth2Pkce`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuth2BeginResult {
    pub authorization_url: String,
    pub state: String,
    pub code_verifier: String,
}

/// Response returned by `RpcCommand::CompleteOAuth2Pkce`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuth2TokenResult {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub expires_at: Option<DateTime<Utc>>,
    pub scope: Option<String>,
}

/// Response returned by `RpcCommand::FlushPendingMutations`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FlushMutationsResult {
    pub flushed: u32,
    pub remaining: u32,
}

/// Response returned by `RpcCommand::BackfillHistory`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackfillHistoryResult {
    pub fetched_count: u32,
    pub oldest_uid: Option<u32>,
    pub next_page_token: Option<String>,
    pub has_more: bool,
    pub total_remote_hint: Option<u32>,
}

/// Response returned by `RpcCommand::CompactStorage`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompactStorageResult {
    pub sqlite_bytes_before: u64,
    pub sqlite_bytes_after: u64,
    pub reclaimed_bytes: u64,
    pub pruned_blobs: u64,
    pub reextracted_messages: u64,
    pub purged_extractions: u64,
}
