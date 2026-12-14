import Foundation
import XCTest
@testable import FrankBeanCore

@MainActor
final class V2SigningTests: XCTestCase {
    private typealias F = V2Fixtures
    private let nonce = "nonce-v2-golden-0001"

    private func pairing(_ address: String = F.address) throws -> Pairing {
        try Pairing(address: address, deviceId: F.device, deviceSecret: F.secret)
    }

    func testGoldenSignatureAndActualPrefixedRequest() throws {
        let expected = "3f4903619c7c837c46f764cfe4dc6318e6b351744c74bca94964865b4117b57a"
        let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        XCTAssertEqual(HMACSigner.v2Signature(method: "get", pathWithSortedQuery: "/v2/home",
                                             timestamp: "1797220000000", nonce: nonce, deviceId: F.device,
                                             bodySha256: empty, deviceSecret: F.secret), expected)
        for base in [F.address, F.address + "/", "https://bridge.example/", "http://127.0.0.1:3196"] {
            let client = MobileAPIV2(pairing: try pairing(base))
            let request = try client.request(.home, now: F.now, nonce: nonce)
            XCTAssertEqual(request.url?.absoluteString, (base.hasSuffix("/") ? String(base.dropLast()) : base) + "/v2/home")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
            let fields = ["Sig-Version": "v2", "Device-Id": F.device, "Timestamp": "1797220000000",
                          "Nonce": nonce, "Body-Sha256": empty, "Signature": expected]
            for (key, value) in fields {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bean-" + key), value)
            }
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
    }

    func testRepeatedQueryKeysSortBeforeRFC3986Encoding() throws {
        let query: [URLQueryItem] = [.init(name: "豆", value: "1"), .init(name: "a", value: "~"),
                                     .init(name: "a", value: " +/%?&=!*'()"), .init(name: "z", value: "豆"),
                                     .init(name: "a", value: nil)]
        let expected = "a=&a=%20%2B%2F%25%3F%26%3D%21%2A%27%28%29&a=~&z=%E8%B1%86&%E8%B1%86=1"
        XCTAssertEqual(HMACSigner.v2SortedQuery(query), expected)
        let request = try MobileAPIV2(pairing: pairing()).request(.home, query: query, now: F.now, nonce: nonce)
        XCTAssertEqual(request.url?.absoluteString, F.address + "/v2/home?" + expected)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bean-Signature"),
                       "91b2e8170894bcbd4fe3c83d4d2c112af9ae21f36045fbcc19e86527c7fae1b9")
    }

