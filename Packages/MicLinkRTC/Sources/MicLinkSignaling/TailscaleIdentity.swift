// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// Snapshot of the local Mac's Tailscale identity and known tailnet peer IPv4 addresses.
public struct TailscaleIdentity: Equatable, Sendable {
    public let selfAddress: String
    public let peerAddresses: Set<String>

    public init?(selfAddress: String, peerAddresses: Set<String>) {
        guard TailscaleAddress.isTailscaleIPv4(selfAddress) else { return nil }
        self.selfAddress = selfAddress
        self.peerAddresses = Set(peerAddresses.filter { TailscaleAddress.isTailscaleIPv4($0) })
    }
}

/// Failure modes when querying `tailscale status --json`.
public enum TailscaleIdentityError: Error, Equatable, Sendable {
    case cliNotFound
    case executionFailed(String)
    case timedOut
    case notRunning(String)
    case missingSelfIPv4
    case invalidJSON
}

/// Supplies the Mac's running Tailscale identity and peer allowlist (injectable for tests).
/// Implementations MUST respect Swift task cancellation and promptly terminate any underlying
/// work (subprocesses, descriptors, timers, or network I/O) when cancelled.
public protocol TailscaleIdentityProvider: Sendable {
    func currentIdentity() async throws -> TailscaleIdentity
}

/// Parses the JSON emitted by `tailscale status --json`.
public enum TailscaleStatusParser: Sendable {
    private struct StatusDocument: Decodable {
        let backendState: String?
        let selfNode: NodeStatus?
        let peer: [String: NodeStatus]?

        enum CodingKeys: String, CodingKey {
            case backendState = "BackendState"
            case selfNode = "Self"
            case peer = "Peer"
        }
    }

    private struct NodeStatus: Decodable {
        let tailscaleIPs: [String]?

        enum CodingKeys: String, CodingKey {
            case tailscaleIPs = "TailscaleIPs"
        }
    }

    public static func parse(_ data: Data) throws -> TailscaleIdentity {
        let document: StatusDocument
        do {
            document = try JSONDecoder().decode(StatusDocument.self, from: data)
        } catch {
            throw TailscaleIdentityError.invalidJSON
        }

        let backendState = document.backendState ?? "Unknown"
        guard backendState == "Running" else {
            throw TailscaleIdentityError.notRunning(backendState)
        }

        guard let selfIPs = document.selfNode?.tailscaleIPs,
              let selfIPv4 = selfIPs.first(where: { TailscaleAddress.isTailscaleIPv4($0) })
        else {
            throw TailscaleIdentityError.missingSelfIPv4
        }

        var peers = Set<String>()
        if let peerMap = document.peer {
            for node in peerMap.values {
                guard let ips = node.tailscaleIPs else { continue }
                for ip in ips where TailscaleAddress.isTailscaleIPv4(ip) {
                    peers.insert(ip)
                }
            }
        }

        guard let identity = TailscaleIdentity(selfAddress: selfIPv4, peerAddresses: peers) else {
            throw TailscaleIdentityError.missingSelfIPv4
        }
        return identity
    }
}

