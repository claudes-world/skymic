// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// SDP direction role for Offer/Answer processing.
public enum SDPRole: Equatable, Sendable {
    case offer
    case answer

    public var expectedAudioDirection: String {
        switch self {
        case .offer: return "sendonly"
        case .answer: return "recvonly"
        }
    }
}

/// Errors raised during SDP filtering and boundary validation.
public enum SDPError: Error, Equatable, Sendable {
    case emptyOrOversized(Int)
    case invalidUTF8
    case malformedSyntax(String)
    case missingBundle
    case invalidMediaSections(String)
    case missingRTCPMux
    case invalidDirection(expected: String, actual: String?)
    case missingOrInvalidFingerprint(String)
    case conflictingFingerprints
    case missingCandidate(expectedAddress: String)
    case foreignOrInvalidCandidate(String)
    case conflictingDestination(String)
    case forbiddenAlternateAddress(String)
    case missingOpusCodec

    /// Maps an SDP validation/filtering error to the contract `SignalFailure`.
    public var signalFailure: SignalFailure {
        switch self {
        case .missingCandidate:
            return .noCandidate
        case .foreignOrInvalidCandidate, .conflictingDestination, .forbiddenAlternateAddress,
             .missingOrInvalidFingerprint, .conflictingFingerprints:
            return .boundaryViolation
        case .emptyOrOversized, .invalidUTF8, .malformedSyntax, .missingBundle,
             .invalidMediaSections, .missingRTCPMux, .invalidDirection, .missingOpusCodec:
            return .malformed
        }
    }
}

/// Verified SDP artifact after boundary filtering or remote validation.
public struct ValidatedSDP: Equatable, Sendable {
    public let sdp: String
    public let utf8Data: Data
    public let byteCount: Int
    /// Uppercase colon-separated 32-byte SHA-256 DTLS certificate fingerprint.
    public let sha256Fingerprint: String
    /// Validated UDP host candidate ports across all media sections.
    public let candidatePorts: [UInt16]
    /// Validated UDP host candidate ports on the BUNDLE-tag transport section.
    public let bundleCandidatePorts: [UInt16]
    public let audioMid: String
    public let dataMid: String
    public let opusPayloadType: Int

    public init(
        sdp: String,
        utf8Data: Data,
        sha256Fingerprint: String,
        candidatePorts: [UInt16],
        bundleCandidatePorts: [UInt16]? = nil,
        audioMid: String,
        dataMid: String,
        opusPayloadType: Int
    ) {
        self.sdp = sdp
        self.utf8Data = utf8Data
        self.byteCount = utf8Data.count
        self.sha256Fingerprint = sha256Fingerprint
        self.candidatePorts = candidatePorts
        self.bundleCandidatePorts = bundleCandidatePorts ?? candidatePorts
        self.audioMid = audioMid
        self.dataMid = dataMid
        self.opusPayloadType = opusPayloadType
    }
}

/// SDP filtering, Opus parameter tuning, and strict network-boundary validation
public enum SDPProcessor: Sendable {
    /// Normalizes a SHA-256 DTLS fingerprint (`AA:BB:...`, 32 hex bytes) to uppercase canonical form.
    /// Returns nil if malformed.
    public static func normalizeSHA256Fingerprint(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 32 else { return nil }
        var normalized: [String] = []
        normalized.reserveCapacity(32)
        for part in parts {
            guard part.count == 2 else { return nil }
            for byte in part.utf8 {
                let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
                let isUpperHex = byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F")
                let isLowerHex = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
                guard isDigit || isUpperHex || isLowerHex else { return nil }
            }
            normalized.append(part.uppercased())
        }
        return normalized.joined(separator: ":")
    }

