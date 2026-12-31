// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

/// Opt-in two-node Tailscale test answerer (macOS RTCLink receiver <- Linux aiortc offerer).
/// Skipped during standard `swift test` unless `MICLINK_TWO_NODE_LISTEN` (e.g. `100.64.10.1:47699`) is set.
final class TwoNodeRunnerTests: XCTestCase {
    private final class ReceiverSession: @unchecked Sendable {
        let id: String
        let link: RTCLink
        let createdUptimeNs: UInt64
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        private struct State {
            var closedReasons: [String] = []
            var mismatchPairs: [String] = []
            var ctlReceivedCount: Int = 0
            var routed: Bool = false
            var ctlSeqSent: UInt64 = 0
            var answerAppliedNs: UInt64?
            var pairSelectedNs: UInt64?
            var dtlsConnectedNs: UInt64?
            var firstStatsDispatchedNs: UInt64?
            var firstStatsCompletedNs: UInt64?
            var lastStatsDispatchedNs: UInt64?
            var lastStatsCompletedNs: UInt64?
            var verifyingStatsDispatchedNs: UInt64?
            var verifyingStatsCompletedNs: UInt64?
            var boundaryVerifiedNs: UInt64?
            var ctlOpenNs: UInt64?
            var firstAudioRtpReceivedNs: UInt64?
            var firstPositivePacketsNs: UInt64?
            var statsDispatchCount: Int = 0
            var statsCompleteCount: Int = 0
            var maxStatsDurationMs: Double = 0
        }

        init(id: String, link: RTCLink, createdUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            self.id = id
            self.link = link
            self.createdUptimeNs = createdUptimeNs
        }

        func recordMilestone(_ milestone: RTCLinkMilestone, uptimeNs: UInt64) {
            lock.withLock { state in
                switch milestone {
                case .answerApplied:
                    if state.answerAppliedNs == nil { state.answerAppliedNs = uptimeNs }
                case .pairSelected:
                    if state.pairSelectedNs == nil { state.pairSelectedNs = uptimeNs }
                case .dtlsConnected:
                    if state.dtlsConnectedNs == nil { state.dtlsConnectedNs = uptimeNs }
                case .statsDispatched:
                    state.statsDispatchCount += 1
                    if state.firstStatsDispatchedNs == nil { state.firstStatsDispatchedNs = uptimeNs }
                    state.lastStatsDispatchedNs = uptimeNs
                case .statsCompleted:
                    state.statsCompleteCount += 1
                    if state.firstStatsCompletedNs == nil { state.firstStatsCompletedNs = uptimeNs }
                    state.lastStatsCompletedNs = uptimeNs
                    if let disp = state.lastStatsDispatchedNs, uptimeNs >= disp {
                        let durMs = Double(uptimeNs - disp) / 1_000_000.0
                        if durMs > state.maxStatsDurationMs { state.maxStatsDurationMs = durMs }
                    }
                case .boundaryVerified:
                    if state.boundaryVerifiedNs == nil {
                        state.boundaryVerifiedNs = uptimeNs
                        state.verifyingStatsDispatchedNs = state.lastStatsDispatchedNs
                        state.verifyingStatsCompletedNs = state.lastStatsCompletedNs
                    }
                case .ctlOpen:
                    if state.ctlOpenNs == nil { state.ctlOpenNs = uptimeNs }
                case .firstAudioRtpReceived:
                    if state.firstAudioRtpReceivedNs == nil { state.firstAudioRtpReceivedNs = uptimeNs }
                case .firstPositivePackets:
                    if state.firstPositivePacketsNs == nil { state.firstPositivePacketsNs = uptimeNs }
                case .remoteDescriptionSet, .audioGateOpened:
                    break
                }
            }
        }

        private func msSinceCreated(_ ns: UInt64?) -> Double {
            guard let ns, ns >= createdUptimeNs else { return -1.0 }
            return (Double(ns - createdUptimeNs) / 1_000_000.0 * 100.0).rounded() / 100.0
        }

