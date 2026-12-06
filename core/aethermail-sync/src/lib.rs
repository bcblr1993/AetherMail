pub mod gmail;
pub mod http_util;
pub mod imap;
pub mod ms_graph;
pub mod oauth;
pub mod scheduler;
pub mod smtp;
pub mod tls;

use std::collections::HashMap;

use aethermail_types::{
    AccountConfig, AuthKind, ComposeMessage, CoreEvent, CoreResult, CredentialPayload,
    EmailAddress, Folder, MessageMutation, OAuth2BeginResult, OAuth2TokenResult, ProviderKind,
    SyncOutcome, SyncPhase, SyncProvider,
};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use tokio::sync::{mpsc, watch};

pub use scheduler::SyncScheduler;

/// Retry/backoff configuration for rate-limited REST/IMAP/SMTP operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetryPolicy {
    pub max_attempts: u32,
    pub initial_backoff_ms: u64,
    pub max_backoff_ms: u64,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            max_attempts: 4,
            initial_backoff_ms: 250,
            max_backoff_ms: 4_000,
        }
    }
}

/// Options controlling incremental, two-phase, and rate-limited sync.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyncOptions {
    pub cursor: Option<String>,
    pub phase: SyncPhase,
    pub hot_window_days: u32,
    pub batch_limit: Option<u32>,
    pub before_uid: Option<u32>,
    pub page_token: Option<String>,
    pub history_days: Option<u32>,
    pub expected_uid_validity: Option<u32>,
    pub folder_cursors: HashMap<String, String>,
    pub retry_policy: RetryPolicy,
}

impl Default for SyncOptions {
    fn default() -> Self {
        Self {
            cursor: None,
            phase: SyncPhase::Incremental,
            hot_window_days: 30,
            batch_limit: None,
            before_uid: None,
            page_token: None,
            history_days: None,
            expected_uid_validity: None,
            folder_cursors: HashMap::new(),
            retry_policy: RetryPolicy::default(),
        }
    }
}

/// Normalized message returned by a sync provider before MIME/storage persistence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FetchedMessage {
    pub remote_id: String,
    pub thread_id: Option<String>,
    pub folder_remote_id: String,
    pub uid: Option<u32>,
    pub subject: String,
    pub from: EmailAddress,
    pub to: Vec<EmailAddress>,
    pub cc: Vec<EmailAddress>,
    pub snippet: String,
    pub received_at: DateTime<Utc>,
    pub sent_at: Option<DateTime<Utc>>,
    pub is_read: bool,
    pub is_starred: bool,
    pub has_attachments: bool,
    pub labels: Vec<String>,
    pub text_body: Option<String>,
    pub html_body: Option<String>,
    pub raw_rfc822: Option<Vec<u8>>,
}

/// Rich sync result containing fetched messages, folder state, and updated cursor.
#[derive(Debug, Clone)]
pub struct SyncBatchOutcome {
    pub outcome: SyncOutcome,
    pub phase: SyncPhase,
    pub folders: Vec<Folder>,
    pub fetched_messages: Vec<FetchedMessage>,
    pub deleted_remote_ids: Vec<String>,
    pub updated_credentials: Option<CredentialPayload>,
    pub oldest_uid: Option<u32>,
    pub next_page_token: Option<String>,
    pub has_more_history: bool,
    pub total_remote_hint: Option<u32>,
    pub uid_validity: Option<u32>,
    pub folder_cursors: HashMap<String, String>,
}

/// Queued outgoing email awaiting retryable delivery.
#[derive(Debug, Clone)]
pub struct OutboxEntry {
    pub local_ref: String,
    pub account: AccountConfig,
    pub credentials: CredentialPayload,
    pub message: ComposeMessage,
    pub attempts: u32,
}

/// Sync coordinator dispatching across Gmail REST, MS Graph, and IMAP/SMTP providers.
#[derive(Debug, Clone)]
pub struct MailSyncCoordinator {
    http: reqwest::Client,
}

impl Default for MailSyncCoordinator {
    fn default() -> Self {
        Self::new()
    }
}

