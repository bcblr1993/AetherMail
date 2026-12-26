mod common;

use std::collections::HashSet;
use std::sync::{Arc, Barrier};
use std::thread;
use std::time::Instant;

use aethermail_storage::StorageManager;
use aethermail_types::{
    CoreError, ExtractionKind, FolderRole, ListMessagesQuery, MailStorage, MessageCategory,
    MessageMutation, PageCursor, ProviderKind,
};
use chrono::{Duration, Utc};
use common::{
    TestDir, make_account, make_attachment, make_bill_extraction, make_folder,
    make_logistics_extraction, make_message, make_nested_rule, make_otp_extraction,
};
use rusqlite::Connection;

#[test]
fn st01_sqlite_wal_pragmas_and_schema_creation() {
    let dir = TestDir::new("st01-wal");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let version = storage.schema_version().expect("schema_version");
    assert!(version >= 1, "expected schema_version >= 1, got {version}");
    assert!(storage.db_path().exists(), "SQLite db file should exist");

    let conn = Connection::open(storage.db_path()).expect("open raw sqlite connection");
    let journal_mode: String = conn
        .query_row("PRAGMA journal_mode;", [], |row| row.get(0))
        .expect("query journal_mode");
    assert_eq!(journal_mode.to_lowercase(), "wal");

    let foreign_keys: i64 = conn
        .query_row("PRAGMA foreign_keys;", [], |row| row.get(0))
        .expect("query foreign_keys");
    assert_eq!(foreign_keys, 1);

    let synchronous: i64 = conn
        .query_row("PRAGMA synchronous;", [], |row| row.get(0))
        .expect("query synchronous");
    // NORMAL = 1, FULL = 2
    assert!(
        synchronous == 1 || synchronous == 2,
        "unexpected PRAGMA synchronous={synchronous}"
    );

    let tables: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
            .expect("prepare sqlite_master");
        stmt.query_map([], |row| row.get(0))
            .expect("query tables")
            .collect::<Result<Vec<_>, _>>()
            .expect("collect table names")
    };
    for required in ["accounts", "folders", "messages", "attachments", "blobs", "extractions", "rules"] {
        assert!(
            tables.iter().any(|t| t == required),
            "missing required table `{required}`, found: {tables:?}"
        );
    }

    assert_eq!(storage.integrity_check().expect("integrity_check"), "ok");
}

#[test]
fn st01_migration_idempotency() {
    let dir = TestDir::new("st01-migrations");
    let storage = StorageManager::open(dir.path()).expect("open storage");
    let v1 = storage.run_migrations().expect("first run_migrations");
    let v2 = storage.run_migrations().expect("second run_migrations");
    assert_eq!(v1, v2);
    assert!(v1 >= 1);

    let account = make_account("acc-mig", "mig@example.com", ProviderKind::Gmail);
    storage.upsert_account(&account).expect("upsert account");

    let reopened = StorageManager::open(dir.path()).expect("reopen storage");
    assert_eq!(reopened.schema_version().expect("schema_version"), v1);
    let accounts = reopened.list_accounts().expect("list accounts");
    assert_eq!(accounts.len(), 1);
    assert_eq!(accounts[0].id, "acc-mig");
}

#[test]
fn st02_blob_zstd_blake3_roundtrip_and_dedup() {
    let dir = TestDir::new("st02-blob-dedup");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    // Highly compressible realistic RFC822 + attachment payload (>4KB)
    let mut payload = Vec::new();
    for i in 0..200 {
        payload.extend_from_slice(
            format!("Subject: 招商银行电子账单 #{i}\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n")
                .as_bytes(),
        );
    }
    let expected_hash = blake3::hash(&payload).to_hex().to_string();

    let h1 = storage.store_blob(&payload).expect("store blob 1");
    let h2 = storage.store_blob(&payload).expect("store blob 2 (duplicate)");

    assert_eq!(h1, expected_hash);
    assert_eq!(h2, expected_hash);
    assert!(storage.blob_exists(&h1).expect("blob_exists"));
    assert_eq!(storage.blob_ref_count(&h1).expect("blob_ref_count"), Some(2));

    let restored = storage.load_blob(&h1).expect("load_blob");
    assert_eq!(restored, payload, "Zstd decompression must be lossless");

    let stats = storage.stats().expect("stats");
    assert_eq!(stats.unique_blob_count, 1, "duplicate payload stored once");
    assert_eq!(stats.logical_blob_bytes, (payload.len() as u64) * 2);
    assert!(stats.physical_blob_bytes > 0);
    assert!(
        stats.physical_blob_bytes < payload.len() as u64,
        "expected zstd physical_blob_bytes ({}) < uncompressed ({})",
        stats.physical_blob_bytes,
        payload.len()
    );
}

#[test]
fn st02_blob_release_and_prune_lifecycle() {
    let dir = TestDir::new("st02-blob-prune");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let bytes = b"identical-attachment-bytes-for-dedup-test".repeat(32);
    let hash = storage.store_blob(&bytes).expect("store 1");
    let hash2 = storage.store_blob(&bytes).expect("store 2");
    assert_eq!(hash, hash2);
    assert_eq!(storage.blob_ref_count(&hash).expect("ref count"), Some(2));

    let remaining_after_first = storage.release_blob(&hash).expect("release 1");
    assert_eq!(remaining_after_first, 1);
    assert!(storage.blob_exists(&hash).expect("blob remains at ref_count=1"));
    assert_eq!(storage.load_blob(&hash).expect("still readable"), bytes);

    let remaining_after_second = storage.release_blob(&hash).expect("release 2");
    assert_eq!(remaining_after_second, 0);
    let _ = storage.prune_blobs().expect("prune_blobs");

    assert!(!storage.blob_exists(&hash).expect("blob removed when ref_count=0"));
    let load_err = storage.load_blob(&hash).expect_err("loading pruned blob must fail");
    assert!(matches!(load_err, CoreError::NotFound(_)), "got {load_err:?}");
    assert_eq!(storage.stats().expect("stats").unique_blob_count, 0);
}

