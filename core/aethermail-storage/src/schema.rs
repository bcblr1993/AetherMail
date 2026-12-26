use aethermail_types::{CoreError, CoreResult};
use rusqlite::{Connection, OptionalExtension};

pub const CURRENT_SCHEMA_VERSION: u32 = 4;

const MIGRATION_V1: &str = r#"
CREATE TABLE IF NOT EXISTS accounts (
    id TEXT PRIMARY KEY,
    email TEXT NOT NULL,
    display_name TEXT,
    provider TEXT NOT NULL,
    auth_kind TEXT NOT NULL,
    imap_json TEXT,
    smtp_json TEXT,
    oauth_client_id TEXT,
    api_base_url TEXT,
    sync_enabled INTEGER NOT NULL DEFAULT 1,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS folders (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    remote_id TEXT NOT NULL,
    name TEXT NOT NULL,
    role TEXT NOT NULL,
    unread_count INTEGER NOT NULL DEFAULT 0,
    total_count INTEGER NOT NULL DEFAULT 0,
    uid_validity INTEGER,
    sync_cursor TEXT
);

CREATE INDEX IF NOT EXISTS idx_folders_account_role
    ON folders(account_id, role);

CREATE TABLE IF NOT EXISTS blobs (
    blake3_hash TEXT PRIMARY KEY,
    raw_size INTEGER NOT NULL,
    physical_size INTEGER NOT NULL,
    ref_count INTEGER NOT NULL DEFAULT 1,
    created_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS messages (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    folder_id TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
    thread_id TEXT,
    remote_id TEXT NOT NULL,
    uid INTEGER,
    message_id_header TEXT,
    subject TEXT NOT NULL,
    from_name TEXT,
    from_address TEXT NOT NULL,
    to_json TEXT NOT NULL,
    cc_json TEXT NOT NULL,
    bcc_json TEXT NOT NULL,
    reply_to_json TEXT NOT NULL,
    snippet TEXT NOT NULL,
    received_at_ms INTEGER NOT NULL,
    sent_at_ms INTEGER,
    is_read INTEGER NOT NULL DEFAULT 0,
    is_starred INTEGER NOT NULL DEFAULT 0,
    has_attachments INTEGER NOT NULL DEFAULT 0,
    category TEXT NOT NULL DEFAULT 'normal',
    labels_json TEXT NOT NULL,
    tracking_pixels_stripped INTEGER NOT NULL DEFAULT 0,
    text_body TEXT,
    html_body TEXT,
    sanitized_html_body TEXT,
    raw_blake3_hash TEXT NOT NULL,
    headers_json TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_messages_keyset
    ON messages(received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_folder_keyset
    ON messages(folder_id, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_account_keyset
    ON messages(account_id, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_category_keyset
    ON messages(category, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_starred_keyset
    ON messages(is_starred, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_folder_read
    ON messages(folder_id, is_read, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_account_read_date
    ON messages(account_id, is_read, received_at_ms DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_messages_thread
    ON messages(thread_id, received_at_ms ASC, id ASC);

CREATE TABLE IF NOT EXISTS attachments (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    filename TEXT NOT NULL,
    content_type TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    content_id TEXT,
    is_inline INTEGER NOT NULL DEFAULT 0,
    blake3_hash TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_attachments_message
    ON attachments(message_id);

CREATE TABLE IF NOT EXISTS extractions (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL UNIQUE REFERENCES messages(id) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    data_json TEXT NOT NULL,
    extracted_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_extractions_acc_kind
    ON extractions(account_id, kind, extracted_at_ms DESC);

CREATE TABLE IF NOT EXISTS rules (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    priority INTEGER NOT NULL DEFAULT 0,
    account_id TEXT,
    stop_processing INTEGER NOT NULL DEFAULT 0,
    condition_json TEXT NOT NULL,
    actions_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_rules_priority
    ON rules(priority ASC, id ASC);
"#;

const MIGRATION_V2: &str = r#"
CREATE TABLE IF NOT EXISTS pending_mutations (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    folder_remote_id TEXT,
    remote_ids_json TEXT NOT NULL,
    mutation_json TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pending_mutations_account
    ON pending_mutations(account_id, id ASC);

CREATE INDEX IF NOT EXISTS idx_blobs_zero_ref
    ON blobs(ref_count) WHERE ref_count <= 0;

CREATE INDEX IF NOT EXISTS idx_messages_folder_uid
    ON messages(folder_id, uid);
"#;

pub fn map_sqlite_err(err: rusqlite::Error) -> CoreError {
    CoreError::Storage(err.to_string())
}

/// Applies required SQLite WAL and durability pragmas for a connection.
pub fn configure_connection(conn: &Connection, read_only: bool) -> CoreResult<()> {
    conn.busy_timeout(std::time::Duration::from_millis(10_000))
        .map_err(map_sqlite_err)?;
    let cache_kib = if read_only { -4096 } else { -16384 };
    let mut sql = format!(
        "PRAGMA foreign_keys = ON;
         PRAGMA temp_store = MEMORY;
         PRAGMA cache_size = {cache_kib};
         PRAGMA mmap_size = 268435456;"
    );
    if read_only {
        sql.push_str("\nPRAGMA query_only = ON;");
    } else {
        sql.push_str(
            "\nPRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA wal_autocheckpoint = 1000;",
        );
    }
    conn.execute_batch(&sql).map_err(map_sqlite_err)
}

/// Runs idempotent schema migrations and returns the current schema version.
pub fn run_migrations(conn: &Connection) -> CoreResult<u32> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS schema_migrations (
            version INTEGER PRIMARY KEY,
            applied_at_ms INTEGER NOT NULL
        );",
    )
    .map_err(map_sqlite_err)?;

    let apply_step = |version: u32, sql: &str| -> CoreResult<()> {
        let already_applied: Option<u32> = conn
            .query_row(
                "SELECT version FROM schema_migrations WHERE version = ?1",
                [version],
                |row| row.get(0),
            )
            .optional()
            .map_err(map_sqlite_err)?;

        if already_applied.is_none() {
            let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;
            tx.execute_batch(sql).map_err(map_sqlite_err)?;
            let now_ms = chrono::Utc::now().timestamp_millis();
            tx.execute(
                "INSERT OR IGNORE INTO schema_migrations (version, applied_at_ms) VALUES (?1, ?2)",
                rusqlite::params![version, now_ms],
            )
            .map_err(map_sqlite_err)?;
            tx.commit().map_err(map_sqlite_err)?;
        }
        Ok(())
    };

    apply_step(1, MIGRATION_V1)?;
    apply_step(2, MIGRATION_V2)?;
    apply_v3_migration(conn)?;
    apply_v4_migration(conn)?;
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_blobs_zero_ref ON blobs(ref_count) WHERE ref_count <= 0;
         CREATE INDEX IF NOT EXISTS idx_messages_folder_uid ON messages(folder_id, uid);",
    )
    .map_err(map_sqlite_err)?;

    current_schema_version(conn)
}

fn parse_uidnext(cursor: Option<&str>) -> Option<u64> {
    cursor
        .and_then(|c| c.strip_prefix("uidnext:"))
        .and_then(|s| s.trim().parse::<u64>().ok())
}

fn pick_newer_cursor(canonical: Option<String>, legacy: Option<String>) -> Option<String> {
    match (parse_uidnext(canonical.as_deref()), parse_uidnext(legacy.as_deref())) {
        (Some(c), Some(l)) => Some(format!("uidnext:{}", c.max(l))),
        (Some(_), None) => canonical,
        (None, Some(_)) => legacy,
        (None, None) => canonical.or(legacy),
    }
}

/// V3 migration:
/// 1. Consolidates legacy single-colon folders (`<account_id>:<remote_id>`) into canonical
///    double-colon folders (`<account_id>::<remote_id>`) so stale legacy cursors cannot cause
///    infinite incremental re-syncs or duplicate INBOX counts.
/// 2. Deduplicates double-stored uncompressed HTML (`html_body` + `sanitized_html_body`).
fn apply_v3_migration(conn: &Connection) -> CoreResult<()> {
    let already_applied: Option<u32> = conn
        .query_row(
            "SELECT version FROM schema_migrations WHERE version = 3",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;

    if already_applied.is_some() {
        return Ok(());
    }

    let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;

    let legacy_folders: Vec<(String, String, String, String, String, Option<i64>, Option<String>)> = {
        let mut stmt = tx
            .prepare(
                "SELECT id, account_id, remote_id, name, role, uid_validity, sync_cursor
                 FROM folders
                 WHERE id = account_id || ':' || remote_id
                   AND instr(id, '::') = 0",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                ))
            })
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(map_sqlite_err)?
    };

    let mut touched_folder_ids: Vec<String> = Vec::new();
    for (legacy_id, account_id, remote_id, name, role, legacy_uv, legacy_cursor) in legacy_folders {
        let canonical_id = format!("{account_id}::{remote_id}");
        let existing_canonical: Option<(Option<i64>, Option<String>)> = tx
            .query_row(
                "SELECT uid_validity, sync_cursor FROM folders WHERE id = ?1",
                [&canonical_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(map_sqlite_err)?;

        if let Some((canon_uv, canon_cursor)) = existing_canonical {
            let merged_uv = canon_uv.or(legacy_uv);
            let merged_cursor = pick_newer_cursor(canon_cursor, legacy_cursor);
            tx.execute(
                "UPDATE folders SET uid_validity = ?2, sync_cursor = ?3 WHERE id = ?1",
                rusqlite::params![canonical_id, merged_uv, merged_cursor],
            )
            .map_err(map_sqlite_err)?;

            // Move unique messages from legacy folder into canonical folder without creating remote_id duplicates.
            tx.execute(
                "UPDATE messages
                 SET folder_id = ?1
                 WHERE folder_id = ?2
                   AND remote_id NOT IN (SELECT remote_id FROM messages WHERE folder_id = ?1)",
                rusqlite::params![canonical_id, legacy_id],
            )
            .map_err(map_sqlite_err)?;

            tx.execute("DELETE FROM folders WHERE id = ?1", [&legacy_id])
                .map_err(map_sqlite_err)?;
        } else {
            tx.execute(
                "INSERT INTO folders (id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor)
                 VALUES (?1, ?2, ?3, ?4, ?5, 0, 0, ?6, ?7)",
                rusqlite::params![canonical_id, account_id, remote_id, name, role, legacy_uv, legacy_cursor],
            )
            .map_err(map_sqlite_err)?;

            tx.execute(
                "UPDATE messages SET folder_id = ?1 WHERE folder_id = ?2",
                rusqlite::params![canonical_id, legacy_id],
            )
            .map_err(map_sqlite_err)?;

            tx.execute("DELETE FROM folders WHERE id = ?1", [&legacy_id])
                .map_err(map_sqlite_err)?;
        }

        touched_folder_ids.push(canonical_id);
    }

    for fid in &touched_folder_ids {
        tx.execute(
            "UPDATE folders
             SET total_count = (SELECT COUNT(*) FROM messages WHERE folder_id = ?1),
                 unread_count = (SELECT COUNT(*) FROM messages WHERE folder_id = ?1 AND is_read = 0)
             WHERE id = ?1",
            [fid],
        )
        .map_err(map_sqlite_err)?;
    }

    // Eliminate duplicate uncompressed HTML storage when sanitized_html_body already exists.
    tx.execute(
        "UPDATE messages
         SET html_body = NULL
         WHERE sanitized_html_body IS NOT NULL AND html_body IS NOT NULL",
        [],
    )
    .map_err(map_sqlite_err)?;

    let now_ms = chrono::Utc::now().timestamp_millis();
    tx.execute(
        "INSERT OR IGNORE INTO schema_migrations (version, applied_at_ms) VALUES (3, ?1)",
        rusqlite::params![now_ms],
    )
    .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(())
}

/// Strips common reply/forward prefixes across EN/CN clients to derive a stable conversation key.
pub fn normalize_subject_for_thread(subject: &str) -> String {
    let mut s = subject.trim();
    loop {
        let lower = s.to_ascii_lowercase();
        let stripped = if lower.starts_with("re:") {
            Some(&s[3..])
        } else if lower.starts_with("fwd:") {
            Some(&s[4..])
        } else if lower.starts_with("fw:") {
            Some(&s[3..])
        } else if let Some(rest) = s.strip_prefix("回复:") {
            Some(rest)
        } else if let Some(rest) = s.strip_prefix("回复：") {
            Some(rest)
        } else if let Some(rest) = s.strip_prefix("转发:") {
            Some(rest)
        } else if let Some(rest) = s.strip_prefix("转发：") {
            Some(rest)
        } else if let Some(rest) = s.strip_prefix("Re：") {
            Some(rest)
        } else {
            None
        };
        if let Some(next) = stripped {
            s = next.trim();
        } else {
            break;
        }
    }
    s.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

pub fn derive_thread_id(account_id: &str, subject: &str, fallback_id: &str) -> String {
    let norm = normalize_subject_for_thread(subject);
    let key = if norm.is_empty() {
        format!("{account_id}::{fallback_id}")
    } else {
        format!("{account_id}::subj::{norm}")
    };
    let hash = blake3::hash(key.as_bytes()).to_hex();
    format!("th:{account_id}:{}", &hash[..16])
}

/// V4 migration: backfills deterministic `thread_id` for existing IMAP messages where `thread_id IS NULL`.
fn apply_v4_migration(conn: &Connection) -> CoreResult<()> {
    let already_applied: Option<u32> = conn
        .query_row(
            "SELECT version FROM schema_migrations WHERE version = ?1",
            [CURRENT_SCHEMA_VERSION],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;

    if already_applied.is_some() {
        return Ok(());
    }

    let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;
    let rows_to_backfill: Vec<(String, String, String)> = {
        let mut stmt = tx
            .prepare("SELECT id, account_id, subject FROM messages WHERE thread_id IS NULL")
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(map_sqlite_err)?
    };

    if !rows_to_backfill.is_empty() {
        let mut update_stmt = tx
            .prepare("UPDATE messages SET thread_id = ?2 WHERE id = ?1")
            .map_err(map_sqlite_err)?;
        for (msg_id, acc_id, subject) in rows_to_backfill {
            let tid = derive_thread_id(&acc_id, &subject, &msg_id);
            update_stmt
                .execute(rusqlite::params![msg_id, tid])
                .map_err(map_sqlite_err)?;
        }
    }

    let now_ms = chrono::Utc::now().timestamp_millis();
    tx.execute(
        "INSERT OR IGNORE INTO schema_migrations (version, applied_at_ms) VALUES (?1, ?2)",
        rusqlite::params![CURRENT_SCHEMA_VERSION, now_ms],
    )
    .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(())
}

/// Reads the highest applied schema version from `schema_migrations`.
pub fn current_schema_version(conn: &Connection) -> CoreResult<u32> {
    let version: Option<u32> = conn
        .query_row("SELECT MAX(version) FROM schema_migrations", [], |row| {
            row.get(0)
        })
        .optional()
        .map_err(map_sqlite_err)?
        .flatten();
    Ok(version.unwrap_or(0))
}