impl MailSyncCoordinator {
    pub fn new() -> Self {
        let http = reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(20))
            .timeout(std::time::Duration::from_secs(45))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Self { http }
    }

    /// Generates an OAuth2 PKCE authorization URL, state, and verifier.
    pub fn begin_oauth2_pkce(
        provider: ProviderKind,
        client_id: &str,
        redirect_uri: &str,
        auth_url_override: Option<&str>,
    ) -> CoreResult<OAuth2BeginResult> {
        oauth::begin_oauth2_pkce(provider, client_id, redirect_uri, auth_url_override)
    }

    /// Exchanges an authorization code and PKCE verifier for OAuth2 tokens.
    pub async fn complete_oauth2_pkce(
        &self,
        provider: ProviderKind,
        client_id: &str,
        code: &str,
        code_verifier: &str,
        redirect_uri: &str,
        token_url_override: Option<&str>,
    ) -> CoreResult<OAuth2TokenResult> {
        oauth::complete_oauth2_pkce(
            &self.http,
            provider,
            client_id,
            code,
            code_verifier,
            redirect_uri,
            token_url_override,
        )
        .await
    }

    /// Refreshes an expired OAuth2 access token using a refresh token.
    pub async fn refresh_oauth2_token(
        &self,
        provider: ProviderKind,
        client_id: &str,
        refresh_token: &str,
        token_url_override: Option<&str>,
    ) -> CoreResult<OAuth2TokenResult> {
        oauth::refresh_oauth2_token(
            &self.http,
            provider,
            client_id,
            refresh_token,
            token_url_override,
        )
        .await
    }

    /// Executes an incremental or two-phase sync with cursor resume and optional event stream.
    pub async fn sync_account_with_options(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        options: &SyncOptions,
        event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
    ) -> CoreResult<SyncBatchOutcome> {
        if account.auth_kind != AuthKind::OAuth2Pkce
            || matches!(credentials, CredentialPayload::Password { .. })
        {
            return imap::sync_imap(account, credentials, options, event_tx).await;
        }
        match account.provider {
            ProviderKind::Gmail => {
                gmail::sync_gmail(&self.http, account, credentials, options, event_tx).await
            }
            ProviderKind::Outlook => {
                ms_graph::sync_ms_graph(&self.http, account, credentials, options, event_tx).await
            }
            ProviderKind::QQ
            | ProviderKind::NetEase163
            | ProviderKind::ICloud
            | ProviderKind::CustomIMAP => {
                imap::sync_imap(account, credentials, options, event_tx).await
            }
        }
    }

    /// Applies remote mutations (mark-read, archive, star, labels, delete) on the provider.
    pub async fn mutate_remote_messages(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        folder_remote_id: Option<&str>,
        remote_ids: &[String],
        mutation: &MessageMutation,
    ) -> CoreResult<()> {
        if account.auth_kind != AuthKind::OAuth2Pkce
            || matches!(credentials, CredentialPayload::Password { .. })
        {
            return imap::mutate_imap(account, credentials, folder_remote_id, remote_ids, mutation)
                .await;
        }
        match account.provider {
            ProviderKind::Gmail => {
                gmail::mutate_gmail(&self.http, account, credentials, remote_ids, mutation).await
            }
            ProviderKind::Outlook => {
                ms_graph::mutate_ms_graph(&self.http, account, credentials, remote_ids, mutation)
                    .await
            }
            ProviderKind::QQ
            | ProviderKind::NetEase163
            | ProviderKind::ICloud
            | ProviderKind::CustomIMAP => {
                imap::mutate_imap(account, credentials, folder_remote_id, remote_ids, mutation)
                    .await
            }
        }
    }

    /// Sends a message with retry/backoff for transient rate limits.
    pub async fn send_message_with_retry(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        message: &ComposeMessage,
        policy: &RetryPolicy,
    ) -> CoreResult<Option<String>> {
        if account.auth_kind != AuthKind::OAuth2Pkce
            || matches!(credentials, CredentialPayload::Password { .. })
        {
            return smtp::send_smtp_with_retry(account, credentials, message, policy).await;
        }
        match account.provider {
            ProviderKind::Gmail => {
                gmail::send_gmail(&self.http, account, credentials, message, policy).await
            }
            ProviderKind::Outlook => {
                ms_graph::send_ms_graph(&self.http, account, credentials, message, policy).await
            }
            ProviderKind::QQ
            | ProviderKind::NetEase163
            | ProviderKind::ICloud
            | ProviderKind::CustomIMAP => {
                smtp::send_smtp_with_retry(account, credentials, message, policy).await
            }
        }
    }

    /// Runs an IMAP IDLE session until shutdown, pushing events when new mail arrives.
    pub async fn watch_imap_idle(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        folder: &str,
        event_tx: mpsc::UnboundedSender<CoreEvent>,
        shutdown: watch::Receiver<bool>,
    ) -> CoreResult<()> {
        imap::watch_imap_idle(account, credentials, folder, event_tx, shutdown).await
    }
}

#[async_trait]
impl SyncProvider for MailSyncCoordinator {
    async fn sync_account(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        full_sync: bool,
    ) -> CoreResult<SyncOutcome> {
        let options = SyncOptions {
            phase: if full_sync {
                SyncPhase::HeadersFast
            } else {
                SyncPhase::Incremental
            },
            ..SyncOptions::default()
        };
        let batch = self
            .sync_account_with_options(account, credentials, &options, None)
            .await?;
        Ok(batch.outcome)
    }

    async fn send_message(
        &self,
        account: &AccountConfig,
        credentials: &CredentialPayload,
        message: &ComposeMessage,
    ) -> CoreResult<Option<String>> {
        self.send_message_with_retry(account, credentials, message, &RetryPolicy::default())
            .await
    }
}