#[test]
fn st02_message_attachment_dedup_and_meta() {
    let dir = TestDir::new("st02-att-meta");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-1", "u@example.com", ProviderKind::Gmail);
    let folder = make_folder("fld-inbox", "acc-1", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&folder).expect("upsert folder");

    let shared_pdf = b"%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n".repeat(40);
    let shared_raw = b"From: a@b.com\r\nSubject: Invoice\r\n\r\nBody".repeat(20);
    let raw_hash = storage.store_blob(&shared_raw).expect("store raw 1");
    let raw_hash_2 = storage.store_blob(&shared_raw).expect("store raw 2");
    assert_eq!(raw_hash, raw_hash_2);

    let att_hash_1 = storage.store_blob(&shared_pdf).expect("store pdf 1");
    let att_hash_2 = storage.store_blob(&shared_pdf).expect("store pdf 2");
    assert_eq!(att_hash_1, att_hash_2);

    let mut m1 = make_message("msg-1", "acc-1", "fld-inbox", Utc::now());
    m1.raw_blake3_hash = raw_hash.clone();
    m1.summary.has_attachments = true;
    m1.attachments = vec![make_attachment("att-1", "msg-1", "invoice.pdf", &shared_pdf)];

    let mut m2 = make_message("msg-2", "acc-1", "fld-inbox", Utc::now() + Duration::seconds(1));
    m2.raw_blake3_hash = raw_hash.clone();
    m2.summary.has_attachments = true;
    m2.attachments = vec![make_attachment("att-2", "msg-2", "invoice-copy.pdf", &shared_pdf)];

    storage.upsert_message(&m1).expect("upsert m1");
    storage.upsert_message(&m2).expect("upsert m2");

    let meta1 = storage.get_attachment_meta("att-1").expect("get att-1");
    let meta2 = storage.get_attachment_meta("att-2").expect("get att-2");
    assert_eq!(meta1.blake3_hash, meta2.blake3_hash);
    assert_eq!(meta1.filename, "invoice.pdf");
    assert_eq!(meta2.filename, "invoice-copy.pdf");

    // Delete m1 permanently; shared blob must still exist for m2.
    storage
        .mutate_messages(&["msg-1".to_string()], &MessageMutation::Delete { permanent: true })
        .expect("delete m1");
    assert!(storage.blob_exists(&att_hash_1).expect("shared att blob preserved"));
    assert_eq!(storage.load_blob(&att_hash_1).expect("load shared pdf"), shared_pdf);
}

#[test]
fn st03_crash_safe_wal_uncheckpointed_and_aborted_tx() {
    let dir = TestDir::new("st03-wal-crash");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-wal", "wal@example.com", ProviderKind::QQ);
    let folder = make_folder("fld-wal", "acc-wal", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&folder).expect("upsert folder");

    let base_time = Utc::now();
    let batch: Vec<_> = (0..50)
        .map(|i| make_message(&format!("wal-msg-{i:03}"), "acc-wal", "fld-wal", base_time + Duration::milliseconds(i)))
        .collect();
    let inserted = storage.upsert_messages_batch(&batch).expect("batch upsert");
    assert_eq!(inserted, 50);

    // Simulate an uncommitted aborted transaction on a separate connection + uncheckpointed WAL activity
    {
        let raw_conn = Connection::open(storage.db_path()).expect("open raw connection");
        raw_conn.execute_batch("PRAGMA foreign_keys = ON;").expect("enable fk");
        raw_conn.execute_batch("BEGIN IMMEDIATE;").expect("begin tx");
        raw_conn
            .execute(
                "INSERT INTO folders (id, account_id, remote_id, name, role, unread_count, total_count)
                 VALUES ('fld-uncommitted', 'acc-wal', 'r-uncommitted', 'Ghost', 'custom', 0, 0)",
                [],
            )
            .expect("insert uncommitted folder");
        // Drop raw_conn without COMMIT -> simulates process crash mid-transaction
    }

    drop(storage);

    let reopened = StorageManager::open(dir.path()).expect("reopen storage after simulated crash");
    assert_eq!(reopened.integrity_check().expect("integrity_check"), "ok");

    let folders = reopened.list_folders("acc-wal").expect("list folders");
    assert!(
        !folders.iter().any(|f| f.id == "fld-uncommitted"),
        "uncommitted transaction must be rolled back"
    );

    let page = reopened
        .list_messages(&ListMessagesQuery {
            account_id: Some("acc-wal".to_string()),
            folder_id: Some("fld-wal".to_string()),
            limit: 100,
            ..Default::default()
        })
        .expect("list committed messages");
    assert_eq!(page.items.len(), 50);
}

