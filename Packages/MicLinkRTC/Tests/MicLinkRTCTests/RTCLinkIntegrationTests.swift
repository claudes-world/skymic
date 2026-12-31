// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicLinkRT
import CommonCrypto
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

internal func extractIcePwd(from sdp: String) -> String? {
    for line in sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n") {
        if line.hasPrefix("a=ice-pwd:") {
            return String(line.dropFirst("a=ice-pwd:".count))
        }
    }
    return nil
}

/// Rewrites `XOR-MAPPED-ADDRESS` port in a STUN Binding Response (`0x0101`) so a local
/// port-forwarding test proxy does not cause WebRTC to invent a local `prflx` candidate,
/// then recomputes `MESSAGE-INTEGRITY` (HMAC-SHA1 with the responder's `ice-pwd`) and `FINGERPRINT`.
private func rewriteSTUNResponseMappedPort(
    _ packet: inout [UInt8],
    length: Int,
    mappedPort: UInt16,
    responderIcePwd: String
) {
    guard length >= 20,
          packet[0] == 0x01, packet[1] == 0x01,
          packet[4] == 0x21, packet[5] == 0x12, packet[6] == 0xA4, packet[7] == 0x42 else {
        return
    }
    let msgLen = Int(UInt16(packet[2]) << 8 | UInt16(packet[3]))
    guard 20 + msgLen <= length else { return }

    var offset = 20
    var miOffset: Int?
    var fpOffset: Int?
    var patched = false

    while offset + 4 <= 20 + msgLen {
        let attrType = UInt16(packet[offset]) << 8 | UInt16(packet[offset + 1])
        let attrLen = Int(UInt16(packet[offset + 2]) << 8 | UInt16(packet[offset + 3]))
        let valStart = offset + 4
        let paddedLen = (attrLen + 3) & ~3
        guard valStart + attrLen <= 20 + msgLen else { break }

        if attrType == 0x0020 && attrLen >= 8 && packet[valStart + 1] == 0x01 {
            // XOR-MAPPED-ADDRESS IPv4: port is XOR'd with top 16 bits of magic cookie (0x2112).
            let xport = mappedPort ^ 0x2112
            packet[valStart + 2] = UInt8((xport >> 8) & 0xFF)
            packet[valStart + 3] = UInt8(xport & 0xFF)
            patched = true
        } else if attrType == 0x0008 && attrLen == 20 {
            miOffset = offset
        } else if attrType == 0x8028 && attrLen == 4 {
            fpOffset = offset
        }
        offset = valStart + paddedLen
    }

    guard patched else { return }

    if let miOff = miOffset {
        let saved2 = packet[2]
        let saved3 = packet[3]
        let lenThroughMI = UInt16((miOff + 24) - 20)
        packet[2] = UInt8((lenThroughMI >> 8) & 0xFF)
        packet[3] = UInt8(lenThroughMI & 0xFF)
        let keyBytes = Array(responderIcePwd.utf8)
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        keyBytes.withUnsafeBytes { keyRaw in
            packet.withUnsafeBytes { pktRaw in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA1),
                    keyRaw.baseAddress,
                    keyRaw.count,
                    pktRaw.baseAddress,
                    miOff,
                    &mac
                )
            }
        }
        for i in 0..<20 {
            packet[miOff + 4 + i] = mac[i]
        }
        packet[2] = saved2
        packet[3] = saved3
    }

    if let fpOff = fpOffset {
        let saved2 = packet[2]
        let saved3 = packet[3]
        let lenThroughFP = UInt16((fpOff + 8) - 20)
        packet[2] = UInt8((lenThroughFP >> 8) & 0xFF)
        packet[3] = UInt8(lenThroughFP & 0xFF)
        let crc = crc32IEEE(Data(packet[0..<fpOff])) ^ 0x5354_554E
        packet[fpOff + 4] = UInt8((crc >> 24) & 0xFF)
        packet[fpOff + 5] = UInt8((crc >> 16) & 0xFF)
        packet[fpOff + 6] = UInt8((crc >> 8) & 0xFF)
        packet[fpOff + 7] = UInt8(crc & 0xFF)
        packet[2] = saved2
        packet[3] = saved3
    }
}

internal func rewriteCandidatePortInSDP(_ sdp: String, from oldPort: UInt16, to newPort: UInt16) -> String {
    sdp
        .replacingOccurrences(of: "m=audio \(oldPort) ", with: "m=audio \(newPort) ")
        .replacingOccurrences(of: "m=application \(oldPort) ", with: "m=application \(newPort) ")
        .replacingOccurrences(of: " \(oldPort) typ host", with: " \(newPort) typ host")
}

private func crc32IEEE(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
        }
    }
    return ~crc
}

private func buildWrongCredentialSTUNBindingRequest(username: String = "wrongufrag:spoofedpeer") -> Data {
    var txID = [UInt8](repeating: 0, count: 12)
    for i in 0..<12 { txID[i] = UInt8.random(in: 0...255) }
    let magic: UInt32 = 0x2112_A442

    var attrs = Data()
    func appendU16(_ v: UInt16, to d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }
    func appendU32(_ v: UInt32, to d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }
    func appendAttr(_ type: UInt16, _ value: Data) {
        appendU16(type, to: &attrs)
        appendU16(UInt16(value.count), to: &attrs)
        attrs.append(value)
        let pad = (4 - (value.count % 4)) % 4
        if pad > 0 { attrs.append(Data(repeating: 0, count: pad)) }
    }

    appendAttr(0x0006, Data(username.utf8)) // USERNAME
    var prio = UInt32(1_853_824_767).bigEndian
    appendAttr(0x0024, Data(bytes: &prio, count: 4)) // PRIORITY
    appendAttr(0x0025, Data()) // USE-CANDIDATE
    var tie = UInt64(0x1122_3344_5566_7788).bigEndian
    appendAttr(0x802A, Data(bytes: &tie, count: 8)) // ICE-CONTROLLING
    appendAttr(0x0008, Data(repeating: 0xAB, count: 20)) // MESSAGE-INTEGRITY (wrong HMAC)

    let lenWithFP = UInt16(attrs.count + 8)
    var msg = Data()
    appendU16(0x0001, to: &msg) // Binding Request
    appendU16(lenWithFP, to: &msg)
    appendU32(magic, to: &msg)
    msg.append(contentsOf: txID)
    msg.append(attrs)

    let fp = (crc32IEEE(msg) ^ 0x5354_554E).bigEndian
    appendU16(0x8028, to: &msg) // FINGERPRINT
    appendU16(4, to: &msg)
    withUnsafeBytes(of: fp) { msg.append(contentsOf: $0) }
    return msg
}