        func handleEvent(_ event: LinkEvent, router: PlayoutRouter) {
            switch event {
            case .transport(let ice, let dtls, let selected):
                if let selected {
                    if selected == link.boundary && ice && dtls {
                        let shouldRoute = lock.withLock { state -> Bool in
                            guard !state.routed else { return false }
                            state.routed = true
                            return true
                        }
                        if shouldRoute {
                            router.route(to: link.playoutAdapter)
                        }
                    } else if selected != link.boundary {
                        lock.withLock { state in
                            state.mismatchPairs.append("\(selected.localAddress)->\(selected.remoteAddress)")
                        }
                    }
                }
            case .control(let ctrl):
                let seqToSend: (seq: UInt64, ack: UInt64)? = lock.withLock { state in
                    state.ctlReceivedCount += 1
                    if case .state(let seq, _, _, _, _) = ctrl {
                        state.ctlSeqSent += 1
                        return (state.ctlSeqSent, seq)
                    }
                    return nil
                }
                if let s = seqToSend {
                    _ = link.sendControl(.health(
                        seq: s.seq,
                        ack: s.ack,
                        rx: max(1, link.receivedAudioPackets),
                        selected: true,
                        output: true
                    ))
                }
            case .closed(let reason):
                lock.withLock { state in
                    state.closedReasons.append(String(describing: reason))
                }
            default:
                break
            }
        }

        func statusDict(output: CountingLoopbackOutput) -> [String: Any] {
            let snap = lock.withLock { $0 }
            let pair = link.lastStatistics?.transport?.selectedPair
            var pairInfo: [String: Any] = [:]
            if let pair {
                pairInfo = [
                    "localAddress": pair.localAddress,
                    "localPort": Int(pair.localPort),
                    "localType": pair.localCandidateType,
                    "localNetworkType": pair.localNetworkType ?? "",
                    "remoteAddress": pair.remoteAddress,
                    "remotePort": Int(pair.remotePort),
                    "remoteType": pair.remoteCandidateType,
                    "state": pair.state ?? "",
                    "nominated": pair.nominated,
                    "rttMs": pair.currentRoundTripTimeMs ?? -1.0,
                ]
            }
            let firstStatsDurMs: Double = {
                if let d = snap.firstStatsDispatchedNs, let c = snap.firstStatsCompletedNs, c >= d {
                    return (Double(c - d) / 1_000_000.0 * 100.0).rounded() / 100.0
                }
                return -1.0
            }()
            let timings: [String: Any] = [
                "answerAppliedMs": msSinceCreated(snap.answerAppliedNs),
                "pairSelectedMs": msSinceCreated(snap.pairSelectedNs),
                "dtlsConnectedMs": msSinceCreated(snap.dtlsConnectedNs),
                "firstStatsDispatchedMs": msSinceCreated(snap.firstStatsDispatchedNs),
                "firstStatsCompletedMs": msSinceCreated(snap.firstStatsCompletedNs),
                "verifyingStatsDispatchedMs": msSinceCreated(snap.verifyingStatsDispatchedNs),
                "verifyingStatsCompletedMs": msSinceCreated(snap.verifyingStatsCompletedNs),
                "boundaryVerifiedMs": msSinceCreated(snap.boundaryVerifiedNs),
                "ctlOpenMs": msSinceCreated(snap.ctlOpenNs),
                "firstAudioRtpReceivedMs": msSinceCreated(snap.firstAudioRtpReceivedNs),
                "firstPositivePacketsMs": msSinceCreated(snap.firstPositivePacketsNs),
                "firstStatsDurationMs": firstStatsDurMs,
                "maxStatsDurationMs": (snap.maxStatsDurationMs * 100.0).rounded() / 100.0,
                "statsDispatchCount": snap.statsDispatchCount,
                "statsCompleteCount": snap.statsCompleteCount,
                "staleCacheRejectCount": link.staleCacheRejectCountForTesting,
                "staleEpochDiscardCount": link.staleEpochDiscardCountForTesting,
            ]
            return [
                "ok": true,
                "id": id,
                "verified": link.isBoundaryVerified,
                "ctlOpen": link.isControlChannelOpen,
                "closed": link.isClosed,
                "violationCount": link.boundaryViolationCount,
                "rxPackets": link.receivedAudioPackets,
                "nonSilentCallbacks": output.nonSilentCallbacks,
                "peakAbsSample": output.peakAbsSample,
                "ctlReceived": snap.ctlReceivedCount,
                "closedReasons": snap.closedReasons,
                "mismatchPairs": snap.mismatchPairs,
                "selectedPair": pairInfo,
                "timings": timings,
            ]
        }
    }

    private final class SenderSession: @unchecked Sendable {
        let id: String
        let link: RTCLink
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        private struct State {
            var closedReasons: [String] = []
            var mismatchPairs: [String] = []
            var ctlReceivedCount: Int = 0
            var sentInitialState: Bool = false
        }

        init(id: String, link: RTCLink) {
            self.id = id
            self.link = link
        }