#[test]
fn st03_concurrent_wal_readers_and_writer() {
    let dir = TestDir::new("st03-concurrent-wal");
    let storage = Arc::new(StorageManager::open(dir.path()).expect("open storage"));

    let acc = make_account("acc-conc", "conc@example.com", ProviderKind::Gmail);
    let folder = make_folder("fld-conc", "acc-conc", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&folder).expect("upsert folder");

    let barrier = Arc::new(Barrier::new(5));
    let writer_storage = Arc::clone(&storage);
    let writer_barrier = Arc::clone(&barrier);
    let writer = thread::spawn(move || {
        writer_barrier.wait();
        let base = Utc::now();
        for chunk in 0..10 {
            let batch: Vec<_> = (0..50)
                .map(|j| {
                    let idx = chunk * 50 + j;
                    make_message(
                        &format!("conc-{idx:04}"),
                        "acc-conc",
                        "fld-conc",
                        base + Duration::milliseconds(idx),
                    )
                })
                .collect();
            let count = writer_storage
                .upsert_messages_batch(&batch)
                .expect("concurrent writer batch");
            assert_eq!(count, 50);
        }
    });

    let readers: Vec<_> = (0..4)
        .map(|_| {
            let s = Arc::clone(&storage);
            let b = Arc::clone(&barrier);
            thread::spawn(move || {
                b.wait();
                for _ in 0..40 {
                    let page = s
                        .list_messages(&ListMessagesQuery {
                            account_id: Some("acc-conc".to_string()),
                            limit: 25,
                            ..Default::default()
                        })
                        .expect("concurrent reader list_messages");
                    assert!(page.items.len() <= 25);
                    let _ = s.stats().expect("concurrent reader stats");
                }
            })
        })
        .collect();

    writer.join().expect("writer thread join");
    for r in readers {
        r.join().expect("reader thread join");
    }

    let final_stats = storage.stats().expect("final stats");
    assert_eq!(final_stats.message_count, 500);
}

#[test]
fn st03_batch_upsert_transaction_throughput() {
    let dir = TestDir::new("st03-batch-perf");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-perf", "perf@example.com", ProviderKind::Outlook);
    let folder = make_folder("fld-perf", "acc-perf", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&folder).expect("upsert folder");

    let base = Utc::now();
    let batch: Vec<_> = (0..2_000)
        .map(|i| make_message(&format!("batch-{i:05}"), "acc-perf", "fld-perf", base + Duration::milliseconds(i)))
        .collect();

    let start = Instant::now();
    let count = storage.upsert_messages_batch(&batch).expect("batch upsert 2000");
    let elapsed = start.elapsed();

    assert_eq!(count, 2_000);
    assert!(
        elapsed.as_secs_f64() < 5.0,
        "2,000-row transactional batch upsert took too long: {elapsed:?}"
    );
    let f = storage.get_folder("fld-perf").expect("get folder");
    assert_eq!(f.total_count, 2_000);
    assert_eq!(f.unread_count, 2_000);
}

#[test]
fn st04_account_crud_lifecycle() {
    let dir = TestDir::new("st04-accounts");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let mut gmail = make_account("acc-g", "g@gmail.com", ProviderKind::Gmail);
    let qq = make_account("acc-q", "12345@qq.com", ProviderKind::QQ);
    storage.upsert_account(&gmail).expect("insert gmail");
    storage.upsert_account(&qq).expect("insert qq");

    let accounts = storage.list_accounts().expect("list accounts");
    assert_eq!(accounts.len(), 2);

    gmail.display_name = Some("Updated Gmail".to_string());
    gmail.sync_enabled = false;
    let updated = storage.upsert_account(&gmail).expect("update gmail");
    assert_eq!(updated.display_name.as_deref(), Some("Updated Gmail"));
    assert!(!updated.sync_enabled);

    // Attach folder + message + extraction to qq, then delete qq -> cascade cleanup
    let fld = make_folder("fld-qq-inbox", "acc-q", "INBOX", FolderRole::Inbox);
    storage.upsert_folder(&fld).expect("insert qq folder");
    let msg = make_message("msg-qq-1", "acc-q", "fld-qq-inbox", Utc::now());
    storage.upsert_message(&msg).expect("insert qq message");
    storage
        .upsert_extraction(&make_otp_extraction("ext-qq-1", "msg-qq-1", "acc-q"))
        .expect("insert extraction");

    storage.delete_account("acc-q").expect("delete qq account");
    let remaining = storage.list_accounts().expect("list after delete");
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0].id, "acc-g");
    assert!(storage.list_folders("acc-q").expect("qq folders").is_empty());
    assert!(
        matches!(storage.get_message("msg-qq-1"), Err(CoreError::NotFound(_))),
        "messages must cascade-delete when account is deleted"
    );
    assert!(
        storage
            .list_extractions(Some("acc-q"), None, 50, 0)
            .expect("qq extractions")
            .is_empty()
    );
}

#[test]
fn st04_folder_and_sync_cursor_crud() {
    let dir = TestDir::new("st04-folders");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-f", "f@example.com", ProviderKind::NetEase163);
    storage.upsert_account(&acc).expect("upsert account");

    let inbox = make_folder("fld-1", "acc-f", "INBOX", FolderRole::Inbox);
    let sent = make_folder("fld-2", "acc-f", "Sent", FolderRole::Sent);
    storage.upsert_folder(&inbox).expect("upsert inbox");
    storage.upsert_folder(&sent).expect("upsert sent");

    storage
        .update_folder_sync_cursor("fld-1", Some("history-99881"), Some(42))
        .expect("update sync cursor");

    let got = storage.get_folder("fld-1").expect("get_folder");
    assert_eq!(got.sync_cursor.as_deref(), Some("history-99881"));
    assert_eq!(got.uid_validity, Some(42));

    let all = storage.list_folders("acc-f").expect("list_folders");
    assert_eq!(all.len(), 2);

    storage.delete_folder("fld-2").expect("delete sent folder");
    let after_del = storage.list_folders("acc-f").expect("list after delete");
    assert_eq!(after_del.len(), 1);
    assert_eq!(after_del[0].id, "fld-1");
}

