// SPDX-License-Identifier: MIT

import XCTest
import MicLinkCore
@testable import MicLinkRTC

final class SDPProcessorTests: XCTestCase {
    private let sampleFingerprint = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

    private func makeRawGatheredOffer(
        originIP: String = "192.168.1.44",
        audioPort: Int = 55111,
        audioConnIP: String = "192.168.1.44",
        candidates: [String] = [
            "a=candidate:1 1 udp 2122260223 192.168.1.44 55111 typ host generation 0 network-id 1",
            "a=candidate:2 1 udp 2122194687 100.64.10.1 55222 typ host generation 0 ufrag abcd network-id 2",
            "a=candidate:3 1 udp 2122129151 fd7a:115c:a1e0::1 55333 typ host generation 0",
            "a=candidate:4 1 tcp 1518280447 100.64.10.1 9 typ host tcptype active generation 0",
            "a=candidate:5 1 udp 1686052607 100.64.10.1 55444 typ srflx raddr 10.0.0.1 rport 1234",
            "a=candidate:6 1 udp 2122200000 some-host.local 55555 typ host generation 0",
            "a=candidate:7 2 udp 2122194686 100.64.10.1 55223 typ host generation 0",
        ],
        audioDirection: String = "a=sendonly",
        includeBundle: Bool = true,
        includeRTCPMux: Bool = true,
        fingerprintLine: String? = nil,
        extraAudioLines: [String] = ["a=rtcp:9 IN IP4 0.0.0.0", "a=altc:1:IP4:192.168.1.44:55111"]
    ) -> String {
        let fp = fingerprintLine ?? "a=fingerprint:sha-256 \(sampleFingerprint)"
        var lines: [String] = [
            "v=0",
            "o=- 123456789 2 IN IP4 \(originIP)",
            "s=-",
            "t=0 0",
        ]
        if includeBundle {
            lines.append("a=group:BUNDLE 0 1")
        }
        lines.append(contentsOf: [
            "m=audio \(audioPort) UDP/TLS/RTP/SAVPF 111",
            "c=IN IP4 \(audioConnIP)",
            "a=mid:0",
            "a=ice-ufrag:abcd",
            "a=ice-pwd:0123456789abcdef01234567",
            fp,
            "a=setup:actpass",
            audioDirection,
            "a=rtpmap:111 opus/48000/2",
            "a=fmtp:111 minptime=10;useinbandfec=1",
        ])
        if includeRTCPMux {
            lines.append("a=rtcp-mux")
        }
        lines.append(contentsOf: extraAudioLines)
        lines.append(contentsOf: candidates)
        lines.append(contentsOf: [
            "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
            "c=IN IP4 0.0.0.0",
            "a=mid:1",
            "a=ice-ufrag:abcd",
            "a=ice-pwd:0123456789abcdef01234567",
            fp,
            "a=setup:actpass",
            "a=sctp-port:5000",
        ])
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    func testFilterLocalSDPRetainsOnlyBoundaryUDPHostAndAlignsDestinations() throws {
        let raw = makeRawGatheredOffer()
        let validated = try SDPProcessor.filterLocalSDP(
            raw,
            role: .offer,
            expectedLocalAddress: "100.64.10.1",
            opus: .production
        )

        XCTAssertEqual(validated.sha256Fingerprint, sampleFingerprint)
        XCTAssertEqual(validated.candidatePorts, [55222])
        XCTAssertEqual(validated.audioMid, "0")
        XCTAssertEqual(validated.dataMid, "1")
        XCTAssertEqual(validated.opusPayloadType, 111)

        // Verify foreign IP, IPv6, TCP, srflx, .local, component 2, a=rtcp:, a=altc:, network-id are ALL gone.
        XCTAssertFalse(validated.sdp.contains("192.168.1.44"))
        XCTAssertFalse(validated.sdp.contains("fd7a:"))
        XCTAssertFalse(validated.sdp.contains("some-host.local"))
        XCTAssertFalse(validated.sdp.contains(" srflx "))
        XCTAssertFalse(validated.sdp.contains(" tcp "))
        XCTAssertFalse(validated.sdp.contains("55223"))
        XCTAssertFalse(validated.sdp.contains("a=rtcp:"))
        XCTAssertFalse(validated.sdp.contains("a=altc:"))
        XCTAssertFalse(validated.sdp.contains("network-id"))
        XCTAssertFalse(validated.sdp.contains("0.0.0.0"))

        // Verify aligned destinations and Opus settings.
        XCTAssertTrue(validated.sdp.contains("m=audio 55222 UDP/TLS/RTP/SAVPF 111"))
        XCTAssertTrue(validated.sdp.contains("m=application 55222 UDP/DTLS/SCTP webrtc-datachannel"))
        XCTAssertTrue(validated.sdp.contains("c=IN IP4 100.64.10.1"))
        XCTAssertTrue(validated.sdp.contains("a=fmtp:111 minptime=10;useinbandfec=1;usedtx=0;stereo=0;sprop-stereo=0;maxaveragebitrate=32000"))
        XCTAssertTrue(validated.sdp.contains("a=ptime:20"))
        XCTAssertTrue(validated.sdp.contains("a=end-of-candidates"))
    }

    func testFilterLocalSDPFailsWithNoCandidateWhenBoundaryAddressMissing() {
        let raw = makeRawGatheredOffer(candidates: [
            "a=candidate:1 1 udp 2122260223 192.168.1.44 55111 typ host generation 0",
        ])
        XCTAssertThrowsError(try SDPProcessor.filterLocalSDP(
            raw,
            role: .offer,
            expectedLocalAddress: "100.64.10.1"
        )) { error in
            guard let sdpErr = error as? SDPError else {
                XCTFail("Expected SDPError, got \(error)")
                return
            }
            XCTAssertEqual(sdpErr, .missingCandidate(expectedAddress: "100.64.10.1"))
            XCTAssertEqual(sdpErr.signalFailure, .noCandidate)
        }
    }

    func testValidateRemoteSDPRejectsForeignCandidateAndBadDestinations() throws {
        let valid = try SDPProcessor.filterLocalSDP(
            makeRawGatheredOffer(),
            role: .offer,
            expectedLocalAddress: "100.64.10.1"
        )

        // 1. Valid SDP passes for matching remote IP.
        let reparsed = try SDPProcessor.validateRemoteSDP(
            valid.utf8Data,
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )
        XCTAssertEqual(reparsed.sha256Fingerprint, sampleFingerprint)

        // 2. Same SDP rejected for different expected remote IP (boundary violation).
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            valid.utf8Data,
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.20.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 3. Appending a foreign candidate fails with boundaryViolation.
        let withForeign = valid.sdp.replacingOccurrences(
            of: "a=end-of-candidates",
            with: "a=candidate:99 1 udp 12345 10.0.0.5 40000 typ host\r\na=end-of-candidates"
        )
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            Data(withForeign.utf8),
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 4. Unresolved mDNS (.local) candidate fails.
        let withMDNS = valid.sdp.replacingOccurrences(
            of: "a=end-of-candidates",
            with: "a=candidate:99 1 udp 12345 deadbeef.local 40000 typ host\r\na=end-of-candidates"
        )
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            Data(withMDNS.utf8),
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 5. Candidate with raddr/rport fails.
        let withRaddr = valid.sdp.replacingOccurrences(
            of: "typ host",
            with: "typ host raddr 10.0.0.1 rport 5000"
        )
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            Data(withRaddr.utf8),
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 6. Conflicting m= port fails.
        let badPort = valid.sdp.replacingOccurrences(
            of: "m=audio 55222 ",
            with: "m=audio 44444 "
        )
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            Data(badPort.utf8),
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 7. Non-SHA-256 fingerprint fails.
        let sha1 = valid.sdp.replacingOccurrences(of: "sha-256", with: "sha-1")
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            Data(sha1.utf8),
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .boundaryViolation)
        }

