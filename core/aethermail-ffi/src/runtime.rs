use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::sync::{Condvar, Mutex};
use std::time::Duration;

use aethermail_auto::MailAutoProcessor;
use aethermail_search::MailSearchIndex;
use aethermail_storage::StorageManager;
use aethermail_sync::{FetchedMessage, MailSyncCoordinator, RetryPolicy, SyncOptions};
use aethermail_types::{
    AccountConfig, AttachmentBytesResult, AttachmentMeta, AutoProcessor, CoreConfig, CoreError,
    CoreEvent, CoreResult, CredentialPayload, ExtractionKind, Folder, FolderRole, MailStorage,
    MessageCategory, MessageDetail, MessageMutation, MessageSummary, PingResult, RpcCommand,
    RpcRequest, RpcResponse, RuleAction, RuleDefinition, SearchEngine, SyncPhase,
};
use base64::Engine as _;
use chrono::Utc;
use tokio::sync::mpsc;

const MAX_EVENT_QUEUE: usize = 8_192;

/// Thread-safe Rust core runtime backing `AetherCoreHandle`.
pub(crate) struct CoreRuntime {
    config: CoreConfig,
    storage: StorageManager,
    search: Option<MailSearchIndex>,
    auto: MailAutoProcessor,
    sync: MailSyncCoordinator,
    tokio_rt: tokio::runtime::Runtime,
    events: Mutex<(VecDeque<CoreEvent>, bool)>,
    events_cv: Condvar,
}

impl CoreRuntime {
    pub(crate) fn new(config: CoreConfig) -> CoreResult<Self> {
        aethermail_sync::tls::ensure_tls_provider_installed();
        if config.data_dir.trim().is_empty() {
            return Err(CoreError::Validation("data_dir must not be empty".into()));
        }

        let storage = StorageManager::open(&config.data_dir)?;
        let search = if config.enable_search {
            Some(MailSearchIndex::open(
                Path::new(&config.data_dir).join("search_index"),
            )?)
        } else {
            None
        };

        let tokio_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .map_err(|e| CoreError::Internal(format!("failed to create tokio runtime: {e}")))?;

        Ok(Self {
            config,
            storage,
            search,
            auto: MailAutoProcessor::new(),
            sync: MailSyncCoordinator::new(),
            tokio_rt,
            events: Mutex::new((VecDeque::new(), false)),
            events_cv: Condvar::new(),
        })
    }

    pub(crate) fn shutdown(&self) {
        if let Ok(mut guard) = self.events.lock() {
            guard.1 = true;
            self.events_cv.notify_all();
        }
    }

    pub(crate) fn push_event(&self, event: CoreEvent) {
        if let Ok(mut guard) = self.events.lock() {
            let was_empty = guard.0.is_empty();
            if guard.0.len() >= MAX_EVENT_QUEUE {
                guard.0.pop_front();
            }
            guard.0.push_back(event);
            if was_empty {
                self.events_cv.notify_all();
            }
        }
    }

    pub(crate) fn poll_events(&self, max_events: u32) -> Vec<CoreEvent> {
        let limit = max_events as usize;
        if limit == 0 {
            return Vec::new();
        }
        let Ok(mut guard) = self.events.lock() else {
            return Vec::new();
        };
        let count = guard.0.len().min(limit);
        guard.0.drain(..count).collect()
    }

    pub(crate) fn wait_events(&self, max_events: u32, timeout_ms: u32) -> Vec<CoreEvent> {
        let limit = max_events as usize;
        if limit == 0 {
            return Vec::new();
        }
        let Ok(mut guard) = self.events.lock() else {
            return Vec::new();
        };
        if guard.0.is_empty() && !guard.1 && timeout_ms > 0 {
            let timeout = Duration::from_millis(timeout_ms as u64);
            let (next_guard, _) = match self
                .events_cv
                .wait_timeout_while(guard, timeout, |(q, down)| q.is_empty() && !*down)
            {
                Ok(pair) => pair,
                Err(_) => return Vec::new(),
            };
            guard = next_guard;
        }
        let count = guard.0.len().min(limit);
        guard.0.drain(..count).collect()
    }

    pub(crate) fn invoke(&self, request: RpcRequest) -> RpcResponse<serde_json::Value> {
        let id = request.id.clone();
        match self.dispatch(request.command) {
            Ok(value) => RpcResponse::success(id, value),
            Err(err) => RpcResponse::from_core_error(id, &err),
        }
    }