#[test]
fn st04_thread_grouping_and_ordering() {
    let dir = TestDir::new("st04-threads");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-t", "t@example.com", ProviderKind::Gmail);
    let fld = make_folder("fld-t", "acc-t", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&fld).expect("upsert folder");

    let base = Utc::now();
    let mut t1_b = make_message("m-t1-2", "acc-t", "fld-t", base + Duration::seconds(20));
    t1_b.summary.thread_id = Some("thread-alpha".to_string());
    let mut t1_a = make_message("m-t1-1", "acc-t", "fld-t", base + Duration::seconds(10));
    t1_a.summary.thread_id = Some("thread-alpha".to_string());
    let mut t1_c = make_message("m-t1-3", "acc-t", "fld-t", base + Duration::seconds(30));
    t1_c.summary.thread_id = Some("thread-alpha".to_string());

    let mut t2_a = make_message("m-t2-1", "acc-t", "fld-t", base + Duration::seconds(15));
    t2_a.summary.thread_id = Some("thread-beta".to_string());

    storage
        .upsert_messages_batch(&[t1_b, t1_a, t2_a, t1_c])
        .expect("upsert thread messages");

    let alpha = storage
        .list_thread_messages("thread-alpha")
        .expect("list_thread_messages");
    let alpha_ids: Vec<_> = alpha.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(alpha_ids, vec!["m-t1-1", "m-t1-2", "m-t1-3"]);
}

#[test]
fn st04_keyset_pagination_550_messages_and_filters() {
    let dir = TestDir::new("st04-keyset");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc1 = make_account("acc-1", "one@gmail.com", ProviderKind::Gmail);
    let acc2 = make_account("acc-2", "two@qq.com", ProviderKind::QQ);
    storage.upsert_account(&acc1).expect("acc1");
    storage.upsert_account(&acc2).expect("acc2");

    let f1_inbox = make_folder("f1-in", "acc-1", "Inbox", FolderRole::Inbox);
    let f1_arch = make_folder("f1-ar", "acc-1", "Archive", FolderRole::Archive);
    let f2_inbox = make_folder("f2-in", "acc-2", "Inbox", FolderRole::Inbox);
    storage.upsert_folder(&f1_inbox).expect("f1_inbox");
    storage.upsert_folder(&f1_arch).expect("f1_arch");
    storage.upsert_folder(&f2_inbox).expect("f2_inbox");

    let base = Utc::now();
    let mut messages = Vec::with_capacity(550);
    for i in 0..550 {
        let account_id = if i % 2 == 0 { "acc-1" } else { "acc-2" };
        let folder_id = match (account_id, i % 5) {
            ("acc-1", 0) => "f1-ar",
            ("acc-1", _) => "f1-in",
            _ => "f2-in",
        };
        // Intentionally introduce timestamp ties every 10th message to verify (received_at_ms, message_id) tie-breaking
        let ts = base + Duration::milliseconds((i / 3) as i64 * 100);
        let mut msg = make_message(&format!("msg-{i:04}"), account_id, folder_id, ts);
        msg.summary.is_read = i % 3 == 0;
        msg.summary.is_starred = i % 7 == 0;
        msg.summary.has_attachments = i % 5 == 0;
        msg.summary.category = match i % 4 {
            0 => MessageCategory::Otp,
            1 => MessageCategory::Bill,
            2 => MessageCategory::Logistics,
            _ => MessageCategory::Normal,
        };
        messages.push(msg);
    }
    storage
        .upsert_messages_batch(&messages)
        .expect("seed 550 messages");

    // Exhaustive keyset paging across all 550 messages with page size 37
    let mut seen_ids = HashSet::new();
    let mut prev_key: Option<(i64, String)> = None;
    let mut cursor: Option<PageCursor> = None;

    loop {
        let page = storage
            .list_messages(&ListMessagesQuery {
                limit: 37,
                cursor: cursor.clone(),
                ..Default::default()
            })
            .expect("keyset page");
        for item in &page.items {
            assert!(
                seen_ids.insert(item.id.clone()),
                "duplicate message_id `{}` returned across keyset pages",
                item.id
            );
            let key = (item.received_at.timestamp_millis(), item.id.clone());
            if let Some(prev) = &prev_key {
                assert!(
                    key < *prev,
                    "keyset order must be strictly descending: prev={prev:?}, cur={key:?}"
                );
            }
            prev_key = Some(key);
        }
        match page.next_cursor {
            Some(next) => cursor = Some(next),
            None => break,
        }
    }
    assert_eq!(seen_ids.len(), 550, "all 550 messages must be visited once");

    // Combined filter checks: inbox role + unread + category + starred + account + attachment filter
    let inbox_unread = storage
        .list_messages(&ListMessagesQuery {
            account_id: Some("acc-1".to_string()),
            folder_role: Some(FolderRole::Inbox),
            unread_only: Some(true),
            limit: 500,
            ..Default::default()
        })
        .expect("inbox unread acc-1");
    assert!(!inbox_unread.items.is_empty());
    assert!(inbox_unread.items.iter().all(|m| {
        m.account_id == "acc-1" && m.folder_id == "f1-in" && !m.is_read
    }));

    let starred_bills = storage
        .list_messages(&ListMessagesQuery {
            starred_only: Some(true),
            category: Some(MessageCategory::Bill),
            limit: 200,
            ..Default::default()
        })
        .expect("starred bills");
    assert!(!starred_bills.items.is_empty());
    assert!(starred_bills
        .items
        .iter()
        .all(|m| m.is_starred && m.category == MessageCategory::Bill));

    let with_att = storage
        .list_messages_filtered(
            &ListMessagesQuery {
                account_id: Some("acc-2".to_string()),
                limit: 300,
                ..Default::default()
            },
            Some(true),
        )
        .expect("with attachments filter");
    assert!(!with_att.items.is_empty());
    assert!(with_att
        .items
        .iter()
        .all(|m| m.account_id == "acc-2" && m.has_attachments));
}

