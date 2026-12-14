import Foundation
import XCTest
@testable import FrankBeanCore

final class SigningTests: XCTestCase {
    func testCrossPlatformGoldenVector() {
        let deviceSecret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let body = Data("OggS-test-payload".utf8)
        let bodySha256 = HMACSigner.sha256(body)
        XCTAssertEqual(bodySha256, "06dd43d08b8cecc97a00d99290fbc8c18e2632df12d6c979af64bf863bb484f0")
        let signature = HMACSigner.signature(
            method: "PUT", path: "/v1/commands/11111111-2222-4333-8444-555555555555/audio",
            timestamp: "1797214000000", nonce: "nonce-1234567890abcdef", deviceId: "iphone-noah-15",
            bodySha256: bodySha256, deviceSecret: deviceSecret)
        XCTAssertEqual(signature, "3c419ae66a9495a59f4189a1a431a8c1b4548b9ccbb0afae77164c65920b3b31")
        let withQuery = HMACSigner.signature(
            method: "put", path: "/v1/commands/11111111-2222-4333-8444-555555555555/audio?retry=1",
            timestamp: "1797214000000", nonce: "nonce-1234567890abcdef", deviceId: "iphone-noah-15",
            bodySha256: bodySha256, deviceSecret: deviceSecret)
        XCTAssertEqual(withQuery, signature)
    }
}