    fn dispatch(&self, command: RpcCommand) -> CoreResult<serde_json::Value> {
        match command {
            RpcCommand::Ping => {
                let payload = PingResult {
                    version: env!("CARGO_PKG_VERSION").to_string(),
                    protocol_version: 1,
                    timestamp: Utc::now(),
                };
                to_json_value(payload)
            }
            RpcCommand::ListAccounts => to_json_value(self.storage.list_accounts()?),
            RpcCommand::UpsertAccount { account } => {
                if account.id.trim().is_empty() || account.email.trim().is_empty() {
                    return Err(CoreError::Validation(
                        "account id and email must not be empty".into(),
                    ));
                }
                to_json_value(self.storage.upsert_account(&account)?)
            }
            RpcCommand::DeleteAccount { account_id } => {
                let existing_msgs = self.collect_account_message_ids(&account_id)?;
                self.storage.delete_account(&account_id)?;
                if let Some(search) = &self.search {
                    if !existing_msgs.is_empty() {
                        for mid in &existing_msgs {
                            search.delete_message(mid)?;
                        }
                        search.commit()?;
                    }
                }
                let _ = self.storage.prune_blobs();
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::ListFolders { account_id } => {
                to_json_value(self.storage.list_folders(&account_id)?)
            }
            RpcCommand::ListMessages { query } => {
                to_json_value(self.storage.list_messages(&query)?)
            }
            RpcCommand::GetMessage { message_id } => {
                to_json_value(self.storage.get_message(&message_id)?)
            }
            RpcCommand::MutateMessages {
                message_ids,
                mutation,
            } => {
                self.handle_mutate_messages(&message_ids, mutation)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::GetAttachmentBytes { attachment_id } => {
                let meta = self.storage.get_attachment_meta(&attachment_id)?;
                let bytes = self.storage.load_blob(&meta.blake3_hash)?;
                let result = AttachmentBytesResult {
                    attachment_id: meta.id,
                    filename: meta.filename,
                    content_type: meta.content_type,
                    data_base64: base64::engine::general_purpose::STANDARD.encode(bytes),
                };
                to_json_value(result)
            }
            RpcCommand::SearchMessages { request } => {
                let search = self.require_search()?;
                to_json_value(search.search(&request)?)
            }
            RpcCommand::ParseSearchQuery { query } => {
                let search = self.require_search()?;
                to_json_value(search.parse_query(&query)?)
            }
            RpcCommand::ListExtractions {
                account_id,
                kind,
                limit,
                offset,
            } => to_json_value(self.storage.list_extractions(
                account_id.as_deref(),
                kind,
                limit,
                offset,
            )?),
            RpcCommand::ListRules => to_json_value(self.storage.list_rules()?),
            RpcCommand::UpsertRule { rule } => {
                if rule.id.trim().is_empty() || rule.name.trim().is_empty() {
                    return Err(CoreError::Validation(
                        "rule id and name must not be empty".into(),
                    ));
                }
                to_json_value(self.storage.upsert_rule(&rule)?)
            }
            RpcCommand::DeleteRule { rule_id } => {
                self.storage.delete_rule(&rule_id)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::RunRuleBackfill { request } => {
                let result = self.auto.run_backfill_with_progress(
                    &self.storage,
                    &request,
                    |event| self.push_event(event),
                )?;
                if !request.dry_run && result.modified_count > 0 {
                    self.reindex_account_scope(request.account_id.as_deref())?;
                }
                to_json_value(result)
            }
            RpcCommand::SyncAccount {
                account_id,
                credentials,
                full_sync,
            } => {
                self.handle_sync_account(&account_id, &credentials, full_sync)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::SendMessage {
                message,
                credentials,
                local_ref,
            } => {
                let account = self.find_account(&message.account_id)?;
                let send_res = self.tokio_rt.block_on(self.sync.send_message_with_retry(
                    &account,
                    &credentials,
                    &message,
                    &RetryPolicy::default(),
                ));
                match send_res {
                    Ok(remote_id) => {
                        let _ = self.persist_sent_message(&account, &message, remote_id.as_deref(), &local_ref);
                        self.push_event(CoreEvent::SendCompleted {
                            account_id: account.id,
                            remote_id,
                            local_ref,
                        });
                        Ok(serde_json::Value::Bool(true))
                    }
                    Err(err) => {
                        self.push_event(CoreEvent::SendFailed {
                            account_id: account.id,
                            local_ref,
                            error: err.to_string(),
                        });
                        Err(err)
                    }
                }
            }
            RpcCommand::BeginOAuth2Pkce {
                provider,
                client_id,
                redirect_uri,
                auth_url_override,
            } => {
                let result = MailSyncCoordinator::begin_oauth2_pkce(
                    provider,
                    &client_id,
                    &redirect_uri,
                    auth_url_override.as_deref(),
                )?;
                to_json_value(result)
            }
            RpcCommand::CompleteOAuth2Pkce {
                provider,
                client_id,
                code,
                code_verifier,
                redirect_uri,
                token_url_override,
            } => {
                let result = self.tokio_rt.block_on(self.sync.complete_oauth2_pkce(
                    provider,
                    &client_id,
                    &code,
                    &code_verifier,
                    &redirect_uri,
                    token_url_override.as_deref(),
                ))?;
                to_json_value(result)
            }
            RpcCommand::GetStorageStats => to_json_value(self.storage.stats()?),
        }
    }

    fn require_search(&self) -> CoreResult<&MailSearchIndex> {
        self.search.as_ref().ok_or_else(|| {
            CoreError::Search(format!(
                "search index is disabled in CoreConfig (data_dir={})",
                self.config.data_dir
            ))
        })
    }

    fn find_account(&self, account_id: &str) -> CoreResult<AccountConfig> {
        self.storage
            .list_accounts()?
            .into_iter()
            .find(|acc| acc.id == account_id)
            .ok_or_else(|| CoreError::NotFound(format!("account `{account_id}` not found")))
    }

    fn collect_account_message_ids(&self, account_id: &str) -> CoreResult<Vec<String>> {
        let mut ids = Vec::new();
        let mut cursor = None;
        loop {
            let page = self.storage.list_messages(&aethermail_types::ListMessagesQuery {
                account_id: Some(account_id.to_string()),
                cursor,
                limit: 500,
                ..Default::default()
            })?;
            if page.items.is_empty() {
                break;
            }
            ids.extend(page.items.iter().map(|m| m.id.clone()));
            match page.next_cursor {
                Some(next) => cursor = Some(next),
                None => break,
            }
        }
        Ok(ids)
    }

    fn reindex_account_scope(&self, account_id: Option<&str>) -> CoreResult<()> {
        let Some(search) = &self.search else {
            return Ok(());
        };
        let mut cursor = None;
        let mut indexed_any = false;
        loop {
            let page = self.storage.list_messages(&aethermail_types::ListMessagesQuery {
                account_id: account_id.map(str::to_string),
                cursor,
                limit: 250,
                ..Default::default()
            })?;
            if page.items.is_empty() {
                break;
            }
            let mut batch = Vec::with_capacity(page.items.len());
            for item in &page.items {
                if let Ok(detail) = self.storage.get_message(&item.id) {
                    batch.push(detail);
                }
            }
            if !batch.is_empty() {
                search.index_batch(&batch)?;
                indexed_any = true;
            }
            match page.next_cursor {
                Some(next) => cursor = Some(next),
                None => break,
            }
        }
        if indexed_any {
            search.commit()?;
        }
        Ok(())
    }

    fn handle_mutate_messages(
        &self,
        message_ids: &[String],
        mutation: MessageMutation,
    ) -> CoreResult<()> {
        if message_ids.is_empty() {
            return Ok(());
        }

        let mut account_id_hint: Option<String> = None;
        for id in message_ids {
            if let Ok(detail) = self.storage.get_message(id) {
                account_id_hint = Some(detail.summary.account_id);
                break;
            }
        }

        let resolved_mutation = match mutation {
            MessageMutation::MoveToFolder { folder_id } if folder_id == "archive" => {
                if self.storage.get_folder("archive").is_ok() {
                    MessageMutation::MoveToFolder { folder_id }
                } else if let Some(acc_id) = account_id_hint.as_deref() {
                    let archive_folder =
                        self.ensure_role_folder(acc_id, FolderRole::Archive, "ARCHIVE", "Archive")?;
                    MessageMutation::MoveToFolder {
                        folder_id: archive_folder.id,
                    }
                } else {
                    MessageMutation::MoveToFolder { folder_id }
                }
            }
            MessageMutation::MoveToFolder { folder_id } if folder_id == "trash" => {
                if self.storage.get_folder("trash").is_ok() {
                    MessageMutation::MoveToFolder { folder_id }
                } else if let Some(acc_id) = account_id_hint.as_deref() {
                    let trash_folder =
                        self.ensure_role_folder(acc_id, FolderRole::Trash, "TRASH", "Trash")?;
                    MessageMutation::MoveToFolder {
                        folder_id: trash_folder.id,
                    }
                } else {
                    MessageMutation::MoveToFolder { folder_id }
                }
            }
            other => other,
        };

        let is_permanent_delete = matches!(
            resolved_mutation,
            MessageMutation::Delete { permanent: true }
        );
        self.storage
            .mutate_messages(message_ids, &resolved_mutation)?;

        if let Some(search) = &self.search {
            let mut changed = false;
            for id in message_ids {
                if is_permanent_delete {
                    search.delete_message(id)?;
                    changed = true;
                } else if let Ok(updated) = self.storage.get_message(id) {
                    search.index_message(&updated)?;
                    changed = true;
                } else {
                    search.delete_message(id)?;
                    changed = true;
                }
            }
            if changed {
                search.commit()?;
            }
        }

        if let Some(acc_id) = account_id_hint {
            self.push_event(CoreEvent::MessagesChanged {
                account_id: acc_id,
                folder_id: None,
                message_ids: message_ids.to_vec(),
            });
        }
        Ok(())
    }

    fn ensure_role_folder(
        &self,
        account_id: &str,
        role: FolderRole,
        remote_id: &str,
        name: &str,
    ) -> CoreResult<Folder> {
        let folders = self.storage.list_folders(account_id)?;
        if let Some(existing) = folders.into_iter().find(|f| f.role == role) {
            return Ok(existing);
        }
        let folder = Folder {
            id: format!("{account_id}::{remote_id}"),
            account_id: account_id.to_string(),
            remote_id: remote_id.to_string(),
            name: name.to_string(),
            role,
            unread_count: 0,
            total_count: 0,
            uid_validity: None,
            sync_cursor: None,
        };
        self.storage.upsert_folder(&folder)
    }

    fn handle_sync_account(
        &self,
        account_id: &str,
        credentials: &CredentialPayload,
        full_sync: bool,
    ) -> CoreResult<()> {
        let account = self.find_account(account_id)?;
        let existing_folders = self.storage.list_folders(account_id)?;
        let cursor = if full_sync {
            None
        } else {
            existing_folders
                .iter()
                .find(|f| f.role == FolderRole::Inbox && f.sync_cursor.is_some())
                .and_then(|f| f.sync_cursor.clone())
                .or_else(|| existing_folders.iter().find_map(|f| f.sync_cursor.clone()))
        };

        let phase = if full_sync || cursor.is_none() {
            SyncPhase::BodiesBackfill
        } else {
            SyncPhase::Incremental
        };

        let options = SyncOptions {
            cursor,
            phase,
            batch_limit: if full_sync || matches!(phase, SyncPhase::BodiesBackfill) {
                Some(25)
            } else {
                None
            },
            ..SyncOptions::default()
        };

        self.push_event(CoreEvent::SyncStarted {
            account_id: account.id.clone(),
            phase,
        });

        let (tx, mut rx) = mpsc::unbounded_channel();
        let sync_res = self.tokio_rt.block_on(self.sync.sync_account_with_options(
            &account,
            credentials,
            &options,
            Some(&tx),
        ));
        drop(tx);
        while let Ok(ev) = rx.try_recv() {
            if !matches!(
                ev,
                CoreEvent::SyncStarted { .. }
                    | CoreEvent::MessagesChanged { .. }
                    | CoreEvent::SyncCompleted { .. }
            ) {
                self.push_event(ev);
            }
        }

        let batch = match sync_res {
            Ok(b) => b,
            Err(err) => {
                self.push_event(CoreEvent::SyncFailed {
                    account_id: account.id,
                    error: err.to_string(),
                    auth_expired: matches!(err, CoreError::Auth(_)),
                });
                return Err(err);
            }
        };

        let mut folder_by_remote: HashMap<String, Folder> = HashMap::new();
        for existing in existing_folders {
            folder_by_remote.insert(existing.remote_id.clone(), existing);
        }
        for mut folder in batch.folders {
            folder.account_id = account.id.clone();
            if folder.id.trim().is_empty() {
                folder.id = format!("{}::{}", account.id, folder.remote_id);
            }
            let persisted = self.storage.upsert_folder(&folder)?;
            folder_by_remote.insert(persisted.remote_id.clone(), persisted);
        }

        let rules = self.storage.list_rules()?;
        let mut details = Vec::with_capacity(batch.fetched_messages.len());
        let mut changed_ids = Vec::with_capacity(batch.fetched_messages.len());

        for fetched in &batch.fetched_messages {
            let folder_id = if let Some(f) = folder_by_remote.get(&fetched.folder_remote_id) {
                f.id.clone()
            } else {
                let role = infer_folder_role(&fetched.folder_remote_id);
                let new_folder = Folder {
                    id: format!("{}::{}", account.id, fetched.folder_remote_id),
                    account_id: account.id.clone(),
                    remote_id: fetched.folder_remote_id.clone(),
                    name: fetched.folder_remote_id.clone(),
                    role,
                    unread_count: 0,
                    total_count: 0,
                    uid_validity: None,
                    sync_cursor: None,
                };
                let saved = self.storage.upsert_folder(&new_folder)?;
                let id = saved.id.clone();
                folder_by_remote.insert(saved.remote_id.clone(), saved);
                id
            };

            let detail =
                self.ingest_fetched_message(&account.id, &folder_id, fetched, &rules, &folder_by_remote)?;
            changed_ids.push(detail.summary.id.clone());
            details.push(detail);
        }

        if !details.is_empty() {
            self.storage.upsert_messages_batch(&details)?;
            if let Some(search) = &self.search {
                search.index_batch(&details)?;
                search.commit()?;
            }
        }

        if !batch.deleted_remote_ids.is_empty() {
            let delete_ids: Vec<String> = batch
                .deleted_remote_ids
                .iter()
                .map(|rid| format!("{}::{}", account.id, rid))
                .collect();
            self.storage
                .mutate_messages(&delete_ids, &MessageMutation::Delete { permanent: true })?;
            if let Some(search) = &self.search {
                for id in &delete_ids {
                    search.delete_message(id)?;
                }
                search.commit()?;
            }
        }

        if let Some(next_cursor) = &batch.outcome.next_cursor {
            if let Some(inbox) = folder_by_remote
                .values()
                .find(|f| f.role == FolderRole::Inbox)
                .or_else(|| folder_by_remote.values().next())
            {
                let _ = self.storage.update_folder_sync_cursor(
                    &inbox.id,
                    Some(next_cursor.as_str()),
                    inbox.uid_validity,
                );
            }
        }

        if !changed_ids.is_empty() {
            self.push_event(CoreEvent::MessagesChanged {
                account_id: account.id.clone(),
                folder_id: None,
                message_ids: changed_ids,
            });
        }

        self.push_event(CoreEvent::SyncCompleted {
            account_id: account.id,
            new_messages: batch.outcome.new_messages,
            updated_messages: batch.outcome.updated_messages,
            phase: batch.phase,
        });

        Ok(())
    }

    fn ingest_fetched_message(
        &self,
        account_id: &str,
        folder_id: &str,
        fetched: &FetchedMessage,
        rules: &[RuleDefinition],
        folder_by_remote: &HashMap<String, Folder>,
    ) -> CoreResult<MessageDetail> {
        let message_id = format!("{}::{}", account_id, fetched.remote_id);
        let parsed_mime = fetched
            .raw_rfc822
            .as_deref()
            .and_then(|raw| self.auto.parse_mime(raw).ok());

        let raw_bytes: Vec<u8> = match &fetched.raw_rfc822 {
            Some(raw) => raw.clone(),
            None => {
                let text = fetched.text_body.as_deref().unwrap_or_default();
                let html = fetched.html_body.as_deref().unwrap_or_default();
                format!("Subject: {}\n\n{}\n{}", fetched.subject, text, html).into_bytes()
            }
        };
        let raw_blake3_hash = self.storage.store_blob(&raw_bytes)?;

        let mut attachments = Vec::new();
        let (
            subject,
            from,
            to,
            cc,
            bcc,
            reply_to,
            message_id_header,
            sent_at,
            text_body,
            html_body,
            sanitized_html_body,
            tracking_pixels_stripped,
            snippet,
            headers,
        ) = if let Some(mime) = parsed_mime {
            for (idx, att) in mime.attachments.into_iter().enumerate() {
                let hash = self.storage.store_blob(&att.bytes)?;
                attachments.push(AttachmentMeta {
                    id: format!("{message_id}::att::{idx}"),
                    message_id: message_id.clone(),
                    filename: att.filename,
                    content_type: att.content_type,
                    size_bytes: att.bytes.len() as u64,
                    content_id: att.content_id,
                    is_inline: att.is_inline,
                    blake3_hash: hash,
                });
            }
            (
                if mime.subject.is_empty() {
                    fetched.subject.clone()
                } else {
                    mime.subject
                },
                if mime.from.address.is_empty() {
                    fetched.from.clone()
                } else {
                    mime.from
                },
                if mime.to.is_empty() {
                    fetched.to.clone()
                } else {
                    mime.to
                },
                mime.cc,
                mime.bcc,
                mime.reply_to,
                mime.message_id_header,
                mime.sent_at.or(fetched.sent_at),
                mime.text_body.or_else(|| fetched.text_body.clone()),
                mime.html_body.or_else(|| fetched.html_body.clone()),
                mime.sanitized_html_body,
                mime.tracking_pixels_stripped,
                if mime.snippet.is_empty() {
                    fetched.snippet.clone()
                } else {
                    mime.snippet
                },
                mime.headers,
            )
        } else {
            let (sanitized, stripped) = match &fetched.html_body {
                Some(html) => {
                    let (clean, count) = self.auto.strip_tracking_pixels(html);
                    (Some(clean), count)
                }
                None => (None, 0),
            };
            (
                fetched.subject.clone(),
                fetched.from.clone(),
                fetched.to.clone(),
                fetched.cc.clone(),
                Vec::new(),
                Vec::new(),
                None,
                fetched.sent_at,
                fetched.text_body.clone(),
                fetched.html_body.clone(),
                sanitized,
                stripped,
                fetched.snippet.clone(),
                Vec::new(),
            )
        };

        let mut detail = MessageDetail {
            summary: MessageSummary {
                id: message_id.clone(),
                account_id: account_id.to_string(),
                folder_id: folder_id.to_string(),
                thread_id: fetched.thread_id.clone(),
                remote_id: fetched.remote_id.clone(),
                uid: fetched.uid,
                message_id_header,
                subject,
                from,
                to,
                snippet,
                received_at: fetched.received_at,
                sent_at,
                is_read: fetched.is_read,
                is_starred: fetched.is_starred,
                has_attachments: fetched.has_attachments || !attachments.is_empty(),
                category: MessageCategory::Normal,
                labels: fetched.labels.clone(),
                tracking_pixels_stripped,
            },
            cc,
            bcc,
            reply_to,
            text_body,
            html_body,
            sanitized_html_body,
            raw_blake3_hash,
            attachments,
            extraction: None,
            headers,
        };

        if let Some(ext) = self.auto.extract(&detail) {
            detail.summary.category = match ext.kind {
                ExtractionKind::Otp => MessageCategory::Otp,
                ExtractionKind::Bill => MessageCategory::Bill,
                ExtractionKind::Logistics => MessageCategory::Logistics,
            };
            self.push_event(CoreEvent::ExtractionDetected {
                message_id: message_id.clone(),
                extraction: ext.clone(),
            });
            detail.extraction = Some(ext);
        }

        if !rules.is_empty() {
            let actions = self.auto.evaluate_rules(rules, &detail);
            for action in actions {
                match action {
                    RuleAction::MarkRead => detail.summary.is_read = true,
                    RuleAction::Star => detail.summary.is_starred = true,
                    RuleAction::AddLabel { label } => {
                        if !detail.summary.labels.contains(&label) {
                            detail.summary.labels.push(label);
                        }
                    }
                    RuleAction::SetCategory { category } => {
                        detail.summary.category = category;
                    }
                    RuleAction::MoveToFolder {
                        folder_role,
                        folder_name,
                    } => {
                        let target = folder_by_remote.values().find(|f| {
                            folder_role.is_some_and(|r| f.role == r)
                                || folder_name
                                    .as_deref()
                                    .is_some_and(|n| f.name.eq_ignore_ascii_case(n))
                        });
                        if let Some(f) = target {
                            detail.summary.folder_id = f.id.clone();
                        }
                    }
                    RuleAction::MarkSpam => {
                        if let Some(spam) = folder_by_remote
                            .values()
                            .find(|f| f.role == FolderRole::Spam)
                        {
                            detail.summary.folder_id = spam.id.clone();
                        }
                    }
                    RuleAction::SkipNotification => {}
                }
            }
        }

        Ok(detail)
    }

    fn persist_sent_message(
        &self,
        account: &AccountConfig,
        compose: &aethermail_types::ComposeMessage,
        remote_id: Option<&str>,
        local_ref: &str,
    ) -> CoreResult<()> {
        let sent_folder = self.ensure_role_folder(&account.id, FolderRole::Sent, "SENT", "已发送")?;
        let rid = remote_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(local_ref)
            .to_string();
        let message_id = format!("{}::sent::{}", account.id, rid);
        let now = Utc::now();

        let raw = aethermail_sync::gmail::build_raw_rfc822(&account.email, compose);
        let raw_hash = self.storage.store_blob(&raw)?;

        let mut attachments = Vec::with_capacity(compose.attachments.len());
        for (idx, att) in compose.attachments.iter().enumerate() {
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(&att.data_base64)
                .unwrap_or_default();
            let hash = self.storage.store_blob(&bytes)?;
            attachments.push(AttachmentMeta {
                id: format!("{message_id}::att::{idx}"),
                message_id: message_id.clone(),
                filename: att.filename.clone(),
                content_type: att.content_type.clone(),
                size_bytes: bytes.len() as u64,
                content_id: None,
                is_inline: false,
                blake3_hash: hash,
            });
        }

        let snippet_src = compose
            .text_body
            .as_deref()
            .or(compose.html_body.as_deref())
            .unwrap_or("");
        let snippet: String = snippet_src
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(160)
            .collect();

        let detail = MessageDetail {
            summary: MessageSummary {
                id: message_id.clone(),
                account_id: account.id.clone(),
                folder_id: sent_folder.id.clone(),
                thread_id: None,
                remote_id: rid,
                uid: None,
                message_id_header: None,
                subject: compose.subject.clone(),
                from: aethermail_types::EmailAddress {
                    name: account.display_name.clone(),
                    address: account.email.clone(),
                },
                to: compose.to.clone(),
                snippet,
                received_at: now,
                sent_at: Some(now),
                is_read: true,
                is_starred: false,
                has_attachments: !attachments.is_empty(),
                category: MessageCategory::Normal,
                labels: vec!["SENT".to_string()],
                tracking_pixels_stripped: 0,
            },
            cc: compose.cc.clone(),
            bcc: compose.bcc.clone(),
            reply_to: Vec::new(),
            text_body: compose.text_body.clone(),
            html_body: compose.html_body.clone(),
            sanitized_html_body: compose.html_body.clone(),
            raw_blake3_hash: raw_hash,
            attachments,
            extraction: None,
            headers: Vec::new(),
        };

        self.storage.upsert_message(&detail)?;
        if let Some(search) = &self.search {
            search.index_message(&detail)?;
            search.commit()?;
        }
        self.push_event(CoreEvent::MessagesChanged {
            account_id: account.id.clone(),
            folder_id: Some(sent_folder.id),
            message_ids: vec![message_id],
        });
        Ok(())
    }
}

fn infer_folder_role(remote_id: &str) -> FolderRole {
    let lower = remote_id.to_ascii_lowercase();
    if lower == "inbox" {
        FolderRole::Inbox
    } else if lower.contains("sent") {
        FolderRole::Sent
    } else if lower.contains("draft") {
        FolderRole::Drafts
    } else if lower.contains("trash") || lower.contains("deleted") {
        FolderRole::Trash
    } else if lower.contains("spam") || lower.contains("junk") {
        FolderRole::Spam
    } else if lower.contains("archive") {
        FolderRole::Archive
    } else if lower.contains("star") || lower.contains("flagged") {
        FolderRole::Starred
    } else if lower.contains("all") {
        FolderRole::AllMail
    } else {
        FolderRole::Custom
    }
}

fn to_json_value<T: serde::Serialize>(value: T) -> CoreResult<serde_json::Value> {
    serde_json::to_value(value).map_err(|e| CoreError::Internal(format!("serialization failure: {e}")))
}
