use aethermail_types::{CoreError, CoreResult};
use rusqlite::{Connection, OptionalExtension};

pub const CURRENT_SCHEMA_VERSION: u32 = 2;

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
    apply_step(CURRENT_SCHEMA_VERSION, MIGRATION_V2)?;
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_blobs_zero_ref ON blobs(ref_count) WHERE ref_count <= 0;
         CREATE INDEX IF NOT EXISTS idx_messages_folder_uid ON messages(folder_id, uid);",
    )
    .map_err(map_sqlite_err)?;

    current_schema_version(conn)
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