#[test]
fn st04_mutations_and_folder_count_accuracy() {
    let dir = TestDir::new("st04-mutations");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-m", "m@example.com", ProviderKind::Gmail);
    let inbox = make_folder("fld-m-in", "acc-m", "Inbox", FolderRole::Inbox);
    let archive = make_folder("fld-m-ar", "acc-m", "Archive", FolderRole::Archive);
    let trash = make_folder("fld-m-tr", "acc-m", "Trash", FolderRole::Trash);
    storage.upsert_account(&acc).expect("acc");
    storage.upsert_folder(&inbox).expect("inbox");
    storage.upsert_folder(&archive).expect("archive");
    storage.upsert_folder(&trash).expect("trash");

    let base = Utc::now();
    let m1 = make_message("mm-1", "acc-m", "fld-m-in", base);
    let m2 = make_message("mm-2", "acc-m", "fld-m-in", base + Duration::seconds(1));
    storage.upsert_messages_batch(&[m1, m2]).expect("upsert 2");

    let f = storage.get_folder("fld-m-in").expect("inbox before");
    assert_eq!(f.total_count, 2);
    assert_eq!(f.unread_count, 2);

    // MarkRead(true) on mm-1
    let affected = storage
        .mutate_messages(&["mm-1".to_string()], &MessageMutation::MarkRead(true))
        .expect("mark read");
    assert_eq!(affected, 1);
    let f = storage.get_folder("fld-m-in").expect("inbox after read");
    assert_eq!(f.unread_count, 1);

    // MarkStarred(true) + AddLabel + RemoveLabel
    storage
        .mutate_messages(&["mm-1".to_string()], &MessageMutation::MarkStarred(true))
        .expect("star");
    storage
        .mutate_messages(
            &["mm-1".to_string()],
            &MessageMutation::AddLabel("VIP".to_string()),
        )
        .expect("add label");
    let d1 = storage.get_message("mm-1").expect("get mm-1");
    assert!(d1.summary.is_starred);
    assert!(d1.summary.labels.contains(&"VIP".to_string()));

    storage
        .mutate_messages(
            &["mm-1".to_string()],
            &MessageMutation::RemoveLabel("VIP".to_string()),
        )
        .expect("remove label");
    assert!(!storage.get_message("mm-1").expect("get mm-1").summary.labels.contains(&"VIP".to_string()));

    // Move mm-2 (unread) to archive -> inbox counts drop, archive counts rise
    storage
        .mutate_messages(
            &["mm-2".to_string()],
            &MessageMutation::MoveToFolder {
                folder_id: "fld-m-ar".to_string(),
            },
        )
        .expect("move to archive");
    let f_in = storage.get_folder("fld-m-in").expect("inbox after move");
    let f_ar = storage.get_folder("fld-m-ar").expect("archive after move");
    assert_eq!((f_in.total_count, f_in.unread_count), (1, 0));
    assert_eq!((f_ar.total_count, f_ar.unread_count), (1, 1));

    // Permanent delete removes mm-1
    storage
        .mutate_messages(&["mm-1".to_string()], &MessageMutation::Delete { permanent: true })
        .expect("permanent delete");
    assert!(matches!(storage.get_message("mm-1"), Err(CoreError::NotFound(_))));
    assert_eq!(storage.get_folder("fld-m-in").expect("inbox final").total_count, 0);
}

