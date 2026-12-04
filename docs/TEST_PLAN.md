# AetherMail Test Plan

This document defines the mandatory automated and integration test suites for AetherMail across all Rust core crates, C FFI bindings, SwiftUI macOS application targets, and final `.app` release verification.

## 1. Storage (`aethermail-storage`)

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `ST-01` | SQLite WAL & Pragmas | Open database via `StorageManager::open`; verify `PRAGMA journal_mode` returns `wal`, `PRAGMA foreign_keys` is `1`, and `PRAGMA synchronous` is `NORMAL` (or `FULL`). |
| `ST-02` | Zstd + BLAKE3 Blob Deduplication | Store two attachments or raw RFC822 bodies with identical byte payloads; verify Zstd compression roundtrips identically, BLAKE3 hex digest matches `blake3::hash(bytes)`, only one physical blob row/file is stored, `ref_count` increments to `2`, and deleting one reference preserves the blob until `ref_count == 0`. |
| `ST-03` | Crash-Safe WAL Recovery | Write a batch of messages inside a transaction, simulate uncheckpointed WAL frames (and an aborted/dropped uncommitted transaction), reopen the database on a fresh connection, verify committed rows remain intact, uncommitted partial writes are rolled back, and `PRAGMA integrity_check` returns `ok`. |
| `ST-04` | Keyset Pagination & CRUD | Insert 500+ messages across folders/accounts; verify cursor-based `ListMessagesQuery` (`PageCursor`) returns deterministic descending `(received_at_ms, message_id)` ordering with zero duplicates or skips, and mutations (`MarkRead`, `MarkStarred`, `MoveToFolder`, `AddLabel`, `Delete`) update folder unread/total counts accurately. |
| `ST-05` | Extraction & Rule Persistence | Persist and query `ExtractionResult` (OTP, Bill, Logistics) and `RuleDefinition` with nested `RuleConditionGroup`s; verify cascade/cleanup behavior when messages or accounts are deleted. |

## 2. Search (`aethermail-search`)

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `SR-01` | CN/EN Tokenization (`tantivy` + `jieba-rs`) | Index mixed Chinese and English emails (e.g., `"您的招商银行账单已出"`, `"GitHub security verification code"`, `"顺丰速运 SF1234567890 已揽收"`); verify segmented Chinese terms (`招商银行`, `账单`, `顺丰速运`) and English lowercase/stemmed tokens match accurately without false substring noise. |
| `SR-02` | Search Syntax AST & Filters | Parse and execute queries combining all frozen `SearchFilter` operators: `from:`, `to:`, `subject:`, `has:attachment`, `after:`, `before:`, `type:` (`otp`/`bill`/`logistics`/`normal`), `account:`, `unread:` (`true`/`false`), quoted phrases `"exact match"`, and negation `-from:spam@example.com`. |
| `SR-03` | Snippet Highlighting | Execute CN and EN queries with `highlight: true`; verify `SearchHit.highlighted_snippet` and `highlighted_subject` wrap matched tokens consistently and preserve UTF-8 character boundaries (no panics or broken multi-byte characters). |
| `SR-04` | 100k-Email Benchmark (Performance SLA) | Seed 100,000 synthetic CN/EN emails into SQLite + Tantivy index; run 100 representative mixed free-text + syntax-filter queries and 100 keyset-paged `list_messages` queries. **Acceptance SLA**: Tantivy search **P95 < 30 ms**; SQLite keyset paging **P95 < 10 ms**. |

## 3. Auto (`aethermail-auto`)

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `AU-01` | MIME Charset & RFC 2047 Repair | Parse raw RFC822 messages encoded in `GBK`, `GB18030`, `BIG5`, `UTF-8`, `ISO-8859-1`, including malformed/split RFC 2047 `=?gbk?B?...?=` and `=?gb2312?Q?...?=` headers and missing charset declarations; verify decoded UTF-8 subjects, sender display names, and HTML/text bodies contain zero mojibake. |
| `AU-02` | Tracking-Pixel Stripper | Process HTML bodies containing 1x1 `<img>` beacons, `width="0" height="0"`, `style="display:none"` images, and known tracking domains (`pixel.example`, `open.track`), alongside legitimate inline `cid:` images and normal content `<img width="600">`; verify trackers are removed, `tracking_pixels_stripped` count matches removed elements, and legitimate images remain intact. |
| `AU-03` | OTP Extractor | Test CN/EN OTP emails (e.g., `"验证码 482910，5分钟内有效"`, `"Your GitHub verification code is 918273"`) and negative cases (years `2026`, prices `¥1299.00`, order IDs); verify extracted `OtpExtraction` (`code`, `service_name`, `expires_in_seconds`, `confidence`) and zero false positives on non-OTP negatives. |
| `AU-04` | Bill / Invoice Extractor | Test CN/EN billing statements (`"本期应还 ¥3,482.50"`, `"AWS Invoice #INV-9910 Total Due $142.80 USD"`); verify `BillExtraction` captures exact decimal `amount` string, `amount_minor_units`, ISO `currency`, `merchant`, `due_date`, and `invoice_number`. |
| `AU-05` | Logistics / Shipment Extractor | Test CN/EN shipping notifications (`顺丰速运 SF1029384756123`, `京东物流 JDVA00123456789`, `UPS 1Z999AA10123456784`, `FedEx`); verify `LogisticsExtraction` captures `tracking_number`, `carrier`, `status`, and `estimated_delivery`. |
| `AU-06` | Rule Engine & Historical Backfill | Evaluate nested `AND`/`OR` `RuleConditionGroup`s with `stop_processing` and priority ordering across all `RuleOperator`s; run `RunRuleBackfill` (`dry_run: true` then `dry_run: false`) over historical stored messages and verify idempotency, `BackfillResult` counts, and emitted `RuleBackfillProgress` events. |

