// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class PairingCodeTests: XCTestCase {
    func testGenerationDisplayAndPasteRoundTrip() throws {
        let ep = try PairingEndpoint(host: "100.64.0.1", port: 47_611)
        let code = try PairingCode.generate()
        XCTAssertEqual(code.code12.count, 12)
        XCTAssertEqual(code.formatted.count, 14) // XXXX-XXXX-XXXX

        let payload = PairingPayload(endpoint: ep, code: code)
        let displayed = payload.displayString
        let parsed = try PairingPayload.parsePaste(displayed)
        XCTAssertEqual(parsed.endpoint, ep)
        XCTAssertEqual(parsed.code, code)

        // Redaction check: code never appears in description or debugDescription
        XCTAssertEqual(code.description, "PairingCode(redacted)")
        XCTAssertEqual(code.debugDescription, "PairingCode(redacted)")
        XCTAssertFalse(payload.description.contains(code.formatted))
        XCTAssertFalse(payload.debugDescription.contains(code.formatted))
    }

    func testEndpointTailnetIPv4AndPortBounds() throws {
        // Default port omitted -> 47611
        let omitted = try PairingEndpoint.parse("100.64.20.1")
        XCTAssertEqual(omitted.host, "100.64.20.1")
        XCTAssertEqual(omitted.port, Timing.defaultPort)

        // Min/max tailnet range 100.64.0.0/10 and port 1..65535
        XCTAssertEqual(try PairingEndpoint.parse("100.64.0.0:1").canonicalString, "100.64.0.0:1")
        XCTAssertEqual(try PairingEndpoint.parse("100.127.255.255:65535").canonicalString, "100.127.255.255:65535")

        // Rejected: non-tailnet, port 0, port 65536 (max+1), leading zeros, empty port, IPv6, whitespace
        let badEndpoints = [
            "",
            "100.63.255.255:47611",   // just below /10
            "100.128.0.0:47611",      // just above /10
            "192.168.1.1:47611",      // LAN
            "127.0.0.1:47611",        // loopback
            "10.0.0.1:47611",         // private
            "100.064.0.1:47611",      // leading zero octet
            "100.64.00.1:47611",      // leading zero octet
            "100.64.0.01:47611",      // leading zero octet
            "100.64.0.256:47611",     // octet > 255
            "100.64.0:47611",         // 3 octets
            "100.64.0.1.2:47611",     // 5 octets
            "100.64.0.1:0",           // port 0
            "100.64.0.1:65536",       // port max+1
            "100.64.0.1:047611",      // leading zero port
            "100.64.0.1:",            // missing port after colon
            "100.64.0.1:47611:1",     // extra colon
            "[fd7a:115c:a1e0::1]:47611", // IPv6
            " 100.64.0.1:47611",      // leading space
            "100.64.0.1:47611 ",      // trailing space
        ]
        for raw in badEndpoints {
            XCTAssertThrowsError(try PairingEndpoint.parse(raw), "Expected rejection for endpoint: \(raw)")
        }
    }

    func testCodeNormalizationSpacesHyphensMappingAndRejectsU() throws {
        // Lowercase, spaces, hyphens, O->0, I->1, L->1
        let parsed = try PairingCode.parse("o-i-l-O I L-a b-c d-e f")
        XCTAssertEqual(parsed.formatted, "0110-11AB-CDEF")
        XCTAssertEqual(parsed.code12, Data("011011ABCDEF".utf8))

        // Paste splits at first ASCII space (remaining spaces stripped inside code)
        let pasted = try PairingPayload.parsePaste("100.64.1.2:1234 0123 4567 89ab")
        XCTAssertEqual(pasted.endpoint.canonicalString, "100.64.1.2:1234")
        XCTAssertEqual(pasted.code.formatted, "0123-4567-89AB")

        // Rejected codes: U, wrong lengths (11, 13), tab, newline, punctuation
        let badCodes = [
            "0123456789AU",  // U not in Crockford alphabet
            "0123456789Au",  // lowercase u
            "0123456789A",   // 11 symbols
            "0123456789ABC", // 13 symbols
            "0123\t4567-89AB", // tab
            "0123\n4567-89AB", // newline
            "0123_4567_89AB",  // underscore
            "",
        ]
        for raw in badCodes {
            XCTAssertThrowsError(try PairingCode.parse(raw), "Expected rejection for code: \(raw)")
        }
    }

    func testRejectsNonASCIIBeforeCaseFoldingInCodeEndpointAndPaste() {
        // Non-ASCII inputs that could fold to ASCII if uppercased first or look like spaces/hyphens/digits:
        // Turkish dotless ı (U+0131), dotted İ (U+0130), sharp s ß (U+00DF), long s ſ (U+017F),
        // fullwidth ０ (U+FF10), NBSP (U+00A0), en-dash (U+2013), combining acute (U+0301).
        let nonASCIICodes = [
            "0123456789A\u{0131}", // dotless ı
            "0123456789A\u{0130}", // dotted İ
            "0123456789\u{00DF}",  // ß -> SS if folded!
            "0123456789A\u{017F}", // ſ -> S if folded!
            "\u{FF10}123456789AB", // fullwidth 0
            "0123\u{00A0}456789AB", // non-breaking space
            "0123\u{2013}4567-89AB", // en-dash
            "0123456789A\u{0301}B",  // combining mark
        ]
        for bad in nonASCIICodes {
            XCTAssertThrowsError(try PairingCode.parse(bad), "Must reject non-ASCII code: \(bad)") { err in
                XCTAssertEqual(err as? PairingCodeError, .nonASCII)
            }
            XCTAssertThrowsError(try PairingPayload.parsePaste("100.64.0.1:47611 \(bad)")) { err in
                XCTAssertEqual(err as? PairingCodeError, .nonASCII)
            }
        }

        // Non-ASCII in paste separator (NBSP instead of ASCII space) or IPv4
        XCTAssertThrowsError(try PairingPayload.parsePaste("100.64.0.1:47611\u{00A0}0123-4567-89AB")) { err in
            XCTAssertEqual(err as? PairingCodeError, .nonASCII)
        }
        XCTAssertThrowsError(try PairingEndpoint.parse("100.64.0.\u{FF11}:47611")) { err in
            XCTAssertEqual(err as? PairingCodeError, .nonASCII)
        }
    }
}