    /// Rewrites `a=setup:active` to `a=setup:passive` in a locally generated Answer SDP when the
    /// remote Offer allowed `a=setup:actpass`, so the Offerer (iPad sender) takes the DTLS client
    /// role (RFC 5763 & protocol rules).
    internal static func setPassiveDTLSRoleInLocalAnswer(
        _ rawAnswerSDP: String,
        remoteOfferSDP: String
    ) throws -> String {
        guard remoteOfferSDP.contains("a=setup:actpass") else {
            return rawAnswerSDP
        }
        let lines = try splitSDPLines(rawAnswerSDP)
        let parsed = try parseSections(lines)
        var media = parsed.media
        for idx in media.indices {
            media[idx].lines = media[idx].lines.map { line in
                line == "a=setup:active" ? "a=setup:passive" : line
            }
        }
        return renderSDP(sessionLines: parsed.sessionLines, media: media)
    }

    /// Tunes Opus `fmtp` and `a=ptime` on a locally generated SDP prior to `setLocalDescription`
    /// (before ICE gathering has populated candidates).
    public static func tuneOpusInLocalSDP(
        _ rawSDP: String,
        opus: OpusConfiguration = .production
    ) throws -> String {
        let lines = try splitSDPLines(rawSDP)
        let parsed = try parseSections(lines)
        guard let audioIdx = parsed.media.firstIndex(where: { $0.mediaType == "audio" }) else {
            throw SDPError.invalidMediaSections("missing m=audio")
        }
        var media = parsed.media
        media[audioIdx].lines = try applyOpusTuning(to: media[audioIdx].lines, opus: opus).lines
        return renderSDP(sessionLines: parsed.sessionLines, media: media)
    }

    /// Filters a fully-gathered local SDP to retain only IPv4 UDP host candidates on
    /// `expectedLocalAddress`, aligns default destinations (`c=`, `m=` ports), omits alternate
    /// addresses, enforces BUNDLE/RTCP-mux/direction/SHA-256 fingerprint, tunes Opus, and
    /// validates the result against the same strict rules applied to remote SDPs.
    public static func filterLocalSDP(
        _ rawSDP: String,
        role: SDPRole,
        expectedLocalAddress: String,
        opus: OpusConfiguration = .production
    ) throws -> ValidatedSDP {
        guard IPv4Address.isCanonical(expectedLocalAddress) else {
            throw SDPError.conflictingDestination("local address is not canonical IPv4")
        }

        let lines = try splitSDPLines(rawSDP)
        let parsed = try parseSections(lines)

        // Verify structural invariants before rewriting.
        let structure = try validateStructureAndFingerprints(
            sessionLines: parsed.sessionLines,
            media: parsed.media,
            expectedRole: role
        )

        // 1. Collect conforming local UDP IPv4 host candidates across sections.
        // Because all media sections are bundled onto one transport (a=group:BUNDLE),
        // we retain conforming candidates and place/keep them on the bundled transport.
        var allRetainedCandidates: [ParsedICECandidate] = []
        var sectionCandidates: [[ParsedICECandidate]] = Array(repeating: [], count: parsed.media.count)

        for (idx, section) in parsed.media.enumerated() {
            var seen = Set<String>()
            for line in section.lines where line.hasPrefix("a=candidate:") {
                guard let cand = ParsedICECandidate.parse(line, requireAttributePrefix: true),
                      cand.conformsToBoundary(expectedIPv4: expectedLocalAddress) else {
                    continue
                }
                let dedupKey = "\(cand.address):\(cand.port)"
                if seen.insert(dedupKey).inserted {
                    sectionCandidates[idx].append(cand)
                }
                if !allRetainedCandidates.contains(where: { $0.address == cand.address && $0.port == cand.port }) {
                    allRetainedCandidates.append(cand)
                }
            }
        }

        guard let primaryCandidate = allRetainedCandidates.first else {
            throw SDPError.missingCandidate(expectedAddress: expectedLocalAddress)
        }
        let primaryPort = primaryCandidate.port

        // 2. Clean session lines: normalize o= unicast address if foreign, align session c=, strip alternate attrs.
        var filteredSessionLines: [String] = []
        filteredSessionLines.reserveCapacity(parsed.sessionLines.count)
        for line in parsed.sessionLines {
            if line.hasPrefix("o=") {
                filteredSessionLines.append(sanitizeOriginLine(line, expectedLocalAddress: expectedLocalAddress))
            } else if line.hasPrefix("c=") {
                filteredSessionLines.append("c=IN IP4 \(expectedLocalAddress)")
            } else if isAlternateAddressLine(line) || line.hasPrefix("a=candidate:") {
                continue
            } else {
                filteredSessionLines.append(line)
            }
        }

        // 3. Rewrite each media section: align m= port and c=, keep only conforming candidates,
        // omit a=rtcp: and alternate address lines, apply Opus tuning on audio, and add end-of-candidates.
        var filteredMedia = parsed.media
        for idx in filteredMedia.indices {
            let section = filteredMedia[idx]
            let isAudio = section.mediaType == "audio"
            let candidatesForSection = sectionCandidates[idx].isEmpty ? allRetainedCandidates : sectionCandidates[idx]

            var out: [String] = []
            out.reserveCapacity(section.lines.count + candidatesForSection.count + 2)

            var emittedConnection = false
            for line in section.lines {
                if line.hasPrefix("m=") {
                    out.append(try rewriteMediaLinePort(line, port: primaryPort))
                } else if line.hasPrefix("c=") {
                    out.append("c=IN IP4 \(expectedLocalAddress)")
                    emittedConnection = true
                } else if line.hasPrefix("a=candidate:")
                    || line.hasPrefix("a=end-of-candidates")
                    || line.hasPrefix("a=rtcp:")
                    || isAlternateAddressLine(line) {
                    continue
                } else {
                    out.append(line)
                }
            }

            if !emittedConnection {
                // Insert c= directly after m= line so every m-section explicitly declares the boundary destination.
                out.insert("c=IN IP4 \(expectedLocalAddress)", at: 1)
            }

            if isAudio {
                out = try applyOpusTuning(to: out, opus: opus).lines
            }

            for cand in candidatesForSection {
                out.append(cand.renderedLocalAttributeLine())
            }
            out.append("a=end-of-candidates")

            filteredMedia[idx].lines = out
        }

        let rendered = renderSDP(sessionLines: filteredSessionLines, media: filteredMedia)
        guard let data = rendered.data(using: .utf8) else {
            throw SDPError.invalidUTF8
        }
        guard !data.isEmpty, data.count <= Timing.maxSDPBytes else {
            throw SDPError.emptyOrOversized(data.count)
        }

        // Self-validate with the exact strict remote validator so local output can never violate policy.
        let validated = try validateRemoteSDP(
            data,
            expectedRole: role,
            expectedRemoteAddress: expectedLocalAddress
        )
        _ = structure
        return validated
    }