        func handleEvent(_ event: LinkEvent) {
            switch event {
            case .channelOpen:
                let shouldSend = lock.withLock { state -> Bool in
                    guard !state.sentInitialState else { return false }
                    state.sentInitialState = true
                    return true
                }
                if shouldSend {
                    _ = link.sendControl(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))
                }
            case .transport(_, _, let selected):
                if let selected, selected != link.boundary {
                    lock.withLock { state in
                        state.mismatchPairs.append("\(selected.localAddress)->\(selected.remoteAddress)")
                    }
                }
            case .control:
                lock.withLock { state in
                    state.ctlReceivedCount += 1
                }
            case .closed(let reason):
                lock.withLock { state in
                    state.closedReasons.append(String(describing: reason))
                }
            default:
                break
            }
        }

        func statusDict() -> [String: Any] {
            let snap = lock.withLock { ($0.closedReasons, $0.mismatchPairs, $0.ctlReceivedCount) }
            return [
                "ok": true,
                "id": id,
                "verified": link.isBoundaryVerified,
                "gateOpen": link.isAudioGateOpen,
                "ctlOpen": link.isControlChannelOpen,
                "closed": link.isClosed,
                "violationCount": link.boundaryViolationCount,
                "deliveredCallbacks": link.captureAdapter?.deliveredCallbacks ?? -1,
                "deliveredFrames": link.captureAdapter?.deliveredFrames ?? -1,
                "ctlReceived": snap.2,
                "closedReasons": snap.0,
                "mismatchPairs": snap.1,
            ]
        }
    }

    private func bindTCPListener(ip: String, port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SignalFailure.unavailable }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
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
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw SignalFailure.unavailable
        }
        return fd
    }

    private func readLine(fd: Int32) -> Data? {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            if let nl = chunk[0..<n].firstIndex(of: UInt8(ascii: "\n")) {
                buf.append(contentsOf: chunk[0..<nl])
                return buf
            }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > 256_000 { return nil }
        }
        return buf.isEmpty ? nil : buf
    }

    private func writeJSONLine(fd: Int32, object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(UInt8(ascii: "\n"))
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    func testTwoNodeReceiverOverTailscale() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let listenSpec = env["MICLINK_TWO_NODE_LISTEN"], !listenSpec.isEmpty else {
            throw XCTSkip("Set MICLINK_TWO_NODE_LISTEN=<mac-tailscale-ip:port> to run the two-node Tailscale receiver")
        }
        let remoteIP = env["MICLINK_TWO_NODE_REMOTE_IP"] ?? "100.64.20.1"
        let parts = listenSpec.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else {
            XCTFail("Expected MICLINK_TWO_NODE_LISTEN in ip:port format")
            return
        }
        let localIP = String(parts[0])
        guard let localIndex = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: localIP) else {
            XCTFail("Tailscale local IP \(localIP) not found on this host")
            return
        }

        let boundary = LinkBoundary(local: localIP, remote: remoteIP, index: localIndex)
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)
        defer { output.stopOutput(token: 1) }

        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        defer { captureStream.stopSyntheticToneThread() }

        let listenFD = try bindTCPListener(ip: localIP, port: port)
        defer { Darwin.close(listenFD) }

        if let pidFile = env["MICLINK_TWO_NODE_PID_FILE"], !pidFile.isEmpty {
            try? "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
        }

        print("MAC_ANSWERER_READY pid=\(getpid()) listen=\(localIP):\(port) remote=\(remoteIP) ifindex=\(localIndex)")
        fflush(stdout)

        var sessions: [String: ReceiverSession] = [:]
        var senderSessions: [String: SenderSession] = [:]
        var localPair: (sender: RTCLink, receiver: RTCLink, receiverPort: UInt16, expectedOfferPort: UInt16)?
        var running = true

        while running {
            var peerAddr = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &peerAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &peerLen)
                }
            }
            if clientFD < 0 { continue }

            // Strictly enforce peer IP == expected Linux Tailscale IP.
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = peerAddr.sin_addr
            let clientIP = inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) } ?? ""
            guard clientIP == remoteIP else {
                Darwin.close(clientFD)
                continue
            }

            if let lineData = readLine(fd: clientFD),
               let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
               let cmd = obj["cmd"] as? String {
                switch cmd {
                case "ping":
                    writeJSONLine(fd: clientFD, object: ["ok": true, "pid": getpid()])

                case "offer":
                    let id = (obj["id"] as? String) ?? UUID().uuidString
                    let offerSDP = (obj["sdp"] as? String) ?? ""
                    let offerStartNs = DispatchTime.now().uptimeNanoseconds
                    output.resetCounters()
                    do {
                        let cfg = RTCLinkConfiguration(statsPollIntervalMs: 100)
                        let receiver = try RTCLink.makeReceiver(
                            boundary: boundary,
                            playoutRouter: router,
                            configuration: cfg
                        )
                        let session = ReceiverSession(id: id, link: receiver, createdUptimeNs: offerStartNs)
                        receiver.testingOnMilestone = { [weak session] milestone, uptimeNs in
                            session?.recordMilestone(milestone, uptimeNs: uptimeNs)
                        }
                        receiver.onEvent = { [weak session] ev in
                            session?.handleEvent(ev, router: router)
                        }
                        sessions[id] = session
                        let res = await receiver.acceptOfferAndPrepareAnswer(Data(offerSDP.utf8))
                        switch res {
                        case .success(let prepared):
                            writeJSONLine(fd: clientFD, object: [
                                "ok": true,
                                "id": id,
                                "sdp": prepared.validated.sdp,
                                "answerPort": Int(prepared.validated.bundleCandidatePorts.first ?? 0),
                                "gatherMs": prepared.gatherDurationMs,
                            ])
                        case .failure(let f):
                            let violCount = receiver.boundaryViolationCount
                            // Flush eventQueue deterministically so mismatchPairs are recorded before reading status.
                            receiver.flushEventQueueSyncForTesting()
                            let st = session.statusDict(output: output)
                            receiver.close()
                            sessions.removeValue(forKey: id)
                            writeJSONLine(fd: clientFD, object: [
                                "ok": false,
                                "error": String(describing: f),
                                "violationCount": violCount,
                                "mismatchPairs": st["mismatchPairs"] ?? [],
                            ])
                        }
                    } catch {
                        writeJSONLine(fd: clientFD, object: [
                            "ok": false,
                            "error": String(describing: error),
                        ])
                    }

                case "status":
                    let id = (obj["id"] as? String) ?? ""
                    if let session = sessions[id] {
                        writeJSONLine(fd: clientFD, object: session.statusDict(output: output))
                    } else {
                        writeJSONLine(fd: clientFD, object: ["ok": false, "error": "not_found"])
                    }

                case "close":
                    let id = (obj["id"] as? String) ?? ""
                    if let session = sessions.removeValue(forKey: id) {
                        let finalStatus = session.statusDict(output: output)
                        router.route(to: nil)
                        session.link.close()
                        writeJSONLine(fd: clientFD, object: finalStatus)
                    } else {
                        writeJSONLine(fd: clientFD, object: ["ok": true])
                    }

                case "sender_offer":
                    let id = (obj["id"] as? String) ?? UUID().uuidString
                    do {
                        let cfg = RTCLinkConfiguration(statsPollIntervalMs: 100)
                        let sender = try RTCLink.makeSender(
                            boundary: boundary,
                            fanOut: fanOut,
                            configuration: cfg
                        )
                        let session = SenderSession(id: id, link: sender)
                        sender.onEvent = { [weak session] ev in
                            session?.handleEvent(ev)
                        }
                        senderSessions[id] = session
                        let res = await sender.prepareOffer()
                        switch res {
                        case .success(let prepared):
                            writeJSONLine(fd: clientFD, object: [
                                "ok": true,
                                "id": id,
                                "sdp": prepared.validated.sdp,
                                "answerPort": Int(prepared.validated.bundleCandidatePorts.first ?? 0),
                                "gatherMs": prepared.gatherDurationMs,
                            ])
                        case .failure(let f):
                            sender.close()
                            senderSessions.removeValue(forKey: id)
                            writeJSONLine(fd: clientFD, object: [
                                "ok": false,
                                "error": String(describing: f),
                            ])
                        }
                    } catch {
                        writeJSONLine(fd: clientFD, object: [
                            "ok": false,
                            "error": String(describing: error),
                        ])
                    }

                case "sender_apply":
                    let id = (obj["id"] as? String) ?? ""
                    let answerSDP = (obj["sdp"] as? String) ?? ""
                    guard let session = senderSessions[id] else {
                        writeJSONLine(fd: clientFD, object: ["ok": false, "error": "not_found"])
                        break
                    }
                    let res = await session.link.applyAnswer(Data(answerSDP.utf8))
                    switch res {
                    case .success:
                        writeJSONLine(fd: clientFD, object: ["ok": true, "id": id])
                    case .failure(let f):
                        session.link.flushEventQueueSyncForTesting()
                        var st = session.statusDict()
                        st["ok"] = false
                        st["error"] = String(describing: f)
                        writeJSONLine(fd: clientFD, object: st)
                    }

                case "sender_status":
                    let id = (obj["id"] as? String) ?? ""
                    if let session = senderSessions[id] {
                        writeJSONLine(fd: clientFD, object: session.statusDict())
                    } else {
                        writeJSONLine(fd: clientFD, object: ["ok": false, "error": "not_found"])
                    }

                case "sender_close":
                    let id = (obj["id"] as? String) ?? ""
                    if let session = senderSessions.removeValue(forKey: id) {
                        session.link.close()
                        let finalStatus = session.statusDict()
                        writeJSONLine(fd: clientFD, object: finalStatus)
                    } else {
                        writeJSONLine(fd: clientFD, object: ["ok": true])
                    }

                case "local_pair_start":
                    // Starts a verified single-host receiver on localIP <-> localIP so another tailnet node
                    // (remoteIP) can blast wrong-credential STUN at receiverPort from a different tailnet address.
                    if let old = localPair {
                        old.sender.close(); old.receiver.close(); localPair = nil
                    }
                    let selfBoundary = LinkBoundary(local: localIP, remote: localIP, index: localIndex)
                    output.resetCounters()
                    var startedObj: [String: Any] = ["ok": false, "error": "failed_to_verify"]
                    for _ in 1...5 {
                        let tx = try RTCLink.makeSender(boundary: selfBoundary, fanOut: fanOut, configuration: RTCLinkConfiguration(statsPollIntervalMs: 100))
                        let rx = try RTCLink.makeReceiver(boundary: selfBoundary, playoutRouter: router, configuration: RTCLinkConfiguration(statsPollIntervalMs: 100))
                        guard case .success(let off) = await tx.prepareOffer(),
                              case .success(let ans) = await rx.acceptOfferAndPrepareAnswer(off.sdpData),
                              let rxPort = ans.validated.bundleCandidatePorts.first,
                              let txPort = off.validated.bundleCandidatePorts.first else {
                            tx.close(); rx.close()
                            break
                        }
                        if case .success = await tx.applyAnswer(ans.sdpData) {
                            let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
                            while DispatchTime.now().uptimeNanoseconds < deadline {
                                if tx.isBoundaryVerified && rx.isBoundaryVerified && tx.isAudioGateOpen { break }
                                if tx.isClosed || rx.isClosed { break }
                                try? await Task.sleep(nanoseconds: 25_000_000)
                            }
                            if !tx.isClosed && !rx.isClosed && tx.isBoundaryVerified && rx.isBoundaryVerified {
                                router.route(to: rx.playoutAdapter)
                                let audioDeadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
                                while DispatchTime.now().uptimeNanoseconds < audioDeadline && rx.receivedAudioPackets < 5 {
                                    try? await Task.sleep(nanoseconds: 25_000_000)
                                }
                                localPair = (tx, rx, rxPort, txPort)
                                startedObj = [
                                    "ok": true,
                                    "receiverPort": Int(rxPort),
                                    "expectedOfferPort": Int(txPort),
                                    "rxPackets": rx.receivedAudioPackets,
                                    "verified": rx.isBoundaryVerified,
                                ]
                                break
                            }
                        }
                        tx.close(); rx.close()
                    }
                    writeJSONLine(fd: clientFD, object: startedObj)

                case "local_pair_status":
                    if let pair = localPair {
                        let st = await pair.receiver.fetchStatistics()
                        writeJSONLine(fd: clientFD, object: [
                            "ok": true,
                            "verified": pair.receiver.isBoundaryVerified,
                            "closed": pair.receiver.isClosed,
                            "violationCount": pair.receiver.boundaryViolationCount,
                            "rxPackets": pair.receiver.receivedAudioPackets,
                            "selectedRemotePort": Int(st?.transport?.selectedPair?.remotePort ?? 0),
                            "selectedLocalPort": Int(st?.transport?.selectedPair?.localPort ?? 0),
                        ])
                    } else {
                        writeJSONLine(fd: clientFD, object: ["ok": false, "error": "not_found"])
                    }

                case "local_pair_close":
                    if let pair = localPair {
                        router.route(to: nil)
                        pair.sender.close()
                        pair.receiver.close()
                        localPair = nil
                    }
                    writeJSONLine(fd: clientFD, object: ["ok": true])

                case "shutdown":
                    if let pair = localPair {
                        pair.sender.close()
                        pair.receiver.close()
                        localPair = nil
                    }
                    for (_, session) in sessions {
                        session.link.close()
                    }
                    sessions.removeAll()
                    for (_, session) in senderSessions {
                        session.link.close()
                    }
                    senderSessions.removeAll()
                    router.route(to: nil)
                    writeJSONLine(fd: clientFD, object: ["ok": true])
                    running = false

                default:
                    writeJSONLine(fd: clientFD, object: ["ok": false, "error": "unknown_cmd"])
                }
            }
            Darwin.close(clientFD)
        }
    }
}
