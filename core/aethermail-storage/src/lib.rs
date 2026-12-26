mod blobs;
mod schema;

use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use aethermail_types::{
    AccountConfig, AttachmentMeta, CoreError, CoreResult, EmailAddress, ExtractionKind,
    ExtractionResult, Folder, FolderRole, HeaderPair, ListMessagesQuery, MailStorage,
    MessageCategory, MessageDetail, MessageMutation, MessagePage, MessageSummary, PageCursor,
    RuleDefinition, StorageStats,
};
use chrono::{DateTime, TimeZone, Utc};
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior, params, types::Value};

use crate::schema::{configure_connection, current_schema_version, map_sqlite_err};
pub use crate::schema::{derive_thread_id, normalize_subject_for_thread};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingMutation {
    pub id: i64,
    pub account_id: String,
    pub folder_remote_id: Option<String>,
    pub remote_ids: Vec<String>,
    pub mutation: MessageMutation,
    pub attempts: u32,
    pub last_error: Option<String>,
    pub created_at_ms: i64,
}

#[derive(Debug)]
struct StorageInner {
    data_dir: PathBuf,
    db_path: PathBuf,
    blobs_dir: PathBuf,
    writer: Mutex<Connection>,
    readers: Mutex<Vec<Connection>>,
}

/// SQLite WAL + Zstd/BLAKE3 content-addressed storage manager.
#[derive(Debug, Clone)]
pub struct StorageManager {
    inner: Arc<StorageInner>,
}

impl StorageManager {
    /// Opens (or initializes) the SQLite WAL database and blob archive in `data_dir`.
    pub fn open(data_dir: impl Into<PathBuf>) -> CoreResult<Self> {
        let data_dir = data_dir.into();
        let blobs_dir = data_dir.join("blobs");
        let db_path = data_dir.join("aethermail.db");

        fs::create_dir_all(&data_dir).map_err(|e| CoreError::Storage(e.to_string()))?;
        fs::create_dir_all(&blobs_dir).map_err(|e| CoreError::Storage(e.to_string()))?;

        let writer = Connection::open(&db_path).map_err(map_sqlite_err)?;
        configure_connection(&writer, false)?;
        schema::run_migrations(&writer)?;

        Ok(Self {
            inner: Arc::new(StorageInner {
                data_dir,
                db_path,
                blobs_dir,
                writer: Mutex::new(writer),
                readers: Mutex::new(Vec::new()),
            }),
        })
    }

    pub fn data_dir(&self) -> &PathBuf {
        &self.inner.data_dir
    }

    pub fn db_path(&self) -> PathBuf {
        self.inner.db_path.clone()
    }

    pub fn blobs_dir(&self) -> PathBuf {
        self.inner.blobs_dir.clone()
    }

    fn with_writer<F, T>(&self, f: F) -> CoreResult<T>
    where
        F: FnOnce(&mut Connection) -> CoreResult<T>,
    {
        let mut guard = self
            .inner
            .writer
            .lock()
            .map_err(|_| CoreError::Storage("writer mutex poisoned".into()))?;
        f(&mut guard)
    }

    fn with_reader<F, T>(&self, f: F) -> CoreResult<T>
    where
        F: FnOnce(&Connection) -> CoreResult<T>,
    {
        let conn = {
            let mut pool = self
                .inner
                .readers
                .lock()
                .map_err(|_| CoreError::Storage("reader pool mutex poisoned".into()))?;
            pool.pop()
        };

        let conn = match conn {
            Some(c) => c,
            None => {
                let c = Connection::open(&self.inner.db_path).map_err(map_sqlite_err)?;
                configure_connection(&c, true)?;
                c
            }
        };

        let res = f(&conn);

        if let Ok(mut pool) = self.inner.readers.lock() {
            if pool.len() < 8 {
                pool.push(conn);
            }
        }
        res
    }

    /// Explicitly runs idempotent schema migrations and returns the resulting schema version.
    pub fn run_migrations(&self) -> CoreResult<u32> {
        self.with_writer(|conn| schema::run_migrations(conn))
    }

    /// Returns the highest applied SQLite schema version.
    pub fn schema_version(&self) -> CoreResult<u32> {
        self.with_reader(current_schema_version)
    }

    /// Executes SQLite `PRAGMA integrity_check` and returns `"ok"` when healthy.
    pub fn integrity_check(&self) -> CoreResult<String> {
        self.with_reader(|conn| {
            conn.query_row("PRAGMA integrity_check;", [], |row| row.get(0))
                .map_err(map_sqlite_err)
        })
    }

    /// Fetches a single folder by ID.
    pub fn get_folder(&self, folder_id: &str) -> CoreResult<Folder> {
        self.with_reader(|conn| {
            conn.query_row(
                "SELECT id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor
                 FROM folders WHERE id = ?1",
                [folder_id],
                row_to_folder,
            )
            .optional()
            .map_err(map_sqlite_err)?
            .ok_or_else(|| CoreError::NotFound(format!("folder `{folder_id}` not found")))
        })
    }

