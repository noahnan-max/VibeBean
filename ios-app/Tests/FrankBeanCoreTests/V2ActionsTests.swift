import Foundation
import XCTest
@testable import FrankBeanCore

@MainActor
final class V2ActionsTests: XCTestCase {
    private typealias F = V2Fixtures
    private let key = "act_0123-ABC"
    private let workRef = "wk:work_123"
    private let escalationRef = "esc:request_123"

    private func pairing() throws -> Pairing {
        try Pairing(address: F.address, deviceId: F.device, deviceSecret: F.secret)
    }

    private func item(_ ref: String = F.ref, kind: ItemKind = .commitment, business: Int? = 12,
                      tracking: Int? = 4, content: Int? = 73, delivery: StatusStages.DeliveryState = .succeeded,
                      authority: ItemAuthority = .frank) -> UnifiedItem {
        UnifiedItem(itemRef: ref, kind: kind, bucket: .decision, title: "核对交付日期", summary: nil, origin: .bean,
                    nextActor: .owner, counterparty: nil, dueText: nil, overdue: false, needsAttention: true,
                    statusStages: .init(deliveryState: delivery), progressStage: 3, progressLabel: "等你拍板",
                    versions: .init(businessVersion: business, trackingVersion: tracking, contentVersion: content,
                                    viewRevision: "rev"), allowedActions: [], linkedCommandIds: [],
                    authority: authority, syncState: .synced, updatedAt: F.time())
    }

    private func detail(_ row: UnifiedItem, workId: String? = "work_123", version: Int? = 32,
                        content: DetailValue = .number(91)) -> ItemDetailResponse {
        ItemDetailResponse(ok: true, item: row, goal: nil, latestReply: nil, milestones: [], linkedCommands: [],
                           linkedEscalation: .object(["contentVersion": content]), linkedWorkId: workId,
                           linkedWorkVersion: version, peerFollowup: nil, warnings: [])
    }

    private func action(_ kind: ItemActionKind, on row: UnifiedItem, detail: ItemDetailResponse? = nil) throws -> ItemActionRequest {
        try .forItem(row, detail: detail, action: kind, idempotencyKey: key,
                     text: kind == .supplement ? "补充交付要求" : nil)
    }

    func testEveryMutationUsesExactlyOneVersionColumnFromItsOwnTarget() throws {
        let cm = item()
        let wk = item(workRef, kind: .work, business: 25)
        let esc = item(escalationRef, kind: .escalation)
        let cases: [(ItemActionKind, UnifiedItem, String, Int)] = [
            (.complete, cm, "expectedVersion", 12), (.ignore, cm, "expectedVersion", 12),
            (.reopen, cm, "expectedVersion", 12), (.park, cm, "expectedTrackingVersion", 4),
            (.resume, cm, "expectedTrackingVersion", 4), (.resolve, esc, "expectedContentVersion", 73),
            (.cancelEscalation, esc, "expectedContentVersion", 73), (.supplement, cm, "expectedVersion", 32),
            (.supplement, wk, "expectedVersion", 25), (.cancelWork, wk, "expectedVersion", 25),
            (.retryWork, wk, "expectedVersion", 25)
        ]
        XCTAssertEqual(Set(cases.map { $0.0 }), Set(ItemActionKind.allCases.filter(\.isMutation)))
        XCTAssertEqual(ItemActionKind.allCases.filter(\.isMutation).count, 10)
        for (kind, row, column, value) in cases {
            let request = try action(kind, on: row, detail: detail(row))
            let bytes = try JSONEncoder().encode(request)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(fields.keys.filter { $0.hasPrefix("expected") }, [column])
            XCTAssertEqual(fields[column] as? Int, value)
            XCTAssertEqual(fields["action"] as? String, kind.rawValue)
            XCTAssertEqual(try JSONDecoder().decode(ItemActionRequest.self, from: bytes), request)
            XCTAssertNoThrow(try MobileAPIV2(pairing: pairing()).request(.itemAction(itemRef: row.itemRef, request)))
        }
    }

    func testLegacyAndLinkedDetailsDecodeAndUseOnlyExactNumericContentFallback() throws {
        let legacy = Data("""
        {"ok":true,"item":\(String(decoding: try JSONEncoder().encode(item()), as: UTF8.self)),
         "milestones":[],"linkedCommands":[],"warnings":[]}
        """.utf8)
        let old = try JSONDecoder().decode(ItemDetailResponse.self, from: legacy)
        XCTAssertNil(old.linkedWorkId)
        XCTAssertNil(old.linkedWorkVersion)
        let esc = item(escalationRef, kind: .escalation, content: nil)
        let linked = try JSONDecoder().decode(ItemDetailResponse.self, from: JSONEncoder().encode(detail(esc)))
        XCTAssertEqual(linked.linkedWorkId, "work_123")
        XCTAssertEqual(linked.linkedWorkVersion, 32)
        for kind in [ItemActionKind.resolve, .cancelEscalation] {
            XCTAssertEqual(try action(kind, on: esc, detail: linked).expectedContentVersion, 91)
            for content in [DetailValue.null, .bool(true), .text("91"), .number(91.5), .array([])] {
                XCTAssertThrowsError(try action(kind, on: esc, detail: detail(esc, content: content))) {
                    XCTAssertEqual($0 as? BeanIssue, .invalidTransition)
                }
            }
        }
    }

