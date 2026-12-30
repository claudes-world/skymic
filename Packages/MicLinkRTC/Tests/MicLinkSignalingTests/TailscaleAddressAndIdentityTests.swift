// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicLinkSignaling
import XCTest

final class TailscaleAddressAndIdentityTests: XCTestCase {
    func testCanonicalIPv4AndTailscaleRangeValidation() {
        // Valid 100.64.0.0/10 addresses
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4("100.64.0.0"))
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4("100.64.0.1"))
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4("100.64.10.1"))
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4("100.64.20.1"))
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4("100.127.255.255"))

        // Out-of-range valid IPv4s
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.63.255.255"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.128.0.0"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("127.0.0.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("192.0.2.16"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("10.0.0.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("0.0.0.0"))

        // Non-canonical / malformed / IPv6 / scoped strings
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("0100.64.10.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.064.10.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10.00"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10.1%utun4"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4(" 100.64.10.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10.1 "))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10.256"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("100.64.10.1.1"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("fd7a:115c:a1e0::10"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4("localhost"))
        XCTAssertFalse(TailscaleAddress.isTailscaleIPv4(""))
    }

    func testTailscaleInterfaceNameValidation() {
        XCTAssertTrue(TailscaleAddress.isTailscaleInterfaceName("utun0"))
        XCTAssertTrue(TailscaleAddress.isTailscaleInterfaceName("utun4"))
        XCTAssertTrue(TailscaleAddress.isTailscaleInterfaceName("utun12"))
        XCTAssertFalse(TailscaleAddress.isTailscaleInterfaceName("utun"))
        XCTAssertFalse(TailscaleAddress.isTailscaleInterfaceName("utun4a"))
        XCTAssertFalse(TailscaleAddress.isTailscaleInterfaceName("en0"))
        XCTAssertFalse(TailscaleAddress.isTailscaleInterfaceName("lo0"))
    }

    func testStatusParserRunningWithPeers() throws {
        let json = """
        {
          "BackendState": "Running",
          "Self": {
            "TailscaleIPs": ["100.64.10.1", "fd7a:115c:a1e0::10"]
          },
          "Peer": {
            "nodekey:aaa": {
              "TailscaleIPs": ["100.64.20.1", "fd7a:115c:a1e0::20"]
            },
            "nodekey:bbb": {
              "TailscaleIPs": ["100.64.40.1", "192.168.1.5"]
            }
          }
        }
        """.data(using: .utf8)!

        let identity = try TailscaleStatusParser.parse(json)
        XCTAssertEqual(identity.selfAddress, "100.64.10.1")
        // Only canonical Tailscale IPv4 peer addresses included (no IPv6, no LAN, no Self).
        XCTAssertEqual(identity.peerAddresses, Set(["100.64.20.1", "100.64.40.1"]))
    }

    func testStatusParserFailsClosedWhenNotRunningOrMissingSelfIPv4() {
        let stopped = #"{"BackendState":"Stopped","Self":{"TailscaleIPs":["100.64.10.1"]}}"#.data(using: .utf8)!
        XCTAssertThrowsError(try TailscaleStatusParser.parse(stopped)) { error in
            XCTAssertEqual(error as? TailscaleIdentityError, .notRunning("Stopped"))
        }

        let ipv6Only = #"{"BackendState":"Running","Self":{"TailscaleIPs":["fd7a:115c:a1e0::1"]}}"#.data(using: .utf8)!
        XCTAssertThrowsError(try TailscaleStatusParser.parse(ipv6Only)) { error in
            XCTAssertEqual(error as? TailscaleIdentityError, .missingSelfIPv4)
        }

        let malformed = Data("{not-json".utf8)
        XCTAssertThrowsError(try TailscaleStatusParser.parse(malformed)) { error in
            XCTAssertEqual(error as? TailscaleIdentityError, .invalidJSON)
        }
    }

    func testFrameBoundsAndSecretRedaction() throws {
        // Max valid payload: 1 byte type + 65,535 bytes body = 65,536 bytes total
        let maxFrame = WireFrame(type: .offer, body: Data(count: Timing.maxFrameLength - 1))
        let wire = try FrameCodec.encode(maxFrame)
        XCTAssertEqual(wire.count, 4 + Timing.maxFrameLength)
        XCTAssertEqual(Array(wire.prefix(4)), [0x00, 0x01, 0x00, 0x00]) // 65536 big-endian

        // Max + 1 rejected by FrameCodec.encode
        let oversized = WireFrame(type: .offer, body: Data(count: Timing.maxFrameLength))
        XCTAssertThrowsError(try FrameCodec.encode(oversized))

        // Descriptions must never leak tags, keys, codes, or SDP.
        let secretSDP = Data("v=0\r\na=fingerprint:sha-256 SECRET_TAG_XYZ\r\n".utf8)
        let frame = WireFrame(type: .offer, body: secretSDP)
        XCTAssertFalse(frame.description.contains("SECRET_TAG_XYZ"))
        XCTAssertFalse(frame.debugDescription.contains("SECRET_TAG_XYZ"))

        let verified = VerifiedOffer(
            peer: DeviceID(bytes: Array(0...15))!,
            revision: UUID(),
            session: UUID(),
            sdp: secretSDP
        )
        XCTAssertFalse(verified.description.contains("SECRET_TAG_XYZ"))
        XCTAssertFalse(verified.debugDescription.contains("SECRET_TAG_XYZ"))
    }

    #if os(macOS)
    func testLiveMacTailscaleCLIAndInterfaceMatch() async throws {
        let cli = TailscaleCLIIdentityProvider()
        let identity = try await cli.currentIdentity()
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4(identity.selfAddress))
        XCTAssertFalse(identity.peerAddresses.isEmpty)

        let ifaceProvider = SystemLocalInterfaceProvider()
        let iface = ifaceProvider.tailscaleInterface(forIPv4: identity.selfAddress)
        XCTAssertNotNil(iface, "Expected active utun interface owning \(identity.selfAddress)")
        XCTAssertNotEqual(iface?.index ?? 0, 0)
        XCTAssertTrue(TailscaleAddress.isTailscaleInterfaceName(iface?.name ?? ""))
    }
    #endif
}
