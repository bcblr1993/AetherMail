use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use aethermail_search::MailSearchIndex;
use aethermail_types::{
    EmailAddress, MessageCategory, MessageDetail, MessageSummary, SearchEngine, SearchRequest,
};
use chrono::{Duration, Utc};

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

struct TestDir {
    path: PathBuf,
}

impl TestDir {
    fn new(prefix: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let seq = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("{prefix}-{}-{nanos}-{seq}", std::process::id()));
        std::fs::create_dir_all(&path).expect("create perf search dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn percentile_ms(sorted_ms: &[f64], p: f64) -> f64 {
    assert!(!sorted_ms.is_empty());
    let idx = ((sorted_ms.len() as f64 - 1.0) * p).round() as usize;
    sorted_ms[idx.min(sorted_ms.len() - 1)]
}

fn synthetic_message(i: usize, base_time: chrono::DateTime<Utc>) -> MessageDetail {
    let accounts = ["acc-gmail", "acc-qq", "acc-outlook"];
    let account_id = accounts[i % accounts.len()];
    let ts = base_time + Duration::seconds(i as i64);

    let (category, from_name, from_addr, subject, body) = match i % 10 {
        0 => (
            MessageCategory::Bill,
            "招商银行信用卡中心",
            "billing@cmbchina.com",
            format!("招商银行电子账单 2026年11月 期号#{i}"),
            format!("尊敬的客户，您的招商银行信用卡电子账单已出，本期应还 ¥{}.50，订单号 ORD-2026-{i:06}。", 100 + (i % 5000)),
        ),
        1 => (
            MessageCategory::Otp,
            "GitHub",
            "noreply@github.com",
            format!("GitHub 登录验证码 {}", 100000 + (i % 899999)),
            format!("Your GitHub login verification code is {}. 请勿泄露给他人，5分钟内有效。", 100000 + (i % 899999)),
        ),
        2 => (
            MessageCategory::Logistics,
            "顺丰速运",
            "notice@sf-express.com",
            format!("顺丰速运运单 SF142988{:07} 已揽收", i),
            format!("您的快件 SF142988{:07} 已由深圳转运中心发往上海，预计明日送达。", i),
        ),
        3 => (
            MessageCategory::Bill,
            "Amazon Web Services",
            "no-reply-aws@amazon.com",
            format!("AWS Invoice #INV-{i:06} Available"),
            format!("Your AWS monthly invoice #INV-{i:06} total due $142.80 USD for compute and storage."),
        ),
        4 => (
            MessageCategory::Logistics,
            "京东物流",
            "service@jd.com",
            format!("京东快递 JDVA{:011} 正在派送", i),
            format!("您的包裹 JDVA{:011} 已到达营业部，快递员正在派送中。", i),
        ),
        _ => (
            MessageCategory::Normal,
            "Engineering Team",
            "team@aether.dev",
            format!("Weekly Architecture & Sprint Review #{i}"),
            format!("Discussion notes for sprint #{i}: latency targets, SQLite WAL throughput, and Tantivy jieba indexing."),
        ),
    };

    let id = format!("perf-msg-{i:06}");
    MessageDetail {
        summary: MessageSummary {
            id: id.clone(),
            account_id: account_id.to_string(),
            folder_id: format!("{account_id}-inbox"),
            thread_id: Some(format!("thr-{}", i / 3)),
            remote_id: format!("rem-{i}"),
            uid: Some(i as u32 + 1),
            message_id_header: Some(format!("<{id}@aethermail.test>")),
            subject,
            from: EmailAddress {
                name: Some(from_name.to_string()),
                address: from_addr.to_string(),
            },
            to: vec![EmailAddress {
                name: Some("Alex".to_string()),
                address: "alex@example.com".to_string(),
            }],
            snippet: body.chars().take(100).collect(),
            received_at: ts,
            sent_at: Some(ts),
            is_read: i % 7 != 0,
            is_starred: i % 19 == 0,
            has_attachments: i % 3 == 0,
            category,
            labels: vec![],
            tracking_pixels_stripped: 0,
        },
        cc: vec![],
        bcc: vec![],
        reply_to: vec![],
        text_body: Some(body),
        html_body: None,
        sanitized_html_body: None,
        raw_blake3_hash: format!("hash-{i:06}"),
        attachments: vec![],
        extraction: None,
        headers: vec![],
    }
}

#[test]
fn perf_100k_tantivy_search_sla() {
    let dir = TestDir::new("perf-100k-search");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");

    let total_messages = 100_000usize;
    let batch_size = 5_000usize;
    let base_time = Utc::now() - Duration::days(180);

    let index_start = Instant::now();
    for start in (0..total_messages).step_by(batch_size) {
        let end = (start + batch_size).min(total_messages);
        let batch: Vec<_> = (start..end)
            .map(|i| synthetic_message(i, base_time))
            .collect();
        let added = index.index_batch(&batch).expect("index batch");
        assert_eq!(added, batch.len() as u64);
    }
    let commit_start = Instant::now();
    index.commit().expect("commit 100k index");
    let commit_elapsed = commit_start.elapsed();
    let total_index_elapsed = index_start.elapsed();

    let throughput = total_messages as f64 / total_index_elapsed.as_secs_f64();
    println!(
        "[perf_100k_search] indexed {total_messages} messages in {:.2?} (commit={:.2?}, throughput={throughput:.1} msgs/s)",
        total_index_elapsed, commit_elapsed
    );
    assert_eq!(index.doc_count().expect("doc_count"), total_messages as u64);

    let query_pool = [
        "招商银行电子账单",
        "GitHub 登录验证码",
        "SF1429880050002",
        "from:cmbchina.com type:bill",
        "type:otp unread:true",
        "has:attachment AWS Invoice",
        "顺丰速运 account:acc-qq",
        "from:github.com -unread:false",
        "京东物流 派送",
        "Weekly Architecture Sprint",
    ];

    // Warm up reader/caches with 3 queries before timed SLA run
    for q in &query_pool[..3] {
        let _ = index
            .search(&SearchRequest {
                query: (*q).to_string(),
                account_id: None,
                limit: 20,
                offset: 0,
                highlight: true,
            })
            .expect("warmup search");
    }

    let mut latencies_ms = Vec::with_capacity(100);
    let bench_start = Instant::now();
    for i in 0..100 {
        let q = query_pool[i % query_pool.len()];
        let t0 = Instant::now();
        let resp = index
            .search(&SearchRequest {
                query: q.to_string(),
                account_id: None,
                limit: 25,
                offset: 0,
                highlight: true,
            })
            .expect("timed search");
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1_000.0;
        assert!(resp.total_hits > 0, "query `{q}` returned 0 hits");
        latencies_ms.push(elapsed_ms);
    }
    let bench_elapsed = bench_start.elapsed();

    latencies_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p50 = percentile_ms(&latencies_ms, 0.50);
    let p95 = percentile_ms(&latencies_ms, 0.95);
    let p99 = percentile_ms(&latencies_ms, 0.99);
    let qps = 100.0 / bench_elapsed.as_secs_f64();

    println!(
        "[perf_100k_search] 100 queries: P50={p50:.3}ms, P95={p95:.3}ms, P99={p99:.3}ms, throughput={qps:.1} qps"
    );
    assert!(
        p95 < 30.0,
        "Tantivy search SLA failed: P95={p95:.3}ms (target < 30.0ms)"
    );
}