    /// Strictly validates an authenticated remote SDP before passing it to `setRemoteDescription`.
    /// Rejects any foreign, unresolved, non-UDP, non-IPv4, or non-host candidate, conflicting
    /// default destination (`c=` / `m=` / `a=rtcp:`), alternate address attributes, missing
    /// BUNDLE/RTCP-mux/Opus/SHA-256 fingerprint, or wrong media direction.
    public static func validateRemoteSDP(
        _ data: Data,
        expectedRole: SDPRole,
        expectedRemoteAddress: String
    ) throws -> ValidatedSDP {
        guard !data.isEmpty, data.count <= Timing.maxSDPBytes else {
            throw SDPError.emptyOrOversized(data.count)
        }
        guard !data.contains(0) else {
            throw SDPError.malformedSyntax("NUL byte in SDP")
        }
        guard let sdp = String(data: data, encoding: .utf8) else {
            throw SDPError.invalidUTF8
        }
        guard IPv4Address.isCanonical(expectedRemoteAddress) else {
            throw SDPError.conflictingDestination("expected remote address is not canonical IPv4")
        }

        let lines = try splitSDPLines(sdp)
        let parsed = try parseSections(lines)

        let structure = try validateStructureAndFingerprints(
            sessionLines: parsed.sessionLines,
            media: parsed.media,
            expectedRole: expectedRole
        )

        // Validate session-level lines for forbidden addresses or candidates.
        var sessionConnectionAddress: String?
        for line in parsed.sessionLines {
            if line.hasPrefix("c=") {
                let addr = try parseConnectionLine(line)
                guard addr == expectedRemoteAddress else {
                    throw SDPError.conflictingDestination("session c= address mismatch")
                }
                sessionConnectionAddress = addr
            } else if isAlternateAddressLine(line) {
                throw SDPError.forbiddenAlternateAddress(String(line.prefix(24)))
            } else if line.hasPrefix("a=candidate:") {
                throw SDPError.foreignOrInvalidCandidate("session-level candidate not allowed")
            }
        }

        var allValidPorts: [UInt16] = []
        var bundleTagPorts: [UInt16] = []
        var sectionPorts: [UInt16] = []
        var rtcpPortsToVerify: [UInt16] = []
        let bundleTagMid = structure.bundleMids.first ?? structure.audioMid
        var bundleTagHasCandidate = false

        for section in parsed.media {
            let mPort = try parseMediaLinePort(section.lines[0])
            guard mPort != 0 else {
                throw SDPError.conflictingDestination("rejected/zero port on m=\(section.mediaType)")
            }
            sectionPorts.append(mPort)

            var sectionConnectionAddress: String?
            var sectionHasCandidate = false

            for line in section.lines.dropFirst() {
                if line.hasPrefix("c=") {
                    let addr = try parseConnectionLine(line)
                    guard addr == expectedRemoteAddress else {
                        throw SDPError.conflictingDestination("media c= address mismatch")
                    }
                    sectionConnectionAddress = addr
                } else if isAlternateAddressLine(line) {
                    throw SDPError.forbiddenAlternateAddress(String(line.prefix(24)))
                } else if line.hasPrefix("a=rtcp:") {
                    let rtcpInfo = try parseRTCPLine(line)
                    if let rtcpAddr = rtcpInfo.address, rtcpAddr != expectedRemoteAddress {
                        throw SDPError.conflictingDestination("a=rtcp address mismatch")
                    }
                    rtcpPortsToVerify.append(rtcpInfo.port)
                } else if line.hasPrefix("a=candidate:") {
                    guard let cand = ParsedICECandidate.parse(line, requireAttributePrefix: true) else {
                        throw SDPError.foreignOrInvalidCandidate("unparseable candidate")
                    }
                    guard cand.conformsToBoundary(expectedIPv4: expectedRemoteAddress) else {
                        throw SDPError.foreignOrInvalidCandidate("candidate violates boundary")
                    }
                    sectionHasCandidate = true
                    if !allValidPorts.contains(cand.port) {
                        allValidPorts.append(cand.port)
                    }
                    if section.mid == bundleTagMid, !bundleTagPorts.contains(cand.port) {
                        bundleTagPorts.append(cand.port)
                    }
                }
            }

            guard (sectionConnectionAddress ?? sessionConnectionAddress) == expectedRemoteAddress else {
                throw SDPError.conflictingDestination("missing c= line for m=\(section.mediaType)")
            }

            if section.mid == bundleTagMid, sectionHasCandidate {
                bundleTagHasCandidate = true
            }
        }

        // Because audio and application share one bundled transport, require a usable candidate
        // on the bundled transport (and at least one overall).
        guard !allValidPorts.isEmpty, bundleTagHasCandidate else {
            throw SDPError.missingCandidate(expectedAddress: expectedRemoteAddress)
        }

        // Ensure every m= default destination port and every a=rtcp port aligns with a validated candidate port.
        for port in sectionPorts where !allValidPorts.contains(port) {
            throw SDPError.conflictingDestination("m= port does not match validated candidate port")
        }
        for port in rtcpPortsToVerify where !allValidPorts.contains(port) {
            throw SDPError.conflictingDestination("a=rtcp port does not match validated candidate port")
        }

        return ValidatedSDP(
            sdp: sdp,
            utf8Data: data,
            sha256Fingerprint: structure.sha256Fingerprint,
            candidatePorts: allValidPorts,
            bundleCandidatePorts: bundleTagPorts,
            audioMid: structure.audioMid,
            dataMid: structure.dataMid,
            opusPayloadType: structure.opusPayloadType
        )
    }