    func testRejectMissingOrUnrelatedVersionsWrongTargetsAndUnknownDelivery() throws {
        let cm = item()
        let noBusiness = item(business: nil)
        let noTracking = item(tracking: nil)
        let wk = item(workRef, kind: .work, business: nil)
        let esc = item(escalationRef, kind: .escalation, content: nil)
        let unknown = item(workRef, kind: .work, delivery: .unknown)
        let invalid: [(ItemActionKind, UnifiedItem, ItemDetailResponse?)] = [
            (.complete, noBusiness, nil), (.ignore, noBusiness, nil), (.reopen, noBusiness, nil),
            (.park, noTracking, nil), (.resume, noTracking, nil), (.resolve, esc, nil),
            (.cancelEscalation, esc, nil), (.resolve, esc, detail(cm)), (.resolve, cm, detail(cm)),
            (.supplement, wk, detail(wk)), (.supplement, cm, nil), (.supplement, cm, detail(cm, workId: nil)),
            (.supplement, cm, detail(cm, workId: " ")), (.supplement, cm, detail(cm, version: nil)),
            (.supplement, cm, detail(item("cm:other"))), (.cancelWork, wk, nil), (.retryWork, wk, nil),
            (.retryWork, unknown, nil), (.cancelWork, cm, nil), (.complete, item(workRef), nil),
            (.complete, item(kind: .approvalSummary), nil), (.complete, item(authority: .approvalReadonly), nil),
            (.openFeishu, cm, nil)
        ]
        for (kind, row, link) in invalid {
            XCTAssertThrowsError(try action(kind, on: row, detail: link), kind.rawValue) {
                XCTAssertEqual($0 as? BeanIssue, .invalidTransition)
            }
        }
        let approval = item("ap:approval_123", kind: .approvalSummary)
        for kind in ItemActionKind.allCases {
            XCTAssertThrowsError(try action(kind, on: approval, detail: detail(approval))) {
                XCTAssertEqual($0 as? BeanIssue, .invalidTransition)
            }
        }
        XCTAssertEqual(try action(.cancelWork, on: unknown).expectedVersion, 12)
        XCTAssertEqual(try action(.supplement, on: noBusiness, detail: detail(noBusiness)).expectedVersion, 32)
    }

    func testRawRequestsCannotMixLocksSendOpenFeishuOrAttachUnrelatedRecordings() throws {
        let client = MobileAPIV2(pairing: try pairing())
        let malformed: [ItemActionRequest] = [
            .init(action: .complete, idempotencyKey: key),
            .init(action: .ignore, idempotencyKey: key, expectedVersion: 12, expectedContentVersion: 7),
            .init(action: .park, idempotencyKey: key, expectedVersion: 4),
            .init(action: .resume, idempotencyKey: key, expectedVersion: 12, expectedTrackingVersion: 4),
            .init(action: .openFeishu, idempotencyKey: key, expectedVersion: 12),
            .init(action: .supplement, idempotencyKey: key, expectedVersion: 32, text: "说明", sourceCommandId: "bad"),
            .init(action: .complete, idempotencyKey: key, expectedVersion: 12, sourceCommandId: F.id)
        ]
        for request in malformed {
            XCTAssertThrowsError(try client.request(.itemAction(itemRef: F.ref, request))) {
                XCTAssertEqual($0 as? BeanIssue, .invalidTransition)
            }
        }
        let valid = try ItemActionRequest.forItem(item(), detail: detail(item()), action: .supplement,
                                                  idempotencyKey: key, text: "周五前", sourceCommandId: F.id)
        let bytes = try XCTUnwrap(client.request(.itemAction(itemRef: F.ref, valid)).httpBody)
        XCTAssertEqual(try JSONDecoder().decode(ItemActionRequest.self, from: bytes).sourceCommandId, F.id)
    }

