use std::path::PathBuf;

use aethermail_types::{
    AccountConfig, AttachmentMeta, CoreError, CoreResult, ExtractionKind, ExtractionResult,
    Folder, ListMessagesQuery, MailStorage, MessageDetail, MessageMutation, MessagePage,
    RuleDefinition, StorageStats,
};

/// SQLite WAL + Zstd/BLAKE3 content-addressed storage manager.
#[derive(Debug, Clone)]
pub struct StorageManager {
    data_dir: PathBuf,
}

impl StorageManager {
    pub fn open(data_dir: impl Into<PathBuf>) -> CoreResult<Self> {
        Ok(Self {
            data_dir: data_dir.into(),
        })
    }

    pub fn data_dir(&self) -> &PathBuf {
        &self.data_dir
    }
}

impl MailStorage for StorageManager {
    fn list_accounts(&self) -> CoreResult<Vec<AccountConfig>> {
        Err(CoreError::NotImplemented("storage::list_accounts".into()))
    }

    fn upsert_account(&self, _account: &AccountConfig) -> CoreResult<AccountConfig> {
        Err(CoreError::NotImplemented("storage::upsert_account".into()))
    }

    fn delete_account(&self, _account_id: &str) -> CoreResult<()> {
        Err(CoreError::NotImplemented("storage::delete_account".into()))
    }

    fn list_folders(&self, _account_id: &str) -> CoreResult<Vec<Folder>> {
        Err(CoreError::NotImplemented("storage::list_folders".into()))
    }

    fn upsert_folder(&self, _folder: &Folder) -> CoreResult<Folder> {
        Err(CoreError::NotImplemented("storage::upsert_folder".into()))
    }

    fn list_messages(&self, _query: &ListMessagesQuery) -> CoreResult<MessagePage> {
        Err(CoreError::NotImplemented("storage::list_messages".into()))
    }

    fn get_message(&self, _message_id: &str) -> CoreResult<MessageDetail> {
        Err(CoreError::NotImplemented("storage::get_message".into()))
    }

    fn mutate_messages(
        &self,
        _message_ids: &[String],
        _mutation: &MessageMutation,
    ) -> CoreResult<u64> {
        Err(CoreError::NotImplemented("storage::mutate_messages".into()))
    }

    fn store_blob(&self, _bytes: &[u8]) -> CoreResult<String> {
        Err(CoreError::NotImplemented("storage::store_blob".into()))
    }

    fn load_blob(&self, _blake3_hash: &str) -> CoreResult<Vec<u8>> {
        Err(CoreError::NotImplemented("storage::load_blob".into()))
    }

    fn get_attachment_meta(&self, _attachment_id: &str) -> CoreResult<AttachmentMeta> {
        Err(CoreError::NotImplemented(
            "storage::get_attachment_meta".into(),
        ))
    }

    fn list_extractions(
        &self,
        _account_id: Option<&str>,
        _kind: Option<ExtractionKind>,
        _limit: u32,
        _offset: u32,
    ) -> CoreResult<Vec<ExtractionResult>> {
        Err(CoreError::NotImplemented("storage::list_extractions".into()))
    }

    fn list_rules(&self) -> CoreResult<Vec<RuleDefinition>> {
        Err(CoreError::NotImplemented("storage::list_rules".into()))
    }

    fn upsert_rule(&self, _rule: &RuleDefinition) -> CoreResult<RuleDefinition> {
        Err(CoreError::NotImplemented("storage::upsert_rule".into()))
    }

    fn delete_rule(&self, _rule_id: &str) -> CoreResult<()> {
        Err(CoreError::NotImplemented("storage::delete_rule".into()))
    }

    fn stats(&self) -> CoreResult<StorageStats> {
        Err(CoreError::NotImplemented("storage::stats".into()))
    }
}