        // 8. Wrong role direction fails (offer validated as answer).
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            valid.utf8Data,
            expectedRole: .answer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual((error as? SDPError)?.signalFailure, .malformed)
        }

        // 9. Oversized SDP (> 65,485 bytes) fails.
        let oversized = Data(repeating: UInt8(ascii: "a"), count: Timing.maxSDPBytes + 1)
        XCTAssertThrowsError(try SDPProcessor.validateRemoteSDP(
            oversized,
            expectedRole: .offer,
            expectedRemoteAddress: "100.64.10.1"
        )) { error in
            XCTAssertEqual(error as? SDPError, .emptyOrOversized(Timing.maxSDPBytes + 1))
        }
    }

    func testStripRemoteCandidatesForTrickleRemovesCandidatesAndPreservesCryptoAndBundlePorts() throws {
        let valid = try SDPProcessor.filterLocalSDP(
            makeRawGatheredOffer(),
            role: .offer,
            expectedLocalAddress: "100.64.10.1"
        )
        XCTAssertEqual(valid.bundleCandidatePorts, [55222])

        let stripped = try SDPProcessor.stripRemoteCandidatesForTrickle(valid)
        XCTAssertFalse(stripped.contains("a=candidate:"))
        XCTAssertFalse(stripped.contains("a=end-of-candidates"))
        XCTAssertFalse(stripped.contains("100.64.10.1"))
        XCTAssertFalse(stripped.contains("55222"))
        XCTAssertTrue(stripped.contains("m=audio 9 UDP/TLS/RTP/SAVPF 111"))
        XCTAssertTrue(stripped.contains("m=application 9 UDP/DTLS/SCTP webrtc-datachannel"))
        XCTAssertTrue(stripped.contains("c=IN IP4 0.0.0.0"))
        // Crypto / ICE credentials / BUNDLE remain intact.
        XCTAssertTrue(stripped.contains("a=fingerprint:sha-256 \(sampleFingerprint)"))
        XCTAssertTrue(stripped.contains("a=ice-ufrag:abcd"))
        XCTAssertTrue(stripped.contains("a=ice-pwd:0123456789abcdef01234567"))
        XCTAssertTrue(stripped.contains("a=group:BUNDLE 0 1"))
    }

    func testSetPassiveDTLSRoleInLocalAnswerRewritesOnlyWhenOfferAllowsActpass() throws {
        let offerActpass = makeRawGatheredOffer()
        let rawAnswerActive = offerActpass
            .replacingOccurrences(of: "a=sendonly", with: "a=recvonly")
            .replacingOccurrences(of: "a=setup:actpass", with: "a=setup:active")

        let passiveAnswer = try SDPProcessor.setPassiveDTLSRoleInLocalAnswer(
            rawAnswerActive,
            remoteOfferSDP: offerActpass
        )
        XCTAssertFalse(passiveAnswer.contains("a=setup:active"))
        XCTAssertTrue(passiveAnswer.contains("a=setup:passive"))

        // If remote Offer explicitly requested `passive`, Answer MUST stay `active` (RFC 5763).
        let offerPassive = offerActpass.replacingOccurrences(of: "a=setup:actpass", with: "a=setup:passive")
        let keptActive = try SDPProcessor.setPassiveDTLSRoleInLocalAnswer(
            rawAnswerActive,
            remoteOfferSDP: offerPassive
        )
        XCTAssertTrue(keptActive.contains("a=setup:active"))
        XCTAssertFalse(keptActive.contains("a=setup:passive"))
    }
}