## 4. Sync (`aethermail-sync`) — Localhost Mock-Server Integration Tests

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `SY-01` | Gmail REST API (OAuth2 PKCE + History + Send) | Spin up localhost HTTP mock server implementing Google OAuth2 token endpoint, `/gmail/v1/users/me/profile`, `/messages`, `/history`, and `/messages/send`. Verify `BeginOAuth2Pkce` & `CompleteOAuth2Pkce` S256 challenge/verifier flow, initial + `historyId` incremental sync, label mapping, and `SendMessage` base64url raw RFC822 upload. |
| `SY-02` | Microsoft Graph API (OAuth2 PKCE + Delta + Send) | Spin up localhost HTTP mock server implementing MS identity token endpoint, `/me/mailFolders`, `/me/mailFolders/{id}/messages/delta`, and `/me/sendMail`. Verify OAuth2 PKCE exchange, `@odata.nextLink` pagination + `@odata.deltaLink` incremental sync, deletion tombstones, and `sendMail` JSON payload. |
| `SY-03` | IMAP + SMTP (`QQ`, `NetEase163`, `iCloud`, `CustomIMAP`) | Spin up localhost mock IMAP & SMTP servers over TLS/plain test sockets. Verify provider presets, NetEase/QQ IMAP `ID` command handshake, **two-phase sync** (`SyncPhase::HeadersFast` followed by `SyncPhase::BodiesBackfill`), `IMAP IDLE` push wakeup handling on new mail arrival, and SMTP `AUTH` + `DATA` delivery. |
| `SY-04` | Auth Expiry & Retry Handling | Simulate HTTP `401 Unauthorized` / IMAP `NO [AUTHENTICATIONFAILED]` from mock server; verify `SyncFailed { auth_expired: true }` event and structured `ErrorCode::AuthError` RPC response without panics or infinite retry loops. |

## 5. FFI C ABI (`aethermail-ffi`)

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `FFI-01` | Lifecycle & RPC Roundtrip | Exercise `aether_create`, `aether_invoke` (`ping`, account/message/search/rule/extraction RPCs), `aether_poll_events`, `aether_free_string`, and `aether_destroy`; verify valid JSON `RpcResponse` envelopes and safe no-ops on `NULL` handles/pointers. |
| `FFI-02` | Error Handling & Invalid Input | Pass malformed JSON, unknown RPC methods, invalid UTF-8 pointers, and `NULL` request pointers; verify structured `RpcResponse` error JSON (`ok: false`, non-null `error.code`) with zero panics across FFI boundary. |
| `FFI-03` | Concurrency & Memory Safety | Spawn 16 concurrent threads invoking `aether_invoke` and `aether_poll_events` on a shared `AetherCoreHandle` for 1,000+ iterations; verify zero crashes, zero data races, deterministic event drainage, and clean teardown via `aether_destroy`. |

## 6. Swift App Unit Tests (`AetherMailTests`)

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `SW-01` | Swift FFI Client (`AetherCoreClient`) | Test Swift wrapper lifecycle, async RPC invocation, Codable roundtrip against frozen DTOs (`MessageSummary`, `SearchResponse`, `ExtractionResult`, `RuleDefinition`), and event stream polling. |
| `SW-02` | ViewModels & Navigation State | Test `InboxViewModel`, `SmartViewsViewModel` (OTP/Bills/Logistics/Unread), `SearchViewModel` (syntax filter chips + debounce), `RulesViewModel` (condition builder + backfill trigger), and `ComposeViewModel` (validation, reply/forward quoting, attachments). |
| `SW-03` | HTML Sanitizer | Test `HTMLSanitizer` on XSS vectors (`<script>`, `onerror=`, `javascript:`, `<iframe srcdoc>`, CSS `expression()`), plus remote-image blocking toggle; verify unsafe elements/attributes are stripped while safe formatting and `cid:` images are preserved. |
| `SW-04` | Keychain Credential Store | Test macOS Keychain wrapper CRUD (`saveOAuthTokens`, `loadOAuthTokens`, `savePassword`, `loadPassword`, `deleteCredential`) using a test-scoped service identifier; verify roundtrip fidelity and cleanup after test completion. |

## 7. Real App Launch, RSS Memory & Visual Verification

| Test ID | Scope | Test Case & Acceptance Criteria |
|---|---|---|
| `APP-01` | Built `AetherMail.app` Launch & RSS Check | Build signed arm64 `AetherMail.app`, launch the real app bundle, confirm process stays alive without crash (`NSRunningApplication` / `ps`), measure resident set size (RSS) under idle state (target **< 200 MB**), and cleanly terminate test instance. |
| `APP-02` | Full-Window Visual Verification | Capture full-window screenshot of running `AetherMail.app` via `screencapture` / macOS window capture; visually inspect three-pane layout (accounts/folders/smart views sidebar, message list with badges/extractions, HTML reader/toolbar) for clipping, broken layout, or unreadable contrast; restore test preferences and clean temporary artifacts per `AGENTS.md`. |