    func testThreeSignedPOSTVectorsUseEncodedPathWithoutProxyPrefixAndExactBody() throws {
        let client = MobileAPIV2(pairing: try pairing())
        let nonce = "nonce-v2-golden-0001"
        // Independent HMAC-SHA256 vectors over seven LF-separated fields (no trailing LF).
        let vectors: [(MobileAPIV2.Endpoint, String, String, String)] = [
            (.itemAction(itemRef: F.ref, .init(action: .complete, idempotencyKey: key, expectedVersion: 12, note: "已核对")),
             "/v2/items/cm%3Acommitment_0123456789abcdef0123456789abcdef/actions",
             #"{"action":"complete","expectedVersion":12,"idempotencyKey":"act_0123-ABC","note":"已核对"}"#,
             "8ea83982fcdba6fd759c76c15e2f27b4224fd2645007bf447f851cef8d46df0e"),
            (.dispatch(.init(text: "周五前核对样品", mode: .todo, dueDate: "2026-12-18", idempotencyKey: "dsp_0123-ABC")),
             "/v2/dispatch",
             #"{"dueDate":"2026-12-18","idempotencyKey":"dsp_0123-ABC","mode":"todo","text":"周五前核对样品"}"#,
             "303f29635dda46af601c83f8499260edb2ffd4155854214e1c9c4b09a473caa0"),
            (.promoteCommand(commandId: F.id, .init(mode: .query, idempotencyKey: "prm_0123-ABC")),
             "/v2/commands/" + F.id + "/promote",
             #"{"dueDate":null,"idempotencyKey":"prm_0123-ABC","mode":"query"}"#,
             "ae1e4e33ce7277bde8c62bd5a78324dc4fea7c9382593733011e9d6d9bd92950")
        ]
        for (endpoint, path, body, signature) in vectors {
            let req = try client.request(endpoint, now: F.now, nonce: nonce)
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertEqual(req.url?.absoluteString, F.address + path)
            XCTAssertEqual(req.httpBody, Data(body.utf8))
            XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertNil(req.value(forHTTPHeaderField: "Origin"))
            XCTAssertFalse(req.httpShouldHandleCookies)
            let headers = ["Sig-Version": "v2", "Device-Id": F.device, "Timestamp": "1797220000000",
                           "Nonce": nonce, "Body-Sha256": HMACSigner.sha256(Data(body.utf8)), "Signature": signature]
            for (name, value) in headers {
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-Bean-" + name), value, name)
            }
        }
    }

    func testRejectPathTraversalAndInvalidIdempotencyKeysOnEveryRoute() throws {
        let client = MobileAPIV2(pairing: try pairing())
        let complete = try action(.complete, on: item())
        for unsafe in ["", ".", "..", "../x", "cm:a/../b", "%2f", "%2e%2e", "x?y", "x#y", "x\\y", "x\n"] {
            for endpoint in [MobileAPIV2.Endpoint.itemAction(itemRef: unsafe, complete),
                             .promoteCommand(commandId: unsafe, .init(idempotencyKey: key))] {
                XCTAssertThrowsError(try client.request(endpoint)) {
                    XCTAssertEqual($0 as? MobileAPIError, .invalidReference)
                }
            }
        }
        func routes(_ key: String) -> [MobileAPIV2.Endpoint] {
            [.itemAction(itemRef: F.ref, .init(action: .complete, idempotencyKey: key, expectedVersion: 12)),
             .dispatch(.init(text: "核对", idempotencyKey: key)),
             .promoteCommand(commandId: F.id, .init(idempotencyKey: key))]
        }
        for invalid in ["", "       ", "1234567", "12345678\n", "a.bcd123", "中文ABC123", String(repeating: "a", count: 101)] {
            for endpoint in routes(invalid) { XCTAssertThrowsError(try client.request(endpoint)) }
        }
        for valid in ["Aa0_-123", String(repeating: "z", count: 100)] {
            for endpoint in routes(valid) { XCTAssertNoThrow(try client.request(endpoint)) }
        }
    }

    func testRequiredTextAndOptionalNoteAndReasonCharacterLimits() throws {
        let client = MobileAPIV2(pairing: try pairing())
        func supplement(_ text: String?) -> MobileAPIV2.Endpoint {
            .itemAction(itemRef: workRef, .init(action: .supplement, idempotencyKey: key, expectedVersion: 8, text: text))
        }
        XCTAssertThrowsError(try client.request(supplement(nil)))
        for invalid in ["", " \t\n", String(repeating: "豆", count: 2001)] {
            XCTAssertThrowsError(try client.request(supplement(invalid)))
            XCTAssertThrowsError(try client.request(.dispatch(.init(text: invalid, idempotencyKey: key))))
        }
        let limit = String(repeating: "豆", count: 2000)
        XCTAssertNoThrow(try client.request(supplement(limit)))
        XCTAssertNoThrow(try client.request(.dispatch(.init(text: limit, idempotencyKey: key))))
        for extra in [0, 1] {
            let endpoints: [MobileAPIV2.Endpoint] = [
                .itemAction(itemRef: F.ref, .init(action: .complete, idempotencyKey: key, expectedVersion: 12,
                                                  note: String(repeating: "豆", count: 400 + extra))),
                .itemAction(itemRef: F.ref, .init(action: .park, idempotencyKey: key, expectedTrackingVersion: 4,
                                                  reason: String(repeating: "豆", count: 200 + extra)))
            ]
            for endpoint in endpoints {
                if extra == 0 { XCTAssertNoThrow(try client.request(endpoint)) }
                else { XCTAssertThrowsError(try client.request(endpoint)) { XCTAssertEqual($0 as? BeanIssue, .tooLarge) } }
            }
        }
    }