private func sendUDPDatagram(fromLocalIP localIP: String, toIP destIP: String, destPort: UInt16, payload: Data, count: Int = 1) throws {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { throw SignalFailure.unavailable }
    defer { Darwin.close(fd) }

    var src = sockaddr_in()
    src.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    src.sin_family = sa_family_t(AF_INET)
    src.sin_port = 0
    guard inet_pton(AF_INET, localIP, &src.sin_addr) == 1 else { throw SignalFailure.boundaryViolation }
    let bindOK = withUnsafePointer(to: &src) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindOK == 0 else { throw SignalFailure.unavailable }

    var dst = sockaddr_in()
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = destPort.bigEndian
    guard inet_pton(AF_INET, destIP, &dst.sin_addr) == 1 else { throw SignalFailure.boundaryViolation }

    for _ in 0..<count {
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, base, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// Tiny Tailscale-bound in-process UDP forwarder for live blackout / consent-expiry tests.
/// Rewrites only Offer/Answer candidate ports onto two ephemeral UDP sockets bound on `bindIP`,
/// forwarding strictly between `(bindIP:senderPort)` and `(bindIP:receiverPort)` while ignoring
/// any other source (including `en0` NAT).
internal final class TailscaleUDPForwarder: @unchecked Sendable {
    private let fdToReceiver: Int32
    private let fdToSender: Int32
    let portSeenByReceiver: UInt16
    let portSeenBySender: UInt16

    private let bindAddr: in_addr
    private let droppingFlag = RTAtomicInt32(0)
    private let dropSTUNResponsesOnlyFlag = RTAtomicInt32(0)
    private let stopFlag = RTAtomicInt32(0)
    private let senderAudioRTPPacketsCounter = RTAtomicInt64(0)
    private let forwardedAudioRTPCounter = RTAtomicInt64(0)
    private let forwardedDTLSCounter = RTAtomicInt64(0)
    private let droppedSTUNResponsesCounter = RTAtomicInt64(0)
    private let portsLock = OSAllocatedUnfairLock<(
        senderPort: UInt16,
        receiverPort: UInt16,
        senderIcePwd: String,
        receiverIcePwd: String,
        expectedAudioPayloadType: UInt8?
    )>(initialState: (0, 0, "", "", nil))
    private let doneSemaphore = DispatchSemaphore(value: 0)

    var dropping: Bool {
        get { droppingFlag.load() != 0 }
        set { droppingFlag.store(newValue ? 1 : 0) }
    }

    /// Suppresses only STUN Binding Success/Error Responses (RFC 5389 / RFC 7675 consent responses)
    /// while continuing to forward STUN Binding Requests, DTLS/SCTP control packets, and SRTP media.
    var dropSTUNResponsesOnly: Bool {
        get { dropSTUNResponsesOnlyFlag.load() != 0 }
        set { dropSTUNResponsesOnlyFlag.store(newValue ? 1 : 0) }
    }

    /// Direct wire count of sender-originated audio RTP packets observed on `fdToSender`,
    /// independent of receiver authorization or `fetchStatistics()`.
    var senderAudioRTPPackets: Int64 {
        senderAudioRTPPacketsCounter.load()
    }

    var forwardedAudioRTPPackets: Int64 { forwardedAudioRTPCounter.load() }
    var forwardedDTLSPackets: Int64 { forwardedDTLSCounter.load() }
    var droppedSTUNResponses: Int64 { droppedSTUNResponsesCounter.load() }

    /// Classifies an RFC 5389 STUN packet (RFC 7983 first byte 0..3 + magic cookie 0x2112A442).
    static func isSTUNPacket(_ buf: [UInt8], length: Int) -> Bool {
        guard length >= 20 else { return false }
        guard (buf[0] & 0xC0) == 0x00 else { return false }
        return buf[4] == 0x21 && buf[5] == 0x12 && buf[6] == 0xA4 && buf[7] == 0x42
    }

    /// Classifies a STUN Binding Success Response (0x0101) or Binding Error Response (0x0111).
    static func isSTUNResponse(_ buf: [UInt8], length: Int) -> Bool {
        guard isSTUNPacket(buf, length: length) else { return false }
        return (buf[0] == 0x01 && buf[1] == 0x01) || (buf[0] == 0x01 && buf[1] == 0x11)
    }

    /// Classifies a DTLS record on a bundled WebRTC UDP socket (RFC 7983 first byte 20..63).
    static func isDTLSPacket(_ buf: [UInt8], length: Int) -> Bool {
        guard length >= 13 else { return false }
        return buf[0] >= 20 && buf[0] <= 63
    }

    /// Classifies an RTP audio packet on a bundled RTCP-mux WebRTC UDP socket (RFC 7983 + RFC 5761).
    static func isAudioRTPPacket(_ buf: [UInt8], length: Int, expectedPayloadType: UInt8? = nil) -> Bool {
        guard length >= 12 else { return false }
        // RFC 7983: RTP/RTCP version 2 occupies first byte 128..191 (excludes STUN 0..3, DTLS 20..63).
        guard (buf[0] & 0xC0) == 0x80 else { return false }
        // RFC 5761 boundary: RTCP packet types occupy second byte 192..223 (SR=200, RR=201, SDES=202, BYE=203, etc.).
        if buf[1] >= 192 && buf[1] <= 223 { return false }
        if let expectedPT = expectedPayloadType {
            return (buf[1] & 0x7F) == expectedPT
        }
        return true
    }

    init(bindIP: String) throws {
        var addr = in_addr()
        guard inet_pton(AF_INET, bindIP, &addr) == 1 else { throw SignalFailure.boundaryViolation }
        self.bindAddr = addr

        func bindEphemeral() throws -> (Int32, UInt16) {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { throw SignalFailure.unavailable }
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = 0
            sin.sin_addr = addr
            let res = withUnsafePointer(to: &sin) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard res == 0 else {
                Darwin.close(fd)
                throw SignalFailure.unavailable
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let gn = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            guard gn == 0 else {
                Darwin.close(fd)
                throw SignalFailure.unavailable
            }
            return (fd, UInt16(bigEndian: bound.sin_port))
        }

        let (fdA, portA) = try bindEphemeral()
        do {
            let (fdB, portB) = try bindEphemeral()
            self.fdToReceiver = fdA
            self.portSeenByReceiver = portA
            self.fdToSender = fdB
            self.portSeenBySender = portB
        } catch {
            Darwin.close(fdA)
            throw error
        }

        let thread = Thread { [self] in
            self.runLoop()
        }
        thread.name = "TailscaleUDPForwarder"
        thread.start()
    }

    func setEndpoints(
        senderPort: UInt16,
        receiverPort: UInt16,
        senderIcePwd: String = "",
        receiverIcePwd: String = "",
        expectedAudioPayloadType: UInt8? = nil
    ) {
        portsLock.withLock { state in
            if senderPort != 0 { state.senderPort = senderPort }
            if receiverPort != 0 { state.receiverPort = receiverPort }
            if !senderIcePwd.isEmpty { state.senderIcePwd = senderIcePwd }
            if !receiverIcePwd.isEmpty { state.receiverIcePwd = receiverIcePwd }
            if let expectedAudioPayloadType { state.expectedAudioPayloadType = expectedAudioPayloadType }
        }
    }

    func stop() {
        guard stopFlag.compareExchange(expected: 0, desired: 1) else { return }
        doneSemaphore.wait()
        Darwin.close(fdToReceiver)
        Darwin.close(fdToSender)
    }

    private func runLoop() {
        defer { doneSemaphore.signal() }
        var buf = [UInt8](repeating: 0, count: 65_536)
        while stopFlag.load() == 0 {
            var pfds = [
                pollfd(fd: fdToSender, events: Int16(POLLIN), revents: 0),
                pollfd(fd: fdToReceiver, events: Int16(POLLIN), revents: 0),
            ]
            let rc = Darwin.poll(&pfds, 2, 20)
            if rc <= 0 { continue }

            let endpoints = portsLock.withLock { $0 }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fdToSender, &buf, buf.count, 0, $0, &fromLen)
                    }
                }
                if n > 0
                    && from.sin_addr.s_addr == bindAddr.s_addr
                    && UInt16(bigEndian: from.sin_port) == endpoints.senderPort {
                    let isAudioRTP = Self.isAudioRTPPacket(buf, length: n, expectedPayloadType: endpoints.expectedAudioPayloadType)
                    if isAudioRTP {
                        senderAudioRTPPacketsCounter.addAndFetch(1)
                    }
                    let dropThis: Bool
                    if droppingFlag.load() != 0 {
                        dropThis = true
                    } else if dropSTUNResponsesOnlyFlag.load() != 0 && Self.isSTUNResponse(buf, length: n) {
                        droppedSTUNResponsesCounter.addAndFetch(1)
                        dropThis = true
                    } else {
                        dropThis = false
                    }
                    if !dropThis && endpoints.receiverPort != 0 {
                        if isAudioRTP {
                            forwardedAudioRTPCounter.addAndFetch(1)
                        } else if Self.isDTLSPacket(buf, length: n) {
                            forwardedDTLSCounter.addAndFetch(1)
                        }
                        if !endpoints.senderIcePwd.isEmpty {
                            rewriteSTUNResponseMappedPort(
                                &buf,
                                length: n,
                                mappedPort: endpoints.receiverPort,
                                responderIcePwd: endpoints.senderIcePwd
                            )
                        }
                        var dst = sockaddr_in()
                        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        dst.sin_family = sa_family_t(AF_INET)
                        dst.sin_addr = bindAddr
                        dst.sin_port = endpoints.receiverPort.bigEndian
                        _ = withUnsafePointer(to: &dst) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.sendto(fdToReceiver, &buf, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }

            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fdToReceiver, &buf, buf.count, 0, $0, &fromLen)
                    }
                }
                if n > 0
                    && from.sin_addr.s_addr == bindAddr.s_addr
                    && UInt16(bigEndian: from.sin_port) == endpoints.receiverPort
                    && endpoints.senderPort != 0 {
                    let dropThis: Bool
                    if droppingFlag.load() != 0 {
                        dropThis = true
                    } else if dropSTUNResponsesOnlyFlag.load() != 0 && Self.isSTUNResponse(buf, length: n) {
                        droppedSTUNResponsesCounter.addAndFetch(1)
                        dropThis = true
                    } else {
                        dropThis = false
                    }
                    if !dropThis {
                        if Self.isDTLSPacket(buf, length: n) {
                            forwardedDTLSCounter.addAndFetch(1)
                        }
                        if !endpoints.receiverIcePwd.isEmpty {
                            rewriteSTUNResponseMappedPort(
                                &buf,
                                length: n,
                                mappedPort: endpoints.senderPort,
                                responderIcePwd: endpoints.receiverIcePwd
                            )
                        }
                        var dst = sockaddr_in()
                        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        dst.sin_family = sa_family_t(AF_INET)
                        dst.sin_addr = bindAddr
                        dst.sin_port = endpoints.senderPort.bigEndian
                        _ = withUnsafePointer(to: &dst) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.sendto(fdToSender, &buf, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
    }
}

private final class MutableBoundaryChecker: BoundaryInterfaceChecking, @unchecked Sendable {
    private let valid = RTAtomicInt32(1)
    private let expectedAddress: String
    private let expectedIndex: UInt32

    init(address: String, index: UInt32) {
        self.expectedAddress = address
        self.expectedIndex = index
    }

    func setValid(_ isValid: Bool) {
        valid.store(isValid ? 1 : 0)
    }

    func verify(localAddress: String, interfaceIndex: UInt32) -> Bool {
        valid.load() != 0 && localAddress == expectedAddress && interfaceIndex == expectedIndex
    }
}

private final class LinkEventCollector: @unchecked Sendable {
    private let expectedBoundary: LinkBoundary
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var events: [LinkEvent] = []
        var controlMessages: [Control] = []
        var closedReasons: [SignalFailure] = []
        var packetCounts: [UInt64] = []
        /// authorization is recorded strictly from `RTCLinkMilestone.boundaryVerified`,
        /// NEVER from `.transport` events (which can carry a same-address wrong-port mismatch).
        var boundaryVerifiedMilestoneCount: Int = 0
        var observedTransportBoundaries: [LinkBoundary] = []
        var mismatchBoundaries: [LinkBoundary] = []
        var channelOpened: Bool = false
    }

    init(expectedBoundary: LinkBoundary) {
        self.expectedBoundary = expectedBoundary
    }

    /// Attaches both event and milestone observers to `link`.
    func attach(to link: RTCLink) {
        link.onEvent = { [self] event in
            self.record(event)
        }
        link.testingOnMilestone = { [self] milestone, _ in
            self.recordMilestone(milestone)
        }
    }

    func recordMilestone(_ milestone: RTCLinkMilestone) {
        guard milestone == .boundaryVerified else { return }
        lock.withLock { state in
            state.boundaryVerifiedMilestoneCount += 1
        }
    }

    func record(_ event: LinkEvent) {
        lock.withLock { state in
            state.events.append(event)
            switch event {
            case .channelOpen:
                state.channelOpened = true
            case .control(let c):
                state.controlMessages.append(c)
            case .packets(let n):
                state.packetCounts.append(n)
            case .closed(let reason):
                state.closedReasons.append(reason)
            case .transport(_, _, let selected):
                // keep `.transport` strictly for mismatch/diagnostic observation.
                if let selected {
                    state.observedTransportBoundaries.append(selected)
                    if selected != expectedBoundary {
                        state.mismatchBoundaries.append(selected)
                    }
                }
            default:
                break
            }
        }
    }

    var controlMessages: [Control] { lock.withLock { $0.controlMessages } }
    var closedReasons: [SignalFailure] { lock.withLock { $0.closedReasons } }
    var packetCounts: [UInt64] { lock.withLock { $0.packetCounts } }
    var boundaryVerifiedMilestoneCount: Int { lock.withLock { $0.boundaryVerifiedMilestoneCount } }
    var observedTransportBoundaries: [LinkBoundary] { lock.withLock { $0.observedTransportBoundaries } }
    var mismatchBoundaries: [LinkBoundary] { lock.withLock { $0.mismatchBoundaries } }
    var everVerifiedExpectedBoundary: Bool { lock.withLock { $0.boundaryVerifiedMilestoneCount > 0 } }
    var channelOpened: Bool { lock.withLock { $0.channelOpened } }
}

final class RTCLinkIntegrationTests: XCTestCase {
    private var tailscaleAddress: String {
        ProcessInfo.processInfo.environment["MICLINK_TAILSCALE_IP"] ?? "100.64.10.1"
    }

    private func requireTailscaleBoundary() throws -> LinkBoundary {
        guard let index = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: tailscaleAddress) else {
            throw XCTSkip("Tailscale address \(tailscaleAddress) not present on this host")
        }
        return LinkBoundary(local: tailscaleAddress, remote: tailscaleAddress, index: index)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 10.0,
        pollIntervalMs: UInt64 = 25,
        _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000.0)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
        }
        return condition()
    }

    /// Establishes a verified sender+receiver pair on single-host macOS.
    /// The Mac receiver strips remote candidates from the Offer and
    /// never probes `en0`, so `acceptOfferAndPrepareAnswer` never hits `.boundaryViolation`.
    /// On single-host macOS, however, the Mac *sender* still has un-maskable `en0`
    /// (`ADAPTER_TYPE_UNKNOWN`), so post-`applyAnswer` can still close on `.boundaryViolation`
    /// when sender's `en0` wins via the VM host NAT. This helper asserts zero audio leaked on any
    /// such sender `en0` closure and opens a fresh link.
    ///
    /// Tests where this single-machine Mac-as-sender retry stays:
    /// - `testFullLinkOverTailscaleWithCodecGatherSDPAndControlChannel`
    /// - `testTwoOverlappingLinksAliveAtOnceWithLiveSwitch`
    /// - `testVaryingCaptureFrameSizes128To512OverLiveWebRTC`
    /// - `testWrongSelectedPairMidCallClosesConnectedLinkImmediately`
    /// - `testBoundaryLossRecheckClosesConnectedLink`
    /// - `testMalformedControlMessageOverLiveChannelClosesLink`
    /// - `testEarlyFetchStatisticsAndRecheckBeforeConnectDoNotBreakLiveCertificateVerification`
    /// - `testReceiverFirstPingAfterMacReady`
    /// - `testReceiverFirstPingBeforeMacReady`
    /// - `testReceiverSpoofedSTUNWithWrongCredentialsChangesNothing`
    private func establishSingleMachineLink(
        boundary: LinkBoundary,
        fanOut: CaptureFanOut,
        playoutRouter: PlayoutRouter,
        senderConfig: RTCLinkConfiguration = RTCLinkConfiguration(),
        receiverConfig: RTCLinkConfiguration = RTCLinkConfiguration(),
        requireControlChannel: Bool = true,
        maxAttempts: Int = 5
    ) async throws -> (
        sender: RTCLink,
        receiver: RTCLink,
        senderCollector: LinkEventCollector,
        receiverCollector: LinkEventCollector,
        offer: PreparedSDP,
        answer: PreparedSDP
    ) {
        for attempt in 1...maxAttempts {
            let senderCollector = LinkEventCollector(expectedBoundary: boundary)
            let receiverCollector = LinkEventCollector(expectedBoundary: boundary)
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: senderConfig)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: receiverConfig)
            senderCollector.attach(to: sender)
            receiverCollector.attach(to: receiver)

            let offerResult = await sender.prepareOffer()
            guard case .success(let off) = offerResult else {
                sender.close(); receiver.close()
                XCTFail("prepareOffer failed on attempt \(attempt): \(offerResult)")
                throw SignalFailure.internalError
            }

            // receiver strips Offer candidates and never probes en0, so no retry here.
            let answerResult = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
            guard case .success(let ans) = answerResult else {
                sender.close(); receiver.close()
                XCTFail("acceptOfferAndPrepareAnswer failed on attempt \(attempt): \(answerResult)")
                throw SignalFailure.internalError
            }

            let applyResult = await sender.applyAnswer(ans.sdpData)
            if case .failure(.boundaryViolation) = applyResult {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "Zero audio may leak on en0 guard closure")
                XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0)
                sender.close(); receiver.close()
                continue
            }
            guard case .success = applyResult else {
                sender.close(); receiver.close()
                XCTFail("applyAnswer failed on attempt \(attempt): \(applyResult)")
                throw SignalFailure.internalError
            }

            let settled = await waitUntil(timeoutSeconds: 20.0) {
                let ready = sender.isBoundaryVerified
                    && receiver.isBoundaryVerified
                    && sender.isAudioGateOpen
                    && (!requireControlChannel || (sender.isControlChannelOpen && receiver.isControlChannelOpen))
                return ready || sender.isClosed || receiver.isClosed
            }
            if settled && !sender.isClosed && !receiver.isClosed
                && sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isAudioGateOpen
                && (!requireControlChannel || (sender.isControlChannelOpen && receiver.isControlChannelOpen)) {
                return (sender, receiver, senderCollector, receiverCollector, off, ans)
            }

            let wasViolation = sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0
                || senderCollector.closedReasons.contains(.boundaryViolation)
                || receiverCollector.closedReasons.contains(.boundaryViolation)
            XCTAssertTrue(wasViolation, "Attempt \(attempt) failed without boundaryViolation: txClosed=\(senderCollector.closedReasons) rxClosed=\(receiverCollector.closedReasons)")
            if !senderCollector.everVerifiedExpectedBoundary && !sender.isBoundaryVerified {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "Zero audio may leak before sender verification")
                XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0)
            }
            if receiver.boundaryViolationCount > 0 || receiver.isClosed {
                XCTAssertFalse(receiver.isBoundaryVerified)
                XCTAssertFalse(receiver.isAudioGateOpen)
            }
            sender.close(); receiver.close()
        }
        XCTFail("Could not establish verified single-machine Tailscale link after \(maxAttempts) attempts")
        throw SignalFailure.unavailable
    }

    // MARK: - 1. Full end-to-end Tailscale link: gate, SDP size, gather time, negotiated codec, ctl, synthetic audio, rx packets

    func testFullLinkOverTailscaleWithCodecGatherSDPAndControlChannel() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()

        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)

        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        // First verify a brand-new sender starts gated CLOSED and delivers ZERO audio before verification!
        do {
            let probeSender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            XCTAssertFalse(probeSender.isAudioGateOpen)
            XCTAssertFalse(probeSender.isBoundaryVerified)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(probeSender.captureAdapter?.deliveredCallbacks ?? -1, 0)
            probeSender.close()
            XCTAssertEqual(probeSender.captureAdapter?.deliveredCallbacks ?? -1, 0)
        }

        let loggedCodec = OSAllocatedUnfairLock<NegotiatedAudioCodec?>(initialState: nil)
        var senderConfig = RTCLinkConfiguration(statsPollIntervalMs: 150)
        senderConfig.onNegotiatedCodecLogged = { codec in
            loggedCodec.withLock { $0 = codec }
        }
        let receiverConfig = RTCLinkConfiguration(statsPollIntervalMs: 150)

        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            senderConfig: senderConfig,
            receiverConfig: receiverConfig,
            requireControlChannel: true
        )
        let sender = link.sender
        let receiver = link.receiver
        let senderCollector = link.senderCollector
        let receiverCollector = link.receiverCollector
        let preparedOffer = link.offer
        let preparedAnswer = link.answer
        defer { sender.close(); receiver.close() }

        XCTAssertGreaterThan(preparedOffer.byteCount, 200)
        XCTAssertLessThanOrEqual(preparedOffer.byteCount, Timing.maxSDPBytes)
        XCTAssertTrue(preparedOffer.validated.sdp.contains("a=sendonly"))
        XCTAssertTrue(preparedOffer.validated.sdp.contains("c=IN IP4 \(tailscaleAddress)"))
        XCTAssertTrue(preparedOffer.validated.sdp.contains("useinbandfec=1;usedtx=0;stereo=0;sprop-stereo=0;maxaveragebitrate=32000"))
        XCTAssertTrue(preparedOffer.validated.sdp.contains("a=ptime:20"))
        XCTAssertFalse(preparedOffer.validated.sdp.lowercased().contains("red/48000"))

        XCTAssertGreaterThan(preparedAnswer.byteCount, 200)
        XCTAssertLessThanOrEqual(preparedAnswer.byteCount, Timing.maxSDPBytes)
        XCTAssertTrue(preparedAnswer.validated.sdp.contains("a=recvonly"))
        XCTAssertTrue(preparedAnswer.validated.sdp.contains("c=IN IP4 \(tailscaleAddress)"))

        // Route receiver playout ONLY AFTER verification.
        playoutRouter.route(to: receiver.playoutAdapter)

        // 5. Exchange strict wire-protocol control messages both ways (including `recovering`) + verify stale seq is dropped.
        XCTAssertTrue(sender.sendControl(.state(seq: 1, ack: 0, capture: CaptureStateWireName.name(for: .recovering), muted: false, muteRev: 0)))
        XCTAssertTrue(sender.sendControl(.state(seq: 2, ack: 0, capture: CaptureStateWireName.name(for: .running), muted: false, muteRev: 0)))
        XCTAssertTrue(sender.sendControl(.ping(seq: 3, ns: 999_001)))
        // Send a stale seq (1 <= 3) from sender: receiver must drop it.
        XCTAssertTrue(sender.sendControl(.state(seq: 1, ack: 0, capture: "off", muted: true, muteRev: 1)))

        let rxGotCtl = await waitUntil(timeoutSeconds: 10.0) {
            receiverCollector.controlMessages.count >= 3
        }
        XCTAssertTrue(rxGotCtl)
        XCTAssertEqual(receiverCollector.controlMessages, [
            .state(seq: 1, ack: 0, capture: "recovering", muted: false, muteRev: 0),
            .state(seq: 2, ack: 0, capture: "running", muted: false, muteRev: 0),
            .ping(seq: 3, ns: 999_001),
        ])

        XCTAssertTrue(receiver.sendControl(.health(seq: 1, ack: 1, rx: receiver.receivedAudioPackets, selected: true, output: true)))
        XCTAssertTrue(receiver.sendControl(.pong(seq: 2, ns: 999_001)))
        let txGotCtl = await waitUntil(timeoutSeconds: 10.0) {
            senderCollector.controlMessages.count >= 2
        }
        XCTAssertTrue(txGotCtl)
        XCTAssertEqual(senderCollector.controlMessages.last, .pong(seq: 2, ns: 999_001))

        // 6. Wait (up to 20 s) for synthetic audio RTP packets, decoded playout, and measured codec stats to settle.
        var settledTxStats: RTCStatisticsSnapshot?
        var settledRxStats: RTCStatisticsSnapshot?
        let statsDeadline = DispatchTime.now().uptimeNanoseconds + 20_000_000_000
        while DispatchTime.now().uptimeNanoseconds < statsDeadline {
            let curTx = await sender.fetchStatistics()
            let curRx = await receiver.fetchStatistics()
            settledTxStats = curTx
            settledRxStats = curRx
            if let curTx, let curRx,
               curRx.inboundAudioPacketsReceived > 30,
               (curTx.outboundAudio?.packetsSent ?? 0) > 30,
               !receiverCollector.packetCounts.isEmpty,
               output.nonSilentCallbacks > 20,
               output.peakAbsSample > 1_000,
               loggedCodec.withLock({ $0?.hasMeasuredMedia == true }) {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let txStats = settledTxStats
        let rxStats = settledRxStats
        guard let txStats, let rxStats else {
            XCTFail("Expected stats snapshots")
            return
        }

        // Verify negotiated codec readback.
        let codec = rxStats.negotiatedCodec ?? txStats.negotiatedCodec
        XCTAssertNotNil(codec)
        XCTAssertEqual(codec?.mimeType.lowercased(), "audio/opus")
        XCTAssertEqual(codec?.clockRate, 48_000)
        XCTAssertTrue(codec?.sdpFmtpLine?.contains("useinbandfec=1") == true)
        XCTAssertTrue(codec?.sdpFmtpLine?.contains("maxaveragebitrate=32000") == true)

        // Verify actual audio RTP packets counted and advancing monotonically.
        XCTAssertNotNil(receiver.firstAudioPacketCallbackMonotonicNsForTesting, "LKRTCRtpReceiverDelegate first-packet callback must fire and timestamp separately")
        XCTAssertGreaterThan(rxStats.inboundAudioPacketsReceived, 30)
        XCTAssertGreaterThan(txStats.outboundAudio?.packetsSent ?? 0, 30)
        XCTAssertFalse(receiverCollector.packetCounts.isEmpty)
        if receiverCollector.packetCounts.count > 1 {
            for i in 1..<receiverCollector.packetCounts.count {
                XCTAssertGreaterThan(receiverCollector.packetCounts[i], receiverCollector.packetCounts[i - 1])
            }
        }

        // Verify decoded non-silent audio reached CountingLoopbackOutput!
        XCTAssertGreaterThan(output.nonSilentCallbacks, 20)
        XCTAssertGreaterThan(output.peakAbsSample, 1_000)

        // Verify selected candidate pair & DTLS certificate fingerprint in stats:
        // Sender strictly host<->host with exact Tailscale IPv4s and exact Offer/Answer ports.
        XCTAssertEqual(txStats.transport?.dtlsState, "connected")
        XCTAssertEqual(txStats.transport?.selectedPair?.localCandidateType, "host")
        XCTAssertEqual(txStats.transport?.selectedPair?.remoteCandidateType, "host")
        XCTAssertEqual(txStats.transport?.selectedPair?.localAddress, tailscaleAddress)
        XCTAssertEqual(txStats.transport?.selectedPair?.remoteAddress, tailscaleAddress)
        XCTAssertEqual(txStats.transport?.selectedPair?.localPort, preparedOffer.validated.bundleCandidatePorts.first)
        XCTAssertEqual(txStats.transport?.selectedPair?.remotePort, preparedAnswer.validated.bundleCandidatePorts.first)
        XCTAssertEqual(txStats.transport?.remoteCertificateFingerprint, preparedAnswer.sha256Fingerprint)

        // Receiver: local host/udp on Tailscale IP + Answer port; remote prflx/udp on Offer port with redacted address.
        XCTAssertEqual(rxStats.transport?.dtlsState, "connected")
        XCTAssertEqual(rxStats.transport?.selectedPair?.localCandidateType, "host")
        XCTAssertEqual(rxStats.transport?.selectedPair?.localAddress, tailscaleAddress)
        XCTAssertEqual(rxStats.transport?.selectedPair?.localPort, preparedAnswer.validated.bundleCandidatePorts.first)
        XCTAssertEqual(rxStats.transport?.selectedPair?.localProtocol, "udp")
        XCTAssertEqual(rxStats.transport?.selectedPair?.remoteCandidateType, "prflx")
        XCTAssertEqual(rxStats.transport?.selectedPair?.remotePort, preparedOffer.validated.bundleCandidatePorts.first)
        XCTAssertTrue(SelectedCandidatePairSnapshot.isRedactedAddress(rxStats.transport?.selectedPair?.remoteAddress ?? "non-redacted"))
        XCTAssertEqual(rxStats.transport?.remoteCertificateFingerprint, preparedOffer.sha256Fingerprint)

        // Verify codec callback fired ONLY with measured packet time and bitrate (and no raw fmtp in summary).
        let logged = loggedCodec.withLock { $0 }
        XCTAssertNotNil(logged)
        XCTAssertTrue(logged?.hasMeasuredMedia == true)
        XCTAssertFalse(logged?.diagnosticSummary.contains("fmtp") == true)

        print(String(
            format: "TAILSCALE_LINK_METRICS gatherMs=(offer:%.1f,answer:%.1f) sdpBytes=(offer:%d,answer:%d) rxPkts=%llu txPkts=%llu peak=%d rttMs=%.2f %@",
            preparedOffer.gatherDurationMs,
            preparedAnswer.gatherDurationMs,
            preparedOffer.byteCount,
            preparedAnswer.byteCount,
            rxStats.inboundAudioPacketsReceived,
            txStats.outboundAudio?.packetsSent ?? 0,
            output.peakAbsSample,
            rxStats.roundTripTimeMs ?? -1,
            codec?.diagnosticSummary ?? "codec=nil"
        ))
    }

    // MARK: - 2. Two overlapping links alive simultaneously (A + B) with live playout route switch

    func testTwoOverlappingLinksAliveAtOnceWithLiveSwitch() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()

        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)

        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        // Establish two overlapping verified links (A + B) concurrently!
        // On single-machine macOS VMs where host runs Tailscale, ~4-9% of links close immediately
        // on un-maskable en0 via the zero-grace boundary-mismatch rule; retry setup if that happens (asserting 0 leaked audio).
        var pairA: (sender: RTCLink, receiver: RTCLink, offer: PreparedSDP, answer: PreparedSDP)?
        var pairB: (sender: RTCLink, receiver: RTCLink, offer: PreparedSDP, answer: PreparedSDP)?
        for attempt in 1...6 {
            let senderA = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiverA = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
            let senderB = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiverB = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)

            async let offerA = senderA.prepareOffer()
            async let offerB = senderB.prepareOffer()
            let (resOfferA, resOfferB) = await (offerA, offerB)
            guard case .success(let offA) = resOfferA, case .success(let offB) = resOfferB else {
                senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                XCTFail("Dual offers failed on attempt \(attempt)")
                return
            }
            // Fresh distinct certificates per link!
            XCTAssertNotEqual(offA.sha256Fingerprint, offB.sha256Fingerprint)

            async let ansA = receiverA.acceptOfferAndPrepareAnswer(offA.sdpData)
            async let ansB = receiverB.acceptOfferAndPrepareAnswer(offB.sdpData)
            let (resAnsA, resAnsB) = await (ansA, ansB)

            // receiver strips remote candidates from Offer and never probes en0.
            guard case .success(let aA) = resAnsA, case .success(let aB) = resAnsB else {
                senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                XCTFail("Dual answers failed on attempt \(attempt): A=\(resAnsA) B=\(resAnsB)")
                return
            }
            XCTAssertNotEqual(aA.sha256Fingerprint, aB.sha256Fingerprint)

            var hadBoundaryViolation = false
            async let applyA = senderA.applyAnswer(aA.sdpData)
            async let applyB = senderB.applyAnswer(aB.sdpData)
            let (resApplyA, resApplyB) = await (applyA, applyB)
            switch resApplyA {
            case .success: break
            case .failure(.boundaryViolation): hadBoundaryViolation = true
            case .failure(let err):
                senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                XCTFail("Apply A failed on attempt \(attempt): \(err)")
                return
            }
            switch resApplyB {
            case .success: break
            case .failure(.boundaryViolation): hadBoundaryViolation = true
            case .failure(let err):
                senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                XCTFail("Apply B failed on attempt \(attempt): \(err)")
                return
            }
            if hadBoundaryViolation {
                XCTAssertEqual(senderA.captureAdapter?.deliveredCallbacks ?? -1, 0)
                XCTAssertEqual(senderB.captureAdapter?.deliveredCallbacks ?? -1, 0)
                senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                continue
            }

            let settled = await waitUntil(timeoutSeconds: 10.0) {
                let allReady = senderA.isBoundaryVerified && receiverA.isBoundaryVerified
                    && senderB.isBoundaryVerified && receiverB.isBoundaryVerified
                    && senderA.isAudioGateOpen && senderB.isAudioGateOpen
                let anyClosed = senderA.isClosed || receiverA.isClosed || senderB.isClosed || receiverB.isClosed
                return allReady || anyClosed
            }
            if settled
                && senderA.isBoundaryVerified && receiverA.isBoundaryVerified
                && senderB.isBoundaryVerified && receiverB.isBoundaryVerified
                && senderA.isAudioGateOpen && senderB.isAudioGateOpen
                && !senderA.isClosed && !receiverA.isClosed && !senderB.isClosed && !receiverB.isClosed {
                pairA = (senderA, receiverA, offA, aA)
                pairB = (senderB, receiverB, offB, aB)
                break
            }

            let anyViolation = senderA.boundaryViolationCount > 0 || receiverA.boundaryViolationCount > 0
                || senderB.boundaryViolationCount > 0 || receiverB.boundaryViolationCount > 0
            XCTAssertTrue(anyViolation, "Attempt \(attempt) closed without boundaryViolation")
            if senderA.boundaryViolationCount > 0 || receiverA.boundaryViolationCount > 0 {
                XCTAssertEqual(senderA.captureAdapter?.deliveredCallbacks ?? -1, 0)
            }
            if senderB.boundaryViolationCount > 0 || receiverB.boundaryViolationCount > 0 {
                XCTAssertEqual(senderB.captureAdapter?.deliveredCallbacks ?? -1, 0)
            }
            senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
        }

        guard let (senderA, receiverA, _, _) = pairA, let (senderB, receiverB, _, _) = pairB else {
            XCTFail("All 4 overlapping peers should verify simultaneously")
            return
        }
        defer {
            senderA.close(); receiverA.close()
            senderB.close(); receiverB.close()
        }

        // Route A to output while B drains on its 10 ms timer.
        playoutRouter.route(to: receiverA.playoutAdapter)
        let bothFlowing = await waitUntil(timeoutSeconds: 20.0) {
            receiverA.receivedAudioPackets > 20 && receiverB.receivedAudioPackets > 20 && output.nonSilentCallbacks > 5
        }
        XCTAssertTrue(bothFlowing, "Both Link A and Link B must carry audio simultaneously")
        XCTAssertGreaterThan(receiverB.playoutAdapter?.drainTickCount ?? 0, 0)
        XCTAssertGreaterThan(output.nonSilentCallbacks, 5)

        // Switch playout route live from A -> B and close A!
        playoutRouter.route(to: receiverB.playoutAdapter)
        senderA.close()
        receiverA.close()

        output.resetCounters()
        let rxBBefore = receiverB.receivedAudioPackets
        let bContinues = await waitUntil(timeoutSeconds: 20.0) {
            receiverB.receivedAudioPackets > rxBBefore + 20 && output.nonSilentCallbacks > 15
        }
        XCTAssertTrue(bContinues, "Link B must seamlessly deliver non-silent audio after A closes")
        XCTAssertGreaterThan(output.peakAbsSample, 1_000)
    }

    // MARK: - 3. Varying capture frame sizes (128..512) over live WebRTC

    func testVaryingCaptureFrameSizes128To512OverLiveWebRTC() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        captureStream.setFrameSizeSequence([128, 192, 256, 320, 384, 480, 512])
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread(timing: StreamTiming(
            PCMFormat(sampleRate: 48_000, channels: 1),
            buffer: 512.0 / 48_000.0,
            latency: 0.005
        ))

        let output = CountingLoopbackOutput()
        output.setFrameSizeSequence([128, 256, 480, 512])
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)

        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            requireControlChannel: false
        )
        let sender = link.sender
        let receiver = link.receiver
        defer { sender.close(); receiver.close() }

        playoutRouter.route(to: receiver.playoutAdapter)

        let receivedAudio = await waitUntil(timeoutSeconds: 20.0) {
            receiver.receivedAudioPackets > 25 && output.nonSilentCallbacks > 15
        }
        XCTAssertTrue(receivedAudio)
        XCTAssertGreaterThan(output.peakAbsSample, 500)
    }

    // MARK: - 4. Wrong pair, interface mismatch, foreign SDP, and malformed ctl close the link

    func testWrongInterfaceIndexNeverOpensGateAndClosesLink() async throws {
        let realBoundary = try requireTailscaleBoundary()
        // Deliberately wrong interface index on sender!
        let wrongIndexBoundary = LinkBoundary(
            local: realBoundary.localAddress,
            remote: realBoundary.remoteAddress,
            index: realBoundary.localInterfaceIndex + 777
        )

        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()

        let playoutRouter = PlayoutRouter()
        defer { captureStream.stopSyntheticToneThread() }

        // receiver strips Offer candidates and never fails acceptOfferAndPrepareAnswer on en0,
        // and sender has a deliberately wrong interface index so sender ALWAYS closes with .boundaryViolation
        // without needing any retry loop.
        let senderCollector = LinkEventCollector(expectedBoundary: wrongIndexBoundary)
        let sender = try RTCLink.makeSender(boundary: wrongIndexBoundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: realBoundary, playoutRouter: playoutRouter)
        senderCollector.attach(to: sender)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer() else {
            XCTFail("prepareOffer failed")
            return
        }
        let ansRes = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
        guard case .success(let ans) = ansRes else {
            XCTFail("acceptOfferAndPrepareAnswer failed: \(ansRes)")
            return
        }
        let applyRes = await sender.applyAnswer(ans.sdpData)
        if case .failure(.boundaryViolation) = applyRes {
            XCTAssertFalse(sender.isAudioGateOpen)
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
            XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0)
            XCTAssertGreaterThanOrEqual(sender.boundaryViolationCount, 1)
            return
        }
        guard case .success = applyRes else {
            XCTFail("applyAnswer failed: \(applyRes)")
            return
        }

        // As soon as ICE selects a pair on 100.64.10.1 (or en0), sender detects wrong interface/address and closes!
        let closedOnViolation = await waitUntil(timeoutSeconds: 10.0) {
            sender.isClosed && senderCollector.closedReasons.contains(.boundaryViolation)
        }
        XCTAssertTrue(closedOnViolation, "Wrong interface index must close link with boundaryViolation")
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "Zero audio frames may leak before verification (persistent adapter counter)")
        XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0, "Zero audio frames may leak before verification (persistent adapter counter)")
        XCTAssertGreaterThanOrEqual(sender.boundaryViolationCount, 1)
    }

    func testWrongSelectedPairMidCallClosesConnectedLinkImmediately() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        defer { captureStream.stopSyntheticToneThread() }

        let playoutRouter = PlayoutRouter()

        // Establish a verified link first (retry setup on macOS single-host en0 VM-NAT race, verifying 0 leaked audio).
        let mutableChecker = MutableBoundaryChecker(address: boundary.localAddress, index: boundary.localInterfaceIndex)
        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            senderConfig: RTCLinkConfiguration(interfaceChecker: mutableChecker),
            requireControlChannel: false
        )
        let sender = link.sender
        let receiver = link.receiver
        let senderCollector = link.senderCollector
        defer { sender.close(); receiver.close() }

        // Inject a wrong selected candidate pair (foreign LAN IP 192.168.50.9) mid-call!
        sender.injectSelectedPairForTesting(
            localSDP: "candidate:1 1 udp 2122260223 192.168.50.9 51000 typ host",
            remoteSDP: "candidate:2 1 udp 2122260223 192.168.50.10 52000 typ host"
        )

        let closed = await waitUntil(timeoutSeconds: 10.0) {
            sender.isClosed && senderCollector.closedReasons.contains(.boundaryViolation)
        }
        XCTAssertTrue(closed, "Wrong selected candidate pair must close link with boundaryViolation")
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertFalse(sender.isBoundaryVerified)
        XCTAssertGreaterThanOrEqual(sender.boundaryViolationCount, 1)
    }

    func testBoundaryLossRecheckClosesConnectedLink() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        defer { captureStream.stopSyntheticToneThread() }

        let playoutRouter = PlayoutRouter()

        // Establish a verified link first (retry setup on macOS single-host en0 VM-NAT race, verifying 0 leaked audio).
        let mutableChecker = MutableBoundaryChecker(address: boundary.localAddress, index: boundary.localInterfaceIndex)
        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            senderConfig: RTCLinkConfiguration(interfaceChecker: mutableChecker),
            requireControlChannel: false
        )
        let sender = link.sender
        let receiver = link.receiver
        let senderCollector = link.senderCollector
        defer { sender.close(); receiver.close() }

        // Simulate Tailscale interface disappearance and trigger boundary recheck.
        mutableChecker.setValid(false)
        sender.recheckBoundary()

        let closed = await waitUntil(timeoutSeconds: 10.0) {
            sender.isClosed && senderCollector.closedReasons.contains(.boundaryViolation)
        }
        XCTAssertTrue(closed, "Boundary loss during recheck must immediately close the link")
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertGreaterThanOrEqual(sender.boundaryViolationCount, 1)
    }

    func testForeignRemoteSDPRejectedBeforeApplying() async throws {
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut()
        let playoutRouter = PlayoutRouter()
        let receiverCollector = LinkEventCollector(expectedBoundary: boundary)

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiverCollector.attach(to: receiver)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer() else {
            XCTFail("prepareOffer failed")
            return
        }

        // Tamper offer by injecting a foreign LAN candidate.
        let tampered = off.validated.sdp.replacingOccurrences(
            of: "a=end-of-candidates",
            with: "a=candidate:99 1 udp 12345 192.168.0.2 50000 typ host\r\na=end-of-candidates"
        )
        let result = await receiver.acceptOfferAndPrepareAnswer(Data(tampered.utf8))
        guard case .failure(let failure) = result else {
            XCTFail("Expected boundaryViolation failure for foreign candidate")
            return
        }
        XCTAssertEqual(failure, .boundaryViolation)
        XCTAssertTrue(receiver.isClosed)
        XCTAssertGreaterThanOrEqual(receiver.boundaryViolationCount, 1)
    }

    func testMalformedControlMessageOverLiveChannelClosesLink() async throws {
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut()
        let playoutRouter = PlayoutRouter()

        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            requireControlChannel: true
        )
        let sender = link.sender
        let receiver = link.receiver
        let receiverCollector = link.receiverCollector
        defer { sender.close(); receiver.close() }

        // Send a wrong-direction message (receiver-only "health" sent by sender) over live `ctl` channel.
        XCTAssertTrue(sender.sendRawControlTextForTesting(#"{"v":2,"t":"health","seq":1,"ack":0,"rx":0,"selected":false,"output":false}"#))

        let rxClosed = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isClosed && receiverCollector.closedReasons.contains(.malformed)
        }
        XCTAssertTrue(rxClosed, "Wrong-direction ctl message must close the link with .malformed")
    }

    func testProtocolV2MuteRequestRoundTripsAndV1OrUnknownControlClosesLink() async throws {
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut()
        let playoutRouter = PlayoutRouter()

        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            requireControlChannel: true
        )
        let sender = link.sender
        let receiver = link.receiver
        let senderCollector = link.senderCollector
        let receiverCollector = link.receiverCollector
        defer { sender.close(); receiver.close() }

        // 1. Valid protocol v2 `.muteRequest` (R -> I) and `.state` (I -> R) with muteRev round-trip cleanly!
        let muteReq = Control.muteRequest(seq: 1, id: 1, muted: true, muteRev: 0)
        XCTAssertTrue(receiver.sendControl(muteReq))
        let stateReply = Control.state(seq: 1, ack: 0, capture: "running", muted: true, muteRev: 1)
        XCTAssertTrue(sender.sendControl(stateReply))

        let receivedBoth = await waitUntil(timeoutSeconds: 15.0) {
            senderCollector.controlMessages.contains(muteReq) && receiverCollector.controlMessages.contains(stateReply)
        }
        XCTAssertTrue(receivedBoth, "Valid v2 muteRequest and state with muteRev must round-trip cleanly")
        XCTAssertFalse(sender.isClosed)
        XCTAssertFalse(receiver.isClosed)

        // 2. Old protocol v1 frame sent over live `ctl` channel closes with .malformed (no per-feature negotiation).
        XCTAssertTrue(sender.sendRawControlTextForTesting(#"{"v":1,"t":"state","seq":2,"ack":0,"capture":"running","muted":false}"#))
        let rxClosedV1 = await waitUntil(timeoutSeconds: 15.0) {
            receiver.isClosed && receiverCollector.closedReasons.contains(.malformed)
        }
        XCTAssertTrue(rxClosedV1, "Protocol v1 ctl frame must close v2 RTCLink with .malformed")
    }

    func testEarlyFetchStatisticsAndRecheckBeforeConnectDoNotBreakLiveCertificateVerification() async throws {
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let playoutRouter = PlayoutRouter()

        var verifiedCerts = false
        for attempt in 1...5 {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)

            // Hammer fetchStatistics() and recheckBoundary() BEFORE PeerConnection connects!
            let preOfferStats = await sender.fetchStatistics()
            XCTAssertNil(preOfferStats)
            sender.recheckBoundary()
            receiver.recheckBoundary()

            guard case .success(let off) = await sender.prepareOffer() else {
                sender.close(); receiver.close()
                XCTFail("prepareOffer failed on attempt \(attempt)")
                return
            }
            let postOfferStats = await sender.fetchStatistics()
            XCTAssertNil(postOfferStats)
            sender.recheckBoundary()

            let ansRes = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
            guard case .success(let ans) = ansRes else {
                sender.close(); receiver.close()
                XCTFail("acceptOfferAndPrepareAnswer failed on attempt \(attempt): \(ansRes)")
                return
            }
            let preApplyRxStats = await receiver.fetchStatistics()
            XCTAssertNil(preApplyRxStats)
            receiver.recheckBoundary()

            let applyRes = await sender.applyAnswer(ans.sdpData)
            if case .failure(.boundaryViolation) = applyRes {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                sender.close(); receiver.close()
                continue
            }
            guard case .success = applyRes else {
                sender.close(); receiver.close()
                XCTFail("applyAnswer failed on attempt \(attempt): \(applyRes)")
                return
            }

            // Immediately after applyAnswer, before DTLS finishes, fire another fetchStatistics + recheckBoundary.
            _ = await sender.fetchStatistics()
            sender.recheckBoundary()

            // Both ends must STILL verify remote DTLS certificate fingerprints cleanly!
            let ready = await waitUntil(timeoutSeconds: 10.0) {
                (sender.isBoundaryVerified && receiver.isBoundaryVerified)
                    || sender.isClosed
                    || receiver.isClosed
            }
            XCTAssertTrue(ready)
            if !sender.isClosed && !receiver.isClosed {
                let txStats = await sender.fetchStatistics()
                let rxStats = await receiver.fetchStatistics()
                XCTAssertEqual(txStats?.transport?.remoteCertificateFingerprint, ans.sha256Fingerprint)
                XCTAssertEqual(rxStats?.transport?.remoteCertificateFingerprint, off.sha256Fingerprint)
                verifiedCerts = true
                sender.close(); receiver.close()
                break
            } else {
                // If a macOS single-host en0 race closed the link, it must have been caught by boundaryViolation.
                XCTAssertTrue(sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0)
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                sender.close(); receiver.close()
            }
        }
        XCTAssertTrue(verifiedCerts, "Expected live certificate verification to succeed cleanly")
    }

    // MARK: - 5. Teardown repeated 200 times under load!

    func testTeardownRepeated200TimesUnderLoad() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        captureStream.setFrameSizeSequence([128, 256, 480, 512])
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()

        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)

        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        var fullConnectCount = 0
        var verifiedFullConnectCount = 0
        var boundaryGuardClosureCount = 0
        var actuallyCancelledMidNegotiateCount = 0
        var actuallyCancelledMidGatherCount = 0

        for i in 0..<200 {
            let cfg = RTCLinkConfiguration(statsPollIntervalMs: 50)
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: cfg)

            let mode = i % 4
            if mode == 0 {
                // Phase 1 (50 of 200): Trigger cancellation strictly from an observed `.gathering` transition
                // while the gather waiter is still live, and count ONLY cancellations that won before completion.
                let observedGatheringFlag = RTAtomicInt32(0)
                sender.testingHookOnPhaseEntered = { [weak sender] phase in
                    guard phase == .gatheringLocalOffer else { return }
                    observedGatheringFlag.store(1)
                    // Called on sender.workQueue: synchronously cancels live gatherWaiter and schedules
                    // teardown on teardownQueue without deadlocking workQueue.
                    sender?.close()
                }
                let offerResult = await sender.prepareOffer()
                sender.testingHookOnPhaseEntered = nil
                sender.close()
                receiver.close()
                if observedGatheringFlag.load() == 1,
                   sender.testingGatherCancellationWins == 1,
                   case .failure(.cancelled) = offerResult {
                    actuallyCancelledMidGatherCount += 1
                } else {
                    XCTFail("Iteration \(i) did not win cancellation in observed .gathering: observed=\(observedGatheringFlag.load()) wins=\(sender.testingGatherCancellationWins) result=\(offerResult)")
                    return
                }
            } else if mode == 1 {
                // Phase 2 (50 of 200): Require Offer + Answer to succeed, then inject a controllable
                // native `setRemoteDescription` operation, hold its completion truly outstanding,
                // cancel the link, then release the held completion and assert exactly one cancellation
                // and zero subsequent success.
                let offRes = await sender.prepareOffer()
                guard case .success(let off) = offRes else {
                    sender.close(); receiver.close()
                    XCTFail("Iteration \(i) prepareOffer failed before mid-negotiate phase: \(offRes)")
                    return
                }
                XCTAssertEqual(sender.testingGatherCancellationWins, 0, "Completed gather must report 0 cancellation wins")
                let ansRes = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
                guard case .success(let ans) = ansRes else {
                    sender.close(); receiver.close()
                    XCTFail("Iteration \(i) acceptOfferAndPrepareAnswer failed before mid-negotiate phase: \(ansRes)")
                    return
                }

                playoutRouter.route(to: receiver.playoutAdapter)
                let appliedSuccessCount = RTAtomicInt32(0)
                let closedEventCount = RTAtomicInt32(0)
                sender.onEvent = { ev in
                    switch ev {
                    case .applied(.success):
                        appliedSuccessCount.addAndFetch(1)
                    case .closed:
                        closedEventCount.addAndFetch(1)
                    default:
                        break
                    }
                }

                let heldCompletionBox = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
                let nativeOpEntered = RTAtomicInt32(0)
                sender.testingSetRemoteDescriptionOperation = { _, _, completion in
                    heldCompletionBox.withLock { $0 = completion }
                    nativeOpEntered.store(1)
                }

                let applyTask = Task { await sender.applyAnswer(ans.sdpData) }
                let entered = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 1) {
                    nativeOpEntered.load() == 1
                }
                XCTAssertTrue(entered, "Iteration \(i) controllable native setRemoteDescription did not start")

                // Cancel while the native operation's completion is genuinely outstanding!
                sender.close(reason: .cancelled)
                let applyResult = await applyTask.value

                // Now release the late native completion as success and prove zero subsequent success!
                let lateCompletion = heldCompletionBox.withLock { cb -> (@Sendable ((any Error)?) -> Void)? in
                    let c = cb
                    cb = nil
                    return c
                }
                lateCompletion?(nil)
                await sender.flushWorkQueueForTesting()
                sender.testingSetRemoteDescriptionOperation = nil
                receiver.close()

                if nativeOpEntered.load() == 1,
                   sender.testingRemoteDescriptionCancellationWins == 1,
                   appliedSuccessCount.load() == 0,
                   closedEventCount.load() == 1,
                   !sender.hasAppliedAnswerForTesting,
                   case .failure(.cancelled) = applyResult {
                    actuallyCancelledMidNegotiateCount += 1
                } else {
                    XCTFail("Iteration \(i) controllable applyAnswer cancellation failed: entered=\(nativeOpEntered.load()) wins=\(sender.testingRemoteDescriptionCancellationWins) appliedSuccess=\(appliedSuccessCount.load()) closed=\(closedEventCount.load()) hasApplied=\(sender.hasAppliedAnswerForTesting) result=\(applyResult)")
                    return
                }
            } else {
                // Phase 3 (100 of 200): Full verified connection with live audio, ctl, and stats under load!
                // NO retries here — measures exact single-machine boundary-violation closure rate under the zero-grace boundary-mismatch rule.
                fullConnectCount += 1
                let senderEverVerified = RTAtomicInt32(0)
                sender.onEvent = { ev in
                    if case .transport(true, true, let sel) = ev, sel == boundary {
                        senderEverVerified.store(1)
                    }
                }
                let offRes = await sender.prepareOffer()
                guard case .success(let off) = offRes else {
                    sender.close(); receiver.close()
                    XCTFail("Iteration \(i) prepareOffer failed: \(offRes)")
                    return
                }
                let ansRes = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
                guard case .success(let ans) = ansRes else {
                    sender.close(); receiver.close()
                    XCTFail("Iteration \(i) acceptOfferAndPrepareAnswer failed: \(ansRes)")
                    return
                }
                do {
                    let applyRes = await sender.applyAnswer(ans.sdpData)
                    if case .failure(.boundaryViolation) = applyRes {
                        XCTAssertTrue(sender.boundaryViolationCount > 0)
                        XCTAssertFalse(sender.isAudioGateOpen)
                        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                        XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0)
                        boundaryGuardClosureCount += 1
                        sender.close()
                        receiver.close()
                    } else {
                        guard case .success = applyRes else {
                            sender.close(); receiver.close()
                            XCTFail("Iteration \(i) applyAnswer failed: \(applyRes)")
                            return
                        }

                        let settled = await waitUntil(timeoutSeconds: 20.0, pollIntervalMs: 10) {
                            (sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen)
                                || sender.isClosed
                                || receiver.isClosed
                        }
                        XCTAssertTrue(settled, "Iteration \(i) timed out waiting for verification or boundary closure")

                        if sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen {
                            verifiedFullConnectCount += 1
                            playoutRouter.route(to: receiver.playoutAdapter)
                            _ = sender.sendControl(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))

                            // Fire concurrent stats fetches and tear down abruptly while audio + stats + ctl callbacks run!
                            let statsTaskA = Task { await sender.fetchStatistics() }
                            let statsTaskB = Task { await receiver.fetchStatistics() }
                            try await Task.sleep(nanoseconds: 20_000_000)

                            async let closeTx: Void = Task.detached { sender.close() }.value
                            async let closeRx: Void = Task.detached { receiver.close() }.value
                            _ = await (closeTx, closeRx)
                            _ = await statsTaskA.value
                            _ = await statsTaskB.value
                        } else {
                            // On macOS VMs whose host runs Tailscale, un-maskable en0 (ADAPTER_TYPE_UNKNOWN) can
                            // win ICE selection via host NAT; the zero-grace boundary-mismatch rule immediately closes the
                            // violating side with zero unverified audio leaked.
                            let caughtViolation = sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0
                            XCTAssertTrue(caughtViolation, "Iteration \(i) closed unexpectedly without boundary violation")
                            if sender.boundaryViolationCount > 0 || sender.isClosed {
                                XCTAssertFalse(sender.isAudioGateOpen)
                            }
                            if receiver.boundaryViolationCount > 0 || receiver.isClosed {
                                XCTAssertFalse(receiver.isBoundaryVerified)
                                XCTAssertFalse(receiver.isAudioGateOpen)
                            }
                            if senderEverVerified.load() == 0 && !sender.isBoundaryVerified {
                                XCTAssertFalse(sender.isAudioGateOpen)
                                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "No audio may leak before verification (persistent adapter counter)")
                                XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0, "No audio may leak before verification (persistent adapter counter)")
                            }
                            boundaryGuardClosureCount += 1
                            sender.close()
                            receiver.close()
                        }
                    }
                }
            }

            XCTAssertTrue(sender.isClosed)
            XCTAssertTrue(receiver.isClosed)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0, "CaptureFanOut slot leaked at iteration \(i)")
        }

        XCTAssertEqual(actuallyCancelledMidGatherCount, 50, "All 50 mid-gather iterations must actually enter gathering and cancel")
        XCTAssertEqual(actuallyCancelledMidNegotiateCount, 50, "All 50 mid-negotiate iterations must actually enter applyAnswer and cancel")
        XCTAssertEqual(verifiedFullConnectCount + boundaryGuardClosureCount, fullConnectCount)
        XCTAssertGreaterThanOrEqual(verifiedFullConnectCount, 50, "Expected majority of single-machine full connects to verify cleanly")
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000.0
        print(String(
            format: "TEARDOWN_200_PROOF total=200 fullConnect=%d verified=%d en0GuardClosures=%d cancelledMidNegotiate=%d cancelledMidGather=%d elapsed=%.2fs",
            fullConnectCount, verifiedFullConnectCount, boundaryGuardClosureCount, actuallyCancelledMidNegotiateCount, actuallyCancelledMidGatherCount, elapsedSeconds
        ))
    }

    func testPhaseEntryHooksSynchronizeActualMidGatherAndMidApplyCancellation() async throws {
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let router = PlayoutRouter()

        // 1. Mid-gather cancellation triggered strictly from an observed `.gathering` transition
        //    while the gather waiter is still live; counts only winning cancellation before completion.
        do {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            defer { sender.close() }
            let observedGathering = RTAtomicInt32(0)
            sender.testingHookOnPhaseEntered = { [weak sender] phase in
                if phase == .gatheringLocalOffer {
                    observedGathering.store(1)
                    sender?.close(reason: .cancelled)
                }
            }
            let res = await sender.prepareOffer()
            sender.testingHookOnPhaseEntered = nil
            sender.close()
            XCTAssertEqual(observedGathering.load(), 1, "Must observe WebRTC .gathering transition before cancelling")
            XCTAssertEqual(sender.testingGatherCancellationWins, 1, "Cancellation must win before gather completion")
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 0)
            guard case .failure(.cancelled) = res else {
                XCTFail("Expected .failure(.cancelled) when cancelled in observed .gathering, got \(res)")
                return
            }
            XCTAssertTrue(sender.isClosed)
        }

        // 2. Mid-negotiation cancellation with a controllable native `setRemoteDescription` operation
        //    hold completion truly outstanding, cancel, then release the completion
        //    as success and assert exactly ONE cancellation and ZERO subsequent success!
        do {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer(),
                  case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) else {
                XCTFail("Offer/Answer setup must succeed before testing controllable applyAnswer cancellation")
                return
            }
            XCTAssertEqual(sender.testingGatherCancellationWins, 0, "Completed gather must not count as a cancellation win")

            let appliedEvents = OSAllocatedUnfairLock<[Result<Void, SignalFailure>]>(initialState: [])
            let closedEvents = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            sender.onEvent = { ev in
                switch ev {
                case .applied(let r):
                    appliedEvents.withLock { $0.append(r) }
                case .closed(let reason):
                    closedEvents.withLock { $0.append(reason) }
                default:
                    break
                }
            }

            let heldCompletion = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
            let opStartedCount = RTAtomicInt32(0)
            sender.testingSetRemoteDescriptionOperation = { type, _, completion in
                XCTAssertEqual(type, .answer)
                heldCompletion.withLock { $0 = completion }
                opStartedCount.addAndFetch(1)
            }

            let applyFinished = RTAtomicInt32(0)
            let applyTask = Task { () -> Result<Void, SignalFailure> in
                let res = await sender.applyAnswer(ans.sdpData)
                applyFinished.store(1)
                return res
            }

            let started = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 1) {
                opStartedCount.load() == 1
            }
            XCTAssertTrue(started, "Controllable native setRemoteDescription operation must start")
            try await Task.sleep(nanoseconds: 20_000_000)

            // Native operation is STILL genuinely outstanding: applyAnswer must NOT have settled!
            XCTAssertEqual(applyFinished.load(), 0, "applyAnswer must remain pending while native completion is held")
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 0)
            XCTAssertTrue(appliedEvents.withLock { $0.isEmpty })

            // Cancel while the native operation is outstanding!
            sender.close(reason: .cancelled)
            let res = await applyTask.value
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 1, "Cancellation must win exactly once")
            guard case .failure(.cancelled) = res else {
                XCTFail("Expected .failure(.cancelled) when cancelled while native completion is held, got \(res)")
                return
            }
            XCTAssertTrue(sender.isClosed)
            XCTAssertFalse(sender.hasAppliedAnswerForTesting)
            XCTAssertFalse(sender.isBoundaryVerified)

            // NOW release the held native completion as SUCCESS (error == nil) AFTER cancellation!
            let completion = heldCompletion.withLock { cb -> (@Sendable ((any Error)?) -> Void)? in
                let c = cb
                cb = nil
                return c
            }
            XCTAssertNotNil(completion)
            completion?(nil)
            await sender.flushWorkQueueForTesting()
            try await Task.sleep(nanoseconds: 25_000_000)
            sender.testingSetRemoteDescriptionOperation = nil

            // Assert EXACTLY ONE cancellation and ZERO subsequent success!
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 1)
            XCTAssertEqual(closedEvents.withLock { $0 }, [.cancelled])
            XCTAssertFalse(sender.hasAppliedAnswerForTesting, "Late native completion must NOT set hasAppliedAnswer")
            XCTAssertFalse(sender.isBoundaryVerified)
            XCTAssertFalse(sender.isAudioGateOpen)
            let successes = appliedEvents.withLock { list in
                list.filter { if case .success = $0 { return true }; return false }
            }
            XCTAssertTrue(successes.isEmpty, "Late native completion after cancellation must produce ZERO .applied(.success) events")
        }

        // 2b. Positive control for the controllable native operation: releasing WITHOUT cancellation succeeds once!
        do {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer(),
                  case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) else {
                XCTFail("Offer/Answer setup failed for controllable positive control")
                return
            }
            let heldCompletion = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
            let opStarted = RTAtomicInt32(0)
            sender.testingSetRemoteDescriptionOperation = { _, _, completion in
                heldCompletion.withLock { $0 = completion }
                opStarted.store(1)
            }
            let applyTask = Task { await sender.applyAnswer(ans.sdpData) }
            let started = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 1) { opStarted.load() == 1 }
            XCTAssertTrue(started)
            let completion = heldCompletion.withLock { cb -> (@Sendable ((any Error)?) -> Void)? in
                let c = cb; cb = nil; return c
            }
            completion?(nil)
            let res = await applyTask.value
            sender.testingSetRemoteDescriptionOperation = nil
            guard case .success = res else {
                XCTFail("Releasing held native completion without cancellation must succeed, got \(res)")
                return
            }
            XCTAssertTrue(sender.hasAppliedAnswerForTesting)
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 0)
        }

        // 3. Negative proof: closing AFTER gather and applyAnswer have already completed MUST count 0 wins!
        do {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer(),
                  case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData),
                  case .success = await sender.applyAnswer(ans.sdpData) else {
                XCTFail("Completed negotiation setup failed")
                return
            }
            sender.close(reason: .cancelled)
            XCTAssertEqual(sender.testingGatherCancellationWins, 0, "Post-completion close must not count as gather cancellation win")
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 0, "Post-completion close must not count as applyAnswer cancellation win")
        }
    }

    // MARK: - 6. Early/late first ping, wrong port, wrong cert, spoofed STUN, consent expiry

    func testReceiverFirstPingAfterMacReady() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        // Single-machine Mac-as-sender still has un-maskable en0, so retry only on sender en0 post-apply.
        var succeeded = false
        for _ in 1...5 {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer(),
                  case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) else {
                XCTFail("Offer/Answer failed")
                return
            }

            // Wait 400 ms AFTER Mac receiver is completely ready before sender sends its first STUN ping!
            try await Task.sleep(nanoseconds: 400_000_000)
            XCTAssertFalse(receiver.isClosed, "Idle ready Mac receiver must not close while waiting for sender's first ping")
            XCTAssertFalse(receiver.isBoundaryVerified)
            XCTAssertEqual(receiver.boundaryViolationCount, 0)

            let applyRes = await sender.applyAnswer(ans.sdpData)
            if case .failure(.boundaryViolation) = applyRes {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                continue
            }
            guard case .success = applyRes else {
                XCTFail("applyAnswer failed: \(applyRes)")
                return
            }

            let settled = await waitUntil(timeoutSeconds: 10.0) {
                (sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen && receiver.isControlChannelOpen)
                    || sender.isClosed || receiver.isClosed
            }
            if settled && !sender.isClosed && !receiver.isClosed && receiver.isBoundaryVerified {
                playoutRouter.route(to: receiver.playoutAdapter)
                let rxStats = await receiver.fetchStatistics()
                XCTAssertEqual(rxStats?.transport?.selectedPair?.remoteCandidateType, "prflx")
                XCTAssertEqual(rxStats?.transport?.selectedPair?.remotePort, off.validated.bundleCandidatePorts.first)
                XCTAssertEqual(rxStats?.transport?.selectedPair?.localPort, ans.validated.bundleCandidatePorts.first)
                let audioOK = await waitUntil(timeoutSeconds: 10.0) {
                    receiver.receivedAudioPackets >= 5 && output.nonSilentCallbacks >= 3
                }
                XCTAssertTrue(audioOK)
                succeeded = true
                break
            }
            XCTAssertTrue(sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0)
            if !sender.isBoundaryVerified {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
            }
            if receiver.boundaryViolationCount > 0 || receiver.isClosed {
                XCTAssertFalse(receiver.isBoundaryVerified)
                XCTAssertFalse(receiver.isAudioGateOpen)
            }
        }
        XCTAssertTrue(succeeded, "First ping after Mac is ready must connect and verify cleanly")
    }

    func testReceiverFirstPingBeforeMacReady() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        // Pause Mac receiver inside acceptOfferAndPrepareAnswer BEFORE committing localValidatedSDP & hasAppliedAnswer,
        // let sender apply Answer and send its first STUN ping(s) WHILE Mac is not ready yet, then let Mac finish!
        var succeeded = false
        for _ in 1...5 {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer() else {
                XCTFail("prepareOffer failed")
                return
            }

            let hookState = OSAllocatedUnfairLock<(earlyApplyResult: Result<Void, SignalFailure>?, verifiedWhileNotReady: Bool)>(
                initialState: (nil, false)
            )
            receiver.testingHookBeforeAnswerReadyCommit = { [weak sender, weak receiver] preparedAnswer in
                guard let sender, let receiver else { return }
                // Deliver Answer to sender BEFORE Mac receiver has committed its ready state!
                let applyRes = await sender.applyAnswer(preparedAnswer.sdpData)
                // Give sender time to send first STUN pings (and even advance ICE/DTLS) while Mac is STILL not ready!
                try? await Task.sleep(nanoseconds: 200_000_000)
                let prematureVerify = receiver.isBoundaryVerified
                hookState.withLock {
                    $0.earlyApplyResult = applyRes
                    $0.verifiedWhileNotReady = prematureVerify
                }
            }

            let ansRes = await receiver.acceptOfferAndPrepareAnswer(off.sdpData)
            receiver.testingHookBeforeAnswerReadyCommit = nil

            let (earlyApply, verifiedWhileNotReady) = hookState.withLock { ($0.earlyApplyResult, $0.verifiedWhileNotReady) }
            XCTAssertFalse(verifiedWhileNotReady, "Receiver must NOT verify before committing ready Answer state")

            if case .failure(.boundaryViolation) = earlyApply {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                continue
            }
            if case .failure(.cancelled) = ansRes, (sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0) {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
                continue
            }
            guard case .success(let ans) = ansRes, case .success = earlyApply else {
                XCTFail("Unexpected failure: ans=\(ansRes), earlyApply=\(String(describing: earlyApply))")
                return
            }

            let settled = await waitUntil(timeoutSeconds: 10.0) {
                (sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen && receiver.isControlChannelOpen)
                    || sender.isClosed || receiver.isClosed
            }
            if settled && !sender.isClosed && !receiver.isClosed && receiver.isBoundaryVerified {
                playoutRouter.route(to: receiver.playoutAdapter)
                let rxStats = await receiver.fetchStatistics()
                XCTAssertEqual(rxStats?.transport?.selectedPair?.remoteCandidateType, "prflx")
                XCTAssertEqual(rxStats?.transport?.selectedPair?.remotePort, off.validated.bundleCandidatePorts.first)
                XCTAssertEqual(rxStats?.transport?.selectedPair?.localPort, ans.validated.bundleCandidatePorts.first)
                let audioOK = await waitUntil(timeoutSeconds: 10.0) {
                    receiver.receivedAudioPackets >= 5 && output.nonSilentCallbacks >= 3
                }
                XCTAssertTrue(audioOK)
                succeeded = true
                break
            }
            XCTAssertTrue(sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0)
            if !sender.isBoundaryVerified {
                XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
            }
            if receiver.boundaryViolationCount > 0 || receiver.isClosed {
                XCTAssertFalse(receiver.isBoundaryVerified)
                XCTAssertFalse(receiver.isAudioGateOpen)
            }
        }
        XCTAssertTrue(succeeded, "First ping arriving before Mac finishes readiness must verify cleanly once Mac commits")
    }

    func testReceiverWrongOfferPortClosesImmediately() async throws {
        // No .boundaryViolation retry needed here: tampering the Offer port guarantees receiver closes on mismatch!
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let playoutRouter = PlayoutRouter()
        let receiverCollector = LinkEventCollector(expectedBoundary: boundary)

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiverCollector.attach(to: receiver)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer(),
              let realOfferPort = off.validated.bundleCandidatePorts.first else {
            XCTFail("prepareOffer failed")
            return
        }

        // Tamper the Offer's port so the receiver expects a DIFFERENT port than the sender's actual UDP socket!
        let wrongPort: UInt16 = (realOfferPort < 65_000) ? (realOfferPort + 1) : (realOfferPort - 1)
        let tamperedOfferSDP = rewriteCandidatePortInSDP(off.validated.sdp, from: realOfferPort, to: wrongPort)

        guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(tamperedOfferSDP.utf8)) else {
            XCTFail("acceptOfferAndPrepareAnswer should succeed with valid tampered Offer")
            return
        }
        _ = await sender.applyAnswer(ans.sdpData)

        let closedOnViolation = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isClosed && receiverCollector.closedReasons.contains(.boundaryViolation)
        }
        XCTAssertTrue(closedOnViolation, "Receiver must close immediately with .boundaryViolation when sender pings from wrong port")
        XCTAssertFalse(receiver.isBoundaryVerified)
        XCTAssertFalse(receiverCollector.everVerifiedExpectedBoundary, "Wrong-port policy violation must never record boundary verification")
        XCTAssertGreaterThanOrEqual(receiver.boundaryViolationCount, 1)
    }

    func testReceiverWrongOfferCertificateFailsAndNeverVerifies() async throws {
        // No .boundaryViolation retry needed here: wrong DTLS fingerprint must fail DTLS and never verify.
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let playoutRouter = PlayoutRouter()
        let receiverCollector = LinkEventCollector(expectedBoundary: boundary)

        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        defer { forwarder.stop() }

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiverCollector.attach(to: receiver)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer(),
              let senderPort = off.validated.bundleCandidatePorts.first,
              let senderPwd = extractIcePwd(from: off.validated.sdp) else {
            XCTFail("prepareOffer failed")
            return
        }
        forwarder.setEndpoints(senderPort: senderPort, receiverPort: 0, senderIcePwd: senderPwd)

        // Flip first byte of Offer SHA-256 fingerprint (and route through forwarder so sender en0 never interferes).
        let origFP = off.sha256Fingerprint
        let flippedPrefix = origFP.hasPrefix("00:") ? "FF:" : "00:"
        let badFP = flippedPrefix + String(origFP.dropFirst(3))
        var badOfferSDP = rewriteCandidatePortInSDP(off.validated.sdp, from: senderPort, to: forwarder.portSeenByReceiver)
        badOfferSDP = badOfferSDP.replacingOccurrences(of: origFP, with: badFP, options: .caseInsensitive)

        guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(badOfferSDP.utf8)),
              let receiverPort = ans.validated.bundleCandidatePorts.first,
              let receiverPwd = extractIcePwd(from: ans.validated.sdp) else {
            XCTFail("acceptOfferAndPrepareAnswer failed")
            return
        }
        forwarder.setEndpoints(senderPort: senderPort, receiverPort: receiverPort, senderIcePwd: senderPwd, receiverIcePwd: receiverPwd)
        let proxiedAnswerSDP = rewriteCandidatePortInSDP(ans.validated.sdp, from: receiverPort, to: forwarder.portSeenBySender)
        guard case .success = await sender.applyAnswer(Data(proxiedAnswerSDP.utf8)) else {
            XCTFail("applyAnswer failed")
            return
        }

        // DTLS rejects the mismatched certificate; receiver must close with .unavailable (not false pair mismatch) and NEVER verify!
        let closed = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isClosed
        }
        XCTAssertTrue(closed, "Wrong Offer certificate must close the receiver")
        XCTAssertFalse(receiver.isBoundaryVerified, "Receiver must never verify with wrong certificate")
        XCTAssertEqual(receiver.boundaryViolationCount, 0, "Failure should be DTLS certificate rejection, not pair mismatch")
        XCTAssertTrue(receiverCollector.closedReasons.contains(.unavailable))
        XCTAssertFalse(receiverCollector.everVerifiedExpectedBoundary)
    }

    func testReceiverSpoofedSTUNWithWrongCredentialsChangesNothing() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let link = try await establishSingleMachineLink(
            boundary: boundary,
            fanOut: fanOut,
            playoutRouter: playoutRouter,
            requireControlChannel: true
        )
        let sender = link.sender
        let receiver = link.receiver
        defer { sender.close(); receiver.close() }

        playoutRouter.route(to: receiver.playoutAdapter)
        guard let receiverPort = link.answer.validated.bundleCandidatePorts.first,
              let expectedOfferPort = link.offer.validated.bundleCandidatePorts.first else {
            XCTFail("Missing Offer/Answer ports")
            return
        }

        let audioFlowing = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets >= 10
        }
        XCTAssertTrue(audioFlowing)
        let pktsBefore = receiver.receivedAudioPackets

        // Blast 20 RFC 5389 STUN Binding Requests with wrong ICE credentials + USE-CANDIDATE from another socket!
        let spoofPacket = buildWrongCredentialSTUNBindingRequest()
        try sendUDPDatagram(
            fromLocalIP: boundary.localAddress,
            toIP: boundary.localAddress,
            destPort: receiverPort,
            payload: spoofPacket,
            count: 20
        )

        let audioContinued = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets > pktsBefore + 5
        }
        XCTAssertTrue(audioContinued, "Audio must keep flowing undisturbed after spoofed STUN packets")
        XCTAssertFalse(receiver.isClosed, "Spoofed STUN with wrong credentials must not close receiver")
        XCTAssertTrue(receiver.isBoundaryVerified, "Spoofed STUN with wrong credentials must not break verification")
        XCTAssertEqual(receiver.boundaryViolationCount, 0)
        XCTAssertGreaterThan(receiver.receivedAudioPackets, pktsBefore, "Audio must keep flowing undisturbed")

        let stats = await receiver.fetchStatistics()
        XCTAssertEqual(stats?.transport?.selectedPair?.remotePort, expectedOfferPort)
        XCTAssertEqual(stats?.transport?.selectedPair?.localPort, receiverPort)
    }

    func testConsentExpiryClosesLink() async throws {
        // Uses TailscaleUDPForwarder on 100.64.10.1 (ignores en0 NAT packets, so zero .boundaryViolation retry needed!).
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        defer {
            forwarder.stop()
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let txCollector = LinkEventCollector(expectedBoundary: boundary)
        let rxCollector = LinkEventCollector(expectedBoundary: boundary)
        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: RTCLinkConfiguration(statsPollIntervalMs: 150))
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: RTCLinkConfiguration(statsPollIntervalMs: 150))
        txCollector.attach(to: sender)
        rxCollector.attach(to: receiver)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer(),
              let senderPort = off.validated.bundleCandidatePorts.first,
              let senderPwd = extractIcePwd(from: off.validated.sdp) else {
            XCTFail("prepareOffer failed")
            return
        }
        forwarder.setEndpoints(
            senderPort: senderPort,
            receiverPort: 0,
            senderIcePwd: senderPwd,
            expectedAudioPayloadType: UInt8(off.validated.opusPayloadType)
        )
        let proxiedOfferSDP = rewriteCandidatePortInSDP(off.validated.sdp, from: senderPort, to: forwarder.portSeenByReceiver)

        guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(proxiedOfferSDP.utf8)),
              let receiverPort = ans.validated.bundleCandidatePorts.first,
              let receiverPwd = extractIcePwd(from: ans.validated.sdp) else {
            XCTFail("acceptOfferAndPrepareAnswer failed")
            return
        }
        forwarder.setEndpoints(
            senderPort: senderPort,
            receiverPort: receiverPort,
            senderIcePwd: senderPwd,
            receiverIcePwd: receiverPwd,
            expectedAudioPayloadType: UInt8(off.validated.opusPayloadType)
        )
        let proxiedAnswerSDP = rewriteCandidatePortInSDP(ans.validated.sdp, from: receiverPort, to: forwarder.portSeenBySender)

        guard case .success = await sender.applyAnswer(Data(proxiedAnswerSDP.utf8)) else {
            XCTFail("applyAnswer failed")
            return
        }

        let connected = await waitUntil(timeoutSeconds: 10.0) {
            sender.isBoundaryVerified
                && receiver.isBoundaryVerified
                && sender.isAudioGateOpen
                && sender.isControlChannelOpen
                && receiver.isControlChannelOpen
        }
        XCTAssertTrue(connected, "Proxied Tailscale link must verify cleanly with open ctl channel")
        XCTAssertTrue(txCollector.everVerifiedExpectedBoundary)
        XCTAssertTrue(rxCollector.everVerifiedExpectedBoundary)
        playoutRouter.route(to: receiver.playoutAdapter)

        let audioStart = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets >= 10
        }
        XCTAssertTrue(audioStart)

        // Phase 1: Suppress ONLY STUN consent responses while continuing to forward audio RTP & DTLS/SCTP ctl!
        // Transient ICE `.disconnected` MUST revoke verification/gate WITHOUT closing the link.
        let p1StunBefore = forwarder.droppedSTUNResponses
        let p1RtpBefore = forwarder.forwardedAudioRTPPackets
        let p1RxCtlBefore = rxCollector.controlMessages.count
        forwarder.dropSTUNResponsesOnly = true

        var ctlSeq: UInt64 = 1
        let p1Deadline = DispatchTime.now().uptimeNanoseconds + 18_000_000_000
        while DispatchTime.now().uptimeNanoseconds < p1Deadline
            && (receiver.isBoundaryVerified || sender.isAudioGateOpen)
            && !receiver.isClosed && !sender.isClosed {
            if sender.isControlChannelOpen {
                sender.sendControl(.ping(seq: ctlSeq, ns: ctlSeq))
                ctlSeq += 1
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertTrue(!receiver.isBoundaryVerified && !sender.isAudioGateOpen, "STUN-response suppression must revoke verification on ICE disconnected")
        XCTAssertFalse(receiver.isClosed, "Transient ICE disconnected must NOT close receiver link")
        XCTAssertFalse(sender.isClosed, "Transient ICE disconnected must NOT close sender link")
        XCTAssertGreaterThan(forwarder.droppedSTUNResponses, p1StunBefore, "Phase 1 must actually drop STUN consent responses")
        XCTAssertGreaterThan(forwarder.forwardedAudioRTPPackets, p1RtpBefore + 10, "Media RTP must keep forwarding during STUN suppression")
        XCTAssertGreaterThan(rxCollector.controlMessages.count, p1RxCtlBefore, "Control DTLS/SCTP must keep forwarding during STUN suppression")

        // Phase 2: Restore STUN responses BEFORE 30 s RFC 7675 consent expiry -> ICE recovers, both re-verify, audio resumes!
        forwarder.dropSTUNResponsesOnly = false
        let recovered = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isBoundaryVerified && sender.isBoundaryVerified && sender.isAudioGateOpen
        }
        XCTAssertTrue(recovered, "Restoring STUN consent responses before expiry must recover verification and audio gate")
        let pktsAfterRecovery = receiver.receivedAudioPackets
        let audioResumed = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets > pktsAfterRecovery + 10
        }
        XCTAssertTrue(audioResumed, "Audio must resume after pre-expiry recovery")

        // Phase 3: Sustained STUN-response-only suppression while media & control
        // keep flowing past RFC 7675 consent expiry (~30 s). Poll stats and record selected-pair state,
        // ICE state, authorization end, and closure timestamps; prove `"in-progress"` consent-ping
        // exception was exercised and authorization ended within the consent-loss bound.
        let p3StunBefore = forwarder.droppedSTUNResponses
        let p3RtpBefore = forwarder.forwardedAudioRTPPackets
        let p3DtlsBefore = forwarder.forwardedDTLSPackets
        let p3RxCtlBefore = rxCollector.controlMessages.count
        let p3TxCtlBefore = txCollector.controlMessages.count
        let expiryStart = DispatchTime.now().uptimeNanoseconds
        forwarder.dropSTUNResponsesOnly = true

        var inProgressAcceptedCount = 0
        var observedPairStates = Set<String>()
        var observedIceStates = Set<String>()
        var firstAuthEndedS: Double?
        var bothAuthEndedS: Double?
        var captureDeliveriesAfterAuthLossSettled: Int64?
        var reopenedAfterAuthLossCount = 0
        var lateCaptureDeliveriesAfterAuthLoss: Int64 = 0
        var firstClosedS: Double?
        var bothClosedS: Double?

        let maxCloseS = isSlowMachine ? 60.0 : 45.0
        let p3Deadline = expiryStart + UInt64(maxCloseS * 1_000_000_000.0)
        while DispatchTime.now().uptimeNanoseconds < p3Deadline {
            let elapsedS = Double(DispatchTime.now().uptimeNanoseconds - expiryStart) / 1_000_000_000.0
            if sender.isControlChannelOpen {
                sender.sendControl(.ping(seq: ctlSeq, ns: ctlSeq))
                ctlSeq += 1
            }
            if receiver.isControlChannelOpen {
                receiver.sendControl(.pong(seq: ctlSeq, ns: ctlSeq))
                ctlSeq += 1
            }

            if !receiver.isClosed, let rxSnap = await receiver.fetchStatistics() {
                if let ps = rxSnap.transport?.selectedPair?.state {
                    observedPairStates.insert(ps)
                    if ps == "in-progress" && receiver.isBoundaryVerified {
                        inProgressAcceptedCount += 1
                    }
                }
                if let ice = rxSnap.transport?.iceState {
                    observedIceStates.insert(ice)
                }
            }
            if !sender.isClosed, let txSnap = await sender.fetchStatistics() {
                if let ps = txSnap.transport?.selectedPair?.state {
                    observedPairStates.insert(ps)
                    if ps == "in-progress" && sender.isBoundaryVerified {
                        inProgressAcceptedCount += 1
                    }
                }
                if let ice = txSnap.transport?.iceState {
                    observedIceStates.insert(ice)
                }
            }

            let nowS = Double(DispatchTime.now().uptimeNanoseconds - expiryStart) / 1_000_000_000.0
            if firstAuthEndedS == nil && (!receiver.isBoundaryVerified || !sender.isBoundaryVerified) {
                firstAuthEndedS = nowS
            }
            if bothAuthEndedS == nil && (!receiver.isBoundaryVerified && !sender.isBoundaryVerified && !sender.isAudioGateOpen) {
                bothAuthEndedS = nowS
                // Drain workQueue and allow any in-progress 10 ms frame to finish before recording baseline (rtclink9 #12).
                await sender.flushWorkQueueForTesting()
                try? await Task.sleep(nanoseconds: 25_000_000)
                captureDeliveriesAfterAuthLossSettled = sender.captureAdapter?.deliveredCallbacks ?? 0
            } else if let settledBase = captureDeliveriesAfterAuthLossSettled {
                if receiver.isBoundaryVerified || sender.isBoundaryVerified || sender.isAudioGateOpen {
                    reopenedAfterAuthLossCount += 1
                }
                let curDeliveries = sender.captureAdapter?.deliveredCallbacks ?? 0
                if curDeliveries > settledBase {
                    lateCaptureDeliveriesAfterAuthLoss = max(lateCaptureDeliveriesAfterAuthLoss, curDeliveries - settledBase)
                }
            }
            if firstClosedS == nil && (receiver.isClosed || sender.isClosed) {
                firstClosedS = nowS
            }
            if receiver.isClosed && sender.isClosed {
                bothClosedS = nowS
                break
            }
            if elapsedS > maxCloseS { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        let p3DroppedStun = forwarder.droppedSTUNResponses - p3StunBefore
        let p3ForwardedRtp = forwarder.forwardedAudioRTPPackets - p3RtpBefore
        let p3ForwardedDtls = forwarder.forwardedDTLSPackets - p3DtlsBefore
        let p3RxCtl = rxCollector.controlMessages.count - p3RxCtlBefore
        let p3TxCtl = txCollector.controlMessages.count - p3TxCtlBefore

        print(String(
            format: "CONSENT_EXPIRY_PROOF droppedStun=%lld fwdRtp=%lld fwdDtls=%lld rxCtl=%d txCtl=%d inProgressAccepted=%d reopenedAfterLoss=%d lateCapDeliv=%lld pairStates=%@ iceStates=%@ authEnded=%.2fs/%.2fs closed=%.2fs/%.2fs rxClosed=%@ txClosed=%@",
            p3DroppedStun,
            p3ForwardedRtp,
            p3ForwardedDtls,
            p3RxCtl,
            p3TxCtl,
            inProgressAcceptedCount,
            reopenedAfterAuthLossCount,
            lateCaptureDeliveriesAfterAuthLoss,
            String(describing: observedPairStates.sorted()),
            String(describing: observedIceStates.sorted()),
            firstAuthEndedS ?? -1.0,
            bothAuthEndedS ?? -1.0,
            firstClosedS ?? -1.0,
            bothClosedS ?? -1.0,
            String(describing: rxCollector.closedReasons),
            String(describing: txCollector.closedReasons)
        ))

        XCTAssertGreaterThan(p3DroppedStun, 0, "Phase 3 must drop real STUN consent responses")
        XCTAssertGreaterThan(p3ForwardedRtp, 10, "Media SRTP must continue forwarding while STUN responses are suppressed")
        XCTAssertGreaterThan(p3ForwardedDtls, 0, "DTLS packets must continue forwarding while STUN responses are suppressed")
        XCTAssertGreaterThan(p3RxCtl + p3TxCtl, 0, "SCTP ctl messages must continue flowing while STUN responses are suppressed")
        XCTAssertGreaterThan(inProgressAcceptedCount, 0, "Consent-ping 'in-progress' exception must be exercised while verified")
        XCTAssertNotNil(bothAuthEndedS, "Authorization must end when consent responses stop")
        XCTAssertEqual(reopenedAfterAuthLossCount, 0, "rtclink9 #12: neither link may reopen after sustained consent loss")
        XCTAssertEqual(lateCaptureDeliveriesAfterAuthLoss, 0, "rtclink9 #12: zero microphone deliveries may occur after sustained consent loss")
        if let authEnd = bothAuthEndedS {
            let maxAuthEndS = isSlowMachine ? 40.0 : 25.0
            XCTAssertLessThan(authEnd, maxAuthEndS, "Authorization must end well before 30s consent expiry (ended at \(authEnd)s, limit \(maxAuthEndS)s)")
        }
        XCTAssertNotNil(bothClosedS, "Full RFC 7675 consent expiry must close both links even while media/ctl continue")
        if let closeS = bothClosedS {
            XCTAssertLessThan(closeS, maxCloseS, "Consent expiry must close within RFC 7675 bound (closed at \(closeS)s, limit \(maxCloseS)s)")
        }
        XCTAssertFalse(receiver.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertTrue(rxCollector.closedReasons.contains(.unavailable), "Consent expiry must close receiver with .unavailable, got \(rxCollector.closedReasons)")
        XCTAssertTrue(txCollector.closedReasons.contains(.unavailable), "Consent expiry must close sender with .unavailable, got \(txCollector.closedReasons)")
    }

    // MARK: - Real WebRTC sender fails closed at 100 ms bound and detaches before late callback wakes up

    func testRealWebRTCStalledCallbackBeyond100msFailsClosedAndLateWakeupCannotSend() async throws {
        let boundary = try requireTailscaleBoundary()
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(playoutRouter.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        defer {
            forwarder.stop()
            output.stopOutput(token: 1)
        }

        let txCollector = LinkEventCollector(expectedBoundary: boundary)
        let txCfg = RTCLinkConfiguration(statsPollIntervalMs: 100)

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: txCfg)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: RTCLinkConfiguration(statsPollIntervalMs: 100))
        txCollector.attach(to: sender)
        defer { sender.close(); receiver.close() }

        guard case .success(let off) = await sender.prepareOffer(),
              let senderPort = off.validated.bundleCandidatePorts.first,
              let senderPwd = extractIcePwd(from: off.validated.sdp) else {
            XCTFail("prepareOffer failed")
            return
        }
        forwarder.setEndpoints(senderPort: senderPort, receiverPort: 0, senderIcePwd: senderPwd)
        let proxiedOfferSDP = rewriteCandidatePortInSDP(off.validated.sdp, from: senderPort, to: forwarder.portSeenByReceiver)

        guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(proxiedOfferSDP.utf8)),
              let receiverPort = ans.validated.bundleCandidatePorts.first,
              let receiverPwd = extractIcePwd(from: ans.validated.sdp) else {
            XCTFail("acceptOfferAndPrepareAnswer failed")
            return
        }
        forwarder.setEndpoints(
            senderPort: senderPort,
            receiverPort: receiverPort,
            senderIcePwd: senderPwd,
            receiverIcePwd: receiverPwd,
            expectedAudioPayloadType: UInt8(off.validated.opusPayloadType)
        )
        let proxiedAnswerSDP = rewriteCandidatePortInSDP(ans.validated.sdp, from: receiverPort, to: forwarder.portSeenBySender)
        guard case .success = await sender.applyAnswer(Data(proxiedAnswerSDP.utf8)) else {
            XCTFail("applyAnswer failed")
            return
        }

        let connected = await waitUntil(timeoutSeconds: 10.0) {
            sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isAudioGateOpen
        }
        XCTAssertTrue(connected, "Proxied real WebRTC link must verify cleanly")
        playoutRouter.route(to: receiver.playoutAdapter)

        // Feed a few real PCM frames and establish a positive pre-stall wire audio RTP count in the UDP forwarder.
        let toneSamples = [Int16](repeating: 8000, count: 480)
        for _ in 0..<15 {
            toneSamples.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialAudioOnWire = await waitUntil(timeoutSeconds: 10.0) {
            forwarder.senderAudioRTPPackets >= 3 && receiver.receivedAudioPackets >= 3
        }
        XCTAssertTrue(initialAudioOnWire, "Real WebRTC audio RTP should be observed on the UDP forwarder before stall (wire=\(forwarder.senderAudioRTPPackets))")

        // Narrow callerWaitTimeoutNs only after live audio is established so a slow-runner pause during WebRTC setup cannot fail it.
        fanOut.updateTimingPolicyForTesting { policy in
            policy.callerWaitTimeoutNs = 100_000_000
            policy.probeStepMs = 15
            policy.degradedProbeSteps = 8
            policy.restartTextSteps = 30
        }

        // Now stall the capture RT worker right before WebRTC's deliverRecordedData!
        let pausedBeforeDeliver = DispatchSemaphore(value: 0)
        let releaseLateWorker = DispatchSemaphore(value: 0)
        let stallOnce = RTAtomicInt32(0)
        let lateWakeupObservedClosed = RTAtomicInt32(0)
        fanOut.testingHookBeforeDeliver = { [weak sender] in
            if stallOnce.compareExchange(expected: 0, desired: 1) {
                pausedBeforeDeliver.signal()
                _ = releaseLateWorker.wait(timeout: .now() + .seconds(20))
                if sender?.isClosed == true && sender?.testingHasActivePeerConnection == false {
                    lateWakeupObservedClosed.store(1)
                }
            }
        }
        defer {
            fanOut.testingHookBeforeDeliver = nil
            releaseLateWorker.signal()
        }

        toneSamples.withUnsafeBufferPointer { buf in
            fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
        }
        XCTAssertEqual(pausedBeforeDeliver.wait(timeout: .now() + .seconds(15)), .success)

        // Trigger recheckBoundary while worker is stalled: caller waits 100 ms, fails closed (.unavailable),
        // supervisor probes and recovers direction #2 automatically!
        let revStartNs = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.global(qos: .default).async {
            sender.recheckBoundary()
        }

        let failedClosed = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 5) {
            sender.isClosed
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - revStartNs) / 1_000_000.0
        XCTAssertTrue(failedClosed, "Sender link must fail closed after 100 ms caller wait bound even while worker is stalled")
        XCTAssertGreaterThanOrEqual(elapsedMs, 90.0, "Must wait the bounded caller timeout before failing closed")
        XCTAssertEqual(sender.closeState, .closed)
        XCTAssertTrue(sender.isPermanentlyRevokedForTesting)
        XCTAssertTrue(txCollector.closedReasons.contains(.unavailable))
        XCTAssertFalse(sender.testingHasActivePeerConnection)
        XCTAssertFalse(sender.testingHasActiveAudioTrack)

        let degraded = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 10) {
            fanOut.healthState == .degraded && fanOut.confirmedStallCountForTesting == 1
        }
        XCTAssertTrue(degraded, "Pure watchdog must mark direction .degraded after probe timeout")

        // Drain any outstanding pre-stall UDP traffic until the forwarder's wire audio RTP count is quiet
        // (completely independent of receiver authorization or `fetchStatistics()` —)!
        var rtpBeforeLateWakeup = forwarder.senderAudioRTPPackets
        let drainDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while DispatchTime.now().uptimeNanoseconds < drainDeadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            let nowCount = forwarder.senderAudioRTPPackets
            if nowCount == rtpBeforeLateWakeup {
                break
            }
            rtpBeforeLateWakeup = nowCount
        }
        XCTAssertGreaterThanOrEqual(rtpBeforeLateWakeup, 3, "Must have established positive pre-stall wire audio RTP count")

        releaseLateWorker.signal()
        let lateObserved = await waitUntil(timeoutSeconds: 15.0, pollIntervalMs: 10) {
            lateWakeupObservedClosed.load() == 1 && fanOut.healthState == .healthy && fanOut.attachedConsumerCount == 0
        }
        XCTAssertTrue(lateObserved, "Late worker must find sender closed, process queued retire, and auto-recover to .healthy")

        // Confirm ZERO crash and ZERO additional sender audio RTP packets on the wire!
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(
            forwarder.senderAudioRTPPackets,
            rtpBeforeLateWakeup,
            "Late-waking worker on abandoned direction must send ZERO additional audio RTP packets on the UDP forwarder"
        )
    }

    func testUDPForwarderAudioRTPClassifierExcludesSTUNDTLSAndRTCP() {
        let opusPT: UInt8 = 111
        var rtp = [UInt8](repeating: 0, count: 40)
        rtp[0] = 0x80; rtp[1] = opusPT
        XCTAssertTrue(TailscaleUDPForwarder.isAudioRTPPacket(rtp, length: rtp.count, expectedPayloadType: opusPT))

        rtp[1] = 0x80 | opusPT // marker bit set
        XCTAssertTrue(TailscaleUDPForwarder.isAudioRTPPacket(rtp, length: rtp.count, expectedPayloadType: opusPT))

        rtp[1] = 96 // wrong payload type
        XCTAssertFalse(TailscaleUDPForwarder.isAudioRTPPacket(rtp, length: rtp.count, expectedPayloadType: opusPT))

        // RTCP SR (200), RR (201), BYE (203) must be excluded even without payload-type filter.
        for rtcpType: UInt8 in [192, 200, 201, 202, 203, 205, 223] {
            var rtcp = [UInt8](repeating: 0, count: 28)
            rtcp[0] = 0x80; rtcp[1] = rtcpType
            XCTAssertFalse(TailscaleUDPForwarder.isAudioRTPPacket(rtcp, length: rtcp.count, expectedPayloadType: nil))
        }

        // STUN (first byte 0x00 / 0x01) and DTLS (first byte 20..23) must be excluded.
        for firstByte: UInt8 in [0x00, 0x01, 20, 21, 22, 23] {
            var pkt = [UInt8](repeating: 0, count: 40)
            pkt[0] = firstByte; pkt[1] = opusPT
            XCTAssertFalse(TailscaleUDPForwarder.isAudioRTPPacket(pkt, length: pkt.count, expectedPayloadType: opusPT))
        }

        // Truncated packet (< 12 bytes) excluded.
        XCTAssertFalse(TailscaleUDPForwarder.isAudioRTPPacket([0x80, opusPT, 0, 0], length: 4, expectedPayloadType: opusPT))

        // STUN Binding Request vs Response & DTLS packet classification.
        var stunReq = [UInt8](repeating: 0, count: 20)
        stunReq[0] = 0x00; stunReq[1] = 0x01; stunReq[4] = 0x21; stunReq[5] = 0x12; stunReq[6] = 0xA4; stunReq[7] = 0x42
        XCTAssertTrue(TailscaleUDPForwarder.isSTUNPacket(stunReq, length: 20))
        XCTAssertFalse(TailscaleUDPForwarder.isSTUNResponse(stunReq, length: 20))
        var stunResp = stunReq
        stunResp[0] = 0x01; stunResp[1] = 0x01
        XCTAssertTrue(TailscaleUDPForwarder.isSTUNResponse(stunResp, length: 20))
        var stunErr = stunReq
        stunErr[0] = 0x01; stunErr[1] = 0x11
        XCTAssertTrue(TailscaleUDPForwarder.isSTUNResponse(stunErr, length: 20))
        XCTAssertFalse(TailscaleUDPForwarder.isDTLSPacket(stunResp, length: 20))
        var dtls = [UInt8](repeating: 0, count: 24)
        dtls[0] = 23 // DTLS application data
        XCTAssertTrue(TailscaleUDPForwarder.isDTLSPacket(dtls, length: 24))
        XCTAssertFalse(TailscaleUDPForwarder.isSTUNResponse(dtls, length: 24))
    }

    func testEventCollectorSeparatesMismatchFromAuthenticatedVerification() async throws {
        let localIdx = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: tailscaleAddress) ?? 11
        let authenticated = LinkBoundary(local: tailscaleAddress, remote: "100.64.20.1", index: localIdx)
        let foreign = LinkBoundary(local: "192.0.2.16", remote: "100.64.30.1", index: 4)
        let collector = LinkEventCollector(expectedBoundary: authenticated)

        // Foreign mismatch notification while ICE and DTLS are connected MUST NOT count as verified.
        collector.record(.transport(iceConnected: true, dtlsConnected: true, selected: foreign))
        collector.record(.closed(.boundaryViolation))
        XCTAssertFalse(collector.everVerifiedExpectedBoundary, "Foreign pair with ice=true, dtls=true must not satisfy verification")
        XCTAssertEqual(collector.mismatchBoundaries, [foreign])
        XCTAssertEqual(collector.closedReasons, [.boundaryViolation])

        // EVEN a same-address `.transport(ice: true, dtls: true, selected: authenticated)`
        // (e.g. a policy violation with matching addresses & interface index but wrong port/protocol)
        // MUST NOT count as verified! Verification is recorded ONLY from `.boundaryVerified` milestone.
        collector.record(.transport(iceConnected: true, dtlsConnected: false, selected: authenticated))
        collector.record(.transport(iceConnected: true, dtlsConnected: true, selected: authenticated))
        XCTAssertFalse(collector.everVerifiedExpectedBoundary, "Observed .transport alone (even same-address) must never record verification")
        XCTAssertEqual(collector.boundaryVerifiedMilestoneCount, 0)

        collector.recordMilestone(.pairSelected)
        collector.recordMilestone(.dtlsConnected)
        XCTAssertFalse(collector.everVerifiedExpectedBoundary)
        collector.recordMilestone(.boundaryVerified)
        XCTAssertTrue(collector.everVerifiedExpectedBoundary)
        XCTAssertEqual(collector.boundaryVerifiedMilestoneCount, 1)
        XCTAssertEqual(collector.mismatchBoundaries, [foreign])

        // End-to-end check on real RTCLink: same-address wrong-port policy violation closes with
        // `.boundaryViolation` and NEVER triggers `.boundaryVerified` milestone!
        let fp = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
        struct AlwaysValidChecker: BoundaryInterfaceChecking {
            func verify(localAddress: String, interfaceIndex: UInt32) -> Bool { true }
        }
        let fanOut = CaptureFanOut(initiallyActive: true)
        let cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: AlwaysValidChecker())
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
            boundary: authenticated,
            fanOut: fanOut,
            configuration: cfg
        )
        defer { sender.close() }
        let realCollector = LinkEventCollector(expectedBoundary: authenticated)
        realCollector.attach(to: sender)

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: fp,
            delegatePair: nil,
            expectedLocalPorts: [50_000],
            expectedRemotePorts: [51_000]
        )
        let wrongPortPair = SelectedCandidatePairSnapshot(
            localAddress: authenticated.localAddress,
            localPort: 50_000,
            localProtocol: "udp",
            localCandidateType: "host",
            localNetworkType: "vpn",
            remoteAddress: authenticated.remoteAddress,
            remotePort: 59_999, // wrong port with matching addresses!
            remoteProtocol: "udp",
            remoteCandidateType: "host",
            state: "succeeded",
            nominated: true,
            currentRoundTripTimeMs: 1.0,
            totalRoundTripTimeMs: 1.0,
            responsesReceived: 1,
            requestsSent: 1,
            lastPacketReceivedTimestampMs: nil,
            lastPacketSentTimestampMs: nil,
            statTimestampUs: 1_000_000
        )
        let snap = RTCStatisticsSnapshot(
            timestampUs: 1_000_000,
            inboundAudio: nil,
            outboundAudio: nil,
            negotiatedCodec: nil,
            transport: TransportStatsSnapshot(
                dtlsState: "connected",
                iceState: "connected",
                srtpCipher: nil,
                tlsVersion: nil,
                localCertificateFingerprint: nil,
                remoteCertificateFingerprint: fp,
                selectedPair: wrongPortPair,
                bytesSent: 0,
                bytesReceived: 0
            ),
            roundTripTimeMs: 1.0,
            jitterMs: nil,
            remotePacketsLost: nil,
            remoteFractionLost: nil,
            rttSource: .selectedCandidatePair,
            selectedPairCurrentRTTMs: 1.0,
            remoteInboundRTTMs: nil,
            remoteInboundTimestampUs: nil,
            capturedHostNs: DispatchTime.now().uptimeNanoseconds
        )
        sender.evaluateBoundarySnapshotSyncForTesting(snap)
        let sawClosed = await waitUntil(timeoutSeconds: 15.0) {
            !realCollector.closedReasons.isEmpty
        }
        XCTAssertTrue(sawClosed)
        XCTAssertTrue(sender.isClosed)
        XCTAssertEqual(sender.boundaryViolationCount, 1)
        XCTAssertEqual(realCollector.closedReasons, [.boundaryViolation])
        XCTAssertFalse(realCollector.everVerifiedExpectedBoundary, "Same-address wrong-port violation must NEVER satisfy everVerifiedExpectedBoundary")
    }

    // MARK: - Opt-in alternating 50+50 before/after first-packet evidence benchmark

    func testAlternating50BeforeAfterFirstPacketEvidenceBenchmark() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MICLINK_FIRST_PACKET_BENCH"] == "1" else {
            throw XCTSkip("Set MICLINK_FIRST_PACKET_BENCH=1 to run the alternating 50+50 first-packet evidence benchmark")
        }
        let pairsCount = Int(env["MICLINK_FIRST_PACKET_PAIRS"] ?? "") ?? 50
        let boundary = try requireTailscaleBoundary()

        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        defer { captureStream.stopSyntheticToneThread() }

        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)
        defer { output.stopOutput(token: 1) }

        struct RunSample {
            let gateToFirstAudioMs: Double?
            let firstAudioToPositivePktsMs: Double?
            let gateToPositivePktsMs: Double
            let positivePktsToNonSilentMs: Double
            let gateToNonSilentMs: Double
            let retryUsed: Bool
        }

        func measureOne(afterFix: Bool, retainByIdentity: Bool? = nil) async throws -> RunSample {
            let useRetain = retainByIdentity ?? afterFix
            for _ in 1...20 {
                var txCfg = RTCLinkConfiguration(requireExplicitGate: true, statsPollIntervalMs: 250)
                txCfg.retryFirstAudioPacketAfterCacheLifetime = afterFix
                txCfg.retainReceiverWrappersByIdentity = useRetain
                var rxCfg = RTCLinkConfiguration(statsPollIntervalMs: 250)
                rxCfg.retryFirstAudioPacketAfterCacheLifetime = afterFix
                rxCfg.retainReceiverWrappersByIdentity = useRetain

                let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: txCfg)
                let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                output.resetCounters()
                router.route(to: nil)

                let stamps = OSAllocatedUnfairLock<[String: UInt64]>(initialState: [:])
                let stampFirst: @Sendable (String, UInt64) -> Void = { key, ts in
                    stamps.withLock { d in if d[key] == nil { d[key] = ts } }
                }
                let gateOpenedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
                let routedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

                sender.testingOnMilestone = { m, ts in
                    if m == .audioGateOpened { stampFirst("gateOpen", ts) }
                }
                receiver.testingOnMilestone = { m, ts in
                    switch m {
                    case .firstAudioRtpReceived: stampFirst("firstAudioCb", ts)
                    case .firstPositivePackets: stampFirst("firstPosPkts", ts)
                    default: break
                    }
                }
                sender.onEvent = { [weak sender] ev in
                    if case .transport(true, true, let sel) = ev, sel == boundary {
                        let shouldOpen = gateOpenedFlag.withLock { opened -> Bool in
                            guard !opened else { return false }
                            opened = true
                            return true
                        }
                        if shouldOpen {
                            sender?.setGate(true)
                        }
                    }
                }
                receiver.onEvent = { [weak receiver] ev in
                    // Strict PLAN rule: NEVER route on raw firstAudioRtpReceived callback; route ONLY
                    // after verified advancing `.packets(rx > 0)` arrives!
                    if case .packets(let rx) = ev, rx > 0 {
                        stampFirst("firstPosPktsEvent", DispatchTime.now().uptimeNanoseconds)
                        let shouldRoute = routedFlag.withLock { r -> Bool in
                            guard !r else { return false }
                            r = true
                            return true
                        }
                        if shouldRoute, let rxLink = receiver, rxLink.isBoundaryVerified {
                            router.route(to: rxLink.playoutAdapter)
                        }
                    }
                }

                defer {
                    router.route(to: nil)
                    sender.close()
                    receiver.close()
                }

                guard case .success(let off) = await sender.prepareOffer(),
                      case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) else {
                    continue
                }
                let applyRes = await sender.applyAnswer(ans.sdpData)
                if case .failure = applyRes { continue }

                var nonSilentNs: UInt64?
                let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
                while DispatchTime.now().uptimeNanoseconds < deadline {
                    if sender.isClosed || receiver.isClosed { break }
                    if nonSilentNs == nil && output.nonSilentCallbacks > 0 {
                        nonSilentNs = DispatchTime.now().uptimeNanoseconds
                    }
                    let snap = stamps.withLock { $0 }
                    let needCb = useRetain
                    if snap["gateOpen"] != nil
                        && (!needCb || snap["firstAudioCb"] != nil)
                        && snap["firstPosPkts"] != nil
                        && nonSilentNs != nil {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }

                let snap = stamps.withLock { $0 }
                if !sender.isClosed && !receiver.isClosed,
                   let gateNs = snap["gateOpen"],
                   let pktNs = snap["firstPosPkts"],
                   let nsNs = nonSilentNs {
                    let cbNs = snap["firstAudioCb"]
                    if useRetain && cbNs == nil { continue }
                    let retryUsed = receiver.firstAudioPacketRetryCountForTesting > 0
                    return RunSample(
                        gateToFirstAudioMs: cbNs.map { Double(Int64($0) - Int64(gateNs)) / 1_000_000.0 },
                        firstAudioToPositivePktsMs: cbNs.map { Double(Int64(pktNs) - Int64($0)) / 1_000_000.0 },
                        gateToPositivePktsMs: Double(Int64(pktNs) - Int64(gateNs)) / 1_000_000.0,
                        positivePktsToNonSilentMs: Double(Int64(nsNs) - Int64(pktNs)) / 1_000_000.0,
                        gateToNonSilentMs: Double(Int64(nsNs) - Int64(gateNs)) / 1_000_000.0,
                        retryUsed: retryUsed
                    )
                }
            }
            XCTFail("Failed to collect verified sample for afterFix=\(afterFix)")
            throw SignalFailure.unavailable
        }

        func fmtStats(_ vals: [Double]) -> String {
            let s = vals.sorted()
            guard !s.isEmpty else { return "n=0" }
            let minV = s.first!
            let medV = s[s.count / 2]
            let meanV = s.reduce(0, +) / Double(s.count)
            let p95V = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            let maxV = s.last!
            return String(format: "n=%d min=%.2f med=%.2f mean=%.2f p95=%.2f max=%.2f", s.count, minV, medV, meanV, p95V, maxV)
        }

        let mode = env["MICLINK_FIRST_PACKET_MODE"] ?? "full" // "full" (pre-fix vs post-fix) or "retry-only"
        let beforeRetain = (mode == "retry-only")

        var beforeSamples: [RunSample] = []
        var afterSamples: [RunSample] = []
        beforeSamples.reserveCapacity(pairsCount)
        afterSamples.reserveCapacity(pairsCount)

        for i in 0..<pairsCount {
            if i % 2 == 0 {
                beforeSamples.append(try await measureOne(afterFix: false, retainByIdentity: beforeRetain))
                afterSamples.append(try await measureOne(afterFix: true, retainByIdentity: true))
            } else {
                afterSamples.append(try await measureOne(afterFix: true, retainByIdentity: true))
                beforeSamples.append(try await measureOne(afterFix: false, retainByIdentity: beforeRetain))
            }
            if (i + 1) % 10 == 0 || i + 1 == pairsCount {
                print("FIRST_PACKET_BENCH_PROGRESS mode=\(mode) pair=\(i + 1)/\(pairsCount)")
                fflush(stdout)
            }
        }

        let beforeCbCount = beforeSamples.compactMap(\.gateToFirstAudioMs).count
        let afterCbCount = afterSamples.compactMap(\.gateToFirstAudioMs).count
        let afterRetries = afterSamples.filter { $0.retryUsed }.count
        let afterRetrySamples = afterSamples.filter { $0.retryUsed }
        let afterImmediateSamples = afterSamples.filter { !$0.retryUsed }
        print("FIRST_PACKET_BENCH_BEFORE mode=\(mode) cbFired=\(beforeCbCount)/\(pairsCount) gateToFirstAudio=(\(fmtStats(beforeSamples.compactMap(\.gateToFirstAudioMs)))) firstAudioToPosPkts=(\(fmtStats(beforeSamples.compactMap(\.firstAudioToPositivePktsMs)))) gateToPosPkts=(\(fmtStats(beforeSamples.map(\.gateToPositivePktsMs)))) posPktsToNonSilent=(\(fmtStats(beforeSamples.map(\.positivePktsToNonSilentMs)))) gateToNonSilent=(\(fmtStats(beforeSamples.map(\.gateToNonSilentMs))))")
        print("FIRST_PACKET_BENCH_AFTER  mode=\(mode) cbFired=\(afterCbCount)/\(pairsCount) gateToFirstAudio=(\(fmtStats(afterSamples.compactMap(\.gateToFirstAudioMs)))) firstAudioToPosPkts=(\(fmtStats(afterSamples.compactMap(\.firstAudioToPositivePktsMs)))) gateToPosPkts=(\(fmtStats(afterSamples.map(\.gateToPositivePktsMs)))) posPktsToNonSilent=(\(fmtStats(afterSamples.map(\.positivePktsToNonSilentMs)))) gateToNonSilent=(\(fmtStats(afterSamples.map(\.gateToNonSilentMs)))) retryUsed=\(afterRetries)/\(pairsCount)")
        print("FIRST_PACKET_BENCH_AFTER_BREAKDOWN retryHits=(\(fmtStats(afterRetrySamples.map(\.gateToPositivePktsMs)))) retryCbToPkts=(\(fmtStats(afterRetrySamples.compactMap(\.firstAudioToPositivePktsMs)))) immediateHits=(\(fmtStats(afterImmediateSamples.map(\.gateToPositivePktsMs)))) immediateCbToPkts=(\(fmtStats(afterImmediateSamples.compactMap(\.firstAudioToPositivePktsMs))))")
        let pairedDiffGateToPkts = zip(beforeSamples, afterSamples).map { $0.gateToPositivePktsMs - $1.gateToPositivePktsMs }
        print("FIRST_PACKET_BENCH_PAIRED_SAVINGS mode=\(mode) gateToPosPkts=(\(fmtStats(pairedDiffGateToPkts)))")
        fflush(stdout)

        XCTAssertEqual(beforeSamples.count, pairsCount)
        XCTAssertEqual(afterSamples.count, pairsCount)
        XCTAssertEqual(afterCbCount, pairsCount, "firstAudioRtpReceived callback must fire on every AFTER connection")
        let beforeMed = beforeSamples.map(\.gateToPositivePktsMs).sorted()[pairsCount / 2]
        let afterMed = afterSamples.map(\.gateToPositivePktsMs).sorted()[pairsCount / 2]
        if mode == "full" {
            XCTAssertLessThan(afterMed, beforeMed, "First-packet evidence fix must reduce median gate->positive-packets delay")
        }
    }
}
