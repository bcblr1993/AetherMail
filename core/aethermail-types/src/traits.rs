use async_trait::async_trait;

use crate::account::{AccountConfig, CredentialPayload};
use crate::error::CoreResult;
use crate::extraction::{ExtractionKind, ExtractionResult};
use crate::mail::{
    AttachmentMeta, ComposeMessage, Folder, ListMessagesQuery, MessageDetail, MessageMutation,
    MessagePage, StorageStats,
};
use crate::rule::{BackfillRequest, BackfillResult, RuleDefinition};
use crate::search::{ParsedSearchQuery, SearchRequest, SearchResponse};

/// Parsed email representation produced by `aethermail-auto` before persistence.
#[derive(Debug, Clone)]
pub struct ParsedMimeMessage {
    pub subject: String,
    pub from: crate::mail::EmailAddress,
    pub to: Vec<crate::mail::EmailAddress>,
    pub cc: Vec<crate::mail::EmailAddress>,
    pub bcc: Vec<crate::mail::EmailAddress>,
    pub reply_to: Vec<crate::mail::EmailAddress>,
    pub message_id_header: Option<String>,
    pub sent_at: Option<chrono::DateTime<chrono::Utc>>,
    pub text_body: Option<String>,
    pub html_body: Option<String>,
    pub sanitized_html_body: Option<String>,
    pub tracking_pixels_stripped: u32,
    pub snippet: String,
    pub headers: Vec<crate::mail::HeaderPair>,
    pub attachments: Vec<ParsedAttachment>,
}

/// Raw decoded MIME attachment ready for content-addressed blob storage.
#[derive(Debug, Clone)]
pub struct ParsedAttachment {
    pub filename: String,
    pub content_type: String,
    pub content_id: Option<String>,
    pub is_inline: bool,
    pub bytes: Vec<u8>,
}

/// Sync result summary returned by a sync provider.
#[derive(Debug, Clone, Default)]
pub struct SyncOutcome {
    pub new_messages: u32,
    pub updated_messages: u32,
    pub next_cursor: Option<String>,
}

/// Contract implemented by `aethermail-storage`.
pub trait MailStorage: Send + Sync {
    fn list_accounts(&self) -> CoreResult<Vec<AccountConfig>>;
    fn upsert_account(&self, account: &AccountConfig) -> CoreResult<AccountConfig>;
    fn delete_account(&self, account_id: &str) -> CoreResult<()>;

    fn list_folders(&self, account_id: &str) -> CoreResult<Vec<Folder>>;
    fn upsert_folder(&self, folder: &Folder) -> CoreResult<Folder>;

    fn list_messages(&self, query: &ListMessagesQuery) -> CoreResult<MessagePage>;
    fn get_message(&self, message_id: &str) -> CoreResult<MessageDetail>;
    fn mutate_messages(&self, message_ids: &[String], mutation: &MessageMutation) -> CoreResult<u64>;
    fn set_message_category(
        &self,
        _message_ids: &[String],
        _category: crate::mail::MessageCategory,
    ) -> CoreResult<u64> {
        Ok(0)
    }

    fn store_blob(&self, bytes: &[u8]) -> CoreResult<String>;
    fn load_blob(&self, blake3_hash: &str) -> CoreResult<Vec<u8>>;
    fn get_attachment_meta(&self, attachment_id: &str) -> CoreResult<AttachmentMeta>;

    fn list_extractions(
        &self,
        account_id: Option<&str>,
        kind: Option<ExtractionKind>,
        limit: u32,
        offset: u32,
    ) -> CoreResult<Vec<ExtractionResult>>;

    fn list_rules(&self) -> CoreResult<Vec<RuleDefinition>>;
    fn upsert_rule(&self, rule: &RuleDefinition) -> CoreResult<RuleDefinition>;
    fn delete_rule(&self, rule_id: &str) -> CoreResult<()>;

    fn stats(&self) -> CoreResult<StorageStats>;
}

/// Contract implemented by `aethermail-search`.
pub trait SearchEngine: Send + Sync {
    fn parse_query(&self, raw: &str) -> CoreResult<ParsedSearchQuery>;
    fn index_message(&self, message: &MessageDetail) -> CoreResult<()>;
    fn delete_message(&self, message_id: &str) -> CoreResult<()>;
    fn commit(&self) -> CoreResult<()>;
    fn search(&self, request: &SearchRequest) -> CoreResult<SearchResponse>;
}

/// Contract implemented by `aethermail-auto`.
pub trait AutoProcessor: Send + Sync {
    fn parse_mime(&self, raw_rfc822: &[u8]) -> CoreResult<ParsedMimeMessage>;
    fn strip_tracking_pixels(&self, html: &str) -> (String, u32);
    fn extract(&self, message: &MessageDetail) -> Option<ExtractionResult>;
    fn evaluate_rules(
        &self,
        rules: &[RuleDefinition],
        message: &MessageDetail,
    ) -> Vec<crate::rule::RuleAction>;
    fn run_backfill(
        &self,
        storage: &dyn MailStorage,
        request: &BackfillRequest,
    ) -> CoreResult<BackfillResult>;
}

/// Contract implemented by `aethermail-sync` providers.
#[async_trait]
pub trait SyncProvider: Send + Sync {
    async fn sync_account(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        full_sync: bool,
    ) -> CoreResult<SyncOutcome>;

    async fn send_message(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        message: &ComposeMessage,
    ) -> CoreResult<Option<String>>;
}