#[test]
fn st05_extraction_persistence_and_cascade() {
    let dir = TestDir::new("st05-extractions");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-e", "e@example.com", ProviderKind::QQ);
    let fld = make_folder("fld-e", "acc-e", "Inbox", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("acc");
    storage.upsert_folder(&fld).expect("fld");

    let base = Utc::now();
    let m_otp = make_message("me-otp", "acc-e", "fld-e", base);
    let m_bill = make_message("me-bill", "acc-e", "fld-e", base + Duration::seconds(1));
    let m_log = make_message("me-log", "acc-e", "fld-e", base + Duration::seconds(2));
    storage.upsert_messages_batch(&[m_otp, m_bill, m_log]).expect("msgs");

    let e_otp = make_otp_extraction("ext-1", "me-otp", "acc-e");
    let e_bill = make_bill_extraction("ext-2", "me-bill", "acc-e");
    let e_log = make_logistics_extraction("ext-3", "me-log", "acc-e");
    storage.upsert_extraction(&e_otp).expect("upsert otp");
    storage.upsert_extraction(&e_bill).expect("upsert bill");
    storage.upsert_extraction(&e_log).expect("upsert log");

    assert_eq!(
        storage.list_extractions(Some("acc-e"), None, 10, 0).expect("list all").len(),
        3
    );
    let bills = storage
        .list_extractions(Some("acc-e"), Some(ExtractionKind::Bill), 10, 0)
        .expect("list bills");
    assert_eq!(bills.len(), 1);
    assert_eq!(bills[0], e_bill);

    let got_log = storage
        .get_message_extraction("me-log")
        .expect("get_message_extraction")
        .expect("should exist");
    assert_eq!(got_log, e_log);

    // Deleting message cascades extraction cleanup
    storage
        .mutate_messages(&["me-otp".to_string()], &MessageMutation::Delete { permanent: true })
        .expect("delete otp msg");
    assert!(storage.get_message_extraction("me-otp").expect("query deleted").is_none());
    assert_eq!(
        storage.list_extractions(Some("acc-e"), Some(ExtractionKind::Otp), 10, 0).expect("otp after del").len(),
        0
    );
}

#[test]
fn st05_rule_crud_nested_condition_groups() {
    let dir = TestDir::new("st05-rules");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let mut r1 = make_nested_rule("rule-1", None);
    r1.priority = 20;
    let mut r2 = make_nested_rule("rule-2", None);
    r2.priority = 5;

    storage.upsert_rule(&r1).expect("upsert r1");
    storage.upsert_rule(&r2).expect("upsert r2");

    let rules = storage.list_rules().expect("list_rules");
    assert_eq!(rules.len(), 2);
    // Ordered by priority ascending (lower number = higher priority) or consistent priority order
    assert_eq!(rules[0].id, "rule-2");
    assert_eq!(rules[1].id, "rule-1");

    let loaded = storage.get_rule("rule-1").expect("get_rule");
    assert_eq!(loaded.condition, r1.condition);
    assert_eq!(loaded.actions, r1.actions);

    r1.enabled = false;
    storage.upsert_rule(&r1).expect("update r1");
    assert!(!storage.get_rule("rule-1").expect("get updated").enabled);

    storage.delete_rule("rule-2").expect("delete r2");
    assert_eq!(storage.list_rules().expect("list after delete").len(), 1);
}

#[test]
fn st06_pending_mutations_queue_and_migration_v2() {
    let dir = TestDir::new("st06-pending-mutations");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let current_v = storage.schema_version().expect("schema_version");
    assert!(current_v >= 2);
    assert_eq!(storage.run_migrations().expect("idempotent migrations"), current_v);

    let acc = make_account("acc-pend", "pend@example.com", ProviderKind::QQ);
    let inbox = make_folder("acc-pend::INBOX", "acc-pend", "INBOX", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("upsert account");
    storage.upsert_folder(&inbox).expect("upsert folder");

    let mut m1 = make_message("acc-pend::101", "acc-pend", "acc-pend::INBOX", Utc::now());
    m1.summary.uid = Some(101);
    let mut m2 = make_message("acc-pend::55", "acc-pend", "acc-pend::INBOX", Utc::now());
    m2.summary.uid = Some(55);
    storage.upsert_messages_batch(&[m1, m2]).expect("upsert msgs");
    assert_eq!(storage.min_inbox_uid("acc-pend").expect("min uid"), Some(55));

    let id1 = storage
        .enqueue_pending_mutation(
            "acc-pend",
            Some("INBOX"),
            &["101".to_string()],
            &MessageMutation::MarkRead(true),
        )
        .expect("enqueue 1");
    let id2 = storage
        .enqueue_pending_mutation(
            "acc-pend",
            Some("INBOX"),
            &["55".to_string()],
            &MessageMutation::MarkStarred(true),
        )
        .expect("enqueue 2");
    assert_eq!(storage.count_pending_mutations(Some("acc-pend")).expect("count"), 2);

    storage
        .record_pending_mutation_failure(id1, "temporary network error")
        .expect("record failure");
    let listed = storage.list_pending_mutations("acc-pend", 10).expect("list pending");
    assert_eq!(listed.len(), 2);
    assert_eq!(listed[0].id, id1);
    assert_eq!(listed[0].attempts, 1);
    assert_eq!(listed[0].last_error.as_deref(), Some("temporary network error"));
    assert_eq!(listed[1].id, id2);

    storage.delete_pending_mutation(id1).expect("delete id1");
    assert_eq!(storage.count_pending_mutations(Some("acc-pend")).expect("count after del"), 1);

    // Deleting account cascades to pending_mutations
    storage
        .upsert_account(&make_account("acc-other", "other@example.com", ProviderKind::Gmail))
        .expect("upsert other");
    storage
        .enqueue_pending_mutation(
            "acc-other",
            Some("INBOX"),
            &["999".to_string()],
            &MessageMutation::MarkRead(false),
        )
        .expect("enqueue other");
    use aethermail_types::MailStorage as _;
    storage.delete_account("acc-pend").expect("delete acc-pend");
    assert_eq!(storage.count_pending_mutations(Some("acc-pend")).expect("pend gone"), 0);
    assert_eq!(storage.count_pending_mutations(Some("acc-other")).expect("other intact"), 1);
}

#[test]
fn st07_resync_refcount_invariance_delete_folder_cleanup_and_atomic_pending() {
    let dir = TestDir::new("st07-refcount-atomic");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let acc = make_account("acc-rc", "rc@example.com", ProviderKind::QQ);
    let fld = make_folder("acc-rc::Sent", "acc-rc", "Sent", FolderRole::Sent);
    storage.upsert_account(&acc).expect("acc");
    storage.upsert_folder(&fld).expect("fld");

    let raw = b"From: me@qq.com\r\nSubject: Sent copy\r\n\r\nPayload".repeat(10);
    let att_v1 = b"attachment-v1".repeat(20);
    let att_v2 = b"attachment-v2".repeat(20);

    let raw_h = storage.ensure_blob_exists(&raw).expect("ensure raw");
    let att1_h = storage.ensure_blob_exists(&att_v1).expect("ensure att1");
    assert_eq!(storage.blob_ref_count(&raw_h).expect("rc0"), Some(0));

    let mut msg = make_message("acc-rc::Sent::1", "acc-rc", "acc-rc::Sent", Utc::now());
    msg.summary.remote_id = "1".to_string();
    msg.raw_blake3_hash = raw_h.clone();
    msg.attachments = vec![make_attachment("att-1", "acc-rc::Sent::1", "v1.bin", &att_v1)];
    msg.summary.has_attachments = true;

    // Repeated re-sync upserts must keep ref_count == 1 (never 3!)
    storage.upsert_messages_with_refcount(&[msg.clone()], true).expect("upsert 1");
    storage.upsert_messages_with_refcount(&[msg.clone()], true).expect("upsert 2");
    storage.upsert_messages_with_refcount(&[msg.clone()], true).expect("upsert 3");
    assert_eq!(storage.blob_ref_count(&raw_h).expect("raw rc"), Some(1));
    assert_eq!(storage.blob_ref_count(&att1_h).expect("att1 rc"), Some(1));

    // Atomic mutate + enqueue pending_mutations, then re-sync preserves local is_read
    storage
        .mutate_messages_and_enqueue_pending(
            &["acc-rc::Sent::1".to_string()],
            &MessageMutation::MarkRead(true),
            &[(
                "acc-rc".to_string(),
                Some("Sent".to_string()),
                vec!["1".to_string()],
                MessageMutation::MarkRead(true),
            )],
        )
        .expect("atomic mutate+enqueue");
    assert_eq!(storage.count_pending_mutations(Some("acc-rc")).expect("pend"), 1);

    // Server still claims is_read=false, but preserve_pending_local_state=true keeps local is_read=true;
    // also update attachments to att_v2 and verify att_v1 drops to ref_count=0.
    let att2_h = storage.ensure_blob_exists(&att_v2).expect("ensure att2");
    msg.summary.is_read = false;
    msg.attachments = vec![make_attachment("att-2", "acc-rc::Sent::1", "v2.bin", &att_v2)];
    storage.upsert_messages_with_refcount(&[msg], true).expect("re-upsert");
    assert!(storage.get_message("acc-rc::Sent::1").expect("get").summary.is_read);
    assert_eq!(storage.blob_ref_count(&att1_h).expect("att1 released"), Some(0));
    assert_eq!(storage.blob_ref_count(&att2_h).expect("att2 active"), Some(1));

    // delete_folder must decrement remaining blobs and prune them from disk
    storage.delete_folder("acc-rc::Sent").expect("delete_folder");
    assert!(!storage.blob_exists(&raw_h).expect("raw pruned"));
    assert!(!storage.blob_exists(&att2_h).expect("att2 pruned"));
}

#[test]
fn st08_v3_migration_consolidates_legacy_single_colon_folders_and_deduplicates_html() {
    let dir = TestDir::new("st08-v3-migration");
    let storage = StorageManager::open(dir.path()).expect("open storage");
    assert!(storage.schema_version().expect("schema v3+") >= 3);

    let acc = make_account("acc-v3", "v3@example.com", ProviderKind::Gmail);
    storage.upsert_account(&acc).expect("upsert account");

    // Simulate a pre-v3 database with both legacy `acc-v3:INBOX` (stale cursor uidnext:2958)
    // and canonical `acc-v3::INBOX` (newer cursor uidnext:3038), plus double-stored HTML.
    drop(storage);
    {
        let conn = Connection::open(dir.path().join("aethermail.db")).expect("open raw");
        conn.execute_batch("PRAGMA foreign_keys = ON;").expect("fk");
        conn.execute("DELETE FROM schema_migrations WHERE version = 3", [])
            .expect("roll back migration marker to v2");
        conn.execute(
            "INSERT INTO folders (id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor)
             VALUES ('acc-v3:INBOX', 'acc-v3', 'INBOX', 'INBOX', 'inbox', 1, 2, NULL, 'uidnext:2958')",
            [],
        )
        .expect("insert legacy inbox");
        conn.execute(
            "INSERT INTO folders (id, account_id, remote_id, name, role, unread_count, total_count, uid_validity, sync_cursor)
             VALUES ('acc-v3::INBOX', 'acc-v3', 'INBOX', 'INBOX', 'inbox', 1, 1, 42, 'uidnext:3038')",
            [],
        )
        .expect("insert canonical inbox");

        // Insert a unique old message in legacy inbox, a colliding duplicate remote_id in legacy inbox,
        // and the canonical message in canonical inbox with both html_body and sanitized_html_body populated.
        for (id, folder_id, remote_id, is_read) in [
            ("acc-v3::2900", "acc-v3:INBOX", "2900", 0),
            ("acc-v3::dup3000", "acc-v3:INBOX", "3000", 0),
            ("acc-v3::3000", "acc-v3::INBOX", "3000", 1),
        ] {
            conn.execute(
                "INSERT INTO messages (
                    id, account_id, folder_id, remote_id, subject, from_address, to_json, cc_json,
                    bcc_json, reply_to_json, snippet, received_at_ms, is_read, is_starred,
                    has_attachments, category, labels_json, tracking_pixels_stripped,
                    html_body, sanitized_html_body, raw_blake3_hash, headers_json
                ) VALUES (
                    ?1, 'acc-v3', ?2, ?3, 'Subj', 'a@b.com', '[]', '[]',
                    '[]', '[]', 'snip', 1700000000000, ?4, 0,
                    0, 'normal', '[]', 0,
                    '<p>Hello HTML</p>', '<p>Hello HTML</p>', 'hash0', '[]'
                )",
                rusqlite::params![id, folder_id, remote_id, is_read],
            )
            .expect("insert message");
        }
    }

    // Reopening runs V3 migration automatically.
    let migrated = StorageManager::open(dir.path()).expect("reopen with v3 migration");
    assert!(migrated.schema_version().expect("v3+") >= 3);

    let folders = migrated.list_folders("acc-v3").expect("list folders");
    assert_eq!(folders.len(), 1, "legacy single-colon folder must be merged away");
    assert_eq!(folders[0].id, "acc-v3::INBOX");
    assert_eq!(folders[0].sync_cursor.as_deref(), Some("uidnext:3038"));
    assert_eq!(folders[0].uid_validity, Some(42));
    assert_eq!(folders[0].total_count, 2);
    assert_eq!(folders[0].unread_count, 1);

    // Unique legacy message preserved; colliding duplicate removed; HTML still returned intact.
    let unique_msg = migrated.get_message("acc-v3::2900").expect("unique legacy msg preserved");
    assert_eq!(unique_msg.summary.folder_id, "acc-v3::INBOX");
    assert_eq!(unique_msg.sanitized_html_body.as_deref(), Some("<p>Hello HTML</p>"));
    assert_eq!(unique_msg.html_body.as_deref(), Some("<p>Hello HTML</p>"));
    assert!(migrated.get_message("acc-v3::dup3000").is_err(), "duplicate remote_id should be removed");

    // Verify html_body column was deduplicated to NULL on disk.
    let conn = Connection::open(migrated.db_path()).expect("raw verify");
    let non_null_both: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM messages WHERE html_body IS NOT NULL AND sanitized_html_body IS NOT NULL",
            [],
            |r| r.get(0),
        )
        .expect("count double html");
    assert_eq!(non_null_both, 0, "messages must not store both html_body and sanitized_html_body");
}

