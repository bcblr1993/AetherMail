use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use aethermail_types::{
    AccountConfig, AccountStatus, CoreError, CoreEvent, CoreResult, CredentialPayload,
};
use tokio::sync::mpsc;
use tokio::task::JoinSet;

use crate::{MailSyncCoordinator, OutboxEntry, RetryPolicy, SyncBatchOutcome, SyncOptions};

/// Coordinates multi-account synchronization, outbox retries, and realtime CoreEvent emission.
#[derive(Debug, Clone)]
pub struct SyncScheduler {
    coordinator: MailSyncCoordinator,
    accounts: Arc<Mutex<Vec<(AccountConfig, CredentialPayload, SyncOptions)>>>,
    statuses: Arc<Mutex<HashMap<String, AccountStatus>>>,
    events: Arc<Mutex<Vec<CoreEvent>>>,
    outbox: Arc<Mutex<Vec<OutboxEntry>>>,
}

impl SyncScheduler {
    pub fn new(coordinator: MailSyncCoordinator) -> Self {
        Self {
            coordinator,
            accounts: Arc::new(Mutex::new(Vec::new())),
            statuses: Arc::new(Mutex::new(HashMap::new())),
            events: Arc::new(Mutex::new(Vec::new())),
            outbox: Arc::new(Mutex::new(Vec::new())),
        }
    }

    pub fn register_account(
        &self,
        account: AccountConfig,
        credentials: CredentialPayload,
        options: SyncOptions,
    ) -> CoreResult<()> {
        let id = account.id.clone();
        {
            let mut list = self.accounts.lock().unwrap();
            if let Some(pos) = list.iter().position(|(a, _, _)| a.id == id) {
                list[pos] = (account, credentials, options);
            } else {
                list.push((account, credentials, options));
            }
        }
        self.statuses
            .lock()
            .unwrap()
            .entry(id)
            .or_insert(AccountStatus::Idle);
        Ok(())
    }

    pub fn account_status(&self, account_id: &str) -> AccountStatus {
        self.statuses
            .lock()
            .unwrap()
            .get(account_id)
            .cloned()
            .unwrap_or(AccountStatus::Idle)
    }

    pub async fn sync_all_once(&self) -> CoreResult<Vec<(String, CoreResult<SyncBatchOutcome>)>> {
        let registered = self.accounts.lock().unwrap().clone();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut set = JoinSet::new();

        for (account, creds, options) in registered {
            let coord = self.coordinator.clone();
            let statuses = Arc::clone(&self.statuses);
            let tx_clone = tx.clone();
            let account_id = account.id.clone();
            statuses
                .lock()
                .unwrap()
                .insert(account_id.clone(), AccountStatus::Syncing);

            set.spawn(async move {
                let res = coord
                    .sync_account_with_options(&account, &creds, &options, Some(&tx_clone))
                    .await;
                let new_status = match &res {
                    Ok(_) => AccountStatus::Idle,
                    Err(CoreError::Auth(_)) => AccountStatus::AuthRequired,
                    Err(err) => AccountStatus::Error {
                        message: err.to_string(),
                    },
                };
                statuses.lock().unwrap().insert(account_id.clone(), new_status);
                (account_id, res)
            });
        }
        drop(tx);

        let mut results = Vec::new();
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok(pair) => results.push(pair),
                Err(err) => {
                    return Err(CoreError::Internal(format!("scheduler task panic: {err}")));
                }
            }
        }

        let mut ev_guard = self.events.lock().unwrap();
        while let Ok(ev) = rx.try_recv() {
            ev_guard.push(ev);
        }

        Ok(results)
    }

    pub fn enqueue_outbox(&self, entry: OutboxEntry) -> CoreResult<()> {
        self.outbox.lock().unwrap().push(entry);
        Ok(())
    }

    pub async fn flush_outbox(
        &self,
        policy: &RetryPolicy,
    ) -> CoreResult<Vec<(String, CoreResult<Option<String>>)>> {
        let items = {
            let mut guard = self.outbox.lock().unwrap();
            std::mem::take(&mut *guard)
        };

        let mut results = Vec::with_capacity(items.len());
        let mut requeue = Vec::new();

        for mut entry in items {
            entry.attempts += 1;
            let res = self
                .coordinator
                .send_message_with_retry(&entry.account, &entry.credentials, &entry.message, policy)
                .await;

            match &res {
                Ok(remote_id) => {
                    self.events.lock().unwrap().push(CoreEvent::SendCompleted {
                        account_id: entry.account.id.clone(),
                        remote_id: remote_id.clone(),
                        local_ref: entry.local_ref.clone(),
                    });
                }
                Err(err) => {
                    self.events.lock().unwrap().push(CoreEvent::SendFailed {
                        account_id: entry.account.id.clone(),
                        local_ref: entry.local_ref.clone(),
                        error: err.to_string(),
                    });
                    if err.is_retryable() {
                        requeue.push(entry.clone());
                    }
                }
            }
            results.push((entry.local_ref, res));
        }

        if !requeue.is_empty() {
            self.outbox.lock().unwrap().extend(requeue);
        }

        Ok(results)
    }

    pub fn drain_events(&self) -> Vec<CoreEvent> {
        let mut guard = self.events.lock().unwrap();
        std::mem::take(&mut *guard)
    }
}