    func testPostSignsExactWireBodyAndLimitsBytes() throws {
        let client = MobileAPIV2(pairing: try pairing())
        let req = try client.request(.sync(.init(cursor: "1042")), now: F.now, nonce: nonce)
        XCTAssertEqual(req.url?.path, "/bean/v2/sync")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let bytes = try XCTUnwrap(req.httpBody)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self),
                       #"{"collections":["items","commands"],"cursor":"1042","limit":100}"#)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Bean-Body-Sha256"), HMACSigner.sha256(bytes))
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Bean-Signature"),
                       "dbd49092d786d87966f898ce7f87dbe21675ee1069d94aca1e0a8e037557e631")
        let size = try XCTUnwrap(client.request(.searchItems(.init())).httpBody).count
        let exact = String(repeating: "a", count: 256 * 1024 - size)
        XCTAssertEqual(try client.request(.searchItems(.init(query: exact))).httpBody?.count, 256 * 1024)
        XCTAssertThrowsError(try client.request(.searchItems(.init(query: exact + "豆")))) {
            XCTAssertEqual($0 as? BeanIssue, .tooLarge)
        }
        XCTAssertThrowsError(try client.request(.home, now: .distantPast))
        XCTAssertThrowsError(try client.request(.home, nonce: "nonce_invalid_00000"))
        for ref in ["", ".", "..", "a/b", "a?b", "a#b", "%2F"] {
            XCTAssertThrowsError(try client.request(.item(ref)))
            XCTAssertThrowsError(try client.request(.command(ref)))
        }
    }

    func testExchangeHasNoSignatureAndReusesAddressAndGrantValidation() async throws {
        let ticket = PairingExchangeRequest(ticket: String(repeating: "a", count: 64), deviceName: "测试手机")
        for address in ["http://example.com", "https://x:pw@bridge.example", F.address + "?a=1",
                        F.address + "#fragment", F.address + "/path"] {
            XCTAssertThrowsError(try MobileAPIV2.exchangeRequest(address: address, request: ticket))
        }
        let grant = try await MobileAPIV2.exchangePairing(address: F.address, request: ticket) { req in
            XCTAssertEqual(req.url?.absoluteString, F.address + "/v2/pairing/exchange")
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertFalse(req.allHTTPHeaderFields?.keys.contains { $0.lowercased().hasPrefix("x-bean-") } == true)
            XCTAssertEqual(try JSONDecoder().decode(PairingExchangeRequest.self, from: XCTUnwrap(req.httpBody)), ticket)
            return (Data("""
              {"ok":true,"deviceId":"\(F.device)","deviceSecret":"\(F.secret)",
               "scopes":["read_work","dispatch_voice"],"issuedAt":"2026-12-14T00:00:00.000Z"}
              """.utf8), 200)
        }
        XCTAssertEqual(try grant.pairing(address: F.address).gatewayKey, F.key)
        for (status, code) in [(401, "PAIRING_TICKET_INVALID"), (410, "PAIRING_TICKET_EXPIRED"),
                               (409, "PAIRING_TICKET_USED")] {
            do {
                _ = try await MobileAPIV2.exchangePairing(address: F.address, request: ticket) { _ in
                    (Data(#"{"error":"\#(code)"}"#.utf8), status)
                }
                XCTFail("Expected ticket rejection")
            } catch {
                XCTAssertEqual(error as? MobileAPIError, .http(status: status, code: code))
            }
        }
        do {
            _ = try await MobileAPIV2.exchangePairing(address: F.address, request: ticket) { _ in
                (Data(#"{"ok":true,"deviceId":"ios-123","deviceSecret":"invalid","scopes":[],"issuedAt":"now"}"#.utf8), 200)
            }
            XCTFail("Expected invalid device secret")
        } catch { XCTAssertEqual(error as? BeanIssue, .pairing) }
    }

    func testFrozenRoutesDecodeAndPreserveUnknownCountsAndVersionColumns() async throws {
        let client = MobileAPIV2(pairing: try pairing()) { req in
            let target = try XCTUnwrap(req.url).path
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-Bean-Sig-Version"), "v2")
            let source = #"{"commitments":"unavailable","works":"fresh","escalations":"fresh","approvals":"fresh","commands":"fresh"}"#
            let item = """
            {"itemRef":"\(F.ref)","kind":"commitment","bucket":"decision","title":"交付日期","summary":"等待你拍板",
             "origin":"bean","nextActor":"owner","counterparty":"林晨","dueText":"今天到期","overdue":false,
             "needsAttention":true,"statusStages":{"audioState":"received","workState":"ready",
             "deliveryState":"succeeded","closureState":"needs_decision"},"progressStage":3,"progressLabel":"等你拍板",
             "versions":{"businessVersion":12,"trackingVersion":4,"contentVersion":null,"viewRevision":"rev"},
             "allowedActions":["open_feishu"],"linkedCommandIds":["\(F.id)"],"authority":"frank",
             "syncState":"synced","updatedAt":"2026-12-14T00:00:00.000Z"}
            """
            let voice = """
            {"commandId":"\(F.id)","mode":"command","status":"completed","riskLevel":"R1","durationMs":8420,
             "recordedAt":"\(F.time())","createdAt":"\(F.time())","updatedAt":"\(F.time())",
             "transcriptPreview":"交付","transcriptFull":null,"replyPreview":"收到","errorCode":null,
             "audioAvailable":true,"linkedItemRefs":["\(F.ref)"]}
            """
            let json: String
            switch (req.httpMethod, target) {
            case ("GET", "/bean/v2/capabilities"):
                json = """
                {"ok":true,"service":"frank-bean-bridge","apiVersion":"v2","adapter":"voice_bridge",
                 "deviceId":"\(F.device)","scopes":["read_work","dispatch_voice"],"features":{"unifiedRead":true,
                 "taskActions":false,"quickDispatch":false,"desktopFeed":true},"serverTime":"\(F.time())"}
                """
            case ("GET", "/bean/v2/home"):
                json = """
                {"ok":true,"checkedAt":"\(F.time())","cursor":"1042","counts":{"decision":null,"active":null,
                 "waiting":null,"parked":null,"completed":null,"needsCheckCommands":0},"recentCommands":[\(voice)],
                 "decisionItems":[],"activeItems":[],"approvalSummary":{"available":true,"pendingCount":1,
                 "todayAutoCount":2,"items":[]},"sourceStatus":\(source),"warnings":[]}
                """
            case ("POST", "/bean/v2/sync"):
                json = """
                {"ok":true,"nextCursor":"1045","cursorResetRequired":false,"hasMore":false,"changes":[
                 {"seq":1043,"collection":"items","ref":"\(F.ref)","eventType":"upsert","item":\(item)}],
                 "removedRefs":[],"sourceStatus":\(source),"checkedAt":"\(F.time())"}
                """
            case ("POST", "/bean/v2/items/search"):
                XCTAssertEqual(String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self),
                               #"{"bucket":"decision","limit":50,"offset":0,"origin":"bean","query":"日期"}"#)
                json = """
                {"ok":true,"items":[\(item)],"total":27,"hasMore":false,"sourceStatus":{},"checkedAt":"\(F.time())"}
                """
            case ("GET", "/bean/v2/items/" + F.ref):
                json = """
                {"ok":true,"item":\(item),"goal":"工作目标","latestReply":"收到","milestones":[
                 {"id":"m1","at":"\(F.time())","actor":"Frank","badge":"进展更新","title":"已联系负责人",
                 "detail":"跟进中","state":"done"}],"linkedCommands":[\(voice)],"linkedEscalation":null,
                 "peerFollowup":null,"warnings":[]}
                """
            case ("POST", "/bean/v2/commands/search"):
                XCTAssertEqual(String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self),
                               #"{"filter":"needs_check","limit":50,"mode":"note","offset":0,"query":""}"#)
                json = #"{"ok":true,"commands":[\#(voice)],"total":12,"hasMore":false}"#
            case ("GET", "/bean/v2/commands/" + F.id):
                let detail = voice.replacingOccurrences(of: #""transcriptFull":null"#, with: #""transcriptFull":"正文""#)
                json = #"{"ok":true,"command":\#(detail),"linkedItems":[\#(item)]}"#
            default: throw BeanIssue.invalidTransition
            }
            return (Data(json.utf8), 200)
        }
        let caps = try await client.capabilities()
        XCTAssertTrue(caps.features.unifiedRead)
        XCTAssertFalse(caps.features.taskActions)
        let home = try await client.home()
        XCTAssertNil(home.counts.decision)
        XCTAssertEqual(home.counts.needsCheckCommands, 0)
        XCTAssertEqual(home.sourceStatus, F.partial)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(home.counts)) as? [String: Any]
        XCTAssertTrue(encoded?["decision"] is NSNull)
        let page = try await client.sync(.init())
        let search = try await client.searchItems(.init(bucket: .decision, origin: .bean, query: "日期"))
        XCTAssertEqual(search.sourceStatus.works, .unavailable)
        let detail = try await client.itemDetail(F.ref)
        XCTAssertEqual(detail.item, page.changes.first?.item)
        XCTAssertEqual(detail.item, search.items.first)
        XCTAssertEqual(detail.item.versions.businessVersion, 12)
        XCTAssertEqual(detail.item.versions.trackingVersion, 4)
        XCTAssertNil(detail.item.versions.contentVersion)
        XCTAssertEqual(detail.item.versions.viewRevision, "rev")
        XCTAssertEqual(detail.item.statusStages.closureState, .needsDecision)
        XCTAssertEqual(detail.milestones.first?.title, "已联系负责人")
        let commands = try await client.searchCommands(.init(mode: .note, filter: .needsCheck))
        XCTAssertNil(commands.commands.first?.transcriptFull)
        let command = try await client.commandDetail(F.id)
        XCTAssertEqual(command.command.transcriptFull, "正文")
        XCTAssertEqual(command.linkedItems, [detail.item])
    }

    func testCommandSyncPayloadsAndExplicitNullsRoundTrip() throws {
        let command = F.command()
        let bytes = try JSONEncoder().encode(command)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertTrue(json["transcriptFull"] is NSNull)
        XCTAssertTrue(json["errorCode"] is NSNull)
        let versions = try JSONEncoder().encode(F.item().versions)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: versions) as? [String: Any])
        XCTAssertTrue(fields["contentVersion"] is NSNull)
        for key in ["item", "command"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "seq": 7, "collection": "commands", "ref": F.id, "eventType": "upsert", key: json
            ] as [String: Any])
            let change = try JSONDecoder().decode(SyncChange.self, from: data)
            XCTAssertEqual(change.command, command)
            XCTAssertNil(change.item)
            XCTAssertEqual(try JSONDecoder().decode(SyncChange.self, from: JSONEncoder().encode(change)), change)
        }
        let removal = Data(#"{"seq":8,"collection":"commands","ref":"c","eventType":"remove"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SyncChange.self, from: removal).eventType, .remove)
        let deletion = Data(#"{"seq":9,"collection":"items","ref":"cm:a","eventType":"delete"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SyncChange.self, from: deletion).eventType, .remove)
        let approvalWire = Data(#"{"available":true,"pendingCount":1,"todayAutoCount":2,"items":[{"title":"差旅报销"}]}"#.utf8)
        let decodedApproval = try JSONDecoder().decode(ApprovalSummary.self, from: approvalWire)
        XCTAssertEqual(decodedApproval.items.first?.title, "差旅报销")
        let undatedMilestone = Data(#"{"id":"m2","at":null,"actor":"Frank","badge":"计划","title":"待确认","detail":null,"state":"upcoming"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ItemMilestone.self, from: undatedMilestone).at)
        let invalid = Data(#"{"audioState":"received","workState":"ready","deliveryState":"succeeded","closureState":"completed"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(StatusStages.self, from: invalid))
        XCTAssertThrowsError(try JSONDecoder().decode(SourceStatus.self, from: Data(#"{"works":"missing"}"#.utf8)))
    }

    func testRejectsMalformedResponsesWrongReferencesAndPrivateContent() async throws {
        let valid = try JSONEncoder().encode(CommandDetailResponse(ok: true, command: F.command(), linkedItems: []))
        for (bytes, status) in [(Data("{}".utf8), 200), (Data(#"{"ok":false}"#.utf8), 200),
                                (valid, 302), (valid, 200)] {
            let client = MobileAPIV2(pairing: try pairing()) { _ in (bytes, status) }
            do {
                _ = try await client.commandDetail("different")
                XCTFail("Expected rejection")
            } catch where status == 302 {
                XCTAssertEqual(error as? MobileAPIError, .http(status: 302, code: nil))
            } catch { XCTAssertEqual(error as? BeanIssue, .invalidReceipt) }
        }
        for text in ["ou_test", "oc_test", "om_test", "cli_test", "Bearer fake", "sk-test", "ghp_test",
                     F.secret, "transportSecret", "voiceBridgeSecret", "/Users/test", "/private/test", "file://test",
                     "Drucker", "Buffett", "Linus", "Clara", "Orson", "负责搭档", "approval_tokens", "formDetail"] {
            let body = try JSONEncoder().encode(CommandDetailResponse(ok: true, command: F.command(full: text), linkedItems: []))
            let client = MobileAPIV2(pairing: try pairing()) { _ in (body, 200) }
            do {
                _ = try await client.commandDetail(F.id)
                XCTFail("Expected private content rejection")
            } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
        }
    }
}