    func testEncodedByteCeilingIsIndependentOfCharacterCount() throws {
        let client = MobileAPIV2(pairing: try pairing())
        let limit = 256 * 1024
        // Repeated combining marks keep the grapheme count small while growing the signed UTF-8 bytes.
        let huge = "e" + String(repeating: "\u{0301}", count: limit / 2)
        XCTAssertEqual(huge.count, 1)
        let endpoints: [MobileAPIV2.Endpoint] = [
            .itemAction(itemRef: workRef, .init(action: .supplement, idempotencyKey: key, expectedVersion: 3, text: huge)),
            .dispatch(.init(text: huge, idempotencyKey: key)),
            .promoteCommand(commandId: F.id, .init(dueDate: huge, idempotencyKey: key))
        ]
        for endpoint in endpoints {
            XCTAssertThrowsError(try client.request(endpoint)) { XCTAssertEqual($0 as? BeanIssue, .tooLarge) }
        }
        func dispatch(_ text: String) -> MobileAPIV2.Endpoint {
            .dispatch(.init(text: text, idempotencyKey: key))
        }
        let spare = limit - (try XCTUnwrap(client.request(dispatch("e")).httpBody)).count
        let exact = "e" + String(repeating: "\u{0301}", count: spare / 2) + String(repeating: "x", count: spare % 2)
        XCTAssertEqual(try client.request(dispatch(exact)).httpBody?.count, limit)
        XCTAssertThrowsError(try client.request(dispatch(exact + "x"))) { XCTAssertEqual($0 as? BeanIssue, .tooLarge) }
    }

    private func client(_ data: Data, status: Int = 200, path: String? = nil) throws -> MobileAPIV2 {
        MobileAPIV2(pairing: try pairing()) { request in
            if let path { XCTAssertEqual(request.url?.absoluteString, F.address + path) }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Bean-Signature"))
            return (data, status)
        }
    }

    private func perform(_ api: MobileAPIV2) async throws -> ItemActionResponse {
        try await api.performAction(itemRef: F.ref, request: action(.complete, on: item()))
    }

    private func receipt(_ row: UnifiedItem?, duplicate: Bool = false, ref: String = F.ref,
                         action: ItemActionKind = .complete) throws -> Data {
        try JSONEncoder().encode(ItemActionResponse(ok: true, duplicate: duplicate, action: action,
                                                    itemRef: ref, item: row, undoAction: .reopen, message: "已标记为办结"))
    }

    private func conflict(_ row: UnifiedItem?, code: String = "VERSION_CONFLICT") throws -> Data {
        try JSONEncoder().encode(ActionConflictPayload(ok: false, error: code, upstreamCode: "UPSTREAM_VERSION", item: row))
    }

