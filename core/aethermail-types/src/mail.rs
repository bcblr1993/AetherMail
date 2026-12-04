use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::extraction::ExtractionResult;

/// Canonical mailbox folder roles.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FolderRole {
    Inbox,
    Sent,
    Drafts,
    Trash,
    Spam,
    Archive,
    Starred,
    AllMail,
    Custom,
}

/// Mailbox folder metadata and sync state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Folder {
    pub id: String,
    pub account_id: String,
    pub remote_id: String,
    pub name: String,
    pub role: FolderRole,
    pub unread_count: u32,
    pub total_count: u32,
    pub uid_validity: Option<u32>,
    pub sync_cursor: Option<String>,
}

/// Parsed email address pair.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EmailAddress {
    pub name: Option<String>,
    pub address: String,
}

/// Attachment metadata referencing a content-addressed BLAKE3 blob.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachmentMeta {
    pub id: String,
    pub message_id: String,
    pub filename: String,
    pub content_type: String,
    pub size_bytes: u64,
    pub content_id: Option<String>,
    pub is_inline: bool,
    pub blake3_hash: String,
}

/// High-level semantic category assigned by auto-classification or rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum MessageCategory {
    #[default]
    Normal,
    Otp,
    Bill,
    Logistics,
    Newsletter,
    Notification,
}

/// Lightweight message summary used in inbox lists and search hits.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageSummary {
    pub id: String,
    pub account_id: String,
    pub folder_id: String,
    pub thread_id: Option<String>,
    pub remote_id: String,
    pub uid: Option<u32>,
    pub message_id_header: Option<String>,
    pub subject: String,
    pub from: EmailAddress,
    pub to: Vec<EmailAddress>,
    pub snippet: String,
    pub received_at: DateTime<Utc>,
    pub sent_at: Option<DateTime<Utc>>,
    pub is_read: bool,
    pub is_starred: bool,
    pub has_attachments: bool,
    pub category: MessageCategory,
    pub labels: Vec<String>,
    pub tracking_pixels_stripped: u32,
}

/// Raw MIME header pair.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeaderPair {
    pub name: String,
    pub value: String,
}

/// Full message payload for the reader pane.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MessageDetail {
    pub summary: MessageSummary,
    pub cc: Vec<EmailAddress>,
    pub bcc: Vec<EmailAddress>,
    pub reply_to: Vec<EmailAddress>,
    pub text_body: Option<String>,
    pub html_body: Option<String>,
    pub sanitized_html_body: Option<String>,
    pub raw_blake3_hash: String,
    pub attachments: Vec<AttachmentMeta>,
    pub extraction: Option<ExtractionResult>,
    pub headers: Vec<HeaderPair>,
}

/// Attachment payload for outgoing compose messages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposeAttachment {
    pub filename: String,
    pub content_type: String,
    pub data_base64: String,
}

/// Outgoing message payload for SMTP / REST send.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposeMessage {
    pub account_id: String,
    pub to: Vec<EmailAddress>,
    pub cc: Vec<EmailAddress>,
    pub bcc: Vec<EmailAddress>,
    pub subject: String,
    pub text_body: Option<String>,
    pub html_body: Option<String>,
    pub in_reply_to: Option<String>,
    pub references: Vec<String>,
    pub attachments: Vec<ComposeAttachment>,
}

/// Keyset pagination cursor ordered descending by `(received_at_ms, message_id)`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PageCursor {
    pub received_at_ms: i64,
    pub message_id: String,
}

/// Query parameters for listing messages from SQLite storage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct ListMessagesQuery {
    pub account_id: Option<String>,
    pub folder_id: Option<String>,
    pub folder_role: Option<FolderRole>,
    pub category: Option<MessageCategory>,
    pub unread_only: Option<bool>,
    pub starred_only: Option<bool>,
    pub cursor: Option<PageCursor>,
    pub limit: u32,
}

/// Paginated message summary list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessagePage {
    pub items: Vec<MessageSummary>,
    pub next_cursor: Option<PageCursor>,
    pub total_estimate: Option<u64>,
}

/// Mutation applied to one or more messages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", content = "params", rename_all = "snake_case")]
pub enum MessageMutation {
    MarkRead(bool),
    MarkStarred(bool),
    MoveToFolder { folder_id: String },
    AddLabel(String),
    RemoveLabel(String),
    Delete { permanent: bool },
}

/// Storage utilization and deduplication statistics.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StorageStats {
    pub account_count: u64,
    pub message_count: u64,
    pub unique_blob_count: u64,
    pub logical_blob_bytes: u64,
    pub physical_blob_bytes: u64,
    pub sqlite_bytes: u64,
    pub wal_bytes: u64,
}
