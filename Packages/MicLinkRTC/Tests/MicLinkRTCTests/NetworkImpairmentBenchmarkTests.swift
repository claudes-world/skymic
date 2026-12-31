// SPDX-License-Identifier: MIT

import CryptoKit
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

// MARK: - Deterministic per-direction PRNG for reproducible impairment seeds

private struct RelaySplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform double in [0, 1).
    mutating func nextUnitDouble() -> Double {
        let upper53 = nextUInt64() >> 11
        return Double(upper53) * (1.0 / Double(UInt64(1) << 53))
    }
}

// MARK: - RFC 7983 / STUN / DTLS / SCTP / SRTP packet classifier

private enum RelayPacketCategory: String, Sendable {
    case stunRequest
    case stunResponse
    case dtlsHandshake
    case dtlsAppData
    case dtlsAlert
    case srtpAudio
    case srtcp
    case unknown
}

private struct ClassifiedPacket: Sendable {
    let category: RelayPacketCategory
    let summary: String
    let hasDtlsInStun: Bool
}

private enum WebRTCPacketClassifier {
    private static func readU16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        guard offset + 1 < bytes.count else { return 0 }
        return (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func dtlsHandshakeTypeName(_ code: UInt8) -> String {
        switch code {
        case 0: return "HelloRequest"
        case 1: return "ClientHello"
        case 2: return "ServerHello"
        case 3: return "HelloVerifyReq"
        case 4: return "NewSessionTicket"
        case 11: return "Certificate"
        case 12: return "ServerKeyExch"
        case 13: return "CertRequest"
        case 14: return "ServerHelloDone"
        case 15: return "CertVerify"
        case 16: return "ClientKeyExch"
        case 20: return "Finished"
        default: return "HS(\(code))"
        }
    }

    static func classify(_ bytes: [UInt8]) -> ClassifiedPacket {
        guard !bytes.isEmpty else {
            return ClassifiedPacket(category: .unknown, summary: "empty", hasDtlsInStun: false)
        }
        let b0 = bytes[0]

        // 1. STUN (RFC 7983: first byte 0..3, magic cookie 0x2112A442 at bytes 4..7)
        if b0 <= 3, bytes.count >= 20,
           bytes[4] == 0x21, bytes[5] == 0x12, bytes[6] == 0xA4, bytes[7] == 0x42 {
            let msgType = readU16(bytes, at: 0)
            let msgLen = Int(readU16(bytes, at: 2))
            let end = min(bytes.count, 20 + msgLen)

            var hasUseCandidate = false
            var hasDtlsInStunData = false
            var hasDtlsInStunAck = false
            var pos = 20
            while pos + 4 <= end {
                let attrType = readU16(bytes, at: pos)
                let attrLen = Int(readU16(bytes, at: pos + 2))
                if attrType == 0x0025 {
                    hasUseCandidate = true
                } else if attrType == 0xC059 {
                    // STUN_ATTR_META_DTLS_IN_STUN (WebRTC-IceHandshakeDtls piggybacked DTLS payload)
                    hasDtlsInStunData = true
                } else if attrType == 0xC05A {
                    // STUN_ATTR_META_DTLS_IN_STUN_ACK
                    hasDtlsInStunAck = true
                }
                let padded = (attrLen + 3) & ~3
                pos += 4 + padded
            }

            let txHex = bytes[8..<12].map { String(format: "%02x", $0) }.joined()
            var tags: [String] = ["tx=\(txHex)"]
            if hasUseCandidate { tags.append("USE-CAND") }
            if hasDtlsInStunData { tags.append("DTLS-PIGGY") }
            if hasDtlsInStunAck { tags.append("DTLS-ACK") }
            let tagStr = tags.joined(separator: ",")

            if msgType == 0x0001 {
                return ClassifiedPacket(
                    category: .stunRequest,
                    summary: "STUN-Req(\(tagStr))",
                    hasDtlsInStun: hasDtlsInStunData
                )
            } else if msgType == 0x0101 {
                return ClassifiedPacket(
                    category: .stunResponse,
                    summary: "STUN-Resp(\(tagStr))",
                    hasDtlsInStun: hasDtlsInStunData
                )
            } else {
                return ClassifiedPacket(
                    category: .stunResponse,
                    summary: String(format: "STUN-0x%04x(%@)", msgType, tagStr),
                    hasDtlsInStun: hasDtlsInStunData
                )
            }
        }

        // 2. DTLS (RFC 7983: first byte 20..63)
        if b0 >= 20, b0 <= 63, bytes.count >= 13 {
            var offset = 0
            var parts: [String] = []
            var sawHandshakeOrCCS = false
            var sawAppData = false
            var sawAlert = false

            while offset + 13 <= bytes.count {
                let ct = bytes[offset]
                let epoch = readU16(bytes, at: offset + 3)
                let seqLo = readU16(bytes, at: offset + 9)
                let recLen = Int(readU16(bytes, at: offset + 11))
                let payloadStart = offset + 13
                let payloadEnd = min(bytes.count, payloadStart + recLen)

                if ct == 20 {
                    sawHandshakeOrCCS = true
                    parts.append("CCS(e\(epoch)#\(seqLo))")
                } else if ct == 21 {
                    sawAlert = true
                    parts.append("Alert(e\(epoch)#\(seqLo))")
                } else if ct == 22 {
                    sawHandshakeOrCCS = true
                    if epoch > 0 {
                        parts.append("EncHS/Finished(e\(epoch)#\(seqLo),len=\(recLen))")
                    } else if payloadStart < payloadEnd {
                        let hsType = bytes[payloadStart]
                        let msgSeq = (payloadStart + 5 < payloadEnd) ? readU16(bytes, at: payloadStart + 4) : 0
                        parts.append("\(dtlsHandshakeTypeName(hsType))(m\(msgSeq),e\(epoch)#\(seqLo),len=\(recLen))")
                    } else {
                        parts.append("HS(e\(epoch)#\(seqLo))")
                    }
                } else if ct == 23 {
                    sawAppData = true
                    parts.append("SCTP/AppData(e\(epoch)#\(seqLo),len=\(recLen))")
                } else if (ct & 0xE0) == 0x20 {
                    // RFC 9147 §4.1 DTLS 1.3 unified header: 001 C S L E E
                    let ep = ct & 0x03
                    let hasLength = (ct & 0x04) != 0
                    let seqBytes = (ct & 0x08) != 0 ? 2 : 1
                    let lenOff = 1 + seqBytes
                    let uLen = (hasLength && offset + lenOff + 2 <= bytes.count)
                        ? Int(readU16(bytes, at: offset + lenOff))
                        : (bytes.count - offset - 1 - seqBytes)
                    if ep == 2 {
                        sawHandshakeOrCCS = true
                        parts.append("DTLS13-HS(e2,len=\(uLen))")
                    } else {
                        sawAppData = true
                        parts.append("DTLS13-App(e\(ep),len=\(uLen))")
                    }
                    let hdrSize = 1 + seqBytes + (hasLength ? 2 : 0)
                    guard uLen >= 0, offset + hdrSize + uLen > offset else { break }
                    offset = offset + hdrSize + uLen
                    continue
                } else {
                    parts.append("DTLS-CT\(ct)(e\(epoch)#\(seqLo))")
                }

                guard recLen >= 0, payloadStart + recLen > offset else { break }
                offset = payloadStart + recLen
            }

            let summary = "DTLS[" + parts.joined(separator: "+") + "]"
            if sawHandshakeOrCCS {
                return ClassifiedPacket(category: .dtlsHandshake, summary: summary, hasDtlsInStun: false)
            } else if sawAppData {
                return ClassifiedPacket(category: .dtlsAppData, summary: summary, hasDtlsInStun: false)
            } else if sawAlert {
                return ClassifiedPacket(category: .dtlsAlert, summary: summary, hasDtlsInStun: false)
            }
            return ClassifiedPacket(category: .dtlsHandshake, summary: summary, hasDtlsInStun: false)
        }

        // 3. RTP / RTCP (RFC 7983: first byte 128..191)
        if b0 >= 128, b0 <= 191, bytes.count >= 12 {
            let b1 = bytes[1]
            let pt = b1 & 0x7F
            if b1 >= 200 && b1 <= 210 {
                return ClassifiedPacket(category: .srtcp, summary: "SRTCP(pt=\(b1),len=\(bytes.count))", hasDtlsInStun: false)
            }
            let seq = readU16(bytes, at: 2)
            return ClassifiedPacket(category: .srtpAudio, summary: "SRTP(pt=\(pt),seq=\(seq),len=\(bytes.count))", hasDtlsInStun: false)
        }

        return ClassifiedPacket(category: .unknown, summary: "UNK(b0=\(b0),len=\(bytes.count))", hasDtlsInStun: false)
    }
}

// MARK: - Transparent non-NAT STUN XOR-MAPPED-ADDRESS port restorer (test relay only)

private enum STUNRelayPortRestorer {
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = ((c & 1) != 0) ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func ieeeCRC32(_ slice: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in slice {
            let idx = Int((crc ^ UInt32(b)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        (UInt16(b[o]) << 8) | UInt16(b[o + 1])
    }

    private static func writeU16(_ v: UInt16, to b: inout [UInt8], at o: Int) {
        b[o] = UInt8((v >> 8) & 0xFF)
        b[o + 1] = UInt8(v & 0xFF)
    }

    private static func writeU32(_ v: UInt32, to b: inout [UInt8], at o: Int) {
        b[o] = UInt8((v >> 24) & 0xFF)
        b[o + 1] = UInt8((v >> 16) & 0xFF)
        b[o + 2] = UInt8((v >> 8) & 0xFF)
        b[o + 3] = UInt8(v & 0xFF)
    }

    /// Rewrites `XOR-MAPPED-ADDRESS` (and `MAPPED-ADDRESS` if present) port inside a STUN Binding
    /// Success Response (`0x0101`) back to the requester's true local port, and recomputes
    /// `MESSAGE-INTEGRITY` (RFC 5389 §15.4) and `FINGERPRINT` (RFC 5389 §15.5).
    /// This keeps the test UDP relay acting as a pure transparent delay/loss link (like netem on a
    /// real Tailscale tunnel) instead of a symmetric NAT, leaving all product boundary checks untouched.
    static func restoreMappedPortIfStunResponse(
        _ packet: [UInt8],
        restoredPort: UInt16,
        responderIcePwd: String
    ) -> [UInt8] {
        guard packet.count >= 20,
              packet[0] == 0x01, packet[1] == 0x01,
              packet[4] == 0x21, packet[5] == 0x12, packet[6] == 0xA4, packet[7] == 0x42,
              !responderIcePwd.isEmpty else {
            return packet
        }
        let msgLen = Int(readU16(packet, 2))
        let end = 20 + msgLen
        guard end <= packet.count else { return packet }

        var out = packet
        var modified = false
        var miOffset: Int?
        var fpOffset: Int?

        var pos = 20
        while pos + 4 <= end {
            let attrType = readU16(out, pos)
            let attrLen = Int(readU16(out, pos + 2))
            let valStart = pos + 4
            guard valStart + attrLen <= end else { break }

            if attrType == 0x0020, attrLen == 8, out[valStart + 1] == 0x01 {
                // XOR-MAPPED-ADDRESS (IPv4): port XOR 0x2112
                let xPort = restoredPort ^ 0x2112
                writeU16(xPort, to: &out, at: valStart + 2)
                modified = true
            } else if attrType == 0x0001, attrLen == 8, out[valStart + 1] == 0x01 {
                // MAPPED-ADDRESS (IPv4)
                writeU16(restoredPort, to: &out, at: valStart + 2)
                modified = true
            } else if attrType == 0x0008, attrLen == 20 {
                miOffset = pos
            } else if attrType == 0x8028, attrLen == 4 {
                fpOffset = pos
            }

            let padded = (attrLen + 3) & ~3
            pos += 4 + padded
        }

        guard modified else { return packet }

        let origMsgLen = readU16(out, 2)
        if let mi = miOffset {
            // Length field during HMAC-SHA1 includes MESSAGE-INTEGRITY (24 bytes), excludes FINGERPRINT.
            let lenForMI = UInt16((mi + 24) - 20)
            writeU16(lenForMI, to: &out, at: 2)
            let key = SymmetricKey(data: Data(responderIcePwd.utf8))
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: out[0..<mi], using: key)
            for (i, byte) in mac.enumerated() {
                out[mi + 4 + i] = byte
            }
            writeU16(origMsgLen, to: &out, at: 2)
        }

        if let fp = fpOffset {
            let lenForFP = UInt16((fp + 8) - 20)
            writeU16(lenForFP, to: &out, at: 2)
            let crc = ieeeCRC32(out[0..<fp]) ^ 0x5354_554E
            writeU32(crc, to: &out, at: fp + 4)
            writeU16(origMsgLen, to: &out, at: 2)
        }

        return out
    }
}

// MARK: - Two-port UDP impairment relay on a macOS Tailscale address

private struct RelayPacketLogEntry: Sendable {
    let seq: Int
    let direction: String // "S->R" or "R->S"
    let sendMs: Double
    let deliverMs: Double?
    let dropped: Bool
    let size: Int
    let category: RelayPacketCategory
    let summary: String
    let hasDtlsInStun: Bool
}

private final class TestUDPRelay: @unchecked Sendable {
    private let bindIP: String
    private let fdSenderSide: Int32
    private let fdReceiverSide: Int32
    let portForSender: UInt16   // Answer candidate port rewritten to this (sender sends here)
    let portForReceiver: UInt16 // Offer candidate port rewritten to this (receiver sends here)

    private struct SessionConfig {
        var senderPort: UInt16 = 0
        var receiverPort: UInt16 = 0
        var senderIcePwd: String = ""
        var receiverIcePwd: String = ""
        var oneWayDelayNs: UInt64 = 0
        var lossRate: Double = 0
        var t0UptimeNs: UInt64 = 0
        var rngS2R = RelaySplitMix64(seed: 1)
        var rngR2S = RelaySplitMix64(seed: 2)
        var active: Bool = false
        var packetSeq: Int = 0
        var log: [RelayPacketLogEntry] = []
        var totalPacketsS2R: Int = 0
        var droppedPacketsS2R: Int = 0
        var totalPacketsR2S: Int = 0
        var droppedPacketsR2S: Int = 0
        var ignoredForeignPackets: Int = 0
    }

    private struct QueuedDatagram {
        let deliverAtNs: UInt64
        let outFD: Int32
        let destAddr: sockaddr_in
        let payload: [UInt8]
        let logIndex: Int
    }

    private let lock = OSAllocatedUnfairLock<SessionConfig>(initialState: SessionConfig())
    private let stopRequested = RTAtomicInt32(0)
    private let clearQueueRequested = RTAtomicInt32(0)
    private let exitSemaphore = DispatchSemaphore(value: 0)
    private let bindAddrNumeric: in_addr

    init(bindIP: String) throws {
        self.bindIP = bindIP
        var addr = in_addr()
        guard inet_pton(AF_INET, bindIP, &addr) == 1 else {
            throw SignalFailure.boundaryViolation
        }
        self.bindAddrNumeric = addr

        let (fd1, p1) = try Self.bindEphemeralUDP(ip: bindIP)
        do {
            let (fd2, p2) = try Self.bindEphemeralUDP(ip: bindIP)
            self.fdSenderSide = fd1
            self.portForSender = p1
            self.fdReceiverSide = fd2
            self.portForReceiver = p2
        } catch {
            Darwin.close(fd1)
            throw error
        }

        let thread = Thread { [self] in
            self.runLoop()
        }
        thread.name = "MicLinkRTC.TestUDPRelay"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        guard stopRequested.compareExchange(expected: 0, desired: 1) else { return }
        _ = exitSemaphore.wait(timeout: .now() + .seconds(15))
        Darwin.close(fdSenderSide)
        Darwin.close(fdReceiverSide)
    }

    func startSession(
        senderPort: UInt16,
        receiverPort: UInt16,
        senderIcePwd: String,
        receiverIcePwd: String,
        rttMs: Double,
        lossRate: Double,
        seed: UInt64,
        t0UptimeNs: UInt64
    ) {
        lock.withLock { cfg in
            cfg.senderPort = senderPort
            cfg.receiverPort = receiverPort
            cfg.senderIcePwd = senderIcePwd
            cfg.receiverIcePwd = receiverIcePwd
            cfg.oneWayDelayNs = UInt64(max(0.0, (rttMs / 2.0) * 1_000_000.0))
            cfg.lossRate = lossRate
            cfg.t0UptimeNs = t0UptimeNs
            cfg.rngS2R = RelaySplitMix64(seed: seed ^ 0xA5A5_5A5A_1111_2222)
            cfg.rngR2S = RelaySplitMix64(seed: seed ^ 0x5A5A_A5A5_3333_4444)
            cfg.packetSeq = 0
            cfg.log.removeAll(keepingCapacity: true)
            cfg.totalPacketsS2R = 0
            cfg.droppedPacketsS2R = 0
            cfg.totalPacketsR2S = 0
            cfg.droppedPacketsR2S = 0
            cfg.ignoredForeignPackets = 0
            cfg.active = true
        }
        clearQueueRequested.store(1)
    }

    func endSession() -> (
        log: [RelayPacketLogEntry],
        totalS2R: Int,
        droppedS2R: Int,
        totalR2S: Int,
        droppedR2S: Int,
        ignoredForeign: Int
    ) {
        clearQueueRequested.store(1)
        return lock.withLock { cfg in
            cfg.active = false
            return (
                cfg.log,
                cfg.totalPacketsS2R,
                cfg.droppedPacketsS2R,
                cfg.totalPacketsR2S,
                cfg.droppedPacketsR2S,
                cfg.ignoredForeignPackets
            )
        }
    }

    private static func bindEphemeralUDP(ip: String) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw SignalFailure.unavailable }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var bufSize: Int32 = 1_048_576
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw SignalFailure.boundaryViolation
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            throw SignalFailure.unavailable
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gn = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard gn == 0 else {
            Darwin.close(fd)
            throw SignalFailure.unavailable
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    private func makeDestAddr(port: UInt16) -> sockaddr_in {
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_addr = bindAddrNumeric
        dst.sin_port = port.bigEndian
        return dst
    }

    private func runLoop() {
        defer { exitSemaphore.signal() }
        var queueS2R: [QueuedDatagram] = []
        var queueR2S: [QueuedDatagram] = []
        var recvBuf = [UInt8](repeating: 0, count: 4096)

        var pfds = [
            pollfd(fd: fdSenderSide, events: Int16(POLLIN), revents: 0),
            pollfd(fd: fdReceiverSide, events: Int16(POLLIN), revents: 0),
        ]

        func flushQueue(_ q: inout [QueuedDatagram], nowNs: UInt64) {
            var idx = 0
            while idx < q.count && q[idx].deliverAtNs <= nowNs {
                let item = q[idx]
                var dst = item.destAddr
                item.payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    withUnsafePointer(to: &dst) { dstPtr in
                        dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            _ = Darwin.sendto(item.outFD, base, item.payload.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                let actualDeliverNs = DispatchTime.now().uptimeNanoseconds
                lock.withLock { cfg in
                    if item.logIndex < cfg.log.count {
                        let e = cfg.log[item.logIndex]
                        let deliverMs = Double(actualDeliverNs &- cfg.t0UptimeNs) / 1_000_000.0
                        cfg.log[item.logIndex] = RelayPacketLogEntry(
                            seq: e.seq,
                            direction: e.direction,
                            sendMs: e.sendMs,
                            deliverMs: deliverMs,
                            dropped: false,
                            size: e.size,
                            category: e.category,
                            summary: e.summary,
                            hasDtlsInStun: e.hasDtlsInStun
                        )
                    }
                }
                idx += 1
            }
            if idx > 0 {
                q.removeFirst(idx)
            }
        }

        while stopRequested.load() == 0 {
            if clearQueueRequested.compareExchange(expected: 1, desired: 0) {
                queueS2R.removeAll(keepingCapacity: true)
                queueR2S.removeAll(keepingCapacity: true)
            }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            flushQueue(&queueS2R, nowNs: nowNs)
            flushQueue(&queueR2S, nowNs: nowNs)

            var timeoutMs: Int32 = 5
            let nextDueA = queueS2R.first?.deliverAtNs
            let nextDueB = queueR2S.first?.deliverAtNs
            if let earliest = [nextDueA, nextDueB].compactMap({ $0 }).min() {
                if earliest <= nowNs {
                    timeoutMs = 0
                } else {
                    let waitMs = (earliest - nowNs) / 1_000_000
                    timeoutMs = Int32(min(1, max(0, waitMs)))
                }
            }

            pfds[0].revents = 0
            pfds[1].revents = 0
            let ready = pfds.withUnsafeMutableBufferPointer { buf in
                Darwin.poll(buf.baseAddress, nfds_t(buf.count), timeoutMs)
            }
            if ready <= 0 {
                continue
            }

            let recvNowNs = DispatchTime.now().uptimeNanoseconds
            for side in 0..<2 {
                guard (pfds[side].revents & Int16(POLLIN)) != 0 else { continue }
                let inFD = pfds[side].fd
                while true {
                    var srcAddr = sockaddr_in()
                    var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = recvBuf.withUnsafeMutableBytes { raw -> ssize_t in
                        withUnsafeMutablePointer(to: &srcAddr) { srcPtr in
                            srcPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                Darwin.recvfrom(inFD, raw.baseAddress, raw.count, 0, sa, &srcLen)
                            }
                        }
                    }
                    if n <= 0 { break }

                    let srcPort = UInt16(bigEndian: srcAddr.sin_port)
                    let srcIPMatches = (srcAddr.sin_addr.s_addr == bindAddrNumeric.s_addr)
                    let bytes = Array(recvBuf[0..<Int(n)])
                    let classified = WebRTCPacketClassifier.classify(bytes)

                    let decision: (
                        forward: Bool,
                        deliverAtNs: UInt64,
                        outFD: Int32,
                        destPort: UInt16,
                        logIndex: Int,
                        payloadToSend: [UInt8]
                    )? = lock.withLock { cfg in
                        guard cfg.active else { return nil }
                        let isFromSenderSide = (side == 0)
                        let expectedSrcPort = isFromSenderSide ? cfg.senderPort : cfg.receiverPort
                        guard srcIPMatches && srcPort == expectedSrcPort else {
                            // Stray en0 / previous-session packet: faithfully filtered out (like real Tailscale utun).
                            cfg.ignoredForeignPackets += 1
                            return nil
                        }

                        cfg.packetSeq += 1
                        let seq = cfg.packetSeq
                        let sendMs = Double(recvNowNs &- cfg.t0UptimeNs) / 1_000_000.0
                        let drop: Bool
                        if isFromSenderSide {
                            cfg.totalPacketsS2R += 1
                            drop = (cfg.lossRate > 0) && (cfg.rngS2R.nextUnitDouble() < cfg.lossRate)
                            if drop { cfg.droppedPacketsS2R += 1 }
                        } else {
                            cfg.totalPacketsR2S += 1
                            drop = (cfg.lossRate > 0) && (cfg.rngR2S.nextUnitDouble() < cfg.lossRate)
                            if drop { cfg.droppedPacketsR2S += 1 }
                        }

                        let logIdx = cfg.log.count
                        // Cap logged SRTP packets after connection setup while preserving ALL STUN/DTLS/SCTP + first 20 SRTP!
                        let shouldRecord: Bool
                        if classified.category == .srtpAudio || classified.category == .srtcp {
                            shouldRecord = cfg.log.count < 250
                        } else {
                            shouldRecord = true
                        }
                        if shouldRecord {
                            cfg.log.append(RelayPacketLogEntry(
                                seq: seq,
                                direction: isFromSenderSide ? "S->R" : "R->S",
                                sendMs: sendMs,
                                deliverMs: nil,
                                dropped: drop,
                                size: bytes.count,
                                category: classified.category,
                                summary: classified.summary,
                                hasDtlsInStun: classified.hasDtlsInStun
                            ))
                        }

                        guard !drop else { return nil }
                        let destPort = isFromSenderSide ? cfg.receiverPort : cfg.senderPort
                        let outFD = isFromSenderSide ? fdReceiverSide : fdSenderSide
                        // Restore requester's true local port inside STUN Binding Success Response so
                        // the relay behaves like a transparent delayed network hop rather than a symmetric NAT.
                        let responderPwd = isFromSenderSide ? cfg.senderIcePwd : cfg.receiverIcePwd
                        let forwardedBytes: [UInt8]
                        if classified.category == .stunResponse {
                            forwardedBytes = STUNRelayPortRestorer.restoreMappedPortIfStunResponse(
                                bytes,
                                restoredPort: destPort,
                                responderIcePwd: responderPwd
                            )
                        } else {
                            forwardedBytes = bytes
                        }
                        return (
                            forward: true,
                            deliverAtNs: recvNowNs &+ cfg.oneWayDelayNs,
                            outFD: outFD,
                            destPort: destPort,
                            logIndex: shouldRecord ? logIdx : Int.max,
                            payloadToSend: forwardedBytes
                        )
                    }

                    if let d = decision, d.forward {
                        let item = QueuedDatagram(
                            deliverAtNs: d.deliverAtNs,
                            outFD: d.outFD,
                            destAddr: makeDestAddr(port: d.destPort),
                            payload: d.payloadToSend,
                            logIndex: d.logIndex
                        )
                        if side == 0 {
                            queueS2R.append(item)
                        } else {
                            queueR2S.append(item)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - SDP port rewriting helper (keeps product SDPProcessor & RTCLink boundary checks untouched!)

private enum TestSDPPortRewriter {
    static func extractIcePwd(from sdp: String) -> String {
        for line in sdp.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("a=ice-pwd:") {
                return String(trimmed.dropFirst("a=ice-pwd:".count))
            }
        }
        return ""
    }

    static func rewritePorts(
        sdp: String,
        tailscaleIP: String,
        fromPort: UInt16,
        toPort: UInt16
    ) -> Data {
        let oldStr = String(fromPort)
        let newStr = String(toPort)
        let hasCRLF = sdp.contains("\r\n")
        let sep = hasCRLF ? "\r\n" : "\n"
        let trailingNewline = sdp.hasSuffix(sep)
        let rawLines = sdp.components(separatedBy: sep)
        var rewritten: [String] = []
        rewritten.reserveCapacity(rawLines.count)

        for (idx, line) in rawLines.enumerated() {
            if trailingNewline && idx == rawLines.count - 1 && line.isEmpty {
                continue
            }
            if line.hasPrefix("m=") {
                var tokens = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                if tokens.count >= 2 && tokens[1] == oldStr {
                    tokens[1] = newStr
                }
                rewritten.append(tokens.joined(separator: " "))
            } else if line.hasPrefix("a=candidate:") {
                var tokens = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                // RFC 8839: a=candidate:<foundation> <component> <transport> <priority> <ip> <port> typ <type> ...
                if tokens.count >= 6 && tokens[4] == tailscaleIP && tokens[5] == oldStr {
                    tokens[5] = newStr
                }
                rewritten.append(tokens.joined(separator: " "))
            } else {
                rewritten.append(line)
            }
        }
        let joined = rewritten.joined(separator: sep) + (trailingNewline ? sep : "")
        return Data(joined.utf8)
    }
}

// MARK: - Benchmark result models & statistics

private struct ConnectionMeasurement: Sendable {
    let scenario: String
    let index: Int
    let seed: UInt64
    let success: Bool
    let failureReason: String?

    // All timestamps in milliseconds relative to t0 (start of connection setup).
    let applyAnswerStartMs: Double?
    let remoteDescSetMs: Double?
    let firstStunReqMs: Double?
    let firstStunRespMs: Double?
    let pairSelectedMs: Double?
    let rxPairSelectedMs: Double?
    let firstDtlsFlightMs: Double?
    let lastDtlsFlightMs: Double?
    let dtlsConnectedMs: Double?
    let txDtlsConnectedMs: Double?
    let rxDtlsConnectedMs: Double?
    let txVerifiedMs: Double?
    let rxVerifiedMs: Double?
    let ctlOpenMs: Double?
    let rxCtlOpenMs: Double?
    let firstAudioRtpRxMs: Double?
    let firstAudioFrameMs: Double?

    let totalPacketsS2R: Int
    let droppedPacketsS2R: Int
    let totalPacketsR2S: Int
    let droppedPacketsR2S: Int
    let ignoredForeignPackets: Int
    let relayLog: [RelayPacketLogEntry]
}

private struct PercentileStats {
    let count: Int
    let median: Double
    let p95: Double
    let maxVal: Double

    static func compute(_ values: [Double]) -> PercentileStats {
        guard !values.isEmpty else {
            return PercentileStats(count: 0, median: -1, p95: -1, maxVal: -1)
        }
        let sorted = values.sorted()
        let n = sorted.count
        let median: Double
        if n % 2 == 1 {
            median = sorted[n / 2]
        } else {
            median = (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
        }
        let p95Index = min(n - 1, max(0, Int(ceil(0.95 * Double(n))) - 1))
        return PercentileStats(count: n, median: median, p95: sorted[p95Index], maxVal: sorted[n - 1])
    }

    var formatted: String {
        guard count > 0 else { return "n=0" }
        return String(format: "med=%6.1f p95=%6.1f max=%6.1f (n=%d)", median, p95, maxVal, count)
    }

    func toDict() -> [String: Any] {
        ["n": count, "medianMs": median, "p95Ms": p95, "maxMs": maxVal]
    }
}

// MARK: - Benchmark Test Suite

final class NetworkImpairmentBenchmarkTests: XCTestCase {
    private func requireTailscaleBoundary() throws -> LinkBoundary {
        let envIP = ProcessInfo.processInfo.environment["MICLINK_TAILSCALE_IP"] ?? "100.64.10.1"
        guard let idx = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: envIP) else {
            throw XCTSkip("Tailscale address \(envIP) not present on this host")
        }
        return LinkBoundary(local: envIP, remote: envIP, index: idx)
    }

    private func runSingleConnection(
        scenario: String,
        index: Int,
        seed: UInt64,
        rttMs: Double,
        lossRate: Double,
        boundary: LinkBoundary,
        relay: TestUDPRelay,
        fanOut: CaptureFanOut,
        output: CountingLoopbackOutput,
        router: PlayoutRouter,
        timeoutSeconds: Double = 20.0
    ) async throws -> ConnectionMeasurement {
        let milestoneLock = OSAllocatedUnfairLock<[String: UInt64]>(initialState: [:])
        let recordFirst: @Sendable (String, UInt64) -> Void = { key, tsNs in
            milestoneLock.withLock { dict in
                if dict[key] == nil {
                    dict[key] = tsNs
                }
            }
        }

        let env = ProcessInfo.processInfo.environment
        var cfg = RTCLinkConfiguration(statsPollIntervalMs: 50)
        if env["MICLINK_BENCH_USE_BASELINE"] == "1" {
            cfg.peerTuning = .baseline
            cfg.receiverPassiveDTLSRole = false
        }
        if let ft = env["MICLINK_BENCH_FIELD_TRIALS"] {
            cfg.peerTuning.fieldTrials = ft
        }
        if let strongStr = env["MICLINK_BENCH_ICE_STRONG_MS"], let strongMs = Int(strongStr) {
            cfg.peerTuning.iceCheckIntervalStrongConnectivityMs = strongMs
        }
        if let weakStr = env["MICLINK_BENCH_ICE_WEAK_MS"], let weakMs = Int(weakStr) {
            cfg.peerTuning.iceCheckIntervalWeakConnectivityMs = weakMs
        }
        if let minStr = env["MICLINK_BENCH_ICE_MIN_MS"], let minMs = Int(minStr) {
            cfg.peerTuning.iceCheckMinIntervalMs = minMs
        }
        if let snapStr = env["MICLINK_BENCH_SCTP_SNAP"] {
            cfg.peerTuning.enableSctpSnap = (snapStr == "1")
        }
        if let passStr = env["MICLINK_BENCH_PASSIVE_DTLS"] {
            cfg.receiverPassiveDTLSRole = (passStr == "1")
        }
        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: cfg)

        sender.testingOnMilestone = { m, ts in
            switch m {
            case .remoteDescriptionSet: recordFirst("remoteDescSet", ts)
            case .pairSelected: recordFirst("txPairSelected", ts)
            case .dtlsConnected: recordFirst("txDtlsConnected", ts)
            case .boundaryVerified: recordFirst("txVerified", ts)
            case .ctlOpen: recordFirst("txCtlOpen", ts)
            case .answerApplied, .statsDispatched, .statsCompleted, .audioGateOpened, .firstAudioRtpReceived, .firstPositivePackets: break
            }
        }
        receiver.testingOnMilestone = { m, ts in
            switch m {
            case .remoteDescriptionSet, .answerApplied, .statsDispatched, .statsCompleted, .audioGateOpened, .firstPositivePackets: break
            case .pairSelected: recordFirst("rxPairSelected", ts)
            case .dtlsConnected: recordFirst("rxDtlsConnected", ts)
            case .boundaryVerified:
                recordFirst("rxVerified", ts)
                // Route playout onto CountingLoopbackOutput immediately on receiver verification,
                // mirroring production ReceiverMachine behavior.
                router.route(to: receiver.playoutAdapter)
            case .ctlOpen: recordFirst("rxCtlOpen", ts)
            case .firstAudioRtpReceived: recordFirst("firstAudioRtpRx", ts)
            }
        }

        output.resetCounters()
        router.route(to: nil)
        let t0Ns = DispatchTime.now().uptimeNanoseconds

        func relMs(_ ns: UInt64?) -> Double? {
            guard let ns, ns >= t0Ns else { return nil }
            return Double(ns - t0Ns) / 1_000_000.0
        }

        var failureReason: String?
        var applyStartNs: UInt64?

        defer {
            router.route(to: nil)
            sender.close()
            receiver.close()
        }

        // 1. Gather Offer on sender.
        let offRes = await sender.prepareOffer()
        guard case .success(let preparedOffer) = offRes,
              let actualSenderPort = preparedOffer.validated.bundleCandidatePorts.first else {
            let summary = relay.endSession()
            return ConnectionMeasurement(
                scenario: scenario, index: index, seed: seed, success: false,
                failureReason: "prepareOffer:\(offRes)",
                applyAnswerStartMs: nil, remoteDescSetMs: nil, firstStunReqMs: nil, firstStunRespMs: nil,
                pairSelectedMs: nil, rxPairSelectedMs: nil, firstDtlsFlightMs: nil, lastDtlsFlightMs: nil,
                dtlsConnectedMs: nil, txDtlsConnectedMs: nil, rxDtlsConnectedMs: nil,
                txVerifiedMs: nil, rxVerifiedMs: nil, ctlOpenMs: nil, rxCtlOpenMs: nil,
                firstAudioRtpRxMs: nil, firstAudioFrameMs: nil,
                totalPacketsS2R: summary.totalS2R, droppedPacketsS2R: summary.droppedS2R,
                totalPacketsR2S: summary.totalR2S, droppedPacketsR2S: summary.droppedR2S,
                ignoredForeignPackets: summary.ignoredForeign, relayLog: summary.log
            )
        }

        // Rewrite Offer candidate/m= ports to relay's receiver-facing port (`portForReceiver`) so receiver's
        // unmodified SDP validation & role-specific selected-pair policy boundary policy expect `portForReceiver`.
        let rewrittenOffer = TestSDPPortRewriter.rewritePorts(
            sdp: preparedOffer.validated.sdp,
            tailscaleIP: boundary.localAddress,
            fromPort: actualSenderPort,
            toPort: relay.portForReceiver
        )

        // 2. Accept Offer & gather Answer on receiver.
        let ansRes = await receiver.acceptOfferAndPrepareAnswer(rewrittenOffer)
        guard case .success(let preparedAnswer) = ansRes,
              let actualReceiverPort = preparedAnswer.validated.bundleCandidatePorts.first else {
            let summary = relay.endSession()
            return ConnectionMeasurement(
                scenario: scenario, index: index, seed: seed, success: false,
                failureReason: "acceptOfferAndPrepareAnswer:\(ansRes)",
                applyAnswerStartMs: nil, remoteDescSetMs: nil, firstStunReqMs: nil, firstStunRespMs: nil,
                pairSelectedMs: nil, rxPairSelectedMs: nil, firstDtlsFlightMs: nil, lastDtlsFlightMs: nil,
                dtlsConnectedMs: nil, txDtlsConnectedMs: nil, rxDtlsConnectedMs: nil,
                txVerifiedMs: nil, rxVerifiedMs: nil, ctlOpenMs: nil, rxCtlOpenMs: nil,
                firstAudioRtpRxMs: nil, firstAudioFrameMs: nil,
                totalPacketsS2R: summary.totalS2R, droppedPacketsS2R: summary.droppedS2R,
                totalPacketsR2S: summary.totalR2S, droppedPacketsR2S: summary.droppedR2S,
                ignoredForeignPackets: summary.ignoredForeign, relayLog: summary.log
            )
        }

        // Rewrite Answer candidate/m= ports to relay's sender-facing port (`portForSender`) so sender's
        // unmodified strict host-to-host SDP & selected-pair checks expect `portForSender`.
        let rewrittenAnswer = TestSDPPortRewriter.rewritePorts(
            sdp: preparedAnswer.validated.sdp,
            tailscaleIP: boundary.remoteAddress,
            fromPort: actualReceiverPort,
            toPort: relay.portForSender
        )

        // Activate relay session right before applying Answer on sender so first STUN packet is captured cleanly.
        let senderIcePwd = TestSDPPortRewriter.extractIcePwd(from: preparedOffer.validated.sdp)
        let receiverIcePwd = TestSDPPortRewriter.extractIcePwd(from: preparedAnswer.validated.sdp)
        relay.startSession(
            senderPort: actualSenderPort,
            receiverPort: actualReceiverPort,
            senderIcePwd: senderIcePwd,
            receiverIcePwd: receiverIcePwd,
            rttMs: rttMs,
            lossRate: lossRate,
            seed: seed,
            t0UptimeNs: t0Ns
        )

        // 3. Apply rewritten Answer on sender.
        applyStartNs = DispatchTime.now().uptimeNanoseconds
        let applyRes = await sender.applyAnswer(rewrittenAnswer)
        if case .failure(let f) = applyRes {
            failureReason = "applyAnswer:\(f)"
        }

        // 4. Wait until BOTH ctl open AND first decoded non-silent audio frame arrive at receiver output (or failure/timeout).
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000.0)
        var succeeded = false
        if failureReason == nil {
            while DispatchTime.now().uptimeNanoseconds < deadlineNs {
                if sender.isClosed || receiver.isClosed {
                    failureReason = "closed(txViol=\(sender.boundaryViolationCount),rxViol=\(receiver.boundaryViolationCount))"
                    break
                }
                let hasAudioFrame = (output.firstNonSilentUptimeNs != 0)
                let hasCtlOpen = milestoneLock.withLock { $0["txCtlOpen"] != nil && $0["rxCtlOpen"] != nil }
                let hasDtls = milestoneLock.withLock { $0["txDtlsConnected"] != nil && $0["rxDtlsConnected"] != nil }
                if hasAudioFrame && hasCtlOpen && hasDtls {
                    succeeded = true
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            if !succeeded && failureReason == nil {
                let m = milestoneLock.withLock { $0 }
                failureReason = "timeout(txDtls=\(m["txDtlsConnected"] != nil),rxDtls=\(m["rxDtlsConnected"] != nil),txVer=\(sender.isBoundaryVerified),rxVer=\(receiver.isBoundaryVerified),txCtl=\(m["txCtlOpen"] != nil),rxCtl=\(m["rxCtlOpen"] != nil),audio=\(output.firstNonSilentUptimeNs != 0))"
            }
        }

        let relaySummary = relay.endSession()
        let milestones = milestoneLock.withLock { $0 }

        let firstStunReqMs = relaySummary.log.first(where: { $0.category == .stunRequest })?.sendMs
        let firstStunRespMs = relaySummary.log.first(where: { $0.category == .stunResponse && !$0.dropped })?.deliverMs
        let firstDtlsFlightMs = relaySummary.log.first(where: { $0.category == .dtlsHandshake || $0.hasDtlsInStun })?.sendMs
        let txDtlsMs = relMs(milestones["txDtlsConnected"])
        let rxDtlsMs = relMs(milestones["rxDtlsConnected"])
        let dtlsConnectedMs: Double?
        if let a = txDtlsMs, let b = rxDtlsMs {
            dtlsConnectedMs = max(a, b)
        } else {
            dtlsConnectedMs = txDtlsMs ?? rxDtlsMs
        }
        // Last DTLS flight: latest delivered DTLS handshake (or DTLS-in-STUN) packet.
        let dtlsDelivered = relaySummary.log.filter {
            ($0.category == .dtlsHandshake || $0.hasDtlsInStun) && !$0.dropped && $0.deliverMs != nil
        }
        let lastDtlsFlightMs: Double?
        if let dtlsConn = dtlsConnectedMs {
            let preConn = dtlsDelivered.filter { ($0.deliverMs ?? Double.infinity) <= dtlsConn + 25.0 }
            lastDtlsFlightMs = (preConn.last ?? dtlsDelivered.last)?.deliverMs
        } else {
            lastDtlsFlightMs = dtlsDelivered.last?.deliverMs
        }

        let firstAudioNs = output.firstNonSilentUptimeNs
        let firstAudioFrameMs = (firstAudioNs != 0) ? relMs(firstAudioNs) : nil

        return ConnectionMeasurement(
            scenario: scenario,
            index: index,
            seed: seed,
            success: succeeded,
            failureReason: failureReason,
            applyAnswerStartMs: relMs(applyStartNs),
            remoteDescSetMs: relMs(milestones["remoteDescSet"]),
            firstStunReqMs: firstStunReqMs,
            firstStunRespMs: firstStunRespMs,
            pairSelectedMs: relMs(milestones["txPairSelected"]),
            rxPairSelectedMs: relMs(milestones["rxPairSelected"]),
            firstDtlsFlightMs: firstDtlsFlightMs,
            lastDtlsFlightMs: lastDtlsFlightMs,
            dtlsConnectedMs: dtlsConnectedMs,
            txDtlsConnectedMs: txDtlsMs,
            rxDtlsConnectedMs: rxDtlsMs,
            txVerifiedMs: relMs(milestones["txVerified"]),
            rxVerifiedMs: relMs(milestones["rxVerified"]),
            ctlOpenMs: relMs(milestones["txCtlOpen"]),
            rxCtlOpenMs: relMs(milestones["rxCtlOpen"]),
            firstAudioRtpRxMs: relMs(milestones["firstAudioRtpRx"]),
            firstAudioFrameMs: firstAudioFrameMs,
            totalPacketsS2R: relaySummary.totalS2R,
            droppedPacketsS2R: relaySummary.droppedS2R,
            totalPacketsR2S: relaySummary.totalR2S,
            droppedPacketsR2S: relaySummary.droppedR2S,
            ignoredForeignPackets: relaySummary.ignoredForeign,
            relayLog: relaySummary.log
        )
    }

    // MARK: - Always-on fast sanity check (2 connections)

    func testUDPRelayImpairedConnectSanity() async throws {
        let boundary = try requireTailscaleBoundary()
        let relay = try TestUDPRelay(bindIP: boundary.localAddress)
        defer { relay.stop() }

        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)
        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        // 1. Clean 0% loss, 250 ms RTT
        let clean = try await runSingleConnection(
            scenario: "sanity-0pct-250ms",
            index: 0,
            seed: 0x0250_0000_0000_0000,
            rttMs: 250.0,
            lossRate: 0.0,
            boundary: boundary,
            relay: relay,
            fanOut: fanOut,
            output: output,
            router: router
        )
        XCTAssertTrue(clean.success, "Clean relay connection failed: \(clean.failureReason ?? "unknown")")
        XCTAssertNotNil(clean.remoteDescSetMs)
        XCTAssertNotNil(clean.firstStunReqMs)
        XCTAssertNotNil(clean.firstStunRespMs)
        XCTAssertNotNil(clean.pairSelectedMs)
        XCTAssertNotNil(clean.firstDtlsFlightMs)
        XCTAssertNotNil(clean.lastDtlsFlightMs)
        XCTAssertNotNil(clean.dtlsConnectedMs)
        XCTAssertNotNil(clean.ctlOpenMs)
        XCTAssertNotNil(clean.firstAudioFrameMs)
        // With 250 ms RTT, first STUN response must reflect at least ~240 ms round-trip through the relay!
        if let req = clean.firstStunReqMs, let resp = clean.firstStunRespMs {
            XCTAssertGreaterThanOrEqual(resp - req, 230.0, "Relay must inject real 250 ms RTT")
        }

        // 2. Impaired 5% loss, 250 ms RTT
        let impaired = try await runSingleConnection(
            scenario: "sanity-5pct-250ms",
            index: 0,
            seed: 0x5250_0000_0000_0000,
            rttMs: 250.0,
            lossRate: 0.05,
            boundary: boundary,
            relay: relay,
            fanOut: fanOut,
            output: output,
            router: router
        )
        XCTAssertTrue(impaired.success, "Impaired relay connection failed: \(impaired.failureReason ?? "unknown")")
        XCTAssertNotNil(impaired.firstAudioFrameMs)
        print(String(
            format: "RELAY_SANITY clean=%.1fms (stunReq=%.1f stunResp=%.1f pair=%.1f dtls1=%.1f dtlsN=%.1f dtlsConn=%.1f ctl=%.1f audio=%.1f) impaired=%.1fms",
            clean.firstAudioFrameMs ?? -1,
            clean.firstStunReqMs ?? -1,
            clean.firstStunRespMs ?? -1,
            clean.pairSelectedMs ?? -1,
            clean.firstDtlsFlightMs ?? -1,
            clean.lastDtlsFlightMs ?? -1,
            clean.dtlsConnectedMs ?? -1,
            clean.ctlOpenMs ?? -1,
            clean.firstAudioFrameMs ?? -1,
            impaired.firstAudioFrameMs ?? -1
        ))
    }

    // MARK: - Opt-in full 400-connection benchmark (200 @ 5%/250ms, 100 @ 0%/250ms, 100 @ 5%/60ms)

    func testConnectTimeBenchmark400Connections() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MICLINK_RUN_CONNECT_BENCHMARK"] == "1" else {
            throw XCTSkip("Set MICLINK_RUN_CONNECT_BENCHMARK=1 to run the 400-connection impaired connect benchmark")
        }

        let boundary = try requireTailscaleBoundary()
        let relay = try TestUDPRelay(bindIP: boundary.localAddress)
        defer { relay.stop() }

        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)
        defer {
            captureStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        let subsetOnly = (env["MICLINK_BENCHMARK_SUBSET"] == "1")
        let scenarios: [(name: String, indices: [Int], loss: Double, rttMs: Double, seedBase: UInt64)]
        if subsetOnly {
            // Fast 30-seed probe on 5%/250ms (includes ALL 6 baseline >3s seeds: 16, 18, 55, 60, 184, 189)
            // plus 10 clean 0%/250ms seeds.
            let probe5pct = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 55, 60, 100, 150, 184, 189]
            scenarios = [
                ("5pct_250ms", probe5pct, 0.05, 250.0, 0x5250_0000_0000_0000),
                ("0pct_250ms", Array(0..<10), 0.00, 250.0, 0x0250_0000_0000_0000),
            ]
        } else {
            scenarios = [
                ("5pct_250ms", Array(0..<200), 0.05, 250.0, 0x5250_0000_0000_0000),
                ("0pct_250ms", Array(0..<100), 0.00, 250.0, 0x0250_0000_0000_0000),
                ("5pct_60ms",  Array(0..<100), 0.05,  60.0, 0x5060_0000_0000_0000),
            ]
        }

        var jsonScenarios: [[String: Any]] = []
        let benchStartNs = DispatchTime.now().uptimeNanoseconds

        for sc in scenarios {
            var measurements: [ConnectionMeasurement] = []
            measurements.reserveCapacity(sc.indices.count)

            for (pos, i) in sc.indices.enumerated() {
                let seed = sc.seedBase ^ UInt64(i)
                let m = try await runSingleConnection(
                    scenario: sc.name,
                    index: i,
                    seed: seed,
                    rttMs: sc.rttMs,
                    lossRate: sc.loss,
                    boundary: boundary,
                    relay: relay,
                    fanOut: fanOut,
                    output: output,
                    router: router,
                    timeoutSeconds: 20.0
                )
                measurements.append(m)
                if (pos + 1) % 25 == 0 || pos + 1 == sc.indices.count {
                    let okCount = measurements.filter(\.success).count
                    let audioTimes = measurements.compactMap(\.firstAudioFrameMs)
                    let curMax = audioTimes.max() ?? -1
                    print(String(format: "[%@] progress %d/%d ok=%d curMaxAudio=%.1fms", sc.name, pos + 1, sc.indices.count, okCount, curMax))
                    fflush(stdout)
                }
            }

            let ok = measurements.filter(\.success)
            let failed = measurements.filter { !$0.success }

            let steps: [(String, (ConnectionMeasurement) -> Double?)] = [
                ("remoteDescSet",    { $0.remoteDescSetMs }),
                ("firstStunReq",     { $0.firstStunReqMs }),
                ("firstStunResp",    { $0.firstStunRespMs }),
                ("pairSelected",     { $0.pairSelectedMs }),
                ("rxPairSelected",   { $0.rxPairSelectedMs }),
                ("firstDtlsFlight",  { $0.firstDtlsFlightMs }),
                ("lastDtlsFlight",   { $0.lastDtlsFlightMs }),
                ("dtlsConnected",    { $0.dtlsConnectedMs }),
                ("txVerified",       { $0.txVerifiedMs }),
                ("rxVerified",       { $0.rxVerifiedMs }),
                ("ctlOpen",          { $0.ctlOpenMs }),
                ("firstAudioRtpRx",  { $0.firstAudioRtpRxMs }),
                ("firstAudioFrame",  { $0.firstAudioFrameMs }),
            ]

            print("=== SCENARIO \(sc.name) (n=\(sc.indices.count), ok=\(ok.count), failed=\(failed.count)) ===")
            var stepStatsDict: [String: Any] = [:]
            for (label, getter) in steps {
                let st = PercentileStats.compute(ok.compactMap(getter))
                stepStatsDict[label] = st.toDict()
                print(String(format: "  %-16s %@", (label as NSString).utf8String!, st.formatted))
            }

            // Also report audio time relative to remoteDescSetMs for clean comparison.
            let audioSinceSRD = PercentileStats.compute(ok.compactMap { m -> Double? in
                guard let a = m.firstAudioFrameMs, let r = m.remoteDescSetMs else { return nil }
                return a - r
            })
            stepStatsDict["firstAudioSinceSRD"] = audioSinceSRD.toDict()
            print(String(format: "  %-16s %@", ("audio-srd" as NSString).utf8String!, audioSinceSRD.formatted))

            let slowConnections = measurements.filter {
                !$0.success
                    || ($0.firstAudioFrameMs ?? 0) > 3_000.0
                    || ($0.ctlOpenMs ?? 0) > 3_000.0
                    || ($0.dtlsConnectedMs ?? 0) > 3_000.0
            }
            print("  Connections > 3000 ms (or failed): \(slowConnections.count)")
            var slowJSON: [[String: Any]] = []
            for m in slowConnections {
                let header = String(
                    format: "  SLOW[%@#%d seed=0x%016llx] ok=%@ audio=%.1f ctl=%.1f dtls=%.1f pair=%.1f stunReq=%.1f stunResp=%.1f dtls1=%.1f dtlsN=%.1f s2r=%d/%d r2s=%d/%d",
                    m.scenario, m.index, m.seed, m.success ? "Y" : "N(\(m.failureReason ?? ""))",
                    m.firstAudioFrameMs ?? -1, m.ctlOpenMs ?? -1, m.dtlsConnectedMs ?? -1,
                    m.pairSelectedMs ?? -1, m.firstStunReqMs ?? -1, m.firstStunRespMs ?? -1,
                    m.firstDtlsFlightMs ?? -1, m.lastDtlsFlightMs ?? -1,
                    m.droppedPacketsS2R, m.totalPacketsS2R, m.droppedPacketsR2S, m.totalPacketsR2S
                )
                print(header)
                var pktLines: [[String: Any]] = []
                for e in m.relayLog {
                    // Include all non-SRTP packets + first 5 SRTP packets in JSON & log.
                    if e.category == .srtpAudio || e.category == .srtcp {
                        if pktLines.filter({ ($0["cat"] as? String) == "srtpAudio" }).count >= 5 { continue }
                    }
                    pktLines.append([
                        "seq": e.seq,
                        "dir": e.direction,
                        "sendMs": e.sendMs,
                        "deliverMs": e.deliverMs ?? -1.0,
                        "dropped": e.dropped,
                        "size": e.size,
                        "cat": e.category.rawValue,
                        "summary": e.summary,
                    ])
                }
                slowJSON.append([
                    "index": m.index,
                    "seed": String(format: "0x%016llx", m.seed),
                    "success": m.success,
                    "failureReason": m.failureReason ?? "",
                    "remoteDescSetMs": m.remoteDescSetMs ?? -1,
                    "firstStunReqMs": m.firstStunReqMs ?? -1,
                    "firstStunRespMs": m.firstStunRespMs ?? -1,
                    "pairSelectedMs": m.pairSelectedMs ?? -1,
                    "rxPairSelectedMs": m.rxPairSelectedMs ?? -1,
                    "firstDtlsFlightMs": m.firstDtlsFlightMs ?? -1,
                    "lastDtlsFlightMs": m.lastDtlsFlightMs ?? -1,
                    "dtlsConnectedMs": m.dtlsConnectedMs ?? -1,
                    "txDtlsConnectedMs": m.txDtlsConnectedMs ?? -1,
                    "rxDtlsConnectedMs": m.rxDtlsConnectedMs ?? -1,
                    "txVerifiedMs": m.txVerifiedMs ?? -1,
                    "rxVerifiedMs": m.rxVerifiedMs ?? -1,
                    "ctlOpenMs": m.ctlOpenMs ?? -1,
                    "rxCtlOpenMs": m.rxCtlOpenMs ?? -1,
                    "firstAudioRtpRxMs": m.firstAudioRtpRxMs ?? -1,
                    "firstAudioFrameMs": m.firstAudioFrameMs ?? -1,
                    "droppedS2R": m.droppedPacketsS2R,
                    "totalS2R": m.totalPacketsS2R,
                    "droppedR2S": m.droppedPacketsR2S,
                    "totalR2S": m.totalPacketsR2S,
                    "ignoredForeign": m.ignoredForeignPackets,
                    "packets": pktLines,
                ])
            }
            fflush(stdout)

            let totalDropsS2R = measurements.reduce(0) { $0 + $1.droppedPacketsS2R }
            let totalPktsS2R = measurements.reduce(0) { $0 + $1.totalPacketsS2R }
            let totalDropsR2S = measurements.reduce(0) { $0 + $1.droppedPacketsR2S }
            let totalPktsR2S = measurements.reduce(0) { $0 + $1.totalPacketsR2S }
            let totalIgnored = measurements.reduce(0) { $0 + $1.ignoredForeignPackets }

            jsonScenarios.append([
                "name": sc.name,
                "count": sc.indices.count,
                "ok": ok.count,
                "failed": failed.count,
                "rttMs": sc.rttMs,
                "lossRate": sc.loss,
                "achievedLossS2R": totalPktsS2R > 0 ? Double(totalDropsS2R) / Double(totalPktsS2R) : 0.0,
                "achievedLossR2S": totalPktsR2S > 0 ? Double(totalDropsR2S) / Double(totalPktsR2S) : 0.0,
                "totalPacketsS2R": totalPktsS2R,
                "droppedPacketsS2R": totalDropsS2R,
                "totalPacketsR2S": totalPktsR2S,
                "droppedPacketsR2S": totalDropsR2S,
                "ignoredForeignPackets": totalIgnored,
                "steps": stepStatsDict,
                "over3sCount": slowConnections.count,
                "over5sAudioCount": ok.filter { ($0.firstAudioFrameMs ?? 0) > 5_000.0 }.count,
                "slowConnections": slowJSON,
            ])

            XCTAssertEqual(failed.count, 0, "Scenario \(sc.name) had \(failed.count) failed connections")
        }

        let elapsedS = Double(DispatchTime.now().uptimeNanoseconds - benchStartNs) / 1_000_000_000.0
        let root: [String: Any] = [
            "label": env["MICLINK_BENCHMARK_LABEL"] ?? "baseline",
            "elapsedSeconds": elapsedS,
            "scenarios": jsonScenarios,
        ]
        if let outPath = env["MICLINK_BENCHMARK_OUT"], !outPath.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try data.write(to: URL(fileURLWithPath: outPath))
            print("BENCHMARK_JSON_WRITTEN \(outPath) elapsed=\(String(format: "%.1fs", elapsedS))")
        }
    }
}
