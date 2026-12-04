use aethermail_types::{
    AccountConfig, ComposeMessage, CoreError, CoreResult, CredentialPayload, SyncOutcome,
    SyncProvider,
};
use async_trait::async_trait;

/// Sync coordinator dispatching across Gmail REST, MS Graph, and IMAP/SMTP providers.
#[derive(Debug, Default, Clone)]
pub struct MailSyncCoordinator;

impl MailSyncCoordinator {
    pub fn new() -> Self {
        Self
    }
}

#[async_trait]
impl SyncProvider for MailSyncCoordinator {
    async fn sync_account(
        &self,
        _account: &AccountConfig,
        _credentials: &CredentialPayload,
        _full_sync: bool,
    ) -> CoreResult<SyncOutcome> {
        Err(CoreError::NotImplemented("sync::sync_account".into()))
    }

    async fn send_message(
        &self,
        _account: &AccountConfig,
        _credentials: &CredentialPayload,
        _message: &ComposeMessage,
    ) -> CoreResult<Option<String>> {
        Err(CoreError::NotImplemented("sync::send_message".into()))
    }
}
