// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import os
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
        let live = try await requireLiveTailscale()
        XCTAssertTrue(TailscaleAddress.isTailscaleIPv4(live.identity.selfAddress))
        XCTAssertFalse(live.identity.peerAddresses.isEmpty)
        XCTAssertNotEqual(live.interface.index, 0)
        XCTAssertTrue(TailscaleAddress.isTailscaleInterfaceName(live.interface.name))
        XCTAssertEqual(live.interface.address, live.identity.selfAddress)
    }

    func testCLITimeoutEscalatesToSIGKILLAndReapsSIGTERMResistantChild() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-term-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let pidURL = tempDir.appendingPathComponent("child.pid")
        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let script = """
        #!/bin/sh
        trap '' TERM
        echo $$ > "\(pidURL.path)"
        exec /bin/sleep 30
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var recordedPID: pid_t?
        defer {
            if let pid = recordedPID ?? Self.readPID(from: pidURL) {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        let baselinePipes = Self.openPipeDescriptorCount()
        // Use SleepSimulatingClock so slow /bin/sh spawn never times out BEFORE child.pid is written.
        let clock = SleepSimulatingClock(startMs: 1_000)
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 1.5,
            searchPATH: false,
            clock: clock
        )

        let queryTask = Task {
            try await provider.currentIdentity()
        }

        guard let childPID = await Self.waitForPID(at: pidURL, timeoutSeconds: 15.0) else {
            queryTask.cancel()
            XCTFail("Expected SIGTERM-resistant child to record its PID before timeout")
            return
        }
        recordedPID = childPID

        // Advance the virtual clock past the 1.5 s CLI timeout deterministically.
        clock.advance(byMs: 1_500)

        do {
            _ = try await queryTask.value
            XCTFail("Expected TailscaleIdentityError.timedOut for SIGTERM-resistant child")
        } catch let error as TailscaleIdentityError {
            XCTAssertEqual(error, .timedOut)
        }

        let reaped = await Self.waitUntilProcessReaped(pid: childPID, timeoutSeconds: 15.0)
        XCTAssertTrue(reaped, "Expected SIGTERM-resistant child pid=\(childPID) to be SIGKILLed and reaped after timeout")

        let pipesSettled = await Self.waitUntilPipeCountAtMost(baselinePipes, timeoutSeconds: 15.0)
        XCTAssertTrue(pipesSettled, "Expected pipe descriptors to close after timeout (baseline=\(baselinePipes), now=\(Self.openPipeDescriptorCount()))")
    }

    func testCLICancellationEscalatesToSIGKILLAndReapsSIGTERMResistantChild() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-term-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let pidURL = tempDir.appendingPathComponent("child.pid")
        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let script = """
        #!/bin/sh
        trap '' TERM
        echo $$ > "\(pidURL.path)"
        exec /bin/sleep 30
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var recordedPID: pid_t?
        defer {
            if let pid = recordedPID ?? Self.readPID(from: pidURL) {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        let baselinePipes = Self.openPipeDescriptorCount()
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 15.0
        )

        let queryTask = Task {
            try await provider.currentIdentity()
        }

        guard let childPID = await Self.waitForPID(at: pidURL, timeoutSeconds: 15.0) else {
            queryTask.cancel()
            XCTFail("Expected SIGTERM-resistant child to start and record its PID")
            return
        }
        recordedPID = childPID

        let cancelStart = ContinuousClock.now
        queryTask.cancel()
        do {
            _ = try await queryTask.value
            XCTFail("Expected CancellationError when task is cancelled")
        } catch is CancellationError {
            // Expected
        }
        let cancelElapsed = ContinuousClock.now - cancelStart
        // Real SIGTERM -> 250 ms killGrace -> SIGKILL -> reap: strict 2 s locally, widened to 15 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(cancelElapsed, isSlowMachine ? .seconds(15) : .seconds(2), "Cancelled CLI wait should return promptly (elapsed: \(cancelElapsed))")

        let reaped = await Self.waitUntilProcessReaped(pid: childPID, timeoutSeconds: 15.0)
        XCTAssertTrue(reaped, "Expected SIGTERM-resistant child pid=\(childPID) to be SIGKILLed and reaped after cancellation")

        let pipesSettled = await Self.waitUntilPipeCountAtMost(baselinePipes, timeoutSeconds: 15.0)
        XCTAssertTrue(pipesSettled, "Expected pipe descriptors to close after cancellation (baseline=\(baselinePipes), now=\(Self.openPipeDescriptorCount()))")
    }

    func testCLIInheritedOpenPipeFinishesPromptlyWithoutWaitingForEOF() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-open-pipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let descPIDURL = tempDir.appendingPathComponent("descendant.pid")
        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let script = """
        #!/bin/sh
        /bin/sleep 30 &
        echo $! > "\(descPIDURL.path)"
        printf '%s\\n' '{"BackendState":"Running","Self":{"TailscaleIPs":["100.64.0.1"]},"Peer":{"n1":{"TailscaleIPs":["100.64.0.20"]}}}'
        exit 0
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var descendantPID: pid_t?
        defer {
            if let pid = descendantPID ?? Self.readPID(from: descPIDURL) {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        let baselinePipes = Self.openPipeDescriptorCount()
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 15.0
        )

        let start = ContinuousClock.now
        let identity = try await provider.currentIdentity()
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(identity.selfAddress, "100.64.0.1")
        XCTAssertEqual(identity.peerAddresses, Set(["100.64.0.20"]))
        // Proves CLI does not block for the descendant's 30 s sleep EOF: strict 2 s locally, 15 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(elapsed, isSlowMachine ? .seconds(15) : .seconds(2), "CLI call must finish promptly even when a descendant keeps pipes open (elapsed: \(elapsed))")

        descendantPID = await Self.waitForPID(at: descPIDURL, timeoutSeconds: 15.0)
        XCTAssertNotNil(descendantPID, "Expected descendant retaining open pipe to have been spawned")
        if let pid = descendantPID {
            XCTAssertEqual(Darwin.kill(pid, 0), 0, "Descendant should still be running when CLI returns without waiting for EOF")
        }

        // Verify our parent read descriptors closed BEFORE we kill the descendant.
        let pipesSettled = await Self.waitUntilPipeCountAtMost(baselinePipes, timeoutSeconds: 15.0)
        XCTAssertTrue(pipesSettled, "Expected pipe read descriptors to close independently of EOF (baseline=\(baselinePipes), now=\(Self.openPipeDescriptorCount()))")
    }

    // MARK: - sighang2 –4: Simplified posix_spawn/waitpid Runner Regressions

    /// regression: exclusive `posix_spawn` + `waitpid` ownership on the serial queue must
    /// keep the child unreaped until the queue reaps it and never deliver a signal (`SIGTERM`/`SIGKILL`)
    /// to an already-reaped PID (`ESRCH`).
    func testCLINeverSignalsAfterReapingChild() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-no-signal-after-reap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let pidURL = tempDir.appendingPathComponent("child.pid")
        let script = """
        #!/bin/sh
        echo $$ > "\(pidURL.path)"
        printf 'x'
        exit 0
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let esrchKills = OSAllocatedUnfairLock(initialState: 0)
        let reapedBeforeQueue = OSAllocatedUnfairLock(initialState: false)
        let pausedOnFirstRead = OSAllocatedUnfairLock(initialState: false)
        let readEntered = DispatchSemaphore(value: 0)
        let cancelQueued = DispatchSemaphore(value: 0)

        let clock = SleepSimulatingClock(startMs: 1_000)
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 10.0,
            searchPATH: false,
            clock: clock,
            readPipe: { fd, buf, count in
                let shouldHold = pausedOnFirstRead.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldHold {
                    // Hold the runner's serial queue briefly right after stdout becomes readable while
                    // the child exits and the caller cancels. Under Foundation `Process`, Foundation
                    // reaps the child off-queue (so `kill(pid, 0)` turns `ESRCH` and the queued cancel
                    // signals a dead/reusable PID). Under `posix_spawn` + `waitpid` on the serial queue,
                    // the child remains an exclusively owned zombie until the queue reaps it first.
                    readEntered.signal()
                    _ = cancelQueued.wait(timeout: .now() + .seconds(15))
                    let deadline = ContinuousClock.now + .milliseconds(150)
                    while ContinuousClock.now < deadline {
                        if let pid = Self.readPID(from: pidURL), Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                            reapedBeforeQueue.withLock { $0 = true }
                            break
                        }
                        usleep(2_000)
                    }
                }
                return Darwin.read(fd, buf, count)
            },
            killProcess: { pid, sig in
                let rc = Darwin.kill(pid, sig)
                if rc != 0 && errno == ESRCH {
                    esrchKills.withLock { $0 += 1 }
                }
                return rc
            }
        )

        let task = Task {
            try await provider.currentIdentity()
        }
        XCTAssertEqual(readEntered.wait(timeout: .now() + .seconds(15)), .success)
        task.cancel()
        cancelQueued.signal()
        _ = try? await task.value

        let zeroChildren = await Self.waitUntilZeroChildren(timeoutSeconds: 15.0)
        XCTAssertTrue(zeroChildren, "Child must be reaped cleanly")
        XCTAssertFalse(
            reapedBeforeQueue.withLock { $0 },
            "Child must never be reaped off-queue behind the runner's back"
        )
        XCTAssertEqual(
            esrchKills.withLock { $0 },
            0,
            "CLI runner must never signal an already-reaped PID (saw \(esrchKills.withLock { $0 }) ESRCH signals)"
        )
    }

    /// regression: continuous stderr flood must fail closed promptly (bounded reads + 4 MB
    /// total cap), reap the child, close descriptors, and cause `SignalingListener` to refuse connections.
    func testCLIFloodingStderrFailsClosedPromptlyAndRefusesConnections() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-stderr-flood-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let pidURL = tempDir.appendingPathComponent("flood.pid")
        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let script = """
        #!/bin/sh
        echo $$ > "\(pidURL.path)"
        exec /usr/bin/yes 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef >&2
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        defer {
            if let pid = Self.readPID(from: pidURL) {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        let baselinePipes = Self.openPipeDescriptorCount()
        // Non-advancing SleepSimulatingClock prevents slow 4 MB stderr drain from throwing .timedOut instead of .executionFailed.
        let clock = SleepSimulatingClock(startMs: 1_000)
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 10.0,
            searchPATH: false,
            clock: clock
        )

        let queryTask = Task { () -> Result<TailscaleIdentity, Error> in
            do {
                return .success(try await provider.currentIdentity())
            } catch {
                return .failure(error)
            }
        }
        let finishedWithinBound = await Self.waitForTask(queryTask, timeoutSeconds: 30.0)
        if !finishedWithinBound {
            if let pid = Self.readPID(from: pidURL) {
                _ = Darwin.kill(pid, SIGKILL)
            }
            queryTask.cancel()
            XCTFail("Stderr flood hung CLI runner past 30.0 s bound (queue starvation / unbounded stderr)")
            return
        }

        let result = await queryTask.value
        switch result {
        case .success:
            XCTFail("Expected stderr flood to fail closed, but got identity")
        case .failure(let error):
            guard case TailscaleIdentityError.executionFailed = error else {
                XCTFail("Expected TailscaleIdentityError.executionFailed on >4 MB stderr flood, got \(error)")
                return
            }
        }

        if let pid = Self.readPID(from: pidURL) {
            let reaped = await Self.waitUntilProcessReaped(pid: pid, timeoutSeconds: 15.0)
            XCTAssertTrue(reaped, "Expected flooding stderr child pid=\(pid) to be terminated and reaped")
        }
        let pipesSettled = await Self.waitUntilPipeCountAtMost(baselinePipes, timeoutSeconds: 15.0)
        XCTAssertTrue(pipesSettled, "Expected pipe descriptors to close after stderr flood")

        // Verify failure means refusing connections on SignalingListener.
        try await Self.assertListenerRefusesConnections(with: provider)
    }

    /// regression: an unrecoverable pipe read error (`EIO`) must fail closed even if valid
    /// status JSON was already read from stdout and the child exits 0.
    func testCLIPipeReadErrorAfterValidJSONFailsClosed() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-read-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("tailscale")
        let script = """
        #!/bin/sh
        printf '%s\\n' '{"BackendState":"Running","Self":{"TailscaleIPs":["100.64.0.1"]},"Peer":{"n1":{"TailscaleIPs":["100.64.0.20"]}}}'
        exit 0
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let injectedError = OSAllocatedUnfairLock(initialState: false)
        let clock = SleepSimulatingClock(startMs: 1_000)
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 10.0,
            searchPATH: false,
            clock: clock,
            readPipe: { fd, buf, count in
                let n = Darwin.read(fd, buf, count)
                if n == 0 {
                    let shouldFail = injectedError.withLock { already -> Bool in
                        if already { return false }
                        already = true
                        return true
                    }
                    if shouldFail {
                        errno = EIO
                        return -1
                    }
                }
                return n
            }
        )

        do {
            let identity = try await provider.currentIdentity()
            XCTFail("Expected pipe read error to fail closed even after valid JSON, but got \(identity)")
        } catch let error as TailscaleIdentityError {
            guard case .executionFailed = error else {
                XCTFail("Expected .executionFailed on pipe read error, got \(error)")
                return
            }
        }

        // Verify failure means refusing connections on SignalingListener.
        injectedError.withLock { $0 = false }
        try await Self.assertListenerRefusesConnections(with: provider)
    }

    /// Combined stdout + stderr exceeding 4 MB must fail closed and refuse connections.
    func testCLICombinedOutputExceeding4MBFailsClosed() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-4mb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("tailscale")
        // Write 2.5 MB to stdout and 2.5 MB to stderr (5 MB total > 4 MB cap).
        let script = """
        #!/bin/sh
        /bin/dd if=/dev/zero bs=65536 count=40 2>/dev/null
        (/bin/dd if=/dev/zero bs=65536 count=40 2>/dev/null) >&2
        exit 0
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let clock = SleepSimulatingClock(startMs: 1_000)
        let provider = TailscaleCLIIdentityProvider(
            executablePaths: [scriptURL.path],
            timeoutSeconds: 10.0,
            searchPATH: false,
            clock: clock
        )

        do {
            _ = try await provider.currentIdentity()
            XCTFail("Expected >4 MB combined stdout+stderr to fail closed")
        } catch let error as TailscaleIdentityError {
            guard case .executionFailed = error else {
                XCTFail("Expected .executionFailed on >4 MB total output, got \(error)")
                return
            }
        }

        try await Self.assertListenerRefusesConnections(with: provider)
    }

    /// Proof: 200 runs of the command runner across all 5 fault scripts (hangs, floods stderr,
    /// closes pipe early, exits non-zero, missing) leave 0 children, 0 additional descriptors,
    /// and 0 additional threads.
    func testCLIRunner200FaultRunsLeakZeroChildrenDescriptorsAndThreads() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-cli-200-runs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hangURL = tempDir.appendingPathComponent("hang.sh")
        try """
        #!/bin/sh
        trap '' TERM
        exec /bin/sleep 30
        """.write(to: hangURL, atomically: true, encoding: .utf8)

        let floodURL = tempDir.appendingPathComponent("flood.sh")
        try """
        #!/bin/sh
        exec /usr/bin/yes 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef >&2
        """.write(to: floodURL, atomically: true, encoding: .utf8)

        let earlyCloseURL = tempDir.appendingPathComponent("early-close.sh")
        try """
        #!/bin/sh
        exec 1>&- 2>&-
        exit 0
        """.write(to: earlyCloseURL, atomically: true, encoding: .utf8)

        let nonZeroURL = tempDir.appendingPathComponent("nonzero.sh")
        try """
        #!/bin/sh
        printf 'tailscaled stopped\\n' >&2
        exit 7
        """.write(to: nonZeroURL, atomically: true, encoding: .utf8)

        let missingURL = tempDir.appendingPathComponent("missing-tailscale")

        for url in [hangURL, floodURL, earlyCloseURL, nonZeroURL] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let providers: [(name: String, provider: TailscaleCLIIdentityProvider)] = [
            ("hang", TailscaleCLIIdentityProvider(executablePaths: [hangURL.path], timeoutSeconds: 0.5)),
            ("flood", TailscaleCLIIdentityProvider(executablePaths: [floodURL.path], timeoutSeconds: 10.0)),
            ("earlyClose", TailscaleCLIIdentityProvider(executablePaths: [earlyCloseURL.path], timeoutSeconds: 10.0)),
            ("nonZero", TailscaleCLIIdentityProvider(executablePaths: [nonZeroURL.path], timeoutSeconds: 10.0)),
            ("missing", TailscaleCLIIdentityProvider(executablePaths: [missingURL.path], timeoutSeconds: 10.0)),
        ]

        // Warm up steady-state thread pool & descriptor baseline with 1 pass of each mode.
        await withTaskGroup(of: Void.self) { group in
            for (_, p) in providers {
                group.addTask { _ = try? await p.currentIdentity() }
            }
        }
        let warmedZeroChildren = await Self.waitUntilZeroChildren(timeoutSeconds: 10.0)
        XCTAssertTrue(warmedZeroChildren, "Expected 0 children after warmup")
        try? await Task.sleep(for: .milliseconds(100))

        let baselineFDs = Self.openFDCount()
        let baselineThreads = Self.currentThreadCount()

        // Execute 200 fault runs total (40 per fault script) in bounded concurrency batches of 5.
        let rounds = 40
        var totalRuns = 0
        for _ in 0..<rounds {
            await withTaskGroup(of: Bool.self) { group in
                for (name, p) in providers {
                    group.addTask {
                        do {
                            _ = try await p.currentIdentity()
                            XCTFail("Fault script '\(name)' must never succeed")
                            return false
                        } catch {
                            return true
                        }
                    }
                }
                for await failedClosed in group {
                    XCTAssertTrue(failedClosed)
                    totalRuns += 1
                }
            }
        }
        XCTAssertEqual(totalRuns, 200)

        let zeroChildren = await Self.waitUntilZeroChildren(timeoutSeconds: 20.0)
        XCTAssertTrue(zeroChildren, "Expected 0 live or zombie children after 200 fault runs")

        let fdsSettled = await Self.waitUntilFDCountAtMost(baselineFDs, timeoutSeconds: 20.0)
        XCTAssertTrue(
            fdsSettled,
            "Expected 0 additional file descriptors after 200 fault runs (baseline=\(baselineFDs), now=\(Self.openFDCount()))"
        )

        // Under SKYMIC_SLOW_MACHINE=1, macOS GCD worker pools can keep idle threads warm for > 15 s under contention;
        // allowing small bounded GCD pool slack (+8) still catches an O(200) per-run thread leak while keeping strict 0 locally.
        let allowedThreads = isSlowMachine ? baselineThreads + 8 : baselineThreads
        let threadsSettled = await Self.waitUntilThreadCountAtMost(allowedThreads, timeoutSeconds: 20.0)
        XCTAssertTrue(
            threadsSettled,
            "Expected bounded threads after 200 fault runs (baseline=\(baselineThreads), allowed=\(allowedThreads), now=\(Self.currentThreadCount()))"
        )
    }

    private static func assertListenerRefusesConnections(with provider: TailscaleCLIIdentityProvider) async throws {
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 10_000),
            codec: FakeServerCodec(),
            identityProvider: provider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: listenerFactory
        )
        let (state, _) = await listener.reconcile(token: 1, port: 47611)
        if case .unavailable = state {
            // expected fail-closed
        } else {
            XCTFail("Expected SignalingListener .unavailable when CLI fails, got \(state)")
        }
        XCTAssertTrue(listenerFactory.created.value.isEmpty, "Listener must refuse to bind/accept connections on CLI failure")
        await listener.stop()
    }

    private static func waitForTask<T: Sendable>(_ task: Task<T, Never>, timeoutSeconds: Double) async -> Bool {
        let done = OSAllocatedUnfairLock(initialState: false)
        let watcher = Task {
            _ = await task.value
            done.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if done.withLock({ $0 }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        watcher.cancel()
        return done.withLock { $0 }
    }

    private static func hasZeroChildren() -> Bool {
        var status: Int32 = 0
        let rc = Darwin.waitpid(-1, &status, WNOHANG)
        return rc == -1 && errno == ECHILD
    }

    private static func waitUntilZeroChildren(timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if hasZeroChildren() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return hasZeroChildren()
    }

    private static func openFDCount() -> Int {
        var count = 0
        let limit = min(Int(getdtablesize()), 4096)
        for fd in 0..<limit {
            if fcntl(Int32(fd), F_GETFD) != -1 {
                count += 1
            }
        }
        return count
    }

    private static func waitUntilFDCountAtMost(_ limit: Int, timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if openFDCount() <= limit { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return openFDCount() <= limit
    }

    private static func currentThreadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &list, &count)
        guard kr == KERN_SUCCESS else { return -1 }
        if let list {
            let size = vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), size)
        }
        return Int(count)
    }

    private static func waitUntilThreadCountAtMost(_ limit: Int, timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if currentThreadCount() <= limit { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return currentThreadCount() <= limit
    }

    private static func readPID(from url: URL) -> pid_t? {
        guard let text = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let raw = Int32(text),
            raw > 1
        else {
            return nil
        }
        return pid_t(raw)
    }

    private static func waitForPID(at url: URL, timeoutSeconds: Double) async -> pid_t? {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if let pid = readPID(from: url) {
                return pid
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return readPID(from: url)
    }

    private static func waitUntilProcessReaped(pid: pid_t, timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return Darwin.kill(pid, 0) != 0 && errno == ESRCH
    }

    private static func openPipeDescriptorCount() -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else {
            return 0
        }
        var count = 0
        for name in entries {
            guard let fd = Int32(name) else { continue }
            var st = stat()
            if fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFIFO {
                count += 1
            }
        }
        return count
    }

    private static func waitUntilPipeCountAtMost(_ limit: Int, timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if openPipeDescriptorCount() <= limit {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return openPipeDescriptorCount() <= limit
    }
    #endif
}
