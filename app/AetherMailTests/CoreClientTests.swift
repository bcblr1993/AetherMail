import XCTest
@testable import AetherMail

final class CoreClientTests: XCTestCase {
    private func makeTempDataDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-ffi-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testEncodeAndDecodeAllRpcCommands() throws {
        let commands: [(String, RpcCommand, String)] = [
            ("listMails", .listMessages(query: ListMessagesQuery(accountId: "acc-1", unreadOnly: true, limit: 50)), "list_messages"),
            ("getMail", .getMessage(messageId: "msg-42"), "get_message"),
            ("searchMails", .searchMessages(request: SearchRequest(query: "验证码", limit: 20, highlight: true)), "search_messages"),
            ("toggleStar", .mutateMessages(messageIds: ["msg-42"], mutation: .markStarred(true)), "mutate_messages"),
            ("archiveMail", .mutateMessages(messageIds: ["msg-42"], mutation: .moveToFolder(folderId: "archive")), "mutate_messages"),
            ("addAccount", .upsertAccount(account: SampleFixtures.gmailAccount), "upsert_account"),
            ("saveRule", .upsertRule(rule: SampleFixtures.sampleRules[0]), "upsert_rule"),
            ("backfillRules", .runRuleBackfill(request: BackfillRequest(ruleId: "r1", dryRun: true)), "run_rule_backfill"),
            ("sendMail", .sendMessage(
                message: ComposeMessage(
                    accountId: "acc-gmail",
                    to: [EmailAddress(address: "to@example.com")],
                    subject: "Hello",
                    textBody: "Body"
                ),
                credentials: .password(username: "u", secret: "s"),
                localRef: "local-1"
            ), "send_message")
        ]

        for (label, command, expectedMethod) in commands {
            let req = RpcRequest(id: "req-\(label)", command: command)
            let data = try AetherCoreClient.encodeRequest(req)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["id"] as? String, "req-\(label)", "id mismatch for \(label)")
            XCTAssertEqual(json["method"] as? String, expectedMethod, "method mismatch for \(label)")
            XCTAssertNotNil(json["params"], "params missing for \(label)")
        }
    }

    func testDecodeRpcResponseAndErrorEnvelope() throws {
        let okJSON = """
        {"id":"1","ok":true,"result":{"version":"0.1.0","protocol_version":1,"timestamp":"2026-12-04T12:00:00Z"}}
        """.data(using: .utf8)!
        let okResp = try AetherCoreClient.decodeResponse(PingResult.self, from: okJSON)
        XCTAssertTrue(okResp.ok)
        XCTAssertEqual(okResp.result?.protocolVersion, 1)
        XCTAssertNil(okResp.error)

        let errJSON = """
        {"id":"2","ok":false,"error":{"code":"auth_error","message":"token expired","retryable":false}}
        """.data(using: .utf8)!
        let errResp = try AetherCoreClient.decodeResponse(PingResult.self, from: errJSON)
        XCTAssertFalse(errResp.ok)
        XCTAssertNil(errResp.result)
        XCTAssertEqual(errResp.error?.code, .authError)
        XCTAssertEqual(errResp.error?.message, "token expired")
    }

    func testLiveFFIPingAndPollEventsAndErrorPropagation() async throws {
        let dir = try makeTempDataDir()
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, enableSearch: false))

        let ping = try await client.ping()
        XCTAssertEqual(ping.protocolVersion, 1)
        XCTAssertFalse(ping.version.isEmpty)

        let events = try await client.pollEvents(maxEvents: 32)
        XCTAssertTrue(events.isEmpty)

        // Error propagation for unimplemented / invalid RPC calls
        do {
            _ = try await client.getMessage(messageId: "non-existent-id")
            XCTFail("Expected CoreClientError.rpcError for non-existent message")
        } catch let CoreClientError.rpcError(rpcErr) {
            XCTAssertFalse(rpcErr.message.isEmpty)
        }
    }

    func testConcurrentAsyncInvocationSafety() async throws {
        let dir = try makeTempDataDir()
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, enableSearch: false))

        try await withThrowingTaskGroup(of: PingResult.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    try await client.ping()
                }
            }
            var count = 0
            for try await res in group {
                XCTAssertEqual(res.protocolVersion, 1)
                count += 1
            }
            XCTAssertEqual(count, 24)
        }
    }

    func testFrozenDTOsCodableRoundtripAgainstRustSnakeCaseJSON() throws {
        let encoder = CoreJSON.makeEncoder()
        let decoder = CoreJSON.makeDecoder()

        let messageJSON = """
        {
          "id":"m-100","account_id":"acc-qq","folder_id":"inbox-qq","thread_id":"t-1","remote_id":"99",
          "uid":99,"message_id_header":"<99@qq.com>","subject":"招商银行账单",
          "from":{"name":"招商银行","address":"ccsvc@message.cmbchina.com"},
          "to":[{"name":"Alex","address":"1029384@qq.com"}],
          "snippet":"本期应还 ¥4,280.50","received_at":"2026-12-04T10:24:00.123Z","sent_at":null,
          "is_read":false,"is_starred":true,"has_attachments":true,"category":"bill",
          "labels":["账单"],"tracking_pixels_stripped":2
        }
        """.data(using: .utf8)!
        let decodedMsg = try decoder.decode(MessageSummary.self, from: messageJSON)
        XCTAssertEqual(decodedMsg.id, "m-100")
        XCTAssertEqual(decodedMsg.category, .bill)
        XCTAssertEqual(decodedMsg.trackingPixelsStripped, 2)
        let reencodedMsg = try decoder.decode(MessageSummary.self, from: try encoder.encode(decodedMsg))
        XCTAssertEqual(reencodedMsg, decodedMsg)

        let searchJSON = """
        {
          "hits":[{
            "message":\(String(data: messageJSON, encoding: .utf8)!),
            "score":4.25,"highlighted_subject":"<mark>招商银行</mark>账单",
            "highlighted_snippet":"本期应还 ¥4,280.50","matched_fields":["subject"]
          }],
          "total_hits":1,"took_ms":3,
          "parsed_query":{"raw":"招商银行","root":{"node":"term","value":"招商银行"},"filters":[],"free_text":["招商银行"]}
        }
        """.data(using: .utf8)!
        let decodedSearch = try decoder.decode(SearchResponse.self, from: searchJSON)
        XCTAssertEqual(decodedSearch.totalHits, 1)
        XCTAssertEqual(decodedSearch.tookMs, 3)
        XCTAssertEqual(decodedSearch.hits.first?.highlightedSubject, "<mark>招商银行</mark>账单")

        let extractionJSON = """
        {
          "id":"ext-1","message_id":"m-100","account_id":"acc-qq","kind":"bill",
          "data":{"kind":"bill","data":{"amount":"4280.50","amount_minor_units":428050,"currency":"CNY","merchant":"招商银行","due_date":"2026-12-22","billing_period":null,"invoice_number":null,"status":null,"confidence":0.98}},
          "extracted_at":"2026-12-04T10:24:01Z"
        }
        """.data(using: .utf8)!
        let decodedExtraction = try decoder.decode(ExtractionResult.self, from: extractionJSON)
        XCTAssertEqual(decodedExtraction.kind, .bill)
        if case let .bill(bill) = decodedExtraction.data {
            XCTAssertEqual(bill.amount, "4280.50")
            XCTAssertEqual(bill.amountMinorUnits, 428050)
        } else {
            XCTFail("Expected bill extraction payload")
        }

        let ruleJSON = """
        {
          "id":"r-1","name":"VIP","enabled":true,"priority":5,"account_id":null,"stop_processing":true,
          "condition":{"op":"and","predicates":[{"field":{"field":"from_domain"},"operator":"equals","value":"cmbchina.com","case_sensitive":false}],"groups":[]},
          "actions":[{"action":"star"},{"action":"add_label","params":{"label":"VIP"}}],
          "created_at":"2026-12-04T10:00:00Z","updated_at":"2026-12-04T10:00:00Z"
        }
        """.data(using: .utf8)!
        let decodedRule = try decoder.decode(RuleDefinition.self, from: ruleJSON)
        XCTAssertEqual(decodedRule.stopProcessing, true)
        XCTAssertEqual(decodedRule.actions, [.star, .addLabel(label: "VIP")])

        let eventJSON = """
        {"type":"sync_completed","payload":{"account_id":"acc-qq","new_messages":12,"updated_messages":3,"phase":"headers_fast"}}
        """.data(using: .utf8)!
        let decodedEvent = try decoder.decode(CoreEvent.self, from: eventJSON)
        XCTAssertEqual(decodedEvent, .syncCompleted(accountId: "acc-qq", newMessages: 12, updatedMessages: 3, phase: .headersFast))
    }

    func testEventStreamPollingCanBeIteratedAndCancelled() async throws {
        let dir = try makeTempDataDir()
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, enableSearch: false))

        let stream = client.eventStream(pollIntervalNanoseconds: 10_000_000)
        let pollTask = Task<[CoreEvent], Never> {
            var collected: [CoreEvent] = []
            for await event in stream {
                collected.append(event)
                if collected.count >= 1 { break }
            }
            return collected
        }

        // Wait briefly and verify ping succeeds while stream task is active, then cancel cleanly
        let ping = try await client.ping()
        XCTAssertEqual(ping.protocolVersion, 1)
        try await Task.sleep(nanoseconds: 25_000_000)
        pollTask.cancel()
        let events = await pollTask.value
        XCTAssertTrue(events.isEmpty)
    }

    func testLiveFFIEndToEndAccountsRulesSearchAndStorageStats() async throws {
        let dir = try makeTempDataDir()
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "info", enableSearch: true))

        // 1. Accounts: listAccounts -> upsertAccount -> listAccounts -> deleteAccount
        let initialAccounts = try await client.listAccounts()
        XCTAssertTrue(initialAccounts.isEmpty)

        let savedAccount = try await client.upsertAccount(SampleFixtures.qqAccount)
        XCTAssertEqual(savedAccount.id, SampleFixtures.qqAccount.id)
        XCTAssertEqual(savedAccount.email, "1029384@qq.com")

        let accountsAfterUpsert = try await client.listAccounts()
        XCTAssertEqual(accountsAfterUpsert.count, 1)
        XCTAssertEqual(accountsAfterUpsert.first?.provider, .qq)

        // 2. Rules: saveRule -> listRules -> deleteRule
        let rule = SampleFixtures.sampleRules[0]
        let savedRule = try await client.saveRule(rule)
        XCTAssertEqual(savedRule.id, rule.id)
        XCTAssertEqual(savedRule.name, rule.name)

        let rulesAfterSave = try await client.listRules()
        XCTAssertEqual(rulesAfterSave.count, 1)
        XCTAssertEqual(rulesAfterSave.first?.condition.op, .and)

        try await client.deleteRule(ruleId: rule.id)
        let rulesAfterDelete = try await client.listRules()
        XCTAssertTrue(rulesAfterDelete.isEmpty)

        // 3. Search: searchMessages against live Tantivy + jieba index
        let searchResponse = try await client.searchMessages(
            SearchRequest(query: "招商银行 from:cmbchina.com", accountId: nil, limit: 20, offset: 0, highlight: true)
        )
        XCTAssertEqual(searchResponse.totalHits, 0)
        XCTAssertTrue(searchResponse.hits.isEmpty)
        XCTAssertEqual(searchResponse.parsedQuery.raw, "招商银行 from:cmbchina.com")

        // 4. StorageStats: getStorageStats against live SQLite WAL
        let stats = try await client.getStorageStats()
        XCTAssertEqual(stats.accountCount, 1)
        XCTAssertEqual(stats.messageCount, 0)
        XCTAssertGreaterThan(stats.sqliteBytes, 0)

        // Clean up account
        try await client.deleteAccount(accountId: SampleFixtures.qqAccount.id)
        let accountsAfterDelete = try await client.listAccounts()
        XCTAssertTrue(accountsAfterDelete.isEmpty)
    }

    func testOAuthLoopbackServerCapturesAuthorizationCodeAndState() async throws {
        let server = try await OAuthLoopbackServer()
        let waitTask = Task {
            try await server.waitForCallback(timeoutSeconds: 5)
        }
        let callbackURL = URL(string: "\(server.redirectURI)?code=pkce-auth-code-99&state=st-xyz")!
        let (_, response) = try await URLSession.shared.data(from: callbackURL)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)

        let res = try await waitTask.value
        XCTAssertEqual(res.code, "pkce-auth-code-99")
        XCTAssertEqual(res.state, "st-xyz")
    }

    func testV14NewEventsAndResultsCodableAndLiveFfiCommands() async throws {
        let decoder = CoreJSON.makeDecoder()

        let refreshJSON = """
        {"type":"oauth_tokens_refreshed","payload":{"account_id":"acc-gm","access_token":"tok-new","refresh_token":"ref-new","scope":"https://mail.google.com/"}}
        """.data(using: .utf8)!
        let decodedRefresh = try decoder.decode(CoreEvent.self, from: refreshJSON)
        XCTAssertEqual(
            decodedRefresh,
            .oauthTokensRefreshed(
                accountId: "acc-gm",
                accessToken: "tok-new",
                refreshToken: "ref-new",
                expiresAt: nil,
                scope: "https://mail.google.com/"
            )
        )

        let bfJSON = """
        {"fetched_count":50,"oldest_uid":1200,"next_page_token":"tok-2","has_more":true,"total_remote_hint":420}
        """.data(using: .utf8)!
        let bf = try decoder.decode(BackfillHistoryResult.self, from: bfJSON)
        XCTAssertEqual(bf, BackfillHistoryResult(fetchedCount: 50, oldestUid: 1200, nextPageToken: "tok-2", hasMore: true, totalRemoteHint: 420))

        let flushJSON = """
        {"flushed":3,"remaining":1}
        """.data(using: .utf8)!
        let fl = try decoder.decode(FlushMutationsResult.self, from: flushJSON)
        XCTAssertEqual(fl, FlushMutationsResult(flushed: 3, remaining: 1))

        // Live C FFI test of new RPC commands (flushPendingMutations on clean account + stopIdleWatch)
        let dir = try makeTempDataDir()
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, enableSearch: false))
        _ = try await client.upsertAccount(SampleFixtures.qqAccount)
        let flushEmpty = try await client.flushPendingMutations(
            accountId: SampleFixtures.qqAccount.id,
            credentials: .password(username: "1029384@qq.com", secret: "pw")
        )
        XCTAssertEqual(flushEmpty, FlushMutationsResult(flushed: 0, remaining: 0))
        try await client.stopIdleWatch(accountId: SampleFixtures.qqAccount.id)
    }
}