    func testActionSuccessDuplicateAndAbsentProjectionArePreserved() async throws {
        let row = F.item(bucket: .completed, stages: .init(closureState: .ownerClosed))
        let path = "/v2/items/cm%3Acommitment_0123456789abcdef0123456789abcdef/actions"
        for duplicate in [false, true] {
            let response = try await perform(client(receipt(row, duplicate: duplicate), path: path))
            XCTAssertEqual(response.duplicate, duplicate)
            XCTAssertEqual(response.action, .complete)
            XCTAssertEqual(response.item, row)
            XCTAssertEqual(response.undoAction, .reopen)
            XCTAssertEqual(response.message, "已标记为办结")
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains(F.device))
        }
        let response = try await perform(client(receipt(nil)))
        XCTAssertNil(response.item)
    }

    func testDispatchAndPromotionKeepAllOutcomesAndSourceCommand() async throws {
        XCTAssertEqual(QuickDispatchMode.allCases.map(\.rawValue), ["auto", "query", "todo"])
        let outcomes: [(String, QuickDispatchOutcome)] = [
            ("answered", .answered), ("candidate_card_sent", .candidateCardSent),
            ("needs_confirmation", .needsConfirmation), ("dry_run", .dryRun)
        ]
        for (wire, expected) in outcomes {
            let body = Data("""
            {"ok":true,"duplicate":false,"outcome":"\(wire)","riskLevel":"R1",
             "reply":"已核对","finalizationId":null,"reviewPackageId":null,"publishStatus":null,"message":"收到"}
            """.utf8)
            let api = try client(body, path: "/v2/dispatch")
            let result = try await api.quickDispatch(.init(text: "查一下进度", idempotencyKey: key))
            XCTAssertEqual(result.outcome, expected)
            XCTAssertEqual(result.reply, "已核对")
            XCTAssertEqual(result.riskLevel, "R1")
            XCTAssertNil(result.sourceCommandId)
        }
        let body = Data("""
        {"ok":true,"duplicate":true,"outcome":"candidate_card_sent","riskLevel":"R2","reply":null,
         "finalizationId":"f1","reviewPackageId":"rp1","publishStatus":"sent","sourceCommandId":"\(F.id)",
         "message":"确认卡已发到飞书"}
        """.utf8)
        let api = try client(body, path: "/v2/commands/" + F.id + "/promote")
        let result = try await api.promoteCommand(F.id, request: .init(mode: .todo, idempotencyKey: key))
        XCTAssertTrue(result.duplicate)
        XCTAssertNil(result.reply)
        XCTAssertEqual(result.finalizationId, "f1")
        XCTAssertEqual(result.reviewPackageId, "rp1")
        XCTAssertEqual(result.publishStatus, "sent")
        XCTAssertEqual(result.sourceCommandId, F.id)
    }

    func testConflictCarriesLatestItemAndPreservesBusinessErrorInsteadOfUpstreamCode() async throws {
        let latest = item(business: 18)
        let data = try conflict(latest)
        XCTAssertEqual(try JSONDecoder().decode(ActionConflictPayload.self, from: data).upstreamCode, "UPSTREAM_VERSION")
        do {
            _ = try await perform(client(data, status: 409))
            XCTFail("Expected version conflict")
        } catch {
            XCTAssertEqual(error as? MobileAPIError, .conflict(code: "VERSION_CONFLICT", item: latest))
        }
        let retry = try action(.retryWork, on: item(workRef, kind: .work))
        do {
            let api = try client(conflict(nil, code: "DELIVERY_UNKNOWN_RETRY_BLOCKED"), status: 409)
            _ = try await api.performAction(itemRef: workRef, request: retry)
            XCTFail("Expected delivery check")
        } catch {
            XCTAssertEqual(error as? MobileAPIError, .conflict(code: "DELIVERY_UNKNOWN_RETRY_BLOCKED", item: nil))
        }
        let api = try client(Data(#"{"ok":false,"error":"IDEMPOTENCY_CONFLICT","item":null}"#.utf8), status: 409)
        for route in 0..<3 {
            do {
                switch route {
                case 0: _ = try await perform(api)
                case 1: _ = try await api.quickDispatch(.init(text: "核对", idempotencyKey: key))
                default: _ = try await api.promoteCommand(F.id, request: .init(idempotencyKey: key))
                }
                XCTFail("Expected idempotency conflict")
            } catch {
                XCTAssertEqual(error as? MobileAPIError, .conflict(code: "IDEMPOTENCY_CONFLICT", item: nil))
            }
        }
    }

    func testErrorOnly409IsTypedForWritesAndRemainsHTTPForSync() async throws {
        let api = try client(Data(#"{"error":"IDEMPOTENCY_CONFLICT"}"#.utf8), status: 409)
        do {
            _ = try await perform(api)
            XCTFail("Lost the conflict code")
        } catch {
            XCTAssertEqual(error as? MobileAPIError, .conflict(code: "IDEMPOTENCY_CONFLICT", item: nil))
        }
        do {
            _ = try await api.sync(.init())
            XCTFail("Expected an HTTP error")
        } catch {
            XCTAssertEqual(error as? MobileAPIError, .http(status: 409, code: "IDEMPOTENCY_CONFLICT"))
        }
    }

    func testNonConflictHTTPStatusAndCodeRemainIntact() async throws {
        for (status, code) in [(403, "APPROVAL_ACTION_FORBIDDEN"), (503, "WORKBENCH_UNCONFIGURED"),
                               (503, "WORKBENCH_UNREACHABLE")] {
            let body = Data(#"{"ok":false,"error":"\#(code)"}"#.utf8)
            do {
                _ = try await perform(client(body, status: status))
                XCTFail("Expected HTTP rejection")
            } catch { XCTAssertEqual(error as? MobileAPIError, .http(status: status, code: code)) }
        }
        for data in [Data("unavailable".utf8), Data(#"{"error":"untrusted message"}"#.utf8)] {
            do {
                _ = try await perform(client(data, status: 502))
                XCTFail("Expected sanitized HTTP error")
            } catch { XCTAssertEqual(error as? MobileAPIError, .http(status: 502, code: nil)) }
        }
    }

    func testRejectWrongActionReferenceConflictOrSourceAndInvalidEnvelope() async throws {
        let other = F.item("cm:other")
        for (bytes, status) in [(try receipt(other), 200), (try receipt(nil, ref: other.itemRef), 200),
                                (try receipt(nil, action: .ignore), 200), (try conflict(other), 409),
                                (Data(#"{"ok":true,"error":"VERSION_CONFLICT"}"#.utf8), 409),
                                (Data(#"{"ok":false}"#.utf8), 200), (Data("malformed".utf8), 200)] {
            do {
                _ = try await perform(client(bytes, status: status))
                XCTFail("Unexpected action receipt")
            } catch { XCTAssertEqual(error as? BeanIssue, .invalidReceipt) }
        }
        let body = Data("""
        {"ok":true,"duplicate":false,"outcome":"answered","riskLevel":"R1","sourceCommandId":"other","message":"收到"}
        """.utf8)
        do {
            _ = try await client(body).promoteCommand(F.id, request: .init(idempotencyKey: key))
            XCTFail("Unrelated command")
        } catch { XCTAssertEqual(error as? BeanIssue, .invalidReceipt) }
    }

    func testPrivacyAppliesToSuccessConflictsOtherErrorsAndUnknownFields() async throws {
        for text in ["ou_private", "oc_private", "cli_private", "om_private", "Linus", "负责搭档",
                     "file://private", "/Users/test", "/private/test", "approval_tokens", F.secret] {
            let privateRow = F.item(title: text)
            for (bytes, status) in [(try receipt(privateRow), 200), (try conflict(privateRow), 409),
                                    (try conflict(privateRow), 403)] {
                do {
                    _ = try await perform(client(bytes, status: status))
                    XCTFail("Private item passed through")
                } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
            }
        }
        let privateReply = Data(#"""
        {"ok":true,"duplicate":false,"outcome":"answered","riskLevel":"R1","message":"已核对",
         "reply":"\u0043lara","sourceCommandId":"\#(F.id)"}
        """#.utf8)
        let unsafe = try client(privateReply)
        do {
            _ = try await unsafe.quickDispatch(.init(text: "核对", idempotencyKey: key))
            XCTFail("Private reply passed through")
        } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
        do {
            _ = try await unsafe.promoteCommand(F.id, request: .init(idempotencyKey: key))
            XCTFail("Private promoted reply passed through")
        } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
        let extra = Data(#"{"ok":false,"error":"VERSION_CONFLICT","internal":{"path":"\/Users\/test"}}"#.utf8)
        do {
            _ = try await perform(client(extra, status: 409))
            XCTFail("Ignored a private field outside the decoded payload")
        } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
    }

    func testAllActionLabelsHintsRolesAndWireValues() throws {
        let expected: [(ItemActionKind, String, String, String?)] = [
            (.complete, "complete", "已办结", "可能联动关闭关联跟进与请示"),
            (.ignore, "ignore", "忽略", nil), (.reopen, "reopen", "恢复跟进", nil),
            (.park, "park", "暂缓", nil), (.resume, "resume", "恢复跟进", nil),
            (.resolve, "resolve", "标记已处理", "仅更新 Frank 待处理状态，不会自动给同事发消息"),
            (.cancelEscalation, "cancel_escalation", "取消请示", "仅关闭这条请示，不会自动通知同事"),
            (.supplement, "supplement", "补充说明", "补充后会重新推进，未执行的旧草稿会自动取消"),
            (.cancelWork, "cancel_work", "停止执行", nil), (.retryWork, "retry_work", "重新尝试", nil),
            (.openFeishu, "open_feishu", "在飞书中打开", nil)
        ]
        XCTAssertEqual(Set(expected.map { $0.0 }), Set(ItemActionKind.allCases))
        for (kind, wire, title, hint) in expected {
            let display = DisplayMapper.action(kind)
            XCTAssertEqual(kind.rawValue, wire)
            XCTAssertEqual(kind.isMutation, kind != .openFeishu)
            XCTAssertEqual(display.title, title)
            XCTAssertEqual(display.confirmHint, hint)
            XCTAssertEqual(display.isDestructive, [.ignore, .cancelEscalation, .cancelWork].contains(kind))
            let text = display.title + (display.confirmHint ?? "")
            XCTAssertFalse(text.unicodeScalars.contains { $0.properties.isEmoji })
            for term in ["网关", "幂等", "版本锁", "回执", "JSON", "HTTP", "接口", "重试", "已回复同事"] {
                XCTAssertFalse(text.contains(term), text)
            }
        }
    }

    private func seed(_ store: LocalCacheStore, main: UnifiedItem = F.item()) async throws -> LocalCacheSnapshot {
        let initial = try await store.snapshot(now: F.now)
        var state = try XCTUnwrap(initial)
        state.cursor = "1041"
        state.sourceStatus = F.fresh
        state.items = [F.item("cm:other"), main]
        state.commands = [F.command()]
        state.home = F.home(items: state.items, commands: state.commands)
        return try await store.commit(state, now: F.now)
    }

    func testApplyActionAndConflictAtomicallyMoveHomeRowsAndPreserveServerMetadata() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let before = try await seed(store)
        let oldFile = try FileHandle(forReadingFrom: store.fileURL)
        defer { try? oldFile.close() }
        let next = F.now.addingTimeInterval(1)
        let decision = F.item(bucket: .decision, title: "确认新日期", at: next)
        let api = try client(conflict(decision), status: 409)
        do {
            _ = try await perform(api)
            XCTFail("Expected conflict")
        } catch MobileAPIError.conflict(let code, let item) {
            XCTAssertEqual(code, "VERSION_CONFLICT")
            let applied = try await store.applyUpdatedItem(XCTUnwrap(item), now: next)
            let state = try XCTUnwrap(applied)
            XCTAssertEqual(state.items, [F.item("cm:other"), decision])
            XCTAssertEqual(state.home?.decisionItems, [decision])
            XCTAssertEqual(state.home?.activeItems, [F.item("cm:other")])
            XCTAssertEqual(state.commands, before.commands)
            XCTAssertEqual(state.cursor, before.cursor)
            XCTAssertEqual(state.home?.cursor, before.home?.cursor)
            XCTAssertEqual(state.home?.counts, before.home?.counts)
            XCTAssertEqual(state.cachedAt, next)
            XCTAssertEqual(try JSONDecoder().decode(LocalCacheSnapshot.self, from: Data(contentsOf: store.fileURL)), state)
        }
        XCTAssertEqual(try JSONDecoder().decode(LocalCacheSnapshot.self, from: XCTUnwrap(oldFile.readToEnd())), before)
        do {
            try await store.commit(before, now: next)
            XCTFail("An earlier sync must not overwrite the receipt")
        } catch { XCTAssertEqual(error as? BeanIssue, .invalidTransition) }

        let active = F.item(bucket: .active, title: "已确认日期", at: next)
        for _ in 0..<2 {
            let applied = try await store.applyUpdatedItem(active, now: next)
            XCTAssertEqual(applied?.home?.decisionItems, [])
            XCTAssertEqual(applied?.home?.activeItems, [active, F.item("cm:other")])
        }
        // No inferred closure state, even if the action is complete.
        let done = F.item(bucket: .completed, stages: .init(closureState: .none), at: next)
        let response = try await perform(client(receipt(done)))
        let final = try await store.applyUpdatedItem(XCTUnwrap(response.item), now: next)
        XCTAssertEqual(final?.items.last, done)
        XCTAssertEqual(final?.home?.decisionItems, [])
        XCTAssertEqual(final?.home?.activeItems, [F.item("cm:other")])
        let reopened = try LocalCacheStore(directory: root, gatewayKey: F.key, now: next)
        let restored = try await reopened.snapshot(now: next)
        XCTAssertEqual(restored, final)
    }

    func testCacheRejectsPrivateLateOrUnrelatedItemsWithoutChangingDisk() async throws {
        let store = try LocalCacheStore(directory: cacheTestDirectory(), gatewayKey: F.key, now: F.now)
        let before = try await seed(store)
        let bytes = try Data(contentsOf: store.fileURL)
        for title in ["ou_private", "Drucker", "/private/test"] {
            do {
                try await store.applyUpdatedItem(F.item(title: title), now: F.now)
                XCTFail("Unsafe replacement")
            } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
        }
        for row in [F.item(at: F.now.addingTimeInterval(-1)), F.item("cm:unrelated")] {
            let state = try await store.applyUpdatedItem(row, now: F.now)
            XCTAssertEqual(state, before)
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
    }

    func testCacheCannotImportLateSuccessOrConflictFromAnotherGatewayEvenForSameRef() async throws {
        let store = try LocalCacheStore(directory: cacheTestDirectory(), gatewayKey: F.key, now: F.now)
        _ = try await seed(store)
        let row = F.item(title: "之前的连接")
        let action = try await perform(client(receipt(row)))
        var delayed = [try XCTUnwrap(action.item)]
        do {
            _ = try await perform(client(conflict(row), status: 409))
            XCTFail("Expected conflict")
        } catch MobileAPIError.conflict(_, let latest) {
            delayed.append(try XCTUnwrap(latest))
        }
        try await store.bind(gatewayKey: "https://other.example|new-device")
        _ = try await seed(store, main: F.item(title: "新的连接"))
        let bytes = try Data(contentsOf: store.fileURL)
        for stale in delayed {
            do {
                try await store.applyUpdatedItem(stale, now: F.now)
                XCTFail("Reused itemRef across gateways")
            } catch { XCTAssertEqual(error as? BeanIssue, .pairingChanged) }
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
        try await store.bind(gatewayKey: nil)
        let unbound = try await store.applyUpdatedItem(delayed[0], now: F.now)
        XCTAssertNil(unbound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testHomeOnlyAndListOnlyCachesKeepUnknownCountsAndRetention() async throws {
        let store = try LocalCacheStore(directory: cacheTestDirectory(), gatewayKey: F.key, now: F.now)
        let initial = try await store.snapshot(now: F.now)
        var state = try XCTUnwrap(initial)
        var home = F.home(items: [F.item()], status: F.partial)
        home.respectCoverage()
        state.home = home
        try await store.commit(state, now: F.now)
        let parked = F.item(bucket: .parked)
        let result = try await store.applyUpdatedItem(parked, now: F.now)
        state = try XCTUnwrap(result)
        XCTAssertEqual(state.items, [parked])
        XCTAssertEqual(state.home?.activeItems, [])
        XCTAssertNil(state.home?.counts.active)
        XCTAssertNil(state.cursor)
        state.home = nil
        try await store.commit(state, now: F.now)
        let ignored = F.item(bucket: .ignored)
        let list = try await store.applyUpdatedItem(ignored, now: F.now)
        XCTAssertEqual(list?.items, [ignored])
        XCTAssertNil(list?.home)
        let expired = try await store.applyUpdatedItem(F.item(), now: F.now.addingTimeInterval(31 * 86400))
        XCTAssertEqual(expired?.items, [])
        XCTAssertNil(expired?.cachedAt)
    }

    func testReceiptEndpointUsesExpectedTimeoutsAndDecodesSuccessAndConflicts() async throws {
        let receiptKey = self.key
        let base = MobileAPIV2(pairing: try pairing())
        XCTAssertEqual(try base.request(.home).timeoutInterval, 10)
        XCTAssertEqual(try base.request(.receipt(idempotencyKey: receiptKey)).timeoutInterval, 10)
        XCTAssertEqual(try base.request(.itemAction(itemRef: F.ref, try action(.complete, on: item()))).timeoutInterval, 20)
        XCTAssertEqual(try base.request(.dispatch(.init(text: "核对合同", idempotencyKey: receiptKey))).timeoutInterval, 60)
        XCTAssertEqual(try base.request(.promoteCommand(commandId: F.id, .init(idempotencyKey: receiptKey))).timeoutInterval, 60)

        let dispatchBody = Data("""
        {"ok":true,"duplicate":true,"outcome":"candidate_card_sent","riskLevel":"R2","reply":null,
         "finalizationId":"f9","reviewPackageId":"rp9","publishStatus":"sent","message":"确认卡已发到飞书"}
        """.utf8)
        let replayAPI = MobileAPIV2(pairing: try pairing()) { req in
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.url?.absoluteString, F.address + "/v2/receipts/" + receiptKey)
            return (dispatchBody, 200)
        }
        let replay = try await replayAPI.dispatchReceipt(receiptKey)
        XCTAssertEqual(replay.outcome, .candidateCardSent)
        XCTAssertEqual(replay.finalizationId, "f9")

        let row = F.item(bucket: .completed)
        let actionBody = try receipt(row, duplicate: true)
        let actionReplayAPI = MobileAPIV2(pairing: try pairing()) { req in
            XCTAssertEqual(req.httpMethod, "GET")
            return (actionBody, 200)
        }
        let actionReplay = try await actionReplayAPI.actionReceipt(receiptKey)
        XCTAssertEqual(actionReplay.item?.responseGatewayKey, F.key)

        for code in ["ACTION_OUTCOME_UNKNOWN", "ACTION_IN_PROGRESS"] {
            let api = MobileAPIV2(pairing: try pairing()) { _ in
                (Data(#"{"ok":false,"error":"\#(code)","item":null}"#.utf8), 409)
            }
            do {
                _ = try await api.dispatchReceipt(receiptKey)
                XCTFail("Expected conflict for \(code)")
            } catch {
                XCTAssertEqual(error as? MobileAPIError, .conflict(code: code, item: nil))
            }
        }

        let missingAPI = MobileAPIV2(pairing: try pairing()) { _ in
            (Data(#"{"ok":false,"error":"RECEIPT_NOT_FOUND"}"#.utf8), 404)
        }
        do {
            _ = try await missingAPI.dispatchReceipt(receiptKey)
            XCTFail("Expected 404 for unknown receipt")
        } catch {
            XCTAssertEqual(error as? MobileAPIError, .http(status: 404, code: "RECEIPT_NOT_FOUND"))
        }
    }

    func testPairingOperationGateCurrentTokenInvalidatesPreviousGeneration() {
        let gate = PairingOperationGate()
        let initial = gate.currentToken
        XCTAssertTrue(gate.isCurrent(initial))
        let next = gate.begin()
        XCTAssertEqual(gate.currentToken, next)
        XCTAssertFalse(gate.isCurrent(initial))
        XCTAssertTrue(gate.isCurrent(next))
    }

    func testCacheRejectsVersionRegressionAndAcceptsStrictlyNewerTrackingVersionAtSameTimestamp() async throws {
        func makeRow(bucket: ItemBucket, tracking: Int?, viewRevision: String) -> UnifiedItem {
            UnifiedItem(
                itemRef: F.ref, kind: .commitment, bucket: bucket, title: "跟进样品", summary: nil, origin: .bean,
                nextActor: .frank, counterparty: nil, dueText: nil, overdue: false, needsAttention: false,
                statusStages: .init(workState: .ready), progressStage: 2, progressLabel: "推进中",
                versions: .init(businessVersion: 12, trackingVersion: tracking, contentVersion: 73, viewRevision: viewRevision),
                allowedActions: ["park", "complete"], linkedCommandIds: [], authority: .frank, syncState: .synced,
                updatedAt: F.time(F.now)
            )
        }
        let store = try LocalCacheStore(directory: cacheTestDirectory(), gatewayKey: F.key, now: F.now)
        let base = makeRow(bucket: .active, tracking: 6, viewRevision: "rev-6")
        let before = try await seed(store, main: base)
        let bytesBefore = try Data(contentsOf: store.fileURL)

        // Older trackingVersion (5 < 6) at the same timestamp must be ignored.
        let olderTracking = makeRow(bucket: .parked, tracking: 5, viewRevision: "rev-5")
        let afterOlder = try await store.applyUpdatedItem(olderTracking, now: F.now)
        XCTAssertEqual(afterOlder, before)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytesBefore)

        // Dropped version column (non-nil -> nil) must be ignored.
        let droppedTracking = makeRow(bucket: .active, tracking: nil, viewRevision: "rev-nil")
        let afterDropped = try await store.applyUpdatedItem(droppedTracking, now: F.now)
        XCTAssertEqual(afterDropped, before)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytesBefore)

        // Ambiguous same-timestamp different viewRevision without any version increase must be ignored.
        let ambiguous = makeRow(bucket: .parked, tracking: 6, viewRevision: "rev-ambiguous")
        let afterAmbiguous = try await store.applyUpdatedItem(ambiguous, now: F.now)
        XCTAssertEqual(afterAmbiguous, before)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytesBefore)

        // Strictly newer trackingVersion (7 > 6) at the same timestamp must be accepted.
        let newerTracking = makeRow(bucket: .parked, tracking: 7, viewRevision: "rev-7")
        let updated = try await store.applyUpdatedItem(newerTracking, now: F.now)
        XCTAssertEqual(updated?.items.first(where: { $0.itemRef == F.ref }), newerTracking)
        XCTAssertEqual(updated?.home?.activeItems.contains(where: { $0.itemRef == F.ref }), false)
    }
}