#[test]
fn st09_v4_migration_backfills_thread_ids_by_normalized_subject() {
    let dir = TestDir::new("st09-v4-threads");
    let storage = StorageManager::open(dir.path()).expect("open storage");
    assert_eq!(storage.schema_version().expect("v4"), 4);

    let acc = make_account("acc-th", "th@example.com", ProviderKind::QQ);
    let fld = make_folder("acc-th::INBOX", "acc-th", "INBOX", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("acc");
    storage.upsert_folder(&fld).expect("fld");
    drop(storage);

    {
        let conn = Connection::open(dir.path().join("aethermail.db")).expect("raw");
        conn.execute("DELETE FROM schema_migrations WHERE version = 4", [])
            .expect("rollback v4 marker");
        for (id, subj, ts) in [
            ("th-m1", "Q4 Roadmap Review", 1700000001000i64),
            ("th-m2", "Re: Q4 Roadmap Review", 1700000002000i64),
            ("th-m3", "回复：Q4 Roadmap Review", 1700000003000i64),
            ("th-other", "Separate Topic", 1700000004000i64),
        ] {
            conn.execute(
                "INSERT INTO messages (
                    id, account_id, folder_id, thread_id, remote_id, subject, from_address, to_json, cc_json,
                    bcc_json, reply_to_json, snippet, received_at_ms, is_read, is_starred,
                    has_attachments, category, labels_json, tracking_pixels_stripped,
                    raw_blake3_hash, headers_json
                ) VALUES (
                    ?1, 'acc-th', 'acc-th::INBOX', NULL, ?1, ?2, 'a@b.com', '[]', '[]',
                    '[]', '[]', 'snip', ?3, 0, 0,
                    0, 'normal', '[]', 0,
                    'hash0', '[]'
                )",
                rusqlite::params![id, subj, ts],
            )
            .expect("insert");
        }
    }

    let migrated = StorageManager::open(dir.path()).expect("reopen v4");
    assert_eq!(migrated.schema_version().expect("v4"), 4);
    let m1 = migrated.get_message("th-m1").expect("m1");
    let m2 = migrated.get_message("th-m2").expect("m2");
    let m3 = migrated.get_message("th-m3").expect("m3");
    let other = migrated.get_message("th-other").expect("other");

    let tid = m1.summary.thread_id.expect("m1 thread_id");
    assert_eq!(m2.summary.thread_id.as_deref(), Some(tid.as_str()));
    assert_eq!(m3.summary.thread_id.as_deref(), Some(tid.as_str()));
    assert_ne!(other.summary.thread_id.as_deref(), Some(tid.as_str()));

    let thread_msgs = migrated.list_thread_messages(&tid).expect("list thread");
    assert_eq!(thread_msgs.len(), 3);
}