#if os(macOS)
/// Reads Tailscale identity by running `tailscale status --json` without modifying tailscaled.
///
/// The CLI remains required on macOS because:
/// 1. Local interface enumeration (`getifaddrs`) cannot verify `BackendState == "Running"` or
///    supply the tailnet peer allowlist (`Peer.*.TailscaleIPs`) required by the protocol rules
/// 2. The local Unix socket (`/var/run/tailscaled.socket`) exists only for standalone/Homebrew
///    `tailscaled`, whereas consumer macOS `Tailscale.app` installs (Standalone System Extension
///    and Mac App Store Network Extension) run an `IPNExtension` whose private loopback/sameuserproof
///    IPC is bridged by `/Applications/Tailscale.app/Contents/MacOS/Tailscale`.
public struct TailscaleCLIIdentityProvider: TailscaleIdentityProvider {
    public static let defaultExecutablePaths: [String] = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/bin/tailscale",
    ]

    public let executablePaths: [String]
    public let timeoutSeconds: TimeInterval
    private let searchPATH: Bool
    private let clock: any SignalingClock
    private let readPipe: @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
    private let killProcess: @Sendable (pid_t, Int32) -> Int32

    public init(executablePaths: [String] = Self.defaultExecutablePaths, timeoutSeconds: TimeInterval = 5.0) {
        self.init(executablePaths: executablePaths, timeoutSeconds: timeoutSeconds, searchPATH: executablePaths == Self.defaultExecutablePaths)
    }

    internal init(
        executablePaths: [String],
        timeoutSeconds: TimeInterval = 5.0,
        searchPATH: Bool = false,
        clock: any SignalingClock = ContinuousSignalingClock(),
        readPipe: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) },
        killProcess: @escaping @Sendable (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) }
    ) {
        self.executablePaths = executablePaths
        self.timeoutSeconds = max(0.5, timeoutSeconds)
        self.searchPATH = searchPATH
        self.clock = clock
        self.readPipe = readPipe
        self.killProcess = killProcess
    }

    public func currentIdentity() async throws -> TailscaleIdentity {
        guard let executablePath = resolveExecutablePath() else {
            throw TailscaleIdentityError.cliNotFound
        }
        let invocation = CLIInvocation(
            executablePath: executablePath,
            timeoutMs: UInt64((timeoutSeconds * 1_000.0).rounded()),
            clock: clock,
            readPipe: readPipe,
            killProcess: killProcess
        )
        let output: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { invocation.start(continuation: $0) }
        } onCancel: {
            invocation.cancel()
        }
        return try TailscaleStatusParser.parse(output)
    }

    private func resolveExecutablePath() -> String? {
        let fm = FileManager.default
        for path in executablePaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        if searchPATH, let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/tailscale"
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    /// Single-queue owner for one `tailscale status --json` child process (`posix_spawn` + `waitpid`).
    /// Retains itself until the child is reaped and both pipe descriptors are closed.
    private final class CLIInvocation: @unchecked Sendable {
        private struct PipeSlot {
            var fd: Int32 = -1
            var source: DispatchSourceRead?
            var closed = true
            var data = Data()
        }

        private static let maxTotalBytes = 4 * 1024 * 1024
        private static let maxStderrBytes = 1024
        private static let maxReadsPerTurn = 8
        private static let killGraceMs: Int64 = 250
        private static let postExitDrainMs: Int64 = 100

        private let queue = DispatchQueue(label: "MicLinkSignaling.TailscaleCLI")
        private let executablePath: String
        private let timeoutMs: UInt64
        private let clock: any SignalingClock
        private let readPipe: @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
        private let killProcess: @Sendable (pid_t, Int32) -> Int32

        // State below is confined strictly to `queue`.
        private var selfRetain: CLIInvocation?
        private var childPID: pid_t = 0
        private var reaped = true
        private var exitStatus: Int32 = -1
        private var terminationStarted = false
        private var deadlineMs: UInt64 = 0
        private var pipes = [PipeSlot(), PipeSlot()] // 0 = stdout, 1 = stderr
        private var totalBytesRead = 0
        private var processSource: DispatchSourceProcess?
        private var deadlineTask: Task<Void, Never>?
        private var killTask: Task<Void, Never>?
        private var postExitDrainTask: Task<Void, Never>?
        private var cancelledBeforeStart = false
        private var callerFinished = false
        private var continuation: CheckedContinuation<Data, any Error>?

        init(
            executablePath: String,
            timeoutMs: UInt64,
            clock: any SignalingClock,
            readPipe: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int,
            killProcess: @escaping @Sendable (pid_t, Int32) -> Int32
        ) {
            self.executablePath = executablePath
            self.timeoutMs = timeoutMs
            self.clock = clock
            self.readPipe = readPipe
            self.killProcess = killProcess
        }

        func start(continuation: CheckedContinuation<Data, any Error>) {
            queue.async { self.startOnQueue(continuation: continuation) }
        }

        func cancel() {
            queue.async {
                self.cancelledBeforeStart = true
                self.abortOnQueue(error: CancellationError())
            }
        }

        private static func makeNonBlockingPipe() -> (readFD: Int32, writeFD: Int32)? {
            var fds: [Int32] = [-1, -1]
            guard Darwin.pipe(&fds) == 0 else { return nil }
            let flags = fcntl(fds[0], F_GETFL, 0)
            guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0,
                  flags >= 0, fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) == 0
            else {
                Darwin.close(fds[0]); Darwin.close(fds[1])
                return nil
            }
            return (fds[0], fds[1])
        }

        private static func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
            var ptrs: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
            ptrs.append(nil)
            defer { for p in ptrs { free(p) } }
            return body(ptrs)
        }

        private func startOnQueue(continuation: CheckedContinuation<Data, any Error>) {
            if cancelledBeforeStart || Task.isCancelled {
                callerFinished = true
                continuation.resume(throwing: CancellationError())
                return
            }
            guard let outPipe = Self.makeNonBlockingPipe() else {
                callerFinished = true
                continuation.resume(throwing: TailscaleIdentityError.executionFailed("pipe() failed errno=\(errno)"))
                return
            }
            guard let errPipe = Self.makeNonBlockingPipe() else {
                let err = errno
                Darwin.close(outPipe.readFD); Darwin.close(outPipe.writeFD)
                callerFinished = true
                continuation.resume(throwing: TailscaleIdentityError.executionFailed("pipe() failed errno=\(err)"))
                return
            }

            let spawnResult = spawnChild(stdoutWriteFD: outPipe.writeFD, stderrWriteFD: errPipe.writeFD)
            Darwin.close(outPipe.writeFD); Darwin.close(errPipe.writeFD)

            guard case .success(let pid) = spawnResult else {
                Darwin.close(outPipe.readFD); Darwin.close(errPipe.readFD)
                callerFinished = true
                if case .failure(let error) = spawnResult { continuation.resume(throwing: error) }
                return
            }

            selfRetain = self
            childPID = pid
            reaped = false
            self.continuation = continuation
            let (sum, overflow) = clock.nowMs().addingReportingOverflow(timeoutMs)
            deadlineMs = overflow ? UInt64.max : sum

            installReadSource(index: 0, fd: outPipe.readFD)
            installReadSource(index: 1, fd: errPipe.readFD)

            let procSrc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            procSrc.setEventHandler { [weak self] in self?.pollChildExitOnQueue() }
            processSource = procSrc
            procSrc.resume()

            let clockRef = clock, deadline = deadlineMs
            deadlineTask = Task<Void, Never> { [weak self] in
                do { try await clockRef.sleep(untilMs: deadline) } catch { return }
                guard let self else { return }
                self.queue.async { self.abortOnQueue(error: TailscaleIdentityError.timedOut) }
            }
            pollChildExitOnQueue()
        }

        private func spawnChild(stdoutWriteFD: Int32, stderrWriteFD: Int32) -> Result<pid_t, TailscaleIdentityError> {
            var actions: posix_spawn_file_actions_t?
            var attr: posix_spawnattr_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else {
                return .failure(.executionFailed("posix_spawn_file_actions_init failed"))
            }
            defer { posix_spawn_file_actions_destroy(&actions) }
            guard posix_spawnattr_init(&attr) == 0 else {
                return .failure(.executionFailed("posix_spawnattr_init failed"))
            }
            defer { posix_spawnattr_destroy(&attr) }

            var sigDef = sigset_t()
            sigemptyset(&sigDef)
            sigaddset(&sigDef, SIGPIPE)
            _ = posix_spawnattr_setsigdefault(&attr, &sigDef)
            guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
                  posix_spawn_file_actions_adddup2(&actions, stdoutWriteFD, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, stderrWriteFD, STDERR_FILENO) == 0,
                  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)) == 0
            else {
                return .failure(.executionFailed("posix_spawn setup failed"))
            }

            let argv = [executablePath, "status", "--json"]
            let envp = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
            var pid: pid_t = 0
            let rc: Int32 = Self.withCStrings(argv) { cArgv in
                Self.withCStrings(envp) { cEnvp in
                    posix_spawn(&pid, executablePath, &actions, &attr, cArgv, cEnvp)
                }
            }
            guard rc == 0, pid > 0 else {
                return .failure(.executionFailed("posix_spawn failed errno=\(rc)"))
            }
            return .success(pid)
        }

        private func installReadSource(index: Int, fd: Int32) {
            pipes[index].fd = fd
            pipes[index].closed = false
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.drainPipeOnQueue(index: index) }
            source.setCancelHandler { [weak self] in
                Darwin.close(fd)
                guard let self else { return }
                self.pipes[index].closed = true
                self.checkNormalCompletionOnQueue()
                self.checkCleanupCompleteOnQueue()
            }
            pipes[index].source = source
            source.resume()
        }

        private func drainPipeOnQueue(index: Int) {
            let fd = pipes[index].fd
            guard fd >= 0 else { return }
            var scratch = [UInt8](repeating: 0, count: 8192)
            var reads = 0
            while reads < Self.maxReadsPerTurn {
                let n = scratch.withUnsafeMutableBytes { readPipe(fd, $0.baseAddress!, $0.count) }
                if n > 0 {
                    reads += 1
                    totalBytesRead += n
                    if totalBytesRead > Self.maxTotalBytes {
                        abortOnQueue(error: TailscaleIdentityError.executionFailed("tailscale status output exceeded 4 MB limit"))
                        return
                    }
                    if index == 0 {
                        pipes[0].data.append(contentsOf: scratch.prefix(n))
                    } else if pipes[1].data.count < Self.maxStderrBytes {
                        pipes[1].data.append(contentsOf: scratch.prefix(min(n, Self.maxStderrBytes - pipes[1].data.count)))
                    }
                    continue
                }
                if n == 0 { closePipeOnQueue(index: index); return }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                abortOnQueue(error: TailscaleIdentityError.executionFailed("pipe read failed errno=\(err)"))
                return
            }
        }

        private func closePipeOnQueue(index: Int) {
            guard pipes[index].fd >= 0 else { return }
            let fd = pipes[index].fd
            pipes[index].fd = -1
            if let src = pipes[index].source {
                pipes[index].source = nil
                src.cancel()
            } else {
                Darwin.close(fd)
                pipes[index].closed = true
            }
        }

        private func pollChildExitOnQueue() {
            guard !reaped, childPID > 0 else { return }
            var status: Int32 = 0
            while true {
                let rc = Darwin.waitpid(childPID, &status, WNOHANG)
                if rc == -1 && errno == EINTR { continue }
                if rc == 0 { return }
                let expectedPID = childPID
                reaped = true
                childPID = 0
                exitStatus = (rc == expectedPID) ? status : -1
                processSource?.cancel(); processSource = nil
                killTask?.cancel(); killTask = nil
                handleChildExitedOnQueue()
                return
            }
        }

        private func handleChildExitedOnQueue() {
            guard !callerFinished else { checkCleanupCompleteOnQueue(); return }
            for i in 0..<2 where !callerFinished && pipes[i].fd >= 0 { drainPipeOnQueue(index: i) }
            guard !callerFinished else { checkCleanupCompleteOnQueue(); return }
            if pipes[0].closed && pipes[1].closed {
                checkNormalCompletionOnQueue()
                checkCleanupCompleteOnQueue()
                return
            }
            guard postExitDrainTask == nil else { return }
            postExitDrainTask = Task<Void, Never> { [weak self] in
                try? await Task.sleep(for: .milliseconds(Self.postExitDrainMs), clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.queue.async {
                    self.postExitDrainTask = nil
                    for i in 0..<2 where !self.callerFinished && self.pipes[i].fd >= 0 {
                        self.drainPipeOnQueue(index: i)
                    }
                    self.closePipeOnQueue(index: 0)
                    self.closePipeOnQueue(index: 1)
                    self.checkNormalCompletionOnQueue()
                    self.checkCleanupCompleteOnQueue()
                }
            }
        }

        private func checkNormalCompletionOnQueue() {
            guard !callerFinished, reaped, pipes[0].closed, pipes[1].closed else { return }
            cancelTimersOnQueue()
            guard clock.nowMs() < deadlineMs else {
                finishCallerOnQueue(.failure(TailscaleIdentityError.timedOut))
                return
            }
            let exitedNormally = (exitStatus & 0x7f) == 0
            let exitCode = (exitStatus >> 8) & 0xff
            if exitedNormally && exitCode == 0 {
                finishCallerOnQueue(.success(pipes[0].data))
            } else {
                let reason = String(data: pipes[1].data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let statusDesc = exitedNormally ? "exit status \(exitCode)" : "signal \(exitStatus & 0x7f)"
                let msg = reason.isEmpty ? statusDesc : "\(statusDesc): \(reason)"
                finishCallerOnQueue(.failure(TailscaleIdentityError.executionFailed(msg)))
            }
        }

        private func abortOnQueue(error: any Error) {
            deadlineTask?.cancel(); deadlineTask = nil
            postExitDrainTask?.cancel(); postExitDrainTask = nil
            finishCallerOnQueue(.failure(error))
            closePipeOnQueue(index: 0)
            closePipeOnQueue(index: 1)
            beginTerminationOnQueue()
            checkCleanupCompleteOnQueue()
        }

        private func beginTerminationOnQueue() {
            guard !terminationStarted else { return }
            pollChildExitOnQueue()
            guard !reaped, childPID > 0 else { return }
            terminationStarted = true
            _ = killProcess(childPID, SIGTERM)
            killTask = Task<Void, Never> { [weak self] in
                try? await Task.sleep(for: .milliseconds(Self.killGraceMs), clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.queue.async { self.escalateKillOnQueue() }
            }
        }

        private func escalateKillOnQueue() {
            killTask = nil
            pollChildExitOnQueue()
            guard !reaped, childPID > 0 else { return }
            _ = killProcess(childPID, SIGKILL)
            killTask = Task<Void, Never> { [weak self] in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(for: .milliseconds(25), clock: .continuous)
                    let done = await withCheckedContinuation { cont in
                        self.queue.async { self.pollChildExitOnQueue(); cont.resume(returning: self.reaped) }
                    }
                    if done { return }
                }
            }
        }

        private func finishCallerOnQueue(_ result: Result<Data, any Error>) {
            guard !callerFinished else { return }
            callerFinished = true
            let cont = continuation
            continuation = nil
            cont?.resume(with: result)
        }

        private func cancelTimersOnQueue() {
            deadlineTask?.cancel(); deadlineTask = nil
            killTask?.cancel(); killTask = nil
            postExitDrainTask?.cancel(); postExitDrainTask = nil
        }

        private func checkCleanupCompleteOnQueue() {
            guard callerFinished, reaped, pipes[0].closed, pipes[1].closed else { return }
            cancelTimersOnQueue()
            processSource?.cancel(); processSource = nil
            selfRetain = nil
        }
    }
}
#endif
