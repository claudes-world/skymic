// SPDX-License-Identifier: MIT

import XCTest
import MicLinkCore
@testable import MicLinkRTC

final class MicLinkRTCTests: XCTestCase {
    func testIPv4CanonicalAndTailscaleValidation() {
        XCTAssertTrue(IPv4Address.isCanonical("100.64.10.1"))
        XCTAssertTrue(IPv4Address.isTailscaleCGNAT("100.64.10.1"))
        XCTAssertTrue(IPv4Address.isTailscaleCGNAT("100.64.0.1"))
        XCTAssertTrue(IPv4Address.isTailscaleCGNAT("100.127.255.254"))
        XCTAssertFalse(IPv4Address.isTailscaleCGNAT("100.63.255.255"))
        XCTAssertFalse(IPv4Address.isTailscaleCGNAT("100.128.0.0"))
        XCTAssertFalse(IPv4Address.isCanonical("01.2.3.4"))
        XCTAssertFalse(IPv4Address.isCanonical("100.64.10.256"))
        XCTAssertFalse(IPv4Address.isCanonical("abc.local"))
        XCTAssertFalse(IPv4Address.isCanonical("fd7a:115c:a1e0::1"))
    }
}