    /// Produces a candidate-stripped copy of an already-validated remote Offer for the receiver's
    /// `setRemoteDescription`: removes all `a=candidate:` and
    /// `a=end-of-candidates` lines and neutralises default destinations (`m=` port -> `9`,
    /// `c=` -> `c=IN IP4 0.0.0.0`, `a=rtcp:` -> `a=rtcp:9 IN IP4 0.0.0.0`).
    ///
    /// DTLS fingerprint, ICE ufrag/pwd, BUNDLE, and codec attributes stay untouched; authentication
    /// and strict boundary validation cover the original Offer bytes prior to this step.
    public static func stripRemoteCandidatesForTrickle(_ validatedOffer: ValidatedSDP) throws -> String {
        let lines = try splitSDPLines(validatedOffer.sdp)
        let parsed = try parseSections(lines)

        var strippedSession: [String] = []
        strippedSession.reserveCapacity(parsed.sessionLines.count)
        for line in parsed.sessionLines {
            if line.hasPrefix("c=") {
                strippedSession.append("c=IN IP4 0.0.0.0")
            } else if line.hasPrefix("a=candidate:") || line == "a=end-of-candidates" || line.hasPrefix("a=end-of-candidates:") {
                continue
            } else {
                strippedSession.append(line)
            }
        }

        var strippedMedia = parsed.media
        for idx in strippedMedia.indices {
            var out: [String] = []
            out.reserveCapacity(strippedMedia[idx].lines.count)
            for line in strippedMedia[idx].lines {
                if line.hasPrefix("m=") {
                    out.append(try rewriteMediaLinePort(line, port: 9))
                } else if line.hasPrefix("c=") {
                    out.append("c=IN IP4 0.0.0.0")
                } else if line.hasPrefix("a=rtcp:") {
                    out.append("a=rtcp:9 IN IP4 0.0.0.0")
                } else if line.hasPrefix("a=candidate:") || line == "a=end-of-candidates" || line.hasPrefix("a=end-of-candidates:") {
                    continue
                } else {
                    out.append(line)
                }
            }
            strippedMedia[idx].lines = out
        }

        return renderSDP(sessionLines: strippedSession, media: strippedMedia)
    }

