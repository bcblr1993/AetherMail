use std::collections::{BTreeMap, HashMap, VecDeque};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use aethermail_auto::MailAutoProcessor;
use aethermail_search::MailSearchIndex;
use aethermail_storage::StorageManager;
use aethermail_sync::{FetchedMessage, MailSyncCoordinator, RetryPolicy, SyncOptions};
use aethermail_types::{
    AccountConfig, AttachmentBytesResult, AttachmentMeta, AuthKind, AutoProcessor,
    BackfillHistoryResult, CompactStorageResult, CoreConfig, CoreError, CoreEvent, CoreResult,
    CredentialPayload, ExtractionKind, FlushMutationsResult, Folder, FolderRole, MailStorage,
    MessageCategory, MessageDetail, MessageMutation, MessageSummary, PingResult, ProviderKind,
    RpcCommand, RpcRequest, RpcResponse, RuleAction, RuleDefinition, SearchEngine, SyncPhase,
};
use base64::Engine as _;
use chrono::{Duration as ChronoDuration, Utc};
use tokio::sync::{mpsc, watch};

const MAX_EVENT_QUEUE: usize = 8_192;

pub(crate) struct CoreRuntimeInner {
    config: CoreConfig,
    storage: StorageManager,
    search: Option<MailSearchIndex>,
    auto: MailAutoProcessor,
    sync: MailSyncCoordinator,
    events: Mutex<(VecDeque<CoreEvent>, bool)>,
    events_cv: Condvar,
    cached_credentials: Mutex<HashMap<String, CredentialPayload>>,
    idle_watchers: Mutex<HashMap<String, watch::Sender<bool>>>,
    sync_locks: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    oauth_locks: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
}

/// Thread-safe Rust core runtime backing `AetherCoreHandle`.
pub(crate) struct CoreRuntime {
    inner: Arc<CoreRuntimeInner>,
    tokio_rt: Option<tokio::runtime::Runtime>,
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

        let inner = Arc::new(CoreRuntimeInner {
            config,
            storage,
            search,
            auto: MailAutoProcessor::new(),
            sync: MailSyncCoordinator::new(),
            events: Mutex::new((VecDeque::new(), false)),
            events_cv: Condvar::new(),
            cached_credentials: Mutex::new(HashMap::new()),
            idle_watchers: Mutex::new(HashMap::new()),
            sync_locks: Mutex::new(HashMap::new()),
            oauth_locks: Mutex::new(HashMap::new()),
        });

        if let Some(search_idx) = &inner.search
            && search_idx.doc_count().unwrap_or(0) == 0
            && inner.storage.stats().is_ok_and(|st| st.message_count > 0)
        {
            let bg = Arc::clone(&inner);
            tokio_rt.spawn_blocking(move || {
                let _ = bg.reindex_account_scope(None);
            });
        }

        // Automatically reclaim large SQLite freelists (> 32 MB, e.g. after V3 HTML dedup) in background.
        if inner.storage.freelist_bytes().unwrap_or(0) >= 32 * 1024 * 1024 {
            let bg = Arc::clone(&inner);
            tokio_rt.spawn_blocking(move || {
                let _ = bg.storage.compact_database();
            });
        }

        Ok(Self {
            inner,
            tokio_rt: Some(tokio_rt),
        })
    }

    fn runtime_ref(&self) -> CoreResult<&tokio::runtime::Runtime> {
        self.tokio_rt
            .as_ref()
            .ok_or_else(|| CoreError::Internal("runtime is shutting down".into()))
    }

    pub(crate) fn shutdown(&self) {
        if let Ok(mut watchers) = self.inner.idle_watchers.lock() {
            for (_, tx) in watchers.drain() {
                let _ = tx.send(true);
            }
        }
        if let Ok(mut guard) = self.inner.events.lock() {
            guard.1 = true;
            self.inner.events_cv.notify_all();
        }
    }

    pub(crate) fn shutdown_and_drop(mut self) {
        self.shutdown();
        if let Some(rt) = self.tokio_rt.take() {
            rt.shutdown_timeout(Duration::from_secs(2));
        }
    }

    pub(crate) fn poll_events(&self, max_events: u32) -> Vec<CoreEvent> {
        self.inner.poll_events(max_events)
    }

    pub(crate) fn wait_events(&self, max_events: u32, timeout_ms: u32) -> Vec<CoreEvent> {
        self.inner.wait_events(max_events, timeout_ms)
    }

    pub(crate) fn invoke(&self, request: RpcRequest) -> RpcResponse<serde_json::Value> {
        let id = request.id.clone();
        match self.dispatch(request.command) {
            Ok(value) => RpcResponse::success(id, value),
            Err(err) => RpcResponse::from_core_error(id, &err),
        }
    }
}

impl CoreRuntimeInner {
    fn is_shutting_down(&self) -> bool {
        self.events.lock().map(|g| g.1).unwrap_or(true)
    }

    fn account_sync_lock(&self, account_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        let mut locks = self.sync_locks.lock().unwrap_or_else(|e| e.into_inner());
        locks
            .entry(account_id.to_string())
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
            .clone()
    }