    /// Deletes a folder and cascades to its messages, decrementing blob reference counts.
    pub fn delete_folder(&self, folder_id: &str) -> CoreResult<()> {
        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;

            let mut msg_hashes = Vec::new();
            {
                let mut stmt = tx
                    .prepare_cached("SELECT raw_blake3_hash FROM messages WHERE folder_id = ?1")
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([folder_id], |r| r.get::<_, String>(0))
                    .map_err(map_sqlite_err)?;
                for row in rows {
                    msg_hashes.push(row.map_err(map_sqlite_err)?);
                }
            }
            let mut att_hashes = Vec::new();
            {
                let mut stmt = tx
                    .prepare_cached(
                        "SELECT a.blake3_hash FROM attachments a
                         INNER JOIN messages m ON m.id = a.message_id
                         WHERE m.folder_id = ?1",
                    )
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([folder_id], |r| r.get::<_, String>(0))
                    .map_err(map_sqlite_err)?;
                for row in rows {
                    att_hashes.push(row.map_err(map_sqlite_err)?);
                }
            }

            let affected = tx
                .execute("DELETE FROM folders WHERE id = ?1", [folder_id])
                .map_err(map_sqlite_err)?;
            if affected == 0 {
                return Err(CoreError::NotFound(format!(
                    "folder `{folder_id}` not found"
                )));
            }

            for hash in msg_hashes.into_iter().chain(att_hashes.into_iter()) {
                blobs::decrement_blob_if_exists(&tx, &hash)?;
            }

            tx.commit().map_err(map_sqlite_err)?;
            Ok(())
        })?;
        let _ = self.prune_blobs();
        Ok(())
    }

    /// Ensures a blob exists on disk and in `blobs` without incrementing `ref_count`.
    pub fn ensure_blob_exists(&self, bytes: &[u8]) -> CoreResult<String> {
        let prepared = blobs::prepare_blob(&self.inner.blobs_dir, bytes)?;
        self.with_writer(|conn| blobs::commit_prepared_blob(conn, prepared, Some(bytes), false))
    }

    /// Recalculates `total_count` and `unread_count` for all folders of an account from stored messages.
    pub fn recalculate_account_folder_counts(&self, account_id: &str) -> CoreResult<()> {
        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let folder_ids: HashSet<String> = {
                let mut stmt = tx
                    .prepare_cached("SELECT id FROM folders WHERE account_id = ?1")
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([account_id], |r| r.get::<_, String>(0))
                    .map_err(map_sqlite_err)?;
                rows.collect::<Result<HashSet<_>, _>>()
                    .map_err(map_sqlite_err)?
            };
            recalculate_folder_counts(&tx, &folder_ids)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Resolves local `messages.id` values matching any of `remote_ids` for `account_id`.
    pub fn list_message_ids_by_remote_ids(
        &self,
        account_id: &str,
        remote_ids: &[String],
    ) -> CoreResult<Vec<String>> {
        if remote_ids.is_empty() {
            return Ok(Vec::new());
        }
        let wanted: HashSet<&str> = remote_ids.iter().map(String::as_str).collect();
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached("SELECT id, remote_id FROM messages WHERE account_id = ?1")
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map([account_id], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })
                .map_err(map_sqlite_err)?;
            let mut matched = Vec::new();
            for row in rows {
                let (id, rid) = row.map_err(map_sqlite_err)?;
                if wanted.contains(rid.as_str()) {
                    matched.push(id);
                }
            }
            Ok(matched)
        })
    }

    /// Updates a folder's remote sync cursor and optional IMAP UIDVALIDITY.
    pub fn update_folder_sync_cursor(
        &self,
        folder_id: &str,
        sync_cursor: Option<&str>,
        uid_validity: Option<u32>,
    ) -> CoreResult<()> {
        self.with_writer(|conn| {
            let affected = conn
                .execute(
                    "UPDATE folders
                     SET sync_cursor = ?2, uid_validity = COALESCE(?3, uid_validity)
                     WHERE id = ?1",
                    params![folder_id, sync_cursor, uid_validity],
                )
                .map_err(map_sqlite_err)?;
            if affected == 0 {
                return Err(CoreError::NotFound(format!(
                    "folder `{folder_id}` not found"
                )));
            }
            Ok(())
        })
    }

    /// Returns the lowest IMAP UID currently stored in the account's INBOX folder, if any.
    pub fn min_inbox_uid(&self, account_id: &str) -> CoreResult<Option<u32>> {
        self.with_reader(|conn| {
            let val: Option<i64> = conn
                .query_row(
                    "SELECT MIN(m.uid)
                     FROM messages m
                     JOIN folders f ON m.folder_id = f.id
                     WHERE m.account_id = ?1 AND f.role = 'inbox' AND m.uid IS NOT NULL",
                    [account_id],
                    |row| row.get(0),
                )
                .optional()
                .map_err(map_sqlite_err)?
                .flatten();
            Ok(val.and_then(|v| u32::try_from(v).ok()))
        })
    }

    /// Enqueues a remote-sync mutation into the durable SQLite outbox.
    pub fn enqueue_pending_mutation(
        &self,
        account_id: &str,
        folder_remote_id: Option<&str>,
        remote_ids: &[String],
        mutation: &MessageMutation,
    ) -> CoreResult<i64> {
        let remote_ids_json = to_json_string(remote_ids)?;
        let mutation_json = to_json_string(mutation)?;
        let now_ms = Utc::now().timestamp_millis();
        self.with_writer(|conn| {
            conn.execute(
                "INSERT INTO pending_mutations (
                    account_id, folder_remote_id, remote_ids_json, mutation_json, attempts, last_error, created_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, 0, NULL, ?5)",
                params![account_id, folder_remote_id, remote_ids_json, mutation_json, now_ms],
            )
            .map_err(map_sqlite_err)?;
            Ok(conn.last_insert_rowid())
        })
    }

    /// Lists queued mutations for an account in FIFO order.
    pub fn list_pending_mutations(
        &self,
        account_id: &str,
        limit: u32,
    ) -> CoreResult<Vec<PendingMutation>> {
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, account_id, folder_remote_id, remote_ids_json, mutation_json, attempts, last_error, created_at_ms
                     FROM pending_mutations
                     WHERE account_id = ?1
                     ORDER BY id ASC
                     LIMIT ?2",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map(params![account_id, limit as i64], |row| {
                    let remote_ids_json: String = row.get(3)?;
                    let mutation_json: String = row.get(4)?;
                    let attempts_i64: i64 = row.get(5)?;
                    Ok(PendingMutation {
                        id: row.get(0)?,
                        account_id: row.get(1)?,
                        folder_remote_id: row.get(2)?,
                        remote_ids: from_json_str(&remote_ids_json).map_err(to_sql_conversion_err)?,
                        mutation: from_json_str(&mutation_json).map_err(to_sql_conversion_err)?,
                        attempts: attempts_i64.max(0) as u32,
                        last_error: row.get(6)?,
                        created_at_ms: row.get(7)?,
                    })
                })
                .map_err(map_sqlite_err)?;
            let mut items = Vec::new();
            for row in rows {
                items.push(row.map_err(map_sqlite_err)?);
            }
            Ok(items)
        })
    }

    /// Removes a completed or permanently abandoned mutation from the outbox.
    pub fn delete_pending_mutation(&self, id: i64) -> CoreResult<()> {
        self.with_writer(|conn| {
            conn.execute("DELETE FROM pending_mutations WHERE id = ?1", [id])
                .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Records a failed writeback attempt for backoff/retry accounting.
    pub fn record_pending_mutation_failure(&self, id: i64, err: &str) -> CoreResult<()> {
        self.with_writer(|conn| {
            conn.execute(
                "UPDATE pending_mutations
                 SET attempts = attempts + 1, last_error = ?2
                 WHERE id = ?1",
                params![id, err],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Returns the number of queued remote mutations (optionally scoped to an account).
    pub fn count_pending_mutations(&self, account_id: Option<&str>) -> CoreResult<u64> {
        self.with_reader(|conn| {
            let count: i64 = match account_id {
                Some(acc) => conn
                    .query_row(
                        "SELECT COUNT(*) FROM pending_mutations WHERE account_id = ?1",
                        [acc],
                        |r| r.get(0),
                    )
                    .map_err(map_sqlite_err)?,
                None => conn
                    .query_row("SELECT COUNT(*) FROM pending_mutations", [], |r| r.get(0))
                    .map_err(map_sqlite_err)?,
            };
            Ok(count.max(0) as u64)
        })
    }

    /// Inserts or updates a single message, its attachments, and optional extraction, updating folder counts.
    pub fn upsert_message(&self, message: &MessageDetail) -> CoreResult<()> {
        self.upsert_messages_batch(std::slice::from_ref(message))?;
        Ok(())
    }

    /// Transactionally inserts or updates a batch of messages and recalculates affected folder counts.
    pub fn upsert_messages_batch(&self, messages: &[MessageDetail]) -> CoreResult<usize> {
        self.upsert_messages_inner(messages, false, false)
    }

    /// Transactionally inserts/updates messages while managing `blobs.ref_count` deltas and optional
    /// preservation of local flags/folder for rows with pending outbox mutations.
    pub fn upsert_messages_with_refcount(
        &self,
        messages: &[MessageDetail],
        preserve_pending_local_state: bool,
    ) -> CoreResult<usize> {
        self.upsert_messages_inner(messages, true, preserve_pending_local_state)
    }

    fn upsert_messages_inner(
        &self,
        messages: &[MessageDetail],
        manage_blob_refs: bool,
        preserve_pending_local_state: bool,
    ) -> CoreResult<usize> {
        if messages.is_empty() {
            return Ok(0);
        }

        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut affected_folders = HashSet::new();
            let mut pending_remote_ids: HashSet<(String, String)> = HashSet::new();

            if preserve_pending_local_state {
                let account_ids: HashSet<&str> = messages
                    .iter()
                    .map(|m| m.summary.account_id.as_str())
                    .collect();
                let mut pend_stmt = tx
                    .prepare_cached(
                        "SELECT remote_ids_json FROM pending_mutations WHERE account_id = ?1",
                    )
                    .map_err(map_sqlite_err)?;
                for acc in account_ids {
                    let rows = pend_stmt
                        .query_map([acc], |row| row.get::<_, String>(0))
                        .map_err(map_sqlite_err)?;
                    for r in rows {
                        let json_s = r.map_err(map_sqlite_err)?;
                        if let Ok(rids) = from_json_str::<Vec<String>>(&json_s) {
                            for rid in rids {
                                pending_remote_ids.insert((acc.to_string(), rid));
                            }
                        }
                    }
                }
            }

            {
                let mut prev_msg_stmt = tx
                    .prepare_cached(
                        "SELECT folder_id, raw_blake3_hash, is_read, is_starred, labels_json
                         FROM messages WHERE id = ?1",
                    )
                    .map_err(map_sqlite_err)?;
                let mut prev_att_stmt = tx
                    .prepare_cached("SELECT blake3_hash FROM attachments WHERE message_id = ?1")
                    .map_err(map_sqlite_err)?;
                let mut upsert_msg_stmt = tx
                    .prepare_cached(
                        "INSERT INTO messages (
                            id, account_id, folder_id, thread_id, remote_id, uid, message_id_header,
                            subject, from_name, from_address, to_json, cc_json, bcc_json, reply_to_json,
                            snippet, received_at_ms, sent_at_ms, is_read, is_starred, has_attachments,
                            category, labels_json, tracking_pixels_stripped, text_body, html_body,
                            sanitized_html_body, raw_blake3_hash, headers_json
                        ) VALUES (
                            ?1, ?2, ?3, ?4, ?5, ?6, ?7,
                            ?8, ?9, ?10, ?11, ?12, ?13, ?14,
                            ?15, ?16, ?17, ?18, ?19, ?20,
                            ?21, ?22, ?23, ?24, ?25,
                            ?26, ?27, ?28
                        )
                        ON CONFLICT(id) DO UPDATE SET
                            account_id = excluded.account_id,
                            folder_id = excluded.folder_id,
                            thread_id = excluded.thread_id,
                            remote_id = excluded.remote_id,
                            uid = excluded.uid,
                            message_id_header = excluded.message_id_header,
                            subject = excluded.subject,
                            from_name = excluded.from_name,
                            from_address = excluded.from_address,
                            to_json = excluded.to_json,
                            cc_json = excluded.cc_json,
                            bcc_json = excluded.bcc_json,
                            reply_to_json = excluded.reply_to_json,
                            snippet = excluded.snippet,
                            received_at_ms = excluded.received_at_ms,
                            sent_at_ms = excluded.sent_at_ms,
                            is_read = excluded.is_read,
                            is_starred = excluded.is_starred,
                            has_attachments = excluded.has_attachments,
                            category = excluded.category,
                            labels_json = excluded.labels_json,
                            tracking_pixels_stripped = excluded.tracking_pixels_stripped,
                            text_body = excluded.text_body,
                            html_body = excluded.html_body,
                            sanitized_html_body = excluded.sanitized_html_body,
                            raw_blake3_hash = excluded.raw_blake3_hash,
                            headers_json = excluded.headers_json",
                    )
                    .map_err(map_sqlite_err)?;
                let mut del_att_stmt = tx
                    .prepare_cached("DELETE FROM attachments WHERE message_id = ?1")
                    .map_err(map_sqlite_err)?;
                let mut ins_att_stmt = tx
                    .prepare_cached(
                        "INSERT INTO attachments (
                            id, message_id, filename, content_type, size_bytes, content_id, is_inline, blake3_hash
                        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                    )
                    .map_err(map_sqlite_err)?;

                for msg in messages {
                    let s = &msg.summary;
                    let existing_row: Option<(String, String, i64, i64, String)> = prev_msg_stmt
                        .query_row([&s.id], |row| {
                            Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?))
                        })
                        .optional()
                        .map_err(map_sqlite_err)?;

                    let old_att_hashes: Vec<String> = if manage_blob_refs && existing_row.is_some() {
                        let rows = prev_att_stmt
                            .query_map([&s.id], |r| r.get::<_, String>(0))
                            .map_err(map_sqlite_err)?;
                        rows.collect::<Result<Vec<_>, _>>()
                            .map_err(map_sqlite_err)?
                    } else {
                        Vec::new()
                    };

                    let mut effective_folder_id = s.folder_id.clone();
                    let mut effective_is_read = s.is_read as i64;
                    let mut effective_is_starred = s.is_starred as i64;
                    let mut effective_labels_json = to_json_string(&s.labels)?;

                    if let Some((old_folder, old_raw_hash, old_read, old_starred, old_labels)) =
                        &existing_row
                    {
                        affected_folders.insert(old_folder.clone());
                        if preserve_pending_local_state
                            && pending_remote_ids
                                .contains(&(s.account_id.clone(), s.remote_id.clone()))
                        {
                            effective_folder_id = old_folder.clone();
                            effective_is_read = *old_read;
                            effective_is_starred = *old_starred;
                            effective_labels_json = old_labels.clone();
                        }
                        if manage_blob_refs && old_raw_hash != &msg.raw_blake3_hash {
                            blobs::decrement_blob_if_exists(&tx, old_raw_hash)?;
                            blobs::increment_blob_if_exists(&tx, &msg.raw_blake3_hash)?;
                        }
                    } else if manage_blob_refs {
                        blobs::increment_blob_if_exists(&tx, &msg.raw_blake3_hash)?;
                    }
                    affected_folders.insert(effective_folder_id.clone());

                    let to_json = to_json_string(&s.to)?;
                    let cc_json = to_json_string(&msg.cc)?;
                    let bcc_json = to_json_string(&msg.bcc)?;
                    let reply_to_json = to_json_string(&msg.reply_to)?;
                    let headers_json = to_json_string(&msg.headers)?;
                    let category = serialize_enum(&s.category)?;

                    let (stored_html_body, stored_sanitized_html_body) =
                        match (msg.html_body.as_deref(), msg.sanitized_html_body.as_deref()) {
                            (Some(_), Some(sanitized)) => (None, Some(sanitized)),
                            (html, sanitized) => (html, sanitized),
                        };

                    upsert_msg_stmt
                        .execute(params![
                            s.id,
                            s.account_id,
                            effective_folder_id,
                            s.thread_id,
                            s.remote_id,
                            s.uid,
                            s.message_id_header,
                            s.subject,
                            s.from.name,
                            s.from.address,
                            to_json,
                            cc_json,
                            bcc_json,
                            reply_to_json,
                            s.snippet,
                            s.received_at.timestamp_millis(),
                            s.sent_at.map(|dt| dt.timestamp_millis()),
                            effective_is_read,
                            effective_is_starred,
                            s.has_attachments as i64,
                            category,
                            effective_labels_json,
                            s.tracking_pixels_stripped,
                            msg.text_body,
                            stored_html_body,
                            stored_sanitized_html_body,
                            msg.raw_blake3_hash,
                            headers_json,
                        ])
                        .map_err(map_sqlite_err)?;

                    del_att_stmt.execute([&s.id]).map_err(map_sqlite_err)?;
                    if manage_blob_refs {
                        for old_h in &old_att_hashes {
                            blobs::decrement_blob_if_exists(&tx, old_h)?;
                        }
                    }
                    for att in &msg.attachments {
                        ins_att_stmt
                            .execute(params![
                                att.id,
                                s.id,
                                att.filename,
                                att.content_type,
                                att.size_bytes as i64,
                                att.content_id,
                                att.is_inline as i64,
                                att.blake3_hash,
                            ])
                            .map_err(map_sqlite_err)?;
                        if manage_blob_refs {
                            blobs::increment_blob_if_exists(&tx, &att.blake3_hash)?;
                        }
                    }

                    if let Some(ext) = &msg.extraction {
                        upsert_extraction_in_tx(&tx, ext)?;
                    }
                }
            }

            recalculate_folder_counts(&tx, &affected_folders)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(messages.len())
        })
    }

    /// Returns all messages belonging to `thread_id` ordered chronologically ascending.
    pub fn list_thread_messages(&self, thread_id: &str) -> CoreResult<Vec<MessageSummary>> {
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, account_id, folder_id, thread_id, remote_id, uid, message_id_header,
                            subject, from_name, from_address, to_json, snippet, received_at_ms, sent_at_ms,
                            is_read, is_starred, has_attachments, category, labels_json, tracking_pixels_stripped
                     FROM messages
                     WHERE thread_id = ?1
                     ORDER BY received_at_ms ASC, id ASC",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map([thread_id], row_to_summary)
                .map_err(map_sqlite_err)?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)
        })
    }

    /// Executes a keyset-paginated message query with optional attachment filter.
    pub fn list_messages_filtered(
        &self,
        query: &ListMessagesQuery,
        has_attachments: Option<bool>,
    ) -> CoreResult<MessagePage> {
        if query.limit == 0 {
            return Ok(MessagePage {
                items: Vec::new(),
                next_cursor: None,
                total_estimate: Some(0),
            });
        }

        const SUMMARY_COLUMNS: &str =
            "m.id, m.account_id, m.folder_id, m.thread_id, m.remote_id, m.uid, m.message_id_header,
             m.subject, m.from_name, m.from_address, m.to_json, m.snippet, m.received_at_ms, m.sent_at_ms,
             m.is_read, m.is_starred, m.has_attachments, m.category, m.labels_json, m.tracking_pixels_stripped";

        self.with_reader(|conn| {
            let mut conditions: Vec<String> = Vec::new();
            let mut bind_values: Vec<Value> = Vec::new();

            if let Some(account_id) = &query.account_id {
                bind_values.push(Value::Text(account_id.clone()));
                conditions.push(format!("m.account_id = ?{}", bind_values.len()));
            }
            if let Some(folder_id) = &query.folder_id {
                bind_values.push(Value::Text(folder_id.clone()));
                conditions.push(format!("m.folder_id = ?{}", bind_values.len()));
            }
            let role_folder_ids = if let Some(role) = query.folder_role {
                let role_str = serialize_enum(&role)?;
                let mut folder_ids = Vec::new();
                if let Some(account_id) = &query.account_id {
                    let mut stmt = conn
                        .prepare_cached(
                            "SELECT id FROM folders WHERE account_id = ?1 AND role = ?2",
                        )
                        .map_err(map_sqlite_err)?;
                    let rows = stmt
                        .query_map(params![account_id, role_str], |row| row.get::<_, String>(0))
                        .map_err(map_sqlite_err)?;
                    for r in rows {
                        folder_ids.push(r.map_err(map_sqlite_err)?);
                    }
                } else {
                    let mut stmt = conn
                        .prepare_cached("SELECT id FROM folders WHERE role = ?1")
                        .map_err(map_sqlite_err)?;
                    let rows = stmt
                        .query_map([&role_str], |row| row.get::<_, String>(0))
                        .map_err(map_sqlite_err)?;
                    for r in rows {
                        folder_ids.push(r.map_err(map_sqlite_err)?);
                    }
                }
                if folder_ids.is_empty() {
                    return Ok(MessagePage {
                        items: Vec::new(),
                        next_cursor: None,
                        total_estimate: Some(0),
                    });
                }
                Some(folder_ids)
            } else {
                None
            };
            if let Some(category) = query.category {
                bind_values.push(Value::Text(serialize_enum(&category)?));
                conditions.push(format!("m.category = ?{}", bind_values.len()));
            }
            if let Some(true) = query.unread_only {
                conditions.push("m.is_read = 0".to_string());
            } else if let Some(false) = query.unread_only {
                conditions.push("m.is_read = 1".to_string());
            }
            if let Some(starred) = query.starred_only {
                bind_values.push(Value::Integer(starred as i64));
                conditions.push(format!("m.is_starred = ?{}", bind_values.len()));
            }
            if let Some(att) = has_attachments {
                bind_values.push(Value::Integer(att as i64));
                conditions.push(format!("m.has_attachments = ?{}", bind_values.len()));
            }
            if let Some(cursor) = &query.cursor {
                bind_values.push(Value::Integer(cursor.received_at_ms));
                let p_ts = bind_values.len();
                bind_values.push(Value::Text(cursor.message_id.clone()));
                let p_id = bind_values.len();
                conditions.push(format!(
                    "(m.received_at_ms < ?{p_ts} OR (m.received_at_ms = ?{p_ts} AND m.id < ?{p_id}))"
                ));
            }

            let fetch_limit = (query.limit as i64).saturating_add(1);
            let sql = match role_folder_ids {
                // Multi-folder role queries (e.g. unified Inbox) use per-folder top-K arms so
                // SQLite satisfies `ORDER BY received_at_ms DESC, id DESC LIMIT K` via
                // `idx_messages_folder_keyset` instead of scanning & temp-sorting all rows.
                Some(folder_ids) if (2..=16).contains(&folder_ids.len()) && query.folder_id.is_none() => {
                    bind_values.push(Value::Integer(fetch_limit));
                    let limit_param = bind_values.len();
                    let mut arms = Vec::with_capacity(folder_ids.len());
                    for fid in folder_ids {
                        bind_values.push(Value::Text(fid));
                        let fid_param = bind_values.len();
                        let mut arm_conditions = vec![format!("m.folder_id = ?{fid_param}")];
                        arm_conditions.extend(conditions.iter().cloned());
                        let arm_where = format!("WHERE {}", arm_conditions.join(" AND "));
                        arms.push(format!(
                            "SELECT * FROM (SELECT {SUMMARY_COLUMNS} FROM messages m {arm_where} ORDER BY m.received_at_ms DESC, m.id DESC LIMIT ?{limit_param})"
                        ));
                    }
                    format!(
                        "{} ORDER BY received_at_ms DESC, id DESC LIMIT ?{limit_param}",
                        arms.join(" UNION ALL ")
                    )
                }
                Some(folder_ids) => {
                    if folder_ids.len() == 1 {
                        bind_values.push(Value::Text(folder_ids.into_iter().next().unwrap()));
                        conditions.push(format!("m.folder_id = ?{}", bind_values.len()));
                    } else {
                        let placeholders: Vec<String> = folder_ids
                            .into_iter()
                            .map(|fid| {
                                bind_values.push(Value::Text(fid));
                                format!("?{}", bind_values.len())
                            })
                            .collect();
                        conditions.push(format!("m.folder_id IN ({})", placeholders.join(", ")));
                    }
                    let where_clause = format!("WHERE {}", conditions.join(" AND "));
                    bind_values.push(Value::Integer(fetch_limit));
                    let limit_param = bind_values.len();
                    format!(
                        "SELECT {SUMMARY_COLUMNS} FROM messages m {where_clause} ORDER BY m.received_at_ms DESC, m.id DESC LIMIT ?{limit_param}"
                    )
                }
                None => {
                    let where_clause = if conditions.is_empty() {
                        String::new()
                    } else {
                        format!("WHERE {}", conditions.join(" AND "))
                    };
                    bind_values.push(Value::Integer(fetch_limit));
                    let limit_param = bind_values.len();
                    format!(
                        "SELECT {SUMMARY_COLUMNS} FROM messages m {where_clause} ORDER BY m.received_at_ms DESC, m.id DESC LIMIT ?{limit_param}"
                    )
                }
            };

            let mut stmt = conn.prepare_cached(&sql).map_err(map_sqlite_err)?;
            let params_refs = rusqlite::params_from_iter(bind_values.iter());
            let mut items: Vec<MessageSummary> = stmt
                .query_map(params_refs, row_to_summary)
                .map_err(map_sqlite_err)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)?;

            let limit_usize = query.limit as usize;
            let next_cursor = if items.len() > limit_usize {
                items.truncate(limit_usize);
                items.last().map(|last| PageCursor {
                    received_at_ms: last.received_at.timestamp_millis(),
                    message_id: last.id.clone(),
                })
            } else {
                None
            };

            let total_estimate = fast_total_estimate(conn, query)?;
            Ok(MessagePage {
                items,
                next_cursor,
                total_estimate,
            })
        })
    }

    /// Inserts or updates a structured extraction record for a message.
    pub fn upsert_extraction(&self, extraction: &ExtractionResult) -> CoreResult<()> {
        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            upsert_extraction_in_tx(&tx, extraction)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Loads the extraction record associated with `message_id`, if present.
    pub fn get_message_extraction(&self, message_id: &str) -> CoreResult<Option<ExtractionResult>> {
        self.with_reader(|conn| {
            conn.query_row(
                "SELECT id, message_id, account_id, kind, data_json, extracted_at_ms
                 FROM extractions WHERE message_id = ?1",
                [message_id],
                row_to_extraction,
            )
            .optional()
            .map_err(map_sqlite_err)
        })
    }

    /// Loads a single rule definition by ID.
    pub fn get_rule(&self, rule_id: &str) -> CoreResult<RuleDefinition> {
        self.with_reader(|conn| {
            conn.query_row(
                "SELECT id, name, enabled, priority, account_id, stop_processing, condition_json, actions_json, created_at_ms, updated_at_ms
                 FROM rules WHERE id = ?1",
                [rule_id],
                row_to_rule,
            )
            .optional()
            .map_err(map_sqlite_err)?
            .ok_or_else(|| CoreError::NotFound(format!("rule `{rule_id}` not found")))
        })
    }

    /// Returns the reference count of a content-addressed blob, or `None` if absent.
    pub fn blob_ref_count(&self, blake3_hash: &str) -> CoreResult<Option<u64>> {
        self.with_reader(|conn| blobs::blob_ref_count(conn, blake3_hash))
    }

    /// Returns true if a blob exists on disk with `ref_count > 0`.
    pub fn blob_exists(&self, blake3_hash: &str) -> CoreResult<bool> {
        self.with_reader(|conn| blobs::blob_exists(conn, &self.inner.blobs_dir, blake3_hash))
    }

    /// Decrements a blob's reference count and returns the remaining count.
    pub fn release_blob(&self, blake3_hash: &str) -> CoreResult<u64> {
        self.with_writer(|conn| blobs::release_blob(conn, blake3_hash))
    }

    /// Atomically mutates local messages and enqueues remote-sync outbox entries in one SQLite TX.
    pub fn mutate_messages_and_enqueue_pending(
        &self,
        message_ids: &[String],
        mutation: &MessageMutation,
        pending_batches: &[(String, Option<String>, Vec<String>, MessageMutation)],
    ) -> CoreResult<u64> {
        if message_ids.is_empty() && pending_batches.is_empty() {
            return Ok(0);
        }
        let now_ms = Utc::now().timestamp_millis();
        let serialized_batches: Vec<(String, Option<String>, String, String)> = pending_batches
            .iter()
            .filter(|(_, _, rids, _)| !rids.is_empty())
            .map(|(acc, fld, rids, mut_cmd)| {
                Ok((
                    acc.clone(),
                    fld.clone(),
                    to_json_string(rids)?,
                    to_json_string(mut_cmd)?,
                ))
            })
            .collect::<CoreResult<Vec<_>>>()?;

        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mutated_count = apply_mutations_in_tx(&tx, message_ids, mutation)?;
            for (acc, fld, rids_json, mut_json) in &serialized_batches {
                tx.execute(
                    "INSERT INTO pending_mutations (
                        account_id, folder_remote_id, remote_ids_json, mutation_json, attempts, last_error, created_at_ms
                     ) VALUES (?1, ?2, ?3, ?4, 0, NULL, ?5)",
                    params![acc, fld, rids_json, mut_json, now_ms],
                )
                .map_err(map_sqlite_err)?;
            }
            tx.commit().map_err(map_sqlite_err)?;
            Ok(mutated_count)
        })
    }

    /// Removes all unreferenced blobs (`ref_count <= 0`) from SQLite and disk.
    pub fn prune_blobs(&self) -> CoreResult<u64> {
        self.with_writer(|conn| blobs::prune_blobs(conn, &self.inner.blobs_dir))
    }

    /// Returns the number of reclaimable freelist bytes inside the SQLite database file.
    pub fn freelist_bytes(&self) -> CoreResult<u64> {
        self.with_reader(|conn| {
            let page_size: i64 = conn
                .query_row("PRAGMA page_size;", [], |r| r.get(0))
                .map_err(map_sqlite_err)?;
            let freelist: i64 = conn
                .query_row("PRAGMA freelist_count;", [], |r| r.get(0))
                .map_err(map_sqlite_err)?;
            Ok((page_size.max(0) as u64).saturating_mul(freelist.max(0) as u64))
        })
    }

    /// Reclaims SQLite freelist space via `VACUUM` + WAL truncate checkpoint and prunes unreferenced blobs.
    /// Returns `(sqlite_total_bytes_before, sqlite_total_bytes_after, pruned_blobs)` including WAL size.
    pub fn compact_database(&self) -> CoreResult<(u64, u64, u64)> {
        let wal_path = self.inner.data_dir.join("aethermail.db-wal");
        let total_sqlite_size = || -> u64 {
            let db_len = fs::metadata(&self.inner.db_path).map(|m| m.len()).unwrap_or(0);
            let wal_len = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
            db_len.saturating_add(wal_len)
        };
        let before = total_sqlite_size();

        // Drain cached reader connections so VACUUM acquires an exclusive write lock cleanly.
        if let Ok(mut pool) = self.inner.readers.lock() {
            pool.clear();
        }

        let pruned_blobs = self.with_writer(|conn| {
            let pruned = blobs::prune_blobs(conn, &self.inner.blobs_dir)?;
            conn.execute_batch(
                "PRAGMA wal_checkpoint(TRUNCATE);
                 VACUUM;
                 PRAGMA wal_checkpoint(TRUNCATE);",
            )
            .map_err(map_sqlite_err)?;
            Ok(pruned)
        })?;

        let after = total_sqlite_size();
        Ok((before, after, pruned_blobs))
    }

    /// Deletes any stored extraction for `message_id`. Returns true if a row was removed.
    pub fn delete_extraction_for_message(&self, message_id: &str) -> CoreResult<bool> {
        self.with_writer(|conn| {
            let affected = conn
                .execute("DELETE FROM extractions WHERE message_id = ?1", [message_id])
                .map_err(map_sqlite_err)?;
            Ok(affected > 0)
        })
    }

    /// Updates a message's classification category.
    pub fn update_message_category(
        &self,
        message_id: &str,
        category: MessageCategory,
    ) -> CoreResult<()> {
        let cat_str = serialize_enum(&category)?;
        self.with_writer(|conn| {
            conn.execute(
                "UPDATE messages SET category = ?2 WHERE id = ?1",
                params![message_id, cat_str],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }
}

fn apply_mutations_in_tx(
    tx: &rusqlite::Transaction<'_>,
    message_ids: &[String],
    mutation: &MessageMutation,
) -> CoreResult<u64> {
    if message_ids.is_empty() {
        return Ok(0);
    }
    let mut affected_folders = HashSet::new();
    let mut mutated_count: u64 = 0;

    for msg_id in message_ids {
        let existing: Option<(String, String, String, String)> = tx
            .query_row(
                "SELECT account_id, folder_id, labels_json, raw_blake3_hash FROM messages WHERE id = ?1",
                [msg_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional()
            .map_err(map_sqlite_err)?;

        let Some((account_id, old_folder_id, labels_json, raw_hash)) = existing else {
            continue;
        };
        affected_folders.insert(old_folder_id.clone());

        match mutation {
            MessageMutation::MarkRead(is_read) => {
                tx.execute(
                    "UPDATE messages SET is_read = ?2 WHERE id = ?1",
                    params![msg_id, *is_read as i64],
                )
                .map_err(map_sqlite_err)?;
            }
            MessageMutation::MarkStarred(is_starred) => {
                tx.execute(
                    "UPDATE messages SET is_starred = ?2 WHERE id = ?1",
                    params![msg_id, *is_starred as i64],
                )
                .map_err(map_sqlite_err)?;
            }
            MessageMutation::MoveToFolder { folder_id } => {
                affected_folders.insert(folder_id.clone());
                tx.execute(
                    "UPDATE messages SET folder_id = ?2 WHERE id = ?1",
                    params![msg_id, folder_id],
                )
                .map_err(map_sqlite_err)?;
            }
            MessageMutation::AddLabel(label) => {
                let mut labels: Vec<String> = from_json_str(&labels_json)?;
                if !labels.contains(label) {
                    labels.push(label.clone());
                    let new_json = to_json_string(&labels)?;
                    tx.execute(
                        "UPDATE messages SET labels_json = ?2 WHERE id = ?1",
                        params![msg_id, new_json],
                    )
                    .map_err(map_sqlite_err)?;
                }
            }
            MessageMutation::RemoveLabel(label) => {
                let mut labels: Vec<String> = from_json_str(&labels_json)?;
                let orig_len = labels.len();
                labels.retain(|l| l != label);
                if labels.len() != orig_len {
                    let new_json = to_json_string(&labels)?;
                    tx.execute(
                        "UPDATE messages SET labels_json = ?2 WHERE id = ?1",
                        params![msg_id, new_json],
                    )
                    .map_err(map_sqlite_err)?;
                }
            }
            MessageMutation::Delete { permanent } => {
                let trash_folder: Option<String> = if *permanent {
                    None
                } else {
                    tx.query_row(
                        "SELECT id FROM folders WHERE account_id = ?1 AND role = 'trash' LIMIT 1",
                        [&account_id],
                        |row| row.get(0),
                    )
                    .optional()
                    .map_err(map_sqlite_err)?
                };

                if let Some(trash_id) = trash_folder {
                    if trash_id != old_folder_id {
                        affected_folders.insert(trash_id.clone());
                        tx.execute(
                            "UPDATE messages SET folder_id = ?2 WHERE id = ?1",
                            params![msg_id, trash_id],
                        )
                        .map_err(map_sqlite_err)?;
                    }
                } else {
                    let att_hashes: Vec<String> = {
                        let mut stmt = tx
                            .prepare_cached(
                                "SELECT blake3_hash FROM attachments WHERE message_id = ?1",
                            )
                            .map_err(map_sqlite_err)?;
                        let rows = stmt
                            .query_map([msg_id], |row| row.get(0))
                            .map_err(map_sqlite_err)?;
                        rows.collect::<Result<Vec<_>, _>>()
                            .map_err(map_sqlite_err)?
                    };
                    tx.execute("DELETE FROM messages WHERE id = ?1", [msg_id])
                        .map_err(map_sqlite_err)?;
                    blobs::decrement_blob_if_exists(tx, &raw_hash)?;
                    for att_hash in att_hashes {
                        blobs::decrement_blob_if_exists(tx, &att_hash)?;
                    }
                }
            }
        }
        mutated_count += 1;
    }

    recalculate_folder_counts(tx, &affected_folders)?;
    Ok(mutated_count)
}

impl MailStorage for StorageManager {
    fn list_accounts(&self) -> CoreResult<Vec<AccountConfig>> {
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, email, display_name, provider, auth_kind, imap_json, smtp_json,
                            oauth_client_id, api_base_url, sync_enabled, created_at_ms, updated_at_ms
                     FROM accounts
                     ORDER BY created_at_ms ASC, id ASC",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map([], row_to_account)
                .map_err(map_sqlite_err)?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)
        })
    }

    fn upsert_account(&self, account: &AccountConfig) -> CoreResult<AccountConfig> {
        self.with_writer(|conn| {
            let provider = serialize_enum(&account.provider)?;
            let auth_kind = serialize_enum(&account.auth_kind)?;
            let imap_json = account
                .imap
                .as_ref()
                .map(to_json_string)
                .transpose()?;
            let smtp_json = account
                .smtp
                .as_ref()
                .map(to_json_string)
                .transpose()?;

            conn.execute(
                "INSERT INTO accounts (
                    id, email, display_name, provider, auth_kind, imap_json, smtp_json,
                    oauth_client_id, api_base_url, sync_enabled, created_at_ms, updated_at_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                ON CONFLICT(id) DO UPDATE SET
                    email = excluded.email,
                    display_name = excluded.display_name,
                    provider = excluded.provider,
                    auth_kind = excluded.auth_kind,
                    imap_json = excluded.imap_json,
                    smtp_json = excluded.smtp_json,
                    oauth_client_id = excluded.oauth_client_id,
                    api_base_url = excluded.api_base_url,
                    sync_enabled = excluded.sync_enabled,
                    updated_at_ms = excluded.updated_at_ms",
                params![
                    account.id,
                    account.email,
                    account.display_name,
                    provider,
                    auth_kind,
                    imap_json,
                    smtp_json,
                    account.oauth_client_id,
                    account.api_base_url,
                    account.sync_enabled as i64,
                    account.created_at.timestamp_millis(),
                    account.updated_at.timestamp_millis(),
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(account.clone())
        })
    }

    fn delete_account(&self, account_id: &str) -> CoreResult<()> {
        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;

            let mut msg_hashes = Vec::new();
            {
                let mut stmt = tx
                    .prepare_cached("SELECT raw_blake3_hash FROM messages WHERE account_id = ?1")
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([account_id], |r| r.get::<_, String>(0))
                    .map_err(map_sqlite_err)?;
                for row in rows {
                    msg_hashes.push(row.map_err(map_sqlite_err)?);
                }
            }
            let mut att_hashes = Vec::new();
            {
                let mut stmt = tx
                    .prepare_cached(
                        "SELECT a.blake3_hash FROM attachments a
                         INNER JOIN messages m ON m.id = a.message_id
                         WHERE m.account_id = ?1",
                    )
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([account_id], |r| r.get::<_, String>(0))
                    .map_err(map_sqlite_err)?;
                for row in rows {
                    att_hashes.push(row.map_err(map_sqlite_err)?);
                }
            }

            let affected = tx
                .execute("DELETE FROM accounts WHERE id = ?1", [account_id])
                .map_err(map_sqlite_err)?;
            if affected == 0 {
                return Err(CoreError::NotFound(format!(
                    "account `{account_id}` not found"
                )));
            }

            for hash in msg_hashes.into_iter().chain(att_hashes.into_iter()) {
                tx.execute(
                    "UPDATE blobs SET ref_count = MAX(0, ref_count - 1) WHERE blake3_hash = ?1",
                    [hash],
                )
                .map_err(map_sqlite_err)?;
            }

            tx.commit().map_err(map_sqlite_err)?;
            Ok(())
        })?;
        let _ = self.prune_blobs();
        Ok(())
    }

    fn list_folders(&self, account_id: &str) -> CoreResult<Vec<Folder>> {
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor
                     FROM folders
                     WHERE account_id = ?1
                     ORDER BY name ASC, id ASC",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map([account_id], row_to_folder)
                .map_err(map_sqlite_err)?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)
        })
    }

    fn upsert_folder(&self, folder: &Folder) -> CoreResult<Folder> {
        self.with_writer(|conn| {
            let role = serialize_enum(&folder.role)?;
            conn.execute(
                "INSERT INTO folders (
                    id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                ON CONFLICT(id) DO UPDATE SET
                    account_id = excluded.account_id,
                    remote_id = excluded.remote_id,
                    name = excluded.name,
                    role = excluded.role,
                    unread_count = CASE WHEN excluded.total_count > 0 THEN excluded.unread_count ELSE folders.unread_count END,
                    total_count = CASE WHEN excluded.total_count > 0 THEN excluded.total_count ELSE folders.total_count END,
                    uid_validity = COALESCE(excluded.uid_validity, folders.uid_validity),
                    sync_cursor = COALESCE(excluded.sync_cursor, folders.sync_cursor)",
                params![
                    folder.id,
                    folder.account_id,
                    folder.remote_id,
                    folder.name,
                    role,
                    folder.unread_count,
                    folder.total_count,
                    folder.uid_validity,
                    folder.sync_cursor,
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(folder.clone())
        })
    }

    fn list_messages(&self, query: &ListMessagesQuery) -> CoreResult<MessagePage> {
        self.list_messages_filtered(query, None)
    }

    fn get_message(&self, message_id: &str) -> CoreResult<MessageDetail> {
        self.with_reader(|conn| {
            let row = conn
                .query_row(
                    "SELECT id, account_id, folder_id, thread_id, remote_id, uid, message_id_header,
                            subject, from_name, from_address, to_json, snippet, received_at_ms, sent_at_ms,
                            is_read, is_starred, has_attachments, category, labels_json, tracking_pixels_stripped,
                            cc_json, bcc_json, reply_to_json, text_body, html_body, sanitized_html_body,
                            raw_blake3_hash, headers_json
                     FROM messages
                     WHERE id = ?1",
                    [message_id],
                    |row| {
                        let summary = row_to_summary(row)?;
                        let cc_json: String = row.get(20)?;
                        let bcc_json: String = row.get(21)?;
                        let reply_to_json: String = row.get(22)?;
                        let text_body: Option<String> = row.get(23)?;
                        let html_body: Option<String> = row.get(24)?;
                        let sanitized_html_body: Option<String> = row.get(25)?;
                        let raw_blake3_hash: String = row.get(26)?;
                        let headers_json: String = row.get(27)?;
                        Ok((
                            summary,
                            cc_json,
                            bcc_json,
                            reply_to_json,
                            text_body,
                            html_body,
                            sanitized_html_body,
                            raw_blake3_hash,
                            headers_json,
                        ))
                    },
                )
                .optional()
                .map_err(map_sqlite_err)?
                .ok_or_else(|| CoreError::NotFound(format!("message `{message_id}` not found")))?;

            let (
                summary,
                cc_json,
                bcc_json,
                reply_to_json,
                text_body,
                html_body,
                sanitized_html_body,
                raw_blake3_hash,
                headers_json,
            ) = row;

            let cc: Vec<EmailAddress> = from_json_str(&cc_json)?;
            let bcc: Vec<EmailAddress> = from_json_str(&bcc_json)?;
            let reply_to: Vec<EmailAddress> = from_json_str(&reply_to_json)?;
            let headers: Vec<HeaderPair> = from_json_str(&headers_json)?;

            let attachments = {
                let mut stmt = conn
                    .prepare_cached(
                        "SELECT id, message_id, filename, content_type, size_bytes, content_id, is_inline, blake3_hash
                         FROM attachments WHERE message_id = ?1 ORDER BY id ASC",
                    )
                    .map_err(map_sqlite_err)?;
                let rows = stmt
                    .query_map([message_id], row_to_attachment)
                    .map_err(map_sqlite_err)?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(map_sqlite_err)?
            };

            let extraction = conn
                .query_row(
                    "SELECT id, message_id, account_id, kind, data_json, extracted_at_ms
                     FROM extractions WHERE message_id = ?1",
                    [message_id],
                    row_to_extraction,
                )
                .optional()
                .map_err(map_sqlite_err)?;

            let resolved_html_body = html_body.or_else(|| sanitized_html_body.clone());

            Ok(MessageDetail {
                summary,
                cc,
                bcc,
                reply_to,
                text_body,
                html_body: resolved_html_body,
                sanitized_html_body,
                raw_blake3_hash,
                attachments,
                extraction,
                headers,
            })
        })
    }

    fn mutate_messages(
        &self,
        message_ids: &[String],
        mutation: &MessageMutation,
    ) -> CoreResult<u64> {
        if message_ids.is_empty() {
            return Ok(0);
        }

        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mutated_count = apply_mutations_in_tx(&tx, message_ids, mutation)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(mutated_count)
        })
    }

    fn set_message_category(
        &self,
        message_ids: &[String],
        category: MessageCategory,
    ) -> CoreResult<u64> {
        if message_ids.is_empty() {
            return Ok(0);
        }
        let cat_str = serialize_enum(&category)?;
        self.with_writer(|conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut stmt = tx
                .prepare_cached("UPDATE messages SET category = ?2 WHERE id = ?1 AND category != ?2")
                .map_err(map_sqlite_err)?;
            let mut updated = 0u64;
            for id in message_ids {
                updated += stmt.execute(params![id, cat_str]).map_err(map_sqlite_err)? as u64;
            }
            drop(stmt);
            tx.commit().map_err(map_sqlite_err)?;
            Ok(updated)
        })
    }

    fn store_blob(&self, bytes: &[u8]) -> CoreResult<String> {
        let prepared = blobs::prepare_blob(&self.inner.blobs_dir, bytes)?;
        self.with_writer(|conn| blobs::commit_prepared_blob(conn, prepared, Some(bytes), true))
    }

    fn load_blob(&self, blake3_hash: &str) -> CoreResult<Vec<u8>> {
        self.with_reader(|conn| blobs::load_blob(conn, &self.inner.blobs_dir, blake3_hash))
    }

    fn get_attachment_meta(&self, attachment_id: &str) -> CoreResult<AttachmentMeta> {
        self.with_reader(|conn| {
            conn.query_row(
                "SELECT id, message_id, filename, content_type, size_bytes, content_id, is_inline, blake3_hash
                 FROM attachments WHERE id = ?1",
                [attachment_id],
                row_to_attachment,
            )
            .optional()
            .map_err(map_sqlite_err)?
            .ok_or_else(|| {
                CoreError::NotFound(format!("attachment `{attachment_id}` not found"))
            })
        })
    }

    fn list_extractions(
        &self,
        account_id: Option<&str>,
        kind: Option<ExtractionKind>,
        limit: u32,
        offset: u32,
    ) -> CoreResult<Vec<ExtractionResult>> {
        if limit == 0 {
            return Ok(Vec::new());
        }
        self.with_reader(|conn| {
            let mut conds = Vec::new();
            let mut vals: Vec<Value> = Vec::new();

            if let Some(acc) = account_id {
                vals.push(Value::Text(acc.to_string()));
                conds.push(format!("account_id = ?{}", vals.len()));
            }
            if let Some(k) = kind {
                vals.push(Value::Text(serialize_enum(&k)?));
                conds.push(format!("kind = ?{}", vals.len()));
            }

            let where_sql = if conds.is_empty() {
                String::new()
            } else {
                format!("WHERE {}", conds.join(" AND "))
            };
            vals.push(Value::Integer(limit as i64));
            let p_lim = vals.len();
            vals.push(Value::Integer(offset as i64));
            let p_off = vals.len();

            let sql = format!(
                "SELECT id, message_id, account_id, kind, data_json, extracted_at_ms
                 FROM extractions
                 {where_sql}
                 ORDER BY extracted_at_ms DESC, id ASC
                 LIMIT ?{p_lim} OFFSET ?{p_off}"
            );
            let mut stmt = conn.prepare_cached(&sql).map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map(rusqlite::params_from_iter(vals.iter()), row_to_extraction)
                .map_err(map_sqlite_err)?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)
        })
    }

    fn list_rules(&self) -> CoreResult<Vec<RuleDefinition>> {
        self.with_reader(|conn| {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, name, enabled, priority, account_id, stop_processing, condition_json, actions_json, created_at_ms, updated_at_ms
                     FROM rules
                     ORDER BY priority ASC, id ASC",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt.query_map([], row_to_rule).map_err(map_sqlite_err)?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(map_sqlite_err)
        })
    }

    fn upsert_rule(&self, rule: &RuleDefinition) -> CoreResult<RuleDefinition> {
        self.with_writer(|conn| {
            let condition_json = to_json_string(&rule.condition)?;
            let actions_json = to_json_string(&rule.actions)?;
            conn.execute(
                "INSERT INTO rules (
                    id, name, enabled, priority, account_id, stop_processing,
                    condition_json, actions_json, created_at_ms, updated_at_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    enabled = excluded.enabled,
                    priority = excluded.priority,
                    account_id = excluded.account_id,
                    stop_processing = excluded.stop_processing,
                    condition_json = excluded.condition_json,
                    actions_json = excluded.actions_json,
                    updated_at_ms = excluded.updated_at_ms",
                params![
                    rule.id,
                    rule.name,
                    rule.enabled as i64,
                    rule.priority,
                    rule.account_id,
                    rule.stop_processing as i64,
                    condition_json,
                    actions_json,
                    rule.created_at.timestamp_millis(),
                    rule.updated_at.timestamp_millis(),
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(rule.clone())
        })
    }

    fn delete_rule(&self, rule_id: &str) -> CoreResult<()> {
        self.with_writer(|conn| {
            let affected = conn
                .execute("DELETE FROM rules WHERE id = ?1", [rule_id])
                .map_err(map_sqlite_err)?;
            if affected == 0 {
                return Err(CoreError::NotFound(format!("rule `{rule_id}` not found")));
            }
            Ok(())
        })
    }

    fn stats(&self) -> CoreResult<StorageStats> {
        self.with_reader(|conn| {
            let account_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM accounts", [], |row| row.get(0))
                .map_err(map_sqlite_err)?;
            let message_count: i64 = conn
                .query_row("SELECT COALESCE(SUM(total_count), 0) FROM folders", [], |row| row.get(0))
                .map_err(map_sqlite_err)?;
            let (unique_blob_count, logical_blob_bytes, physical_blob_bytes): (i64, i64, i64) = conn
                .query_row(
                    "SELECT COUNT(*), COALESCE(SUM(raw_size * ref_count), 0), COALESCE(SUM(physical_size), 0)
                     FROM blobs WHERE ref_count > 0",
                    [],
                    |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                )
                .map_err(map_sqlite_err)?;

            let sqlite_bytes = fs::metadata(&self.inner.db_path)
                .map(|m| m.len())
                .unwrap_or(0);
            let wal_path = PathBuf::from(format!("{}-wal", self.inner.db_path.display()));
            let wal_bytes = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);

            Ok(StorageStats {
                account_count: account_count.max(0) as u64,
                message_count: message_count.max(0) as u64,
                unique_blob_count: unique_blob_count.max(0) as u64,
                logical_blob_bytes: logical_blob_bytes.max(0) as u64,
                physical_blob_bytes: physical_blob_bytes.max(0) as u64,
                sqlite_bytes,
                wal_bytes,
            })
        })
    }
}