    // MARK: - Internal parsing helpers

    private struct MediaSection {
        let mediaType: String
        let mid: String
        var lines: [String]
    }

    private struct ParsedSections {
        let sessionLines: [String]
        let media: [MediaSection]
    }

    private struct ValidatedStructure {
        let sha256Fingerprint: String
        let bundleMids: [String]
        let audioMid: String
        let dataMid: String
        let opusPayloadType: Int
    }

    private static func splitSDPLines(_ sdp: String) throws -> [String] {
        guard !sdp.isEmpty else {
            throw SDPError.emptyOrOversized(0)
        }
        var lines: [String] = []
        var current = ""
        let scalars = Array(sdp.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\r" {
                guard i + 1 < scalars.count, scalars[i + 1] == "\n" else {
                    throw SDPError.malformedSyntax("bare CR in SDP")
                }
                lines.append(current)
                current = ""
                i += 2
            } else if s == "\n" {
                lines.append(current)
                current = ""
                i += 1
            } else {
                current.unicodeScalars.append(s)
                i += 1
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        // Drop trailing empty line from final CRLF if any
        while lines.last == "" {
            lines.removeLast()
        }
        guard !lines.isEmpty else {
            throw SDPError.malformedSyntax("no SDP lines")
        }
        for line in lines {
            let utf8 = Array(line.utf8)
            guard utf8.count >= 2,
                  utf8[0] >= UInt8(ascii: "a") && utf8[0] <= UInt8(ascii: "z"),
                  utf8[1] == UInt8(ascii: "=") else {
                throw SDPError.malformedSyntax("invalid SDP line syntax")
            }
        }
        return lines
    }

    private static func parseSections(_ lines: [String]) throws -> ParsedSections {
        var sessionLines: [String] = []
        var mediaRaw: [[String]] = []

        for line in lines {
            if line.hasPrefix("m=") {
                mediaRaw.append([line])
            } else if mediaRaw.isEmpty {
                sessionLines.append(line)
            } else {
                mediaRaw[mediaRaw.count - 1].append(line)
            }
        }

        guard sessionLines.first == "v=0" else {
            throw SDPError.malformedSyntax("missing v=0")
        }
        guard sessionLines.contains(where: { $0.hasPrefix("o=") }),
              sessionLines.contains(where: { $0.hasPrefix("s=") }) else {
            throw SDPError.malformedSyntax("missing o= or s=")
        }

        var media: [MediaSection] = []
        for mLines in mediaRaw {
            let parts = mLines[0].dropFirst(2).split(separator: " ")
            guard parts.count >= 4 else {
                throw SDPError.malformedSyntax("malformed m= line")
            }
            let mediaType = String(parts[0])
            guard let midLine = mLines.first(where: { $0.hasPrefix("a=mid:") }) else {
                throw SDPError.invalidMediaSections("missing a=mid on m=\(mediaType)")
            }
            let mid = String(midLine.dropFirst("a=mid:".count))
            guard !mid.isEmpty else {
                throw SDPError.invalidMediaSections("empty a=mid")
            }
            media.append(MediaSection(mediaType: mediaType, mid: mid, lines: mLines))
        }
        return ParsedSections(sessionLines: sessionLines, media: media)
    }

    private static func validateStructureAndFingerprints(
        sessionLines: [String],
        media: [MediaSection],
        expectedRole: SDPRole
    ) throws -> ValidatedStructure {
        guard media.count == 2 else {
            throw SDPError.invalidMediaSections("expected exactly 2 m-sections (audio + application), found \(media.count)")
        }
        guard let audioSection = media.first(where: { $0.mediaType == "audio" }),
              let dataSection = media.first(where: { $0.mediaType == "application" }) else {
            throw SDPError.invalidMediaSections("expected one m=audio and one m=application section")
        }
        guard audioSection.mid != dataSection.mid else {
            throw SDPError.invalidMediaSections("duplicate a=mid")
        }

        // Require a=group:BUNDLE covering both mids.
        guard let bundleLine = sessionLines.first(where: { $0.hasPrefix("a=group:BUNDLE ") }) else {
            throw SDPError.missingBundle
        }
        let bundleMids = bundleLine.dropFirst("a=group:BUNDLE ".count).split(separator: " ").map(String.init)
        guard bundleMids.count == 2,
              Set(bundleMids) == Set([audioSection.mid, dataSection.mid]) else {
            throw SDPError.missingBundle
        }

        // Require RTCP mux on audio.
        guard audioSection.lines.contains("a=rtcp-mux") || audioSection.lines.contains("a=rtcp-mux-only") else {
            throw SDPError.missingRTCPMux
        }

        // Require exact audio direction (sendonly in offer, recvonly in answer).
        let directionAttrs = audioSection.lines.compactMap { line -> String? in
            switch line {
            case "a=sendonly": return "sendonly"
            case "a=recvonly": return "recvonly"
            case "a=sendrecv": return "sendrecv"
            case "a=inactive": return "inactive"
            default: return nil
            }
        }
        let expectedDir = expectedRole.expectedAudioDirection
        guard directionAttrs.count == 1, directionAttrs[0] == expectedDir else {
            throw SDPError.invalidDirection(expected: expectedDir, actual: directionAttrs.first)
        }

        // Require ICE credentials on each section (or session level).
        let sessionHasUfrag = sessionLines.contains(where: { $0.hasPrefix("a=ice-ufrag:") && $0.count > "a=ice-ufrag:".count })
        let sessionHasPwd = sessionLines.contains(where: { $0.hasPrefix("a=ice-pwd:") && $0.count > "a=ice-pwd:".count })
        for section in media {
            let hasUfrag = sessionHasUfrag || section.lines.contains(where: { $0.hasPrefix("a=ice-ufrag:") && $0.count > "a=ice-ufrag:".count })
            let hasPwd = sessionHasPwd || section.lines.contains(where: { $0.hasPrefix("a=ice-pwd:") && $0.count > "a=ice-pwd:".count })
            guard hasUfrag && hasPwd else {
                throw SDPError.malformedSyntax("missing ICE credentials")
            }
        }

        // Require SHA-256 DTLS fingerprint(s) covering every section, with zero non-sha-256 or conflicting fingerprints.
        let sessionFingerprints = try extractFingerprints(from: sessionLines)
        var resolvedFingerprint: String?
        if let first = sessionFingerprints.first {
            for fp in sessionFingerprints where fp != first {
                throw SDPError.conflictingFingerprints
            }
            resolvedFingerprint = first
        }
        for section in media {
            let sectionFps = try extractFingerprints(from: section.lines)
            if sectionFps.isEmpty {
                guard resolvedFingerprint != nil else {
                    throw SDPError.missingOrInvalidFingerprint("missing fingerprint on m=\(section.mediaType)")
                }
            } else {
                for fp in sectionFps {
                    if let existing = resolvedFingerprint {
                        guard fp == existing else { throw SDPError.conflictingFingerprints }
                    } else {
                        resolvedFingerprint = fp
                    }
                }
            }
        }
        guard let finalFingerprint = resolvedFingerprint else {
            throw SDPError.missingOrInvalidFingerprint("no sha-256 fingerprint present")
        }

        // Require Opus codec in audio section.
        guard let opusPT = findOpusPayloadType(in: audioSection.lines) else {
            throw SDPError.missingOpusCodec
        }

        return ValidatedStructure(
            sha256Fingerprint: finalFingerprint,
            bundleMids: bundleMids,
            audioMid: audioSection.mid,
            dataMid: dataSection.mid,
            opusPayloadType: opusPT
        )
    }

    private static func extractFingerprints(from lines: [String]) throws -> [String] {
        var result: [String] = []
        for line in lines where line.hasPrefix("a=fingerprint:") {
            let body = line.dropFirst("a=fingerprint:".count)
            let parts = body.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw SDPError.missingOrInvalidFingerprint("malformed fingerprint attribute")
            }
            guard parts[0].lowercased() == "sha-256" else {
                throw SDPError.missingOrInvalidFingerprint("non-sha-256 fingerprint algorithm")
            }
            guard let normalized = normalizeSHA256Fingerprint(String(parts[1])) else {
                throw SDPError.missingOrInvalidFingerprint("invalid sha-256 hex digest")
            }
            result.append(normalized)
        }
        return result
    }