    fn account_oauth_lock(&self, account_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        let mut locks = self.oauth_locks.lock().unwrap_or_else(|e| e.into_inner());
        locks
            .entry(account_id.to_string())
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
            .clone()
    }

    fn cache_credentials(&self, account_id: &str, creds: &CredentialPayload) {
        if let Ok(mut map) = self.cached_credentials.lock() {
            map.insert(account_id.to_string(), creds.clone());
        }
    }

    fn get_cached_credentials(&self, account_id: &str) -> Option<CredentialPayload> {
        self.cached_credentials
            .lock()
            .ok()
            .and_then(|map| map.get(account_id).cloned())
    }

    fn remove_account_runtime_state(&self, account_id: &str) {
        if let Ok(mut watchers) = self.idle_watchers.lock()
            && let Some(tx) = watchers.remove(account_id)
        {
            let _ = tx.send(true);
        }
        if let Ok(mut map) = self.cached_credentials.lock() {
            map.remove(account_id);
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
}

impl CoreRuntime {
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
            RpcCommand::ListAccounts => to_json_value(self.inner.storage.list_accounts()?),
            RpcCommand::UpsertAccount { account } => {
                if account.id.trim().is_empty() || account.email.trim().is_empty() {
                    return Err(CoreError::Validation(
                        "account id and email must not be empty".into(),
                    ));
                }
                to_json_value(self.inner.storage.upsert_account(&account)?)
            }
            RpcCommand::DeleteAccount { account_id } => {
                self.inner.remove_account_runtime_state(&account_id);
                let existing_msgs = self.inner.collect_account_message_ids(&account_id)?;
                self.inner.storage.delete_account(&account_id)?;
                if let Some(search) = &self.inner.search {
                    if !existing_msgs.is_empty() {
                        for mid in &existing_msgs {
                            search.delete_message(mid)?;
                        }
                        search.commit()?;
                    }
                }
                let _ = self.inner.storage.prune_blobs();
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::ListFolders { account_id } => {
                to_json_value(self.inner.storage.list_folders(&account_id)?)
            }
            RpcCommand::ListMessages { query } => {
                to_json_value(self.inner.storage.list_messages(&query)?)
            }
            RpcCommand::ListThreadMessages { thread_id } => {
                to_json_value(self.inner.storage.list_thread_messages(&thread_id)?)
            }
            RpcCommand::GetMessage { message_id } => {
                to_json_value(self.inner.storage.get_message(&message_id)?)
            }
            RpcCommand::MutateMessages {
                message_ids,
                mutation,
            } => {
                self.handle_mutate_messages(&message_ids, mutation)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::GetAttachmentBytes { attachment_id } => {
                let meta = self.inner.storage.get_attachment_meta(&attachment_id)?;
                let bytes = self.inner.storage.load_blob(&meta.blake3_hash)?;
                let result = AttachmentBytesResult {
                    attachment_id: meta.id,
                    filename: meta.filename,
                    content_type: meta.content_type,
                    data_base64: base64::engine::general_purpose::STANDARD.encode(bytes),
                };
                to_json_value(result)
            }
            RpcCommand::SearchMessages { request } => {
                let search = self.inner.require_search()?;
                to_json_value(search.search(&request)?)
            }
            RpcCommand::ParseSearchQuery { query } => {
                let search = self.inner.require_search()?;
                to_json_value(search.parse_query(&query)?)
            }
            RpcCommand::ListExtractions {
                account_id,
                kind,
                limit,
                offset,
            } => to_json_value(self.inner.storage.list_extractions(
                account_id.as_deref(),
                kind,
                limit,
                offset,
            )?),
            RpcCommand::ListRules => to_json_value(self.inner.storage.list_rules()?),
            RpcCommand::UpsertRule { rule } => {
                if rule.id.trim().is_empty() || rule.name.trim().is_empty() {
                    return Err(CoreError::Validation(
                        "rule id and name must not be empty".into(),
                    ));
                }
                to_json_value(self.inner.storage.upsert_rule(&rule)?)
            }
            RpcCommand::DeleteRule { rule_id } => {
                self.inner.storage.delete_rule(&rule_id)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::RunRuleBackfill { request } => {
                let inner_cb = Arc::clone(&self.inner);
                let (result, modified_ids) = self.inner.auto.run_backfill_collecting_ids(
                    &self.inner.storage,
                    &request,
                    |event| inner_cb.push_event(event),
                )?;
                if !request.dry_run && !modified_ids.is_empty() {
                    self.inner.reindex_message_ids(&modified_ids)?;
                }
                to_json_value(result)
            }
            RpcCommand::SyncAccount {
                account_id,
                credentials,
                full_sync,
            } => {
                self.inner.cache_credentials(&account_id, &credentials);
                self.runtime_ref()?
                    .block_on(self.inner.sync_account_async(&account_id, &credentials, full_sync))?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::SendMessage {
                message,
                credentials,
                local_ref,
            } => {
                self.inner
                    .cache_credentials(&message.account_id, &credentials);
                let account = self.inner.find_account(&message.account_id)?;
                let send_res = self.runtime_ref()?.block_on(async {
                    let active_creds = self
                        .inner
                        .ensure_fresh_credentials(&account, &credentials, false)
                        .await
                        .unwrap_or_else(|_| credentials.clone());
                    match self
                        .inner
                        .sync
                        .send_message_with_retry(
                            &account,
                            &active_creds,
                            &message,
                            &RetryPolicy::default(),
                        )
                        .await
                    {
                        Ok(r) => Ok(r),
                        Err(orig_err @ CoreError::Auth(_)) => {
                            match self
                                .inner
                                .ensure_fresh_credentials(&account, &active_creds, true)
                                .await
                            {
                                Ok(refreshed) => {
                                    self.inner
                                        .sync
                                        .send_message_with_retry(
                                            &account,
                                            &refreshed,
                                            &message,
                                            &RetryPolicy::default(),
                                        )
                                        .await
                                }
                                Err(refresh_err @ CoreError::Auth(_)) => Err(refresh_err),
                                Err(_) => Err(orig_err),
                            }
                        }
                        Err(err) => Err(err),
                    }
                });
                match send_res {
                    Ok(remote_id) => {
                        let _ = self.inner.persist_sent_message(
                            &account,
                            &message,
                            remote_id.as_deref(),
                            &local_ref,
                        );
                        self.inner.push_event(CoreEvent::SendCompleted {
                            account_id: account.id,
                            remote_id,
                            local_ref,
                        });
                        Ok(serde_json::Value::Bool(true))
                    }
                    Err(err) => {
                        self.inner.push_event(CoreEvent::SendFailed {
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
                let result = self.runtime_ref()?.block_on(self.inner.sync.complete_oauth2_pkce(
                    provider,
                    &client_id,
                    &code,
                    &code_verifier,
                    &redirect_uri,
                    token_url_override.as_deref(),
                ))?;
                to_json_value(result)
            }
            RpcCommand::FlushPendingMutations {
                account_id,
                credentials,
            } => {
                self.inner.cache_credentials(&account_id, &credentials);
                let result = self.runtime_ref()?.block_on(
                    self.inner
                        .flush_pending_mutations_for_account(&account_id, &credentials),
                )?;
                to_json_value(result)
            }
            RpcCommand::StartIdleWatch {
                account_id,
                credentials,
            } => {
                self.start_idle_watch(&account_id, &credentials)?;
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::StopIdleWatch { account_id } => {
                if let Ok(mut watchers) = self.inner.idle_watchers.lock()
                    && let Some(tx) = watchers.remove(&account_id)
                {
                    let _ = tx.send(true);
                }
                Ok(serde_json::Value::Bool(true))
            }
            RpcCommand::BackfillHistory {
                account_id,
                credentials,
                before_uid,
                page_token,
                batch_limit,
                history_days,
            } => {
                self.inner.cache_credentials(&account_id, &credentials);
                let result = self.runtime_ref()?.block_on(self.inner.backfill_history_async(
                    &account_id,
                    &credentials,
                    before_uid,
                    page_token,
                    batch_limit,
                    history_days,
                ))?;
                to_json_value(result)
            }
            RpcCommand::GetStorageStats => to_json_value(self.inner.storage.stats()?),
            RpcCommand::CompactStorage {
                reextract_smart_data,
            } => {
                let result = self.inner.compact_storage(reextract_smart_data)?;
                to_json_value(result)
            }
        }
    }
}

impl CoreRuntimeInner {

    fn require_search(&self) -> CoreResult<&MailSearchIndex> {
        self.search.as_ref().ok_or_else(|| {
            CoreError::Search(format!(
                "search index is disabled in CoreConfig (data_dir={})",
                self.config.data_dir
            ))
        })
    }

    fn compact_storage(&self, reextract_smart_data: bool) -> CoreResult<CompactStorageResult> {
        let mut reextracted_messages: u64 = 0;
        let mut purged_extractions: u64 = 0;

        if reextract_smart_data {
            let mut cursor = None;
            loop {
                let page = self.storage.list_messages(&aethermail_types::ListMessagesQuery {
                    cursor,
                    limit: 250,
                    ..Default::default()
                })?;
                if page.items.is_empty() {
                    break;
                }
                for item in &page.items {
                    if let Ok(detail) = self.storage.get_message(&item.id) {
                        reextracted_messages += 1;
                        if let Some(ext) = self.auto.extract(&detail) {
                            let new_cat = match ext.kind {
                                ExtractionKind::Otp => MessageCategory::Otp,
                                ExtractionKind::Bill => MessageCategory::Bill,
                                ExtractionKind::Logistics => MessageCategory::Logistics,
                            };
                            let _ = self.storage.upsert_extraction(&ext);
                            if detail.summary.category != new_cat {
                                let _ = self.storage.update_message_category(&item.id, new_cat);
                            }
                        } else {
                            if self.storage.delete_extraction_for_message(&item.id).unwrap_or(false) {
                                purged_extractions += 1;
                            }
                            if matches!(
                                detail.summary.category,
                                MessageCategory::Otp | MessageCategory::Bill | MessageCategory::Logistics
                            ) {
                                let _ = self
                                    .storage
                                    .update_message_category(&item.id, MessageCategory::Normal);
                            }
                        }
                    }
                }
                match page.next_cursor {
                    Some(next) => cursor = Some(next),
                    None => break,
                }
            }
        }

        let (sqlite_bytes_before, sqlite_bytes_after, pruned_blobs) =
            self.storage.compact_database()?;
        let reclaimed_bytes = sqlite_bytes_before.saturating_sub(sqlite_bytes_after);

        Ok(CompactStorageResult {
            sqlite_bytes_before,
            sqlite_bytes_after,
            reclaimed_bytes,
            pruned_blobs,
            reextracted_messages,
            purged_extractions,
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

    fn reindex_message_ids(&self, message_ids: &[String]) -> CoreResult<()> {
        let Some(search) = &self.search else {
            return Ok(());
        };
        if message_ids.is_empty() {
            return Ok(());
        }
        let mut batch = Vec::with_capacity(message_ids.len());
        let mut deleted = false;
        for id in message_ids {
            if let Ok(detail) = self.storage.get_message(id) {
                batch.push(detail);
            } else {
                search.delete_message(id)?;
                deleted = true;
            }
        }
        if !batch.is_empty() {
            search.index_batch(&batch)?;
        }
        if !batch.is_empty() || deleted {
            search.commit()?;
        }
        Ok(())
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

}

impl CoreRuntime {
    fn handle_mutate_messages(
        &self,
        message_ids: &[String],
        mutation: MessageMutation,
    ) -> CoreResult<()> {
        if message_ids.is_empty() {
            return Ok(());
        }

        let mut grouped_remote: BTreeMap<(String, Option<String>), Vec<String>> = BTreeMap::new();
        let mut touched_accounts: Vec<String> = Vec::new();
        let mut account_id_hint: Option<String> = None;

        for id in message_ids {
            if let Ok(detail) = self.inner.storage.get_message(id) {
                let acc_id = detail.summary.account_id.clone();
                if account_id_hint.is_none() {
                    account_id_hint = Some(acc_id.clone());
                }
                if !touched_accounts.contains(&acc_id) {
                    touched_accounts.push(acc_id.clone());
                }
                let folder_remote = self
                    .inner
                    .storage
                    .get_folder(&detail.summary.folder_id)
                    .ok()
                    .map(|f| f.remote_id)
                    .or_else(|| {
                        detail
                            .summary
                            .folder_id
                            .strip_prefix(&format!("{acc_id}::"))
                            .map(str::to_string)
                    });
                if !detail.summary.remote_id.trim().is_empty() {
                    grouped_remote
                        .entry((acc_id, folder_remote))
                        .or_default()
                        .push(detail.summary.remote_id);
                }
            }
        }

        let resolved_mutation = match mutation {
            MessageMutation::MoveToFolder { folder_id } if folder_id == "archive" => {
                if self.inner.storage.get_folder("archive").is_ok() {
                    MessageMutation::MoveToFolder { folder_id }
                } else if let Some(acc_id) = account_id_hint.as_deref() {
                    let archive_folder = self.inner.ensure_role_folder(
                        acc_id,
                        FolderRole::Archive,
                        "ARCHIVE",
                        "Archive",
                    )?;
                    MessageMutation::MoveToFolder {
                        folder_id: archive_folder.id,
                    }
                } else {
                    MessageMutation::MoveToFolder { folder_id }
                }
            }
            MessageMutation::MoveToFolder { folder_id } if folder_id == "trash" => {
                if self.inner.storage.get_folder("trash").is_ok() {
                    MessageMutation::MoveToFolder { folder_id }
                } else if let Some(acc_id) = account_id_hint.as_deref() {
                    let trash_folder = self.inner.ensure_role_folder(
                        acc_id,
                        FolderRole::Trash,
                        "TRASH",
                        "Trash",
                    )?;
                    MessageMutation::MoveToFolder {
                        folder_id: trash_folder.id,
                    }
                } else {
                    MessageMutation::MoveToFolder { folder_id }
                }
            }
            other => other,
        };

        let mut pending_batches: Vec<(String, Option<String>, Vec<String>, MessageMutation)> =
            Vec::with_capacity(grouped_remote.len());
        let mut flush_accounts: Vec<String> = Vec::new();
        for ((acc_id, folder_remote), remote_ids) in grouped_remote {
            let remote_mutation = match &resolved_mutation {
                MessageMutation::MoveToFolder { folder_id } => {
                    let remote_target = self
                        .inner
                        .storage
                        .get_folder(folder_id)
                        .ok()
                        .map(|f| f.remote_id)
                        .unwrap_or_else(|| folder_id.clone());
                    MessageMutation::MoveToFolder {
                        folder_id: remote_target,
                    }
                }
                MessageMutation::Delete { permanent: false } => {
                    let is_imap = self.inner.find_account(&acc_id).is_ok_and(|acc| {
                        acc.auth_kind != AuthKind::OAuth2Pkce
                            || matches!(
                                acc.provider,
                                ProviderKind::QQ
                                    | ProviderKind::NetEase163
                                    | ProviderKind::ICloud
                                    | ProviderKind::CustomIMAP
                            )
                    });
                    if is_imap {
                        if let Ok(folders) = self.inner.storage.list_folders(&acc_id)
                            && let Some(trash) = folders.iter().find(|f| f.role == FolderRole::Trash)
                        {
                            MessageMutation::MoveToFolder {
                                folder_id: trash.remote_id.clone(),
                            }
                        } else {
                            MessageMutation::Delete { permanent: false }
                        }
                    } else {
                        MessageMutation::Delete { permanent: false }
                    }
                }
                other => other.clone(),
            };
            if !flush_accounts.contains(&acc_id) {
                flush_accounts.push(acc_id.clone());
            }
            pending_batches.push((acc_id, folder_remote, remote_ids, remote_mutation));
        }

        let is_permanent_delete = matches!(
            resolved_mutation,
            MessageMutation::Delete { permanent: true }
        );
        self.inner.storage.mutate_messages_and_enqueue_pending(
            message_ids,
            &resolved_mutation,
            &pending_batches,
        )?;

        if let Some(search) = &self.inner.search {
            let mut changed = false;
            for id in message_ids {
                if is_permanent_delete {
                    search.delete_message(id)?;
                    changed = true;
                } else if let Ok(updated) = self.inner.storage.get_message(id) {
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

        if let Ok(rt) = self.runtime_ref() {
            for acc_id in flush_accounts {
                if let Some(creds) = self.inner.get_cached_credentials(&acc_id) {
                    let inner_bg = Arc::clone(&self.inner);
                    rt.spawn(async move {
                        let _ = inner_bg
                            .flush_pending_mutations_for_account(&acc_id, &creds)
                            .await;
                    });
                }
            }
        }

        for acc_id in touched_accounts {
            self.inner.push_event(CoreEvent::MessagesChanged {
                account_id: acc_id,
                folder_id: None,
                message_ids: message_ids.to_vec(),
            });
        }
        Ok(())
    }

    fn start_idle_watch(&self, account_id: &str, credentials: &CredentialPayload) -> CoreResult<()> {
        self.inner.cache_credentials(account_id, credentials);
        let account = self.inner.find_account(account_id)?;
        let is_imap_idle_supported = account.auth_kind != AuthKind::OAuth2Pkce
            || matches!(credentials, CredentialPayload::Password { .. })
            || matches!(
                account.provider,
                ProviderKind::QQ
                    | ProviderKind::NetEase163
                    | ProviderKind::ICloud
                    | ProviderKind::CustomIMAP
            );
        if !is_imap_idle_supported || !account.sync_enabled {
            return Ok(());
        }

        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
        {
            let mut watchers = self
                .inner
                .idle_watchers
                .lock()
                .map_err(|_| CoreError::Internal("idle_watchers mutex poisoned".into()))?;
            if let Some(old_tx) = watchers.insert(account_id.to_string(), shutdown_tx) {
                let _ = old_tx.send(true);
            }
        }

        let inner = Arc::clone(&self.inner);
        let acc_id = account_id.to_string();
        let initial_creds = credentials.clone();
        self.runtime_ref()?.spawn(async move {
            let mut backoff_secs: u64 = 2;
            while !*shutdown_rx.borrow() && !inner.is_shutting_down() {
                let active_acc = match inner.find_account(&acc_id) {
                    Ok(a) if a.sync_enabled => a,
                    _ => break,
                };
                let base_creds = inner
                    .get_cached_credentials(&acc_id)
                    .unwrap_or_else(|| initial_creds.clone());
                let active_creds = inner
                    .ensure_fresh_credentials(&active_acc, &base_creds, false)
                    .await
                    .unwrap_or(base_creds);

                let (idle_tx, mut idle_rx) = mpsc::unbounded_channel::<CoreEvent>();
                let inner_forward = Arc::clone(&inner);
                let acc_id_forward = acc_id.clone();
                let forward_task = tokio::spawn(async move {
                    while let Some(ev) = idle_rx.recv().await {
                        if matches!(
                            ev,
                            CoreEvent::SyncCompleted {
                                phase: SyncPhase::IdlePush,
                                ..
                            }
                        ) {
                            let creds_now = inner_forward.get_cached_credentials(&acc_id_forward);
                            if let Some(creds) = creds_now {
                                let _ = inner_forward
                                    .sync_account_async(&acc_id_forward, &creds, false)
                                    .await;
                            } else {
                                inner_forward.push_event(ev);
                            }
                        }
                    }
                });

                let res = inner
                    .sync
                    .watch_imap_idle(&active_acc, &active_creds, "INBOX", idle_tx, shutdown_rx.clone())
                    .await;
                let _ = forward_task.await;

                if *shutdown_rx.borrow() || inner.is_shutting_down() {
                    break;
                }
                match res {
                    Ok(()) => backoff_secs = 2,
                    Err(CoreError::Auth(msg)) => {
                        inner.push_event(CoreEvent::SyncFailed {
                            account_id: acc_id.clone(),
                            error: msg,
                            auth_expired: true,
                        });
                        break;
                    }
                    Err(_) => {
                        tokio::select! {
                            _ = shutdown_rx.changed() => {
                                if *shutdown_rx.borrow() {
                                    break;
                                }
                            }
                            _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
                        }
                        backoff_secs = (backoff_secs * 2).min(60);
                    }
                }
            }
        });
        Ok(())
    }
}

impl CoreRuntimeInner {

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

    async fn ensure_fresh_credentials(
        &self,
        account: &AccountConfig,
        creds: &CredentialPayload,
        force: bool,
    ) -> CoreResult<CredentialPayload> {
        let oauth_lock = self.account_oauth_lock(&account.id);
        let _oauth_guard = oauth_lock.lock().await;

        let latest_creds = self
            .get_cached_credentials(&account.id)
            .unwrap_or_else(|| creds.clone());
        let CredentialPayload::OAuth2 {
            access_token: latest_access,
            refresh_token: Some(rt),
            expires_at,
            scope,
        } = &latest_creds
        else {
            return Ok(latest_creds);
        };
        let Some(client_id) = account
            .oauth_client_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        else {
            return Ok(latest_creds);
        };

        // If another concurrent caller already rotated the token while we waited for oauth_lock,
        // return the newly refreshed token instead of refreshing the stale token again.
        let caller_token = match creds {
            CredentialPayload::OAuth2 { access_token, .. } => Some(access_token.as_str()),
            _ => None,
        };
        let token_already_rotated = caller_token.is_some_and(|t| t != latest_access.as_str())
            && expires_at.is_some_and(|dt| dt > Utc::now() + ChronoDuration::seconds(120));
        if token_already_rotated {
            return Ok(latest_creds);
        }

        let needs_refresh = force
            || expires_at.is_some_and(|dt| dt <= Utc::now() + ChronoDuration::seconds(120));
        if !needs_refresh {
            return Ok(latest_creds);
        }

        let token_url_override = account
            .api_base_url
            .as_deref()
            .filter(|u| u.starts_with("http://127.0.0.1") || u.starts_with("http://localhost"))
            .map(|u| format!("{}/oauth/token", u.trim_end_matches('/')));

        let refreshed = self
            .sync
            .refresh_oauth2_token(
                account.provider,
                client_id,
                rt,
                token_url_override.as_deref(),
            )
            .await?;

        let next_refresh = refreshed.refresh_token.or_else(|| Some(rt.clone()));
        let next_scope = refreshed.scope.or_else(|| scope.clone());
        let updated = CredentialPayload::OAuth2 {
            access_token: refreshed.access_token.clone(),
            refresh_token: next_refresh.clone(),
            expires_at: refreshed.expires_at,
            scope: next_scope.clone(),
        };
        self.cache_credentials(&account.id, &updated);
        self.push_event(CoreEvent::OAuthTokensRefreshed {
            account_id: account.id.clone(),
            access_token: refreshed.access_token,
            refresh_token: next_refresh,
            expires_at: refreshed.expires_at,
            scope: next_scope,
        });
        Ok(updated)
    }

    async fn flush_pending_mutations_for_account(
        &self,
        account_id: &str,
        initial_creds: &CredentialPayload,
    ) -> CoreResult<FlushMutationsResult> {
        let lock = self.account_sync_lock(account_id);
        let _guard = lock.lock().await;
        self.flush_pending_mutations_locked(account_id, initial_creds)
            .await
    }

    async fn flush_pending_mutations_locked(
        &self,
        account_id: &str,
        initial_creds: &CredentialPayload,
    ) -> CoreResult<FlushMutationsResult> {
        let account = self.find_account(account_id)?;
        let items = self.storage.list_pending_mutations(account_id, 100)?;
        let mut flushed = 0u32;

        for item in items {
            if item.remote_ids.is_empty() {
                let _ = self.storage.delete_pending_mutation(item.id);
                continue;
            }
            let base_creds = self
                .get_cached_credentials(account_id)
                .unwrap_or_else(|| initial_creds.clone());
            let mut active_creds = self
                .ensure_fresh_credentials(&account, &base_creds, false)
                .await
                .unwrap_or(base_creds);

            let res = self
                .sync
                .mutate_remote_messages(
                    &account,
                    &active_creds,
                    item.folder_remote_id.as_deref(),
                    &item.remote_ids,
                    &item.mutation,
                )
                .await;

            let final_res = match res {
                Err(CoreError::Auth(_)) => {
                    if let Ok(refreshed) = self
                        .ensure_fresh_credentials(&account, &active_creds, true)
                        .await
                    {
                        active_creds = refreshed;
                        self.sync
                            .mutate_remote_messages(
                                &account,
                                &active_creds,
                                item.folder_remote_id.as_deref(),
                                &item.remote_ids,
                                &item.mutation,
                            )
                            .await
                    } else {
                        res
                    }
                }
                other => other,
            };

            match final_res {
                Ok(()) => {
                    self.storage.delete_pending_mutation(item.id)?;
                    flushed += 1;
                }
                Err(err @ CoreError::Auth(_)) => {
                    let _ = self
                        .storage
                        .record_pending_mutation_failure(item.id, &err.to_string());
                    self.push_event(CoreEvent::SyncFailed {
                        account_id: account_id.to_string(),
                        error: err.to_string(),
                        auth_expired: true,
                    });
                    // Keep mutation queued safely until user re-authenticates.
                    break;
                }
                Err(err @ (CoreError::NotFound(_) | CoreError::Validation(_))) => {
                    let _ = self
                        .storage
                        .record_pending_mutation_failure(item.id, &err.to_string());
                    let _ = self.storage.delete_pending_mutation(item.id);
                    continue;
                }
                Err(err) => {
                    let _ = self
                        .storage
                        .record_pending_mutation_failure(item.id, &err.to_string());
                    let next_attempts = item.attempts.saturating_add(1);
                    if !err.is_retryable() && next_attempts >= 5 {
                        let _ = self.storage.delete_pending_mutation(item.id);
                        continue;
                    }
                    if next_attempts >= 10 {
                        let _ = self.storage.delete_pending_mutation(item.id);
                        continue;
                    }
                    break;
                }
            }
        }

        let remaining = self.storage.count_pending_mutations(Some(account_id))? as u32;
        Ok(FlushMutationsResult { flushed, remaining })
    }

    async fn sync_account_async(
        &self,
        account_id: &str,
        credentials: &CredentialPayload,
        full_sync: bool,
    ) -> CoreResult<()> {
        let lock = self.account_sync_lock(account_id);
        let _sync_guard = lock.lock().await;

        let _ = self
            .flush_pending_mutations_locked(account_id, credentials)
            .await;

        let account = self.find_account(account_id)?;
        let existing_folders = self.storage.list_folders(account_id)?;
        let inbox_folder = existing_folders
            .iter()
            .filter(|f| f.role == FolderRole::Inbox)
            .max_by_key(|f| {
                let is_canonical = f.id.contains("::") as u8;
                let uidnext = f
                    .sync_cursor
                    .as_deref()
                    .and_then(|c| c.strip_prefix("uidnext:"))
                    .and_then(|s| s.parse::<u64>().ok())
                    .unwrap_or(0);
                let has_cursor = f.sync_cursor.is_some() as u8;
                (has_cursor, uidnext, is_canonical)
            });
        let cursor = if full_sync {
            None
        } else {
            inbox_folder
                .and_then(|f| f.sync_cursor.clone())
                .or_else(|| existing_folders.iter().find_map(|f| f.sync_cursor.clone()))
        };
        let expected_uid_validity = if full_sync {
            None
        } else {
            inbox_folder.and_then(|f| f.uid_validity)
        };
        let mut folder_cursors = HashMap::new();
        if !full_sync {
            for f in &existing_folders {
                if let Some(c) = &f.sync_cursor {
                    folder_cursors.insert(f.remote_id.clone(), c.clone());
                }
            }
        }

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
            expected_uid_validity,
            folder_cursors,
            ..SyncOptions::default()
        };

        self.push_event(CoreEvent::SyncStarted {
            account_id: account.id.clone(),
            phase,
        });

        let base_creds = self
            .get_cached_credentials(account_id)
            .unwrap_or_else(|| credentials.clone());
        let mut active_creds = match self.ensure_fresh_credentials(&account, &base_creds, false).await
        {
            Ok(c) => c,
            Err(err) => {
                self.push_event(CoreEvent::SyncFailed {
                    account_id: account.id.clone(),
                    error: err.to_string(),
                    auth_expired: matches!(err, CoreError::Auth(_)),
                });
                return Err(err);
            }
        };

        let (tx, mut rx) = mpsc::unbounded_channel();
        let sync_res = self
            .sync
            .sync_account_with_options(&account, &active_creds, &options, Some(&tx))
            .await;
        let sync_res = match sync_res {
            Err(CoreError::Auth(_)) => {
                if let Ok(refreshed) = self
                    .ensure_fresh_credentials(&account, &active_creds, true)
                    .await
                {
                    active_creds = refreshed;
                    self.sync
                        .sync_account_with_options(&account, &active_creds, &options, Some(&tx))
                        .await
                } else {
                    sync_res
                }
            }
            other => other,
        };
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

        self.persist_sync_batch(&account, existing_folders, batch, true)
    }

    async fn backfill_history_async(
        &self,
        account_id: &str,
        credentials: &CredentialPayload,
        before_uid: Option<u32>,
        page_token: Option<String>,
        batch_limit: u32,
        history_days: Option<u32>,
    ) -> CoreResult<BackfillHistoryResult> {
        let lock = self.account_sync_lock(account_id);
        let _sync_guard = lock.lock().await;

        let account = self.find_account(account_id)?;
        let existing_folders = self.storage.list_folders(account_id)?;

        let effective_before_uid = if before_uid.is_some() {
            before_uid
        } else if account.auth_kind != AuthKind::OAuth2Pkce
            || matches!(credentials, CredentialPayload::Password { .. })
            || matches!(
                account.provider,
                ProviderKind::QQ
                    | ProviderKind::NetEase163
                    | ProviderKind::ICloud
                    | ProviderKind::CustomIMAP
            )
        {
            self.storage.min_inbox_uid(account_id)?
        } else {
            None
        };

        let options = SyncOptions {
            cursor: None,
            phase: SyncPhase::BodiesBackfill,
            batch_limit: Some(batch_limit.clamp(1, 200)),
            before_uid: effective_before_uid,
            page_token,
            history_days,
            ..SyncOptions::default()
        };

        let base_creds = self
            .get_cached_credentials(account_id)
            .unwrap_or_else(|| credentials.clone());
        let active_creds = self
            .ensure_fresh_credentials(&account, &base_creds, false)
            .await
            .unwrap_or(base_creds);

        let (tx, mut rx) = mpsc::unbounded_channel();
        let sync_res = self
            .sync
            .sync_account_with_options(&account, &active_creds, &options, Some(&tx))
            .await;
        let sync_res = match sync_res {
            Err(CoreError::Auth(_)) => {
                if let Ok(refreshed) = self
                    .ensure_fresh_credentials(&account, &active_creds, true)
                    .await
                {
                    self.sync
                        .sync_account_with_options(&account, &refreshed, &options, Some(&tx))
                        .await
                } else {
                    sync_res
                }
            }
            other => other,
        };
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

        let batch = sync_res?;
        let fetched_count = batch.fetched_messages.len() as u32;
        let result = BackfillHistoryResult {
            fetched_count,
            oldest_uid: batch.oldest_uid,
            next_page_token: batch.next_page_token.clone(),
            has_more: batch.has_more_history,
            total_remote_hint: batch.total_remote_hint,
        };

        self.persist_sync_batch(&account, existing_folders, batch, false)?;
        Ok(result)
    }

    fn persist_sync_batch(
        &self,
        account: &AccountConfig,
        existing_folders: Vec<Folder>,
        batch: aethermail_sync::SyncBatchOutcome,
        update_forward_cursor: bool,
    ) -> CoreResult<()> {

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
            self.storage.upsert_messages_with_refcount(&details, true)?;
            if let Some(search) = &self.search {
                search.index_batch(&details)?;
                search.commit()?;
            }
        }

        if !batch.deleted_remote_ids.is_empty() {
            let delete_ids = self
                .storage
                .list_message_ids_by_remote_ids(&account.id, &batch.deleted_remote_ids)?;
            if !delete_ids.is_empty() {
                self.storage
                    .mutate_messages(&delete_ids, &MessageMutation::Delete { permanent: true })?;
                if let Some(search) = &self.search {
                    for id in &delete_ids {
                        search.delete_message(id)?;
                    }
                    search.commit()?;
                }
            }
        }

        if update_forward_cursor {
            if let Some(next_cursor) = &batch.outcome.next_cursor {
                if let Some(inbox) = folder_by_remote
                    .values()
                    .find(|f| f.role == FolderRole::Inbox)
                    .or_else(|| folder_by_remote.values().next())
                {
                    let _ = self.storage.update_folder_sync_cursor(
                        &inbox.id,
                        Some(next_cursor.as_str()),
                        batch.uid_validity.or(inbox.uid_validity),
                    );
                }
            }
            for (sec_remote_id, sec_cursor) in &batch.folder_cursors {
                if let Some(sec_folder) = folder_by_remote.get(sec_remote_id) {
                    let _ = self.storage.update_folder_sync_cursor(
                        &sec_folder.id,
                        Some(sec_cursor.as_str()),
                        sec_folder.uid_validity,
                    );
                }
            }
        }

        let _ = self.storage.recalculate_account_folder_counts(&account.id);

        if !changed_ids.is_empty() {
            self.push_event(CoreEvent::MessagesChanged {
                account_id: account.id.clone(),
                folder_id: None,
                message_ids: changed_ids,
            });
        }

        self.push_event(CoreEvent::SyncCompleted {
            account_id: account.id.clone(),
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
        let message_id = if fetched.uid.is_some() && !fetched.folder_remote_id.eq_ignore_ascii_case("INBOX") {
            format!("{}::{}::{}", account_id, fetched.folder_remote_id, fetched.remote_id)
        } else {
            format!("{}::{}", account_id, fetched.remote_id)
        };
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
        let raw_blake3_hash = self.storage.ensure_blob_exists(&raw_bytes)?;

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
                let hash = self.storage.ensure_blob_exists(&att.bytes)?;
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

        let resolved_thread_id = fetched.thread_id.clone().or_else(|| {
            let root_ref = headers
                .iter()
                .find(|h| h.name.eq_ignore_ascii_case("References"))
                .and_then(|h| h.value.split_whitespace().next())
                .or_else(|| {
                    headers
                        .iter()
                        .find(|h| h.name.eq_ignore_ascii_case("In-Reply-To"))
                        .and_then(|h| h.value.split_whitespace().next())
                })
                .map(|tok| tok.trim_matches(|c| c == '<' || c == '>' || c == ' '))
                .filter(|s| !s.is_empty());

            if let Some(ref_id) = root_ref {
                let hash = blake3::hash(format!("{account_id}::ref::{ref_id}").as_bytes()).to_hex();
                Some(format!("th:{account_id}:{}", &hash[..16]))
            } else {
                Some(aethermail_storage::derive_thread_id(
                    account_id,
                    &subject,
                    &message_id,
                ))
            }
        });

        let mut detail = MessageDetail {
            summary: MessageSummary {
                id: message_id.clone(),
                account_id: account_id.to_string(),
                folder_id: folder_id.to_string(),
                thread_id: resolved_thread_id,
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