#[test]
fn st10_compact_database_reclaims_freelist_bytes_on_disk() {
    let dir = TestDir::new("st10-compact");
    let storage = StorageManager::open(dir.path()).expect("open");
    let acc = make_account("acc-cmp", "cmp@example.com", ProviderKind::Gmail);
    let fld = make_folder("acc-cmp::INBOX", "acc-cmp", "INBOX", FolderRole::Inbox);
    storage.upsert_account(&acc).expect("acc");
    storage.upsert_folder(&fld).expect("fld");

    let huge_body = "<p>AetherMail storage compaction test payload</p>".repeat(500);
    let now = Utc::now();
    let mut batch = Vec::new();
    let mut ids = Vec::new();
    for i in 0..40 {
        let id = format!("cmp-msg-{i}");
        let mut m = make_message(&id, "acc-cmp", "acc-cmp::INBOX", now + Duration::seconds(i));
        m.html_body = None;
        m.sanitized_html_body = Some(huge_body.clone());
        ids.push(id);
        batch.push(m);
    }
    storage.upsert_messages_batch(&batch).expect("seed");
    storage
        .mutate_messages(&ids[..35], &MessageMutation::Delete { permanent: true })
        .expect("delete 35 large messages");

    let freelist_before = storage.freelist_bytes().expect("freelist before");
    assert!(freelist_before > 100_000, "expected substantial freelist before VACUUM, got {freelist_before}");

    let (before_bytes, after_bytes, _pruned) = storage.compact_database().expect("compact_database");
    assert!(after_bytes < before_bytes, "expected SQLite file to shrink ({before_bytes} -> {after_bytes})");
    assert_eq!(storage.freelist_bytes().expect("freelist after"), 0);
}
