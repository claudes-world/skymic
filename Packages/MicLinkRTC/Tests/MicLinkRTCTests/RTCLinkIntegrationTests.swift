// SPDX-License-Identifier: MIT

import AudioToolbox
import CommonCrypto
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

private func extractIcePwd(from sdp: String) -> String? {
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

private func rewriteCandidatePortInSDP(_ sdp: String, from oldPort: UInt16, to newPort: UInt16) -> String {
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
private final class TailscaleUDPForwarder: @unchecked Sendable {
    private let fdToReceiver: Int32
    private let fdToSender: Int32
    let portSeenByReceiver: UInt16
    let portSeenBySender: UInt16

    private let bindAddr: in_addr
    private let droppingFlag = RTAtomicInt32(0)
    private let stopFlag = RTAtomicInt32(0)
    private let portsLock = OSAllocatedUnfairLock<(
        senderPort: UInt16,
        receiverPort: UInt16,
        senderIcePwd: String,
        receiverIcePwd: String
    )>(initialState: (0, 0, "", ""))
    private let doneSemaphore = DispatchSemaphore(value: 0)

    var dropping: Bool {
        get { droppingFlag.load() != 0 }
        set { droppingFlag.store(newValue ? 1 : 0) }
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
        receiverIcePwd: String = ""
    ) {
        portsLock.withLock { state in
            if senderPort != 0 { state.senderPort = senderPort }
            if receiverPort != 0 { state.receiverPort = receiverPort }
            if !senderIcePwd.isEmpty { state.senderIcePwd = senderIcePwd }
            if !receiverIcePwd.isEmpty { state.receiverIcePwd = receiverIcePwd }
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
                if n > 0 && droppingFlag.load() == 0
                    && from.sin_addr.s_addr == bindAddr.s_addr
                    && UInt16(bigEndian: from.sin_port) == endpoints.senderPort
                    && endpoints.receiverPort != 0 {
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

            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fdToReceiver, &buf, buf.count, 0, $0, &fromLen)
                    }
                }
                if n > 0 && droppingFlag.load() == 0
                    && from.sin_addr.s_addr == bindAddr.s_addr
                    && UInt16(bigEndian: from.sin_port) == endpoints.receiverPort
                    && endpoints.senderPort != 0 {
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
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var events: [LinkEvent] = []
        var controlMessages: [Control] = []
        var closedReasons: [SignalFailure] = []
        var packetCounts: [UInt64] = []
        var verifiedBoundaries: [LinkBoundary] = []
        var channelOpened: Bool = false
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
            case .transport(let ice, let dtls, let selected):
                if ice && dtls, let selected {
                    state.verifiedBoundaries.append(selected)
                }
            default:
                break
            }
        }
    }

    var controlMessages: [Control] { lock.withLock { $0.controlMessages } }
    var closedReasons: [SignalFailure] { lock.withLock { $0.closedReasons } }
    var packetCounts: [UInt64] { lock.withLock { $0.packetCounts } }
    var verifiedBoundaries: [LinkBoundary] { lock.withLock { $0.verifiedBoundaries } }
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
            let senderCollector = LinkEventCollector()
            let receiverCollector = LinkEventCollector()
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: senderConfig)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: receiverConfig)
            sender.onEvent = { senderCollector.record($0) }
            receiver.onEvent = { receiverCollector.record($0) }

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

            let settled = await waitUntil(timeoutSeconds: 10.0) {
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
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "Zero audio may leak on en0 guard closure")
            XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0)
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
        XCTAssertTrue(sender.sendControl(.state(seq: 1, ack: 0, capture: CaptureStateWireName.name(for: .recovering), muted: false)))
        XCTAssertTrue(sender.sendControl(.state(seq: 2, ack: 0, capture: CaptureStateWireName.name(for: .running), muted: false)))
        XCTAssertTrue(sender.sendControl(.ping(seq: 3, ns: 999_001)))
        // Send a stale seq (1 <= 3) from sender: receiver must drop it.
        XCTAssertTrue(sender.sendControl(.state(seq: 1, ack: 0, capture: "off", muted: true)))

        let rxGotCtl = await waitUntil(timeoutSeconds: 10.0) {
            receiverCollector.controlMessages.count >= 3
        }
        XCTAssertTrue(rxGotCtl)
        XCTAssertEqual(receiverCollector.controlMessages, [
            .state(seq: 1, ack: 0, capture: "recovering", muted: false),
            .state(seq: 2, ack: 0, capture: "running", muted: false),
            .ping(seq: 3, ns: 999_001),
        ])

        XCTAssertTrue(receiver.sendControl(.health(seq: 1, ack: 1, rx: receiver.receivedAudioPackets, selected: true, output: true)))
        XCTAssertTrue(receiver.sendControl(.pong(seq: 2, ns: 999_001)))
        let txGotCtl = await waitUntil(timeoutSeconds: 10.0) {
            senderCollector.controlMessages.count >= 2
        }
        XCTAssertTrue(txGotCtl)
        XCTAssertEqual(senderCollector.controlMessages.last, .pong(seq: 2, ns: 999_001))

        // 6. Wait (up to 10 s) for synthetic audio RTP packets, decoded playout, and measured codec stats to settle.
        var settledTxStats: RTCStatisticsSnapshot?
        var settledRxStats: RTCStatisticsSnapshot?
        let statsDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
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
        let bothFlowing = await waitUntil(timeoutSeconds: 10.0) {
            receiverA.receivedAudioPackets > 20 && receiverB.receivedAudioPackets > 20
        }
        XCTAssertTrue(bothFlowing, "Both Link A and Link B must carry audio simultaneously")
        XCTAssertTrue(receiverB.playoutAdapter?.isDrainRunning == true)
        XCTAssertGreaterThan(output.nonSilentCallbacks, 5)

        // Switch playout route live from A -> B and close A!
        playoutRouter.route(to: receiverB.playoutAdapter)
        senderA.close()
        receiverA.close()

        output.resetCounters()
        let rxBBefore = receiverB.receivedAudioPackets
        let bContinues = await waitUntil(timeoutSeconds: 10.0) {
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

        let receivedAudio = await waitUntil(timeoutSeconds: 10.0) {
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
        let senderCollector = LinkEventCollector()
        let sender = try RTCLink.makeSender(boundary: wrongIndexBoundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: realBoundary, playoutRouter: playoutRouter)
        sender.onEvent = { senderCollector.record($0) }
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
        let receiverCollector = LinkEventCollector()

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiver.onEvent = { receiverCollector.record($0) }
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
        XCTAssertTrue(sender.sendRawControlTextForTesting(#"{"v":1,"t":"health","seq":1,"ack":0,"rx":0,"selected":false,"output":false}"#))

        let rxClosed = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isClosed && receiverCollector.closedReasons.contains(.malformed)
        }
        XCTAssertTrue(rxClosed, "Wrong-direction ctl message must close the link with .malformed")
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
                // Phase 2 (50 of 200): Require Offer + Answer to succeed, then synchronize cancellation
                // against an explicitly outstanding `setRemoteDescription` completion and count ONLY
                // cancellations that won before completion.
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
                let observedOutstandingApplyFlag = RTAtomicInt32(0)
                sender.testingHookOnPhaseEntered = { [weak sender] phase in
                    guard phase == .applyingAnswer else { return }
                    observedOutstandingApplyFlag.store(1)
                    // Called on sender.workQueue while remoteDescriptionWaiter is explicitly outstanding:
                    // synchronously cancels the live waiter before completion can settle.
                    sender?.close()
                }
                let applyResult = await sender.applyAnswer(ans.sdpData)
                sender.testingHookOnPhaseEntered = nil
                sender.close()
                receiver.close()
                if observedOutstandingApplyFlag.load() == 1,
                   sender.testingRemoteDescriptionCancellationWins == 1,
                   case .failure(.cancelled) = applyResult {
                    actuallyCancelledMidNegotiateCount += 1
                } else {
                    XCTFail("Iteration \(i) did not win cancellation against outstanding applyAnswer: observed=\(observedOutstandingApplyFlag.load()) wins=\(sender.testingRemoteDescriptionCancellationWins) result=\(applyResult)")
                    return
                }
            } else {
                // Phase 3 (100 of 200): Full verified connection with live audio, ctl, and stats under load!
                // NO retries here — measures exact single-machine boundary-violation closure rate under the zero-grace boundary-mismatch rule.
                fullConnectCount += 1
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

                        let settled = await waitUntil(timeoutSeconds: 10.0, pollIntervalMs: 10) {
                            (sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen)
                                || sender.isClosed
                                || receiver.isClosed
                        }
                        XCTAssertTrue(settled, "Iteration \(i) timed out waiting for verification or boundary closure")

                        if sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen {
                            verifiedFullConnectCount += 1
                            playoutRouter.route(to: receiver.playoutAdapter)
                            _ = sender.sendControl(.state(seq: 1, ack: 0, capture: "running", muted: false))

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
                            // win ICE selection via host NAT; the zero-grace boundary-mismatch rule immediately closes with 0 leaked audio.
                            let caughtViolation = sender.boundaryViolationCount > 0 || receiver.boundaryViolationCount > 0
                            XCTAssertTrue(caughtViolation, "Iteration \(i) closed unexpectedly without boundary violation")
                            XCTAssertFalse(sender.isAudioGateOpen)
                            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0, "No audio may leak before verification (persistent adapter counter)")
                            XCTAssertEqual(sender.captureAdapter?.deliveredFrames ?? -1, 0, "No audio may leak before verification (persistent adapter counter)")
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

        // 2. Mid-negotiation cancellation synchronized against an explicitly outstanding
        //    `setRemoteDescription` completion; counts only winning cancellation before completion.
        do {
            let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
            let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router)
            defer { sender.close(); receiver.close() }

            guard case .success(let off) = await sender.prepareOffer(),
                  case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) else {
                XCTFail("Offer/Answer setup must succeed before testing .applyingAnswer cancellation")
                return
            }
            XCTAssertEqual(sender.testingGatherCancellationWins, 0, "Completed gather must not count as a cancellation win")

            let observedOutstanding = RTAtomicInt32(0)
            sender.testingHookOnPhaseEntered = { [weak sender] phase in
                if phase == .applyingAnswer {
                    observedOutstanding.store(1)
                    sender?.close(reason: .cancelled)
                }
            }
            let res = await sender.applyAnswer(ans.sdpData)
            sender.testingHookOnPhaseEntered = nil
            sender.close()
            XCTAssertEqual(observedOutstanding.load(), 1, "Must synchronize against an explicitly outstanding applyAnswer completion")
            XCTAssertEqual(sender.testingRemoteDescriptionCancellationWins, 1, "Cancellation must win before setRemoteDescription completion settles")
            guard case .failure(.cancelled) = res else {
                XCTFail("Expected .failure(.cancelled) when cancelled against outstanding applyAnswer, got \(res)")
                return
            }
            XCTAssertTrue(sender.isClosed)
            XCTAssertFalse(sender.isBoundaryVerified)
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
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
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
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, 0)
        }
        XCTAssertTrue(succeeded, "First ping arriving before Mac finishes readiness must verify cleanly once Mac commits")
    }

    func testReceiverWrongOfferPortClosesImmediately() async throws {
        // No .boundaryViolation retry needed here: tampering the Offer port guarantees receiver closes on mismatch!
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let playoutRouter = PlayoutRouter()
        let receiverCollector = LinkEventCollector()

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiver.onEvent = { receiverCollector.record($0) }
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
        XCTAssertGreaterThanOrEqual(receiver.boundaryViolationCount, 1)
    }

    func testReceiverWrongOfferCertificateFailsAndNeverVerifies() async throws {
        // No .boundaryViolation retry needed here: wrong DTLS fingerprint must fail DTLS and never verify.
        let boundary = try requireTailscaleBoundary()
        let fanOut = CaptureFanOut(initiallyActive: true)
        let playoutRouter = PlayoutRouter()
        let receiverCollector = LinkEventCollector()

        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        defer { forwarder.stop() }

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter)
        receiver.onEvent = { receiverCollector.record($0) }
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
        XCTAssertTrue(receiverCollector.verifiedBoundaries.isEmpty)
    }

    func testReceiverSpoofedSTUNWithWrongCredentialsChangesNothing() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let playoutRouter = PlayoutRouter(output: output)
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
        output.startOutput(token: 1)
        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        defer {
            forwarder.stop()
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let rxCollector = LinkEventCollector()
        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: RTCLinkConfiguration(statsPollIntervalMs: 150))
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: playoutRouter, configuration: RTCLinkConfiguration(statsPollIntervalMs: 150))
        receiver.onEvent = { rxCollector.record($0) }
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
        forwarder.setEndpoints(senderPort: senderPort, receiverPort: receiverPort, senderIcePwd: senderPwd, receiverIcePwd: receiverPwd)
        let proxiedAnswerSDP = rewriteCandidatePortInSDP(ans.validated.sdp, from: receiverPort, to: forwarder.portSeenBySender)

        guard case .success = await sender.applyAnswer(Data(proxiedAnswerSDP.utf8)) else {
            XCTFail("applyAnswer failed")
            return
        }

        let connected = await waitUntil(timeoutSeconds: 10.0) {
            sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isAudioGateOpen
        }
        XCTAssertTrue(connected, "Proxied Tailscale link must verify cleanly")
        playoutRouter.route(to: receiver.playoutAdapter)

        let audioStart = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets >= 10
        }
        XCTAssertTrue(audioStart)

        // Phase 1: Silent blackout -> transient ICE `.disconnected` MUST immediately gate/unverify WITHOUT closing!
        forwarder.dropping = true
        let disconnected = await waitUntil(timeoutSeconds: 12.0) {
            !receiver.isBoundaryVerified && !sender.isAudioGateOpen
        }
        XCTAssertTrue(disconnected, "Silent blackout must revoke verification and gate audio upon ICE disconnected")
        XCTAssertFalse(receiver.isClosed, "Transient ICE disconnected must NOT close receiver link")
        XCTAssertFalse(sender.isClosed, "Transient ICE disconnected must NOT close sender link")

        // Phase 2: Restore path BEFORE 30 s RFC 7675 consent expiry -> ICE recovers, both re-verify, audio resumes!
        forwarder.dropping = false
        let recovered = await waitUntil(timeoutSeconds: 10.0) {
            receiver.isBoundaryVerified && sender.isBoundaryVerified && sender.isAudioGateOpen
        }
        XCTAssertTrue(recovered, "Path restoration before consent expiry must recover verification and audio gate")
        let pktsAfterRecovery = receiver.receivedAudioPackets
        let audioResumed = await waitUntil(timeoutSeconds: 10.0) {
            receiver.receivedAudioPackets > pktsAfterRecovery + 10
        }
        XCTAssertTrue(audioResumed, "Audio must resume after pre-expiry recovery")

        // Phase 3: Sustained silent blackout past RFC 7675 consent expiry (~30 s) -> ICE fails & closes link (.unavailable)!
        let expiryStart = DispatchTime.now().uptimeNanoseconds
        forwarder.dropping = true
        let expiredClosed = await waitUntil(timeoutSeconds: 45.0, pollIntervalMs: 100) {
            receiver.isClosed && sender.isClosed
        }
        let expiryElapsedS = Double(DispatchTime.now().uptimeNanoseconds - expiryStart) / 1_000_000_000.0
        XCTAssertTrue(expiredClosed, "Full RFC 7675 consent expiry must close both links")
        XCTAssertFalse(receiver.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertTrue(rxCollector.closedReasons.contains(.unavailable), "Consent expiry must close with .unavailable, got \(rxCollector.closedReasons)")
        print(String(format: "CONSENT_EXPIRY_PROOF elapsed=%.2fs rxClosed=%@", expiryElapsedS, String(describing: rxCollector.closedReasons)))
    }
}