fn recalculate_folder_counts(conn: &Connection, folder_ids: &HashSet<String>) -> CoreResult<()> {
    let mut stmt = conn
        .prepare_cached(
            "UPDATE folders SET
                total_count = (SELECT COUNT(*) FROM messages WHERE folder_id = ?1),
                unread_count = (SELECT COUNT(*) FROM messages WHERE folder_id = ?1 AND is_read = 0)
             WHERE id = ?1",
        )
        .map_err(map_sqlite_err)?;
    for folder_id in folder_ids {
        stmt.execute([folder_id]).map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn fast_total_estimate(conn: &Connection, query: &ListMessagesQuery) -> CoreResult<Option<u64>> {
    if query.category.is_some()
        || query.unread_only.is_some()
        || query.starred_only.is_some()
        || query.cursor.is_some()
    {
        return Ok(None);
    }
    let total: i64 = match (&query.account_id, &query.folder_id, query.folder_role) {
        (_, Some(fid), _) => conn
            .query_row(
                "SELECT COALESCE(total_count, 0) FROM folders WHERE id = ?1",
                [fid],
                |r| r.get(0),
            )
            .optional()
            .map_err(map_sqlite_err)?
            .unwrap_or(0),
        (Some(acc), None, Some(role)) => {
            let role_s = serialize_enum(&role)?;
            conn.query_row(
                "SELECT COALESCE(SUM(total_count), 0) FROM folders WHERE account_id = ?1 AND role = ?2",
                params![acc, role_s],
                |r| r.get(0),
            )
            .map_err(map_sqlite_err)?
        }
        (None, None, Some(role)) => {
            let role_s = serialize_enum(&role)?;
            conn.query_row(
                "SELECT COALESCE(SUM(total_count), 0) FROM folders WHERE role = ?1",
                [role_s],
                |r| r.get(0),
            )
            .map_err(map_sqlite_err)?
        }
        (Some(acc), None, None) => conn
            .query_row(
                "SELECT COALESCE(SUM(total_count), 0) FROM folders WHERE account_id = ?1",
                [acc],
                |r| r.get(0),
            )
            .map_err(map_sqlite_err)?,
        (None, None, None) => conn
            .query_row("SELECT COALESCE(SUM(total_count), 0) FROM folders", [], |r| {
                r.get(0)
            })
            .map_err(map_sqlite_err)?,
    };
    Ok(Some(total.max(0) as u64))
}

fn upsert_extraction_in_tx(conn: &Connection, ext: &ExtractionResult) -> CoreResult<()> {
    let kind = serialize_enum(&ext.kind)?;
    let data_json = to_json_string(&ext.data)?;
    let extracted_ns = ext
        .extracted_at
        .timestamp_nanos_opt()
        .unwrap_or_else(|| ext.extracted_at.timestamp_millis().saturating_mul(1_000_000));
    conn.execute(
        "INSERT INTO extractions (id, message_id, account_id, kind, data_json, extracted_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(message_id) DO UPDATE SET
            id = excluded.id,
            account_id = excluded.account_id,
            kind = excluded.kind,
            data_json = excluded.data_json,
            extracted_at_ms = excluded.extracted_at_ms",
        params![
            ext.id,
            ext.message_id,
            ext.account_id,
            kind,
            data_json,
            extracted_ns,
        ],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

fn ns_to_utc(ns: i64) -> DateTime<Utc> {
    DateTime::from_timestamp_nanos(ns)
}

fn ms_to_utc(ms: i64) -> DateTime<Utc> {
    Utc.timestamp_millis_opt(ms)
        .single()
        .unwrap_or_else(|| DateTime::<Utc>::from_timestamp(0, 0).expect("unix epoch"))
}

fn serialize_enum<T: serde::Serialize>(val: &T) -> CoreResult<String> {
    match serde_json::to_value(val).map_err(|e| CoreError::Storage(e.to_string()))? {
        serde_json::Value::String(s) => Ok(s),
        other => Err(CoreError::Storage(format!(
            "expected string enum serialization, got {other}"
        ))),
    }
}

fn deserialize_enum<T: serde::de::DeserializeOwned>(s: &str) -> CoreResult<T> {
    serde_json::from_value(serde_json::Value::String(s.to_string()))
        .map_err(|e| CoreError::Storage(format!("invalid enum `{s}`: {e}")))
}

fn to_json_string<T: serde::Serialize + ?Sized>(val: &T) -> CoreResult<String> {
    serde_json::to_string(val).map_err(|e| CoreError::Storage(e.to_string()))
}

fn from_json_str<T: serde::de::DeserializeOwned>(s: &str) -> CoreResult<T> {
    serde_json::from_str(s).map_err(|e| CoreError::Storage(e.to_string()))
}

fn to_sql_conversion_err(err: CoreError) -> rusqlite::Error {
    rusqlite::Error::FromSqlConversionFailure(
        0,
        rusqlite::types::Type::Text,
        Box::new(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            err.to_string(),
        )),
    )
}

fn row_to_account(row: &Row<'_>) -> rusqlite::Result<AccountConfig> {
    let provider_s: String = row.get(3)?;
    let auth_s: String = row.get(4)?;
    let imap_json: Option<String> = row.get(5)?;
    let smtp_json: Option<String> = row.get(6)?;
    let sync_enabled: i64 = row.get(9)?;
    let created_ms: i64 = row.get(10)?;
    let updated_ms: i64 = row.get(11)?;

    Ok(AccountConfig {
        id: row.get(0)?,
        email: row.get(1)?,
        display_name: row.get(2)?,
        provider: deserialize_enum(&provider_s).map_err(to_sql_conversion_err)?,
        auth_kind: deserialize_enum(&auth_s).map_err(to_sql_conversion_err)?,
        imap: imap_json
            .as_deref()
            .map(from_json_str)
            .transpose()
            .map_err(to_sql_conversion_err)?,
        smtp: smtp_json
            .as_deref()
            .map(from_json_str)
            .transpose()
            .map_err(to_sql_conversion_err)?,
        oauth_client_id: row.get(7)?,
        api_base_url: row.get(8)?,
        sync_enabled: sync_enabled != 0,
        created_at: ms_to_utc(created_ms),
        updated_at: ms_to_utc(updated_ms),
    })
}

fn row_to_folder(row: &Row<'_>) -> rusqlite::Result<Folder> {
    let role_s: String = row.get(4)?;
    Ok(Folder {
        id: row.get(0)?,
        account_id: row.get(1)?,
        remote_id: row.get(2)?,
        name: row.get(3)?,
        role: deserialize_enum::<FolderRole>(&role_s).map_err(to_sql_conversion_err)?,
        unread_count: row.get(5)?,
        total_count: row.get(6)?,
        uid_validity: row.get(7)?,
        sync_cursor: row.get(8)?,
    })
}

fn row_to_summary(row: &Row<'_>) -> rusqlite::Result<MessageSummary> {
    let to_json: String = row.get(10)?;
    let received_ms: i64 = row.get(12)?;
    let sent_ms: Option<i64> = row.get(13)?;
    let is_read: i64 = row.get(14)?;
    let is_starred: i64 = row.get(15)?;
    let has_attachments: i64 = row.get(16)?;
    let category_s: String = row.get(17)?;
    let labels_json: String = row.get(18)?;

    Ok(MessageSummary {
        id: row.get(0)?,
        account_id: row.get(1)?,
        folder_id: row.get(2)?,
        thread_id: row.get(3)?,
        remote_id: row.get(4)?,
        uid: row.get(5)?,
        message_id_header: row.get(6)?,
        subject: row.get(7)?,
        from: EmailAddress {
            name: row.get(8)?,
            address: row.get(9)?,
        },
        to: from_json_str(&to_json).map_err(to_sql_conversion_err)?,
        snippet: row.get(11)?,
        received_at: ms_to_utc(received_ms),
        sent_at: sent_ms.map(ms_to_utc),
        is_read: is_read != 0,
        is_starred: is_starred != 0,
        has_attachments: has_attachments != 0,
        category: deserialize_enum::<MessageCategory>(&category_s).map_err(to_sql_conversion_err)?,
        labels: from_json_str(&labels_json).map_err(to_sql_conversion_err)?,
        tracking_pixels_stripped: row.get(19)?,
    })
}

fn row_to_attachment(row: &Row<'_>) -> rusqlite::Result<AttachmentMeta> {
    let size_bytes: i64 = row.get(4)?;
    let is_inline: i64 = row.get(6)?;
    Ok(AttachmentMeta {
        id: row.get(0)?,
        message_id: row.get(1)?,
        filename: row.get(2)?,
        content_type: row.get(3)?,
        size_bytes: size_bytes.max(0) as u64,
        content_id: row.get(5)?,
        is_inline: is_inline != 0,
        blake3_hash: row.get(7)?,
    })
}

fn row_to_extraction(row: &Row<'_>) -> rusqlite::Result<ExtractionResult> {
    let kind_s: String = row.get(3)?;
    let data_json: String = row.get(4)?;
    let extracted_ns: i64 = row.get(5)?;
    Ok(ExtractionResult {
        id: row.get(0)?,
        message_id: row.get(1)?,
        account_id: row.get(2)?,
        kind: deserialize_enum(&kind_s).map_err(to_sql_conversion_err)?,
        data: from_json_str(&data_json).map_err(to_sql_conversion_err)?,
        extracted_at: ns_to_utc(extracted_ns),
    })
}

fn row_to_rule(row: &Row<'_>) -> rusqlite::Result<RuleDefinition> {
    let enabled: i64 = row.get(2)?;
    let stop_processing: i64 = row.get(5)?;
    let condition_json: String = row.get(6)?;
    let actions_json: String = row.get(7)?;
    let created_ms: i64 = row.get(8)?;
    let updated_ms: i64 = row.get(9)?;
    Ok(RuleDefinition {
        id: row.get(0)?,
        name: row.get(1)?,
        enabled: enabled != 0,
        priority: row.get(3)?,
        account_id: row.get(4)?,
        stop_processing: stop_processing != 0,
        condition: from_json_str(&condition_json).map_err(to_sql_conversion_err)?,
        actions: from_json_str(&actions_json).map_err(to_sql_conversion_err)?,
        created_at: ms_to_utc(created_ms),
        updated_at: ms_to_utc(updated_ms),
    })
}