    private static func findOpusPayloadType(in audioLines: [String]) -> Int? {
        for line in audioLines where line.hasPrefix("a=rtpmap:") {
            let body = line.dropFirst("a=rtpmap:".count)
            let parts = body.split(separator: " ")
            guard parts.count == 2,
                  let pt = Int(parts[0]),
                  parts[1].lowercased().hasPrefix("opus/48000") else {
                continue
            }
            return pt
        }
        return nil
    }

    private static func applyOpusTuning(
        to audioLines: [String],
        opus: OpusConfiguration
    ) throws -> (lines: [String], payloadType: Int) {
        guard let opusPT = findOpusPayloadType(in: audioLines) else {
            throw SDPError.missingOpusCodec
        }
        let fmtpPrefix = "a=fmtp:\(opusPT) "
        let rtpmapPrefix = "a=rtpmap:\(opusPT) "
        let desiredFmtp = "a=fmtp:\(opusPT) \(opus.fmtpParameters)"
        let desiredPtime = "a=ptime:\(opus.ptimeMs)"

        var out: [String] = []
        out.reserveCapacity(audioLines.count + 2)
        var replacedFmtp = false

        for line in audioLines {
            if line.hasPrefix("a=ptime:") {
                continue
            }
            if line.hasPrefix("a=maxptime:") {
                // Keep maxptime only if >= ptimeMs
                if let maxVal = Int(line.dropFirst("a=maxptime:".count)), maxVal < opus.ptimeMs {
                    continue
                }
            }
            if line.hasPrefix(fmtpPrefix) || line == "a=fmtp:\(opusPT)" {
                out.append(desiredFmtp)
                out.append(desiredPtime)
                replacedFmtp = true
            } else {
                out.append(line)
            }
        }

        if !replacedFmtp {
            // Insert right after a=rtpmap:<opusPT>
            if let idx = out.firstIndex(where: { $0.hasPrefix(rtpmapPrefix) }) {
                out.insert(desiredPtime, at: idx + 1)
                out.insert(desiredFmtp, at: idx + 1)
            } else {
                out.append(desiredFmtp)
                out.append(desiredPtime)
            }
        }

        return (out, opusPT)
    }

