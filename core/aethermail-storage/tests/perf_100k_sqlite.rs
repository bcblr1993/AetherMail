mod common;

use std::time::Instant;

use aethermail_storage::StorageManager;
use aethermail_types::{
    EmailAddress, FolderRole, ListMessagesQuery, MailStorage, MessageCategory, MessageDetail,
    MessageSummary, ProviderKind,
};
use chrono::{Duration, Utc};
use common::{TestDir, make_account, make_folder};

fn percentile_ms(sorted_ms: &[f64], p: f64) -> f64 {
    assert!(!sorted_ms.is_empty());
    let idx = ((sorted_ms.len() as f64 - 1.0) * p).round() as usize;
    sorted_ms[idx.min(sorted_ms.len() - 1)]
}

#[test]
fn perf_100k_sqlite_keyset_paging() {
    let dir = TestDir::new("perf-100k-sqlite");
    let storage = StorageManager::open(dir.path()).expect("open storage");

    let accounts = [
        ("acc-gmail", "alex@gmail.com", ProviderKind::Gmail),
        ("acc-qq", "8848123@qq.com", ProviderKind::QQ),
        ("acc-outlook", "alex@outlook.com", ProviderKind::Outlook),
    ];
    for (id, email, provider) in &accounts {
        storage
            .upsert_account(&make_account(id, email, *provider))
            .expect("upsert account");
        storage
            .upsert_folder(&make_folder(
                &format!("{id}-inbox"),
                id,
                "Inbox",
                FolderRole::Inbox,
            ))
            .expect("upsert inbox");
        storage
            .upsert_folder(&make_folder(
                &format!("{id}-archive"),
                id,
                "Archive",
                FolderRole::Archive,
            ))
            .expect("upsert archive");
    }

    let total_messages = 100_000usize;
    let chunk_size = 2_500usize;
    let base_time = Utc::now() - Duration::days(180);

    let seed_start = Instant::now();
    for chunk_start in (0..total_messages).step_by(chunk_size) {
        let chunk_end = (chunk_start + chunk_size).min(total_messages);
        let mut batch = Vec::with_capacity(chunk_end - chunk_start);
        for i in chunk_start..chunk_end {
            let (acc_id, _, _) = accounts[i % accounts.len()];
            let folder_id = if i % 5 == 0 {
                format!("{acc_id}-archive")
            } else {
                format!("{acc_id}-inbox")
            };
            let category = match i % 8 {
                0 => MessageCategory::Otp,
                1 => MessageCategory::Bill,
                2 => MessageCategory::Logistics,
                3 => MessageCategory::Newsletter,
                _ => MessageCategory::Normal,
            };
            let ts = base_time + Duration::seconds(i as i64);
            let id = format!("sqlite-100k-{i:06}");
            batch.push(MessageDetail {
                summary: MessageSummary {
                    id: id.clone(),
                    account_id: acc_id.to_string(),
                    folder_id,
                    thread_id: Some(format!("thr-{}", i / 4)),
                    remote_id: format!("rem-{i}"),
                    uid: Some(i as u32 + 1),
                    message_id_header: Some(format!("<{id}@aethermail.test>")),
                    subject: match category {
                        MessageCategory::Bill => format!("招商银行电子账单 #{i}"),
                        MessageCategory::Otp => format!("GitHub 登录验证码 {}", 100000 + (i % 899999)),
                        MessageCategory::Logistics => format!("顺丰速运 SF142988{i:07} 已发出"),
                        _ => format!("Weekly Engineering Sync & Project Update #{i}"),
                    },
                    from: EmailAddress {
                        name: Some(format!("Sender {}", i % 50)),
                        address: format!("sender{}@example.com", i % 50),
                    },
                    to: vec![EmailAddress {
                        name: Some("Alex".to_string()),
                        address: accounts[i % accounts.len()].1.to_string(),
                    }],
                    snippet: format!("Message preview snippet for item {i} in bilingual archive."),
                    received_at: ts,
                    sent_at: Some(ts),
                    is_read: i % 4 != 0,
                    is_starred: i % 17 == 0,
                    has_attachments: i % 6 == 0,
                    category,
                    labels: vec![],
                    tracking_pixels_stripped: 0,
                },
                cc: vec![],
                bcc: vec![],
                reply_to: vec![],
                text_body: Some(format!("Body content for message {i}")),
                html_body: None,
                sanitized_html_body: None,
                raw_blake3_hash: format!("hash-{i:06}"),
                attachments: vec![],
                extraction: None,
                headers: vec![],
            });
        }
        let inserted = storage
            .upsert_messages_batch(&batch)
            .expect("seed 100k batch");
        assert_eq!(inserted, batch.len());
    }
    let seed_elapsed = seed_start.elapsed();
    let seed_throughput = total_messages as f64 / seed_elapsed.as_secs_f64();
    println!(
        "[perf_100k_sqlite] seeded {total_messages} messages in {:.2?} ({seed_throughput:.1} msgs/s)",
        seed_elapsed
    );

    assert_eq!(storage.stats().expect("stats").message_count, total_messages as u64);

    // Warm up one page and walk a deep cursor for realistic deep-paging tests
    let mut deep_cursor = None;
    for _ in 0..20 {
        let page = storage
            .list_messages(&ListMessagesQuery {
                folder_role: Some(FolderRole::Inbox),
                cursor: deep_cursor,
                limit: 50,
                ..Default::default()
            })
            .expect("warmup deep page");
        deep_cursor = page.next_cursor;
    }

    let queries = [
        ListMessagesQuery {
            folder_role: Some(FolderRole::Inbox),
            limit: 50,
            ..Default::default()
        },
        ListMessagesQuery {
            account_id: Some("acc-qq".to_string()),
            folder_role: Some(FolderRole::Inbox),
            unread_only: Some(true),
            limit: 50,
            ..Default::default()
        },
        ListMessagesQuery {
            category: Some(MessageCategory::Bill),
            limit: 50,
            ..Default::default()
        },
        ListMessagesQuery {
            starred_only: Some(true),
            limit: 50,
            ..Default::default()
        },
        ListMessagesQuery {
            folder_role: Some(FolderRole::Inbox),
            cursor: deep_cursor,
            limit: 50,
            ..Default::default()
        },
    ];

    let mut latencies_ms = Vec::with_capacity(100);
    let bench_start = Instant::now();
    for i in 0..100 {
        let q = &queries[i % queries.len()];
        let t0 = Instant::now();
        let page = storage.list_messages(q).expect("keyset query");
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1_000.0;
        assert!(!page.items.is_empty(), "query #{i} returned empty page");
        latencies_ms.push(elapsed_ms);
    }
    let bench_elapsed = bench_start.elapsed();

    latencies_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p50 = percentile_ms(&latencies_ms, 0.50);
    let p95 = percentile_ms(&latencies_ms, 0.95);
    let p99 = percentile_ms(&latencies_ms, 0.99);
    let qps = 100.0 / bench_elapsed.as_secs_f64();

    println!(
        "[perf_100k_sqlite] 100 keyset queries: P50={p50:.3}ms, P95={p95:.3}ms, P99={p99:.3}ms, throughput={qps:.1} qps"
    );
    assert!(
        p95 < 10.0,
        "SQLite keyset paging SLA failed: P95={p95:.3}ms (target < 10.0ms)"
    );
}