    private static func parseConnectionLine(_ line: String) throws -> String {
        // c=IN IP4 <addr>
        let body = line.dropFirst(2)
        let parts = body.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "IN", parts[1] == "IP4" else {
            throw SDPError.conflictingDestination("non-IPv4 or malformed c= line")
        }
        let addr = String(parts[2])
        guard IPv4Address.isCanonical(addr) else {
            throw SDPError.conflictingDestination("non-canonical IPv4 in c= line")
        }
        return addr
    }

    private static func parseRTCPLine(_ line: String) throws -> (port: UInt16, address: String?) {
        // a=rtcp:<port> [IN IP4 <addr>]
        let body = line.dropFirst("a=rtcp:".count)
        let parts = body.split(separator: " ", omittingEmptySubsequences: false)
        guard !parts.isEmpty, let port = UInt16(parts[0]), port != 0 else {
            throw SDPError.conflictingDestination("invalid a=rtcp port")
        }
        if parts.count == 1 {
            return (port, nil)
        }
        guard parts.count == 4, parts[1] == "IN", parts[2] == "IP4" else {
            throw SDPError.conflictingDestination("non-IPv4 or malformed a=rtcp line")
        }
        let addr = String(parts[3])
        guard IPv4Address.isCanonical(addr) else {
            throw SDPError.conflictingDestination("non-canonical IPv4 in a=rtcp line")
        }
        return (port, addr)
    }

    private static func parseMediaLinePort(_ line: String) throws -> UInt16 {
        let parts = line.dropFirst(2).split(separator: " ")
        guard parts.count >= 4, let port = UInt16(parts[1]) else {
            throw SDPError.malformedSyntax("invalid m= port")
        }
        return port
    }

    private static func rewriteMediaLinePort(_ line: String, port: UInt16) throws -> String {
        var parts = line.dropFirst(2).split(separator: " ").map(String.init)
        guard parts.count >= 4 else {
            throw SDPError.malformedSyntax("invalid m= line")
        }
        parts[1] = String(port)
        return "m=" + parts.joined(separator: " ")
    }

    private static func sanitizeOriginLine(_ line: String, expectedLocalAddress: String) -> String {
        // o=<username> <sess-id> <sess-version> <nettype> <addrtype> <unicast-address>
        var parts = line.dropFirst(2).split(separator: " ").map(String.init)
        guard parts.count == 6 else { return line }
        if parts[4] != "IP4" || (parts[5] != "127.0.0.1" && parts[5] != "0.0.0.0" && parts[5] != expectedLocalAddress) {
            parts[4] = "IP4"
            parts[5] = "127.0.0.1"
        }
        return "o=" + parts.joined(separator: " ")
    }

    private static func isAlternateAddressLine(_ line: String) -> Bool {
        line.hasPrefix("a=altc:") || line.hasPrefix("a=remote-candidates:")
    }

    private static func renderSDP(sessionLines: [String], media: [MediaSection]) -> String {
        var all: [String] = []
        all.reserveCapacity(sessionLines.count + media.reduce(0) { $0 + $1.lines.count })
        all.append(contentsOf: sessionLines)
        for section in media {
            all.append(contentsOf: section.lines)
        }
        return all.joined(separator: "\r\n") + "\r\n"
    }
}
