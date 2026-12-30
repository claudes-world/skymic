// SPDX-License-Identifier: MIT

#if DEBUG
import Darwin
import Foundation
import os

/// Shared DEBUG-only local Unix domain control socket server hardened for local-user access:
/// - Requires an existing, non-symlink parent directory owned by `geteuid()` with mode `0700` or stricter.
/// - Never unlinks an unrelated existing file (only unlinks an existing Unix socket owned by `geteuid()`).
/// - Sets socket permissions to `0600` BEFORE `listen()`.
/// - Verifies `getpeereid` == `geteuid()` on every accepted connection.
/// - Bounds concurrent clients (`maxConcurrentClients`) and per-connection read/write time (`ioTimeoutSeconds`).
/// - Closes all active client descriptors cleanly during `stop()`.
///
/// Excluded from Release builds as a whole file in `project.yml`.
public final class DebugUnixControlServer: @unchecked Sendable {
    public enum StartError: Error, Equatable, Sendable {
        case invalidSocketPath
        case insecureParentDirectory
        case existingPathNotOwnedSocket
        case socketCreationFailed(Int32)
        case bindFailed(Int32)
        case chmodFailed(Int32)
        case listenFailed(Int32)
    }

    private struct ClientRegistry {
        var stopped: Bool = false
        var activeFDs: Set<Int32> = []
        var activeTasks: [Int32: Task<Void, Never>] = [:]
    }

    private let socketPath: String
    private let handler: @Sendable (Data) async -> Data
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let maxConcurrentClients: Int
    private let ioTimeoutSeconds: TimeInterval
    private let clientsLock = OSAllocatedUnfairLock<ClientRegistry>(initialState: ClientRegistry())

    private var listenFD: Int32 = -1
    private var didBindSocket: Bool = false
    private var acceptSource: DispatchSourceRead?

    public init(
        socketPath: String,
        queueLabel: String = "do.claude.skymic.debugctl",
        maxConcurrentClients: Int = 8,
        ioTimeoutSeconds: TimeInterval = 5.0,
        handler: @escaping @Sendable (Data) async -> Data
    ) {
        self.socketPath = socketPath
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)
        self.queue.setSpecific(key: queueKey, value: 1)
        self.maxConcurrentClients = max(1, maxConcurrentClients)
        self.ioTimeoutSeconds = max(0.05, ioTimeoutSeconds)
        self.handler = handler
    }

    deinit {
        clientsLock.withLock { $0.stopped = true }
        closeAllActiveClients()
        stopOnQueue()
    }

    /// Starts the Unix domain control server asynchronously.
    public func start() {
        queue.async {
            _ = self.startOnQueue()
        }
    }

    /// Starts synchronously and returns any validation/socket error (useful for tests).
    @discardableResult
    public func startSync() -> Result<Void, StartError> {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return startOnQueue()
        }
        return queue.sync {
            startOnQueue()
        }
    }

    public func stop() {
        clientsLock.withLock { $0.stopped = true }
        closeAllActiveClients()
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.async {
                self.stopOnQueue()
            }
        }
    }

    public func stopSync() {
        clientsLock.withLock { $0.stopped = true }
        closeAllActiveClients()
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync {
                self.stopOnQueue()
            }
        }
    }

    public var activeClientCount: Int {
        clientsLock.withLock { $0.activeFDs.count }
    }

    private func startOnQueue() -> Result<Void, StartError> {
        clientsLock.withLock { $0.stopped = false }
        guard !socketPath.isEmpty else { return .failure(.invalidSocketPath) }

        let parentPath = (socketPath as NSString).deletingLastPathComponent
        guard !parentPath.isEmpty, Self.isOwnedPrivateDirectory(parentPath) else {
            return .failure(.insecureParentDirectory)
        }

        // Never blindly unlink an unrelated existing file: only unlink an existing Unix socket owned by us.
        var existingStat = stat()
        if Darwin.lstat(socketPath, &existingStat) == 0 {
            let isSocket = (existingStat.st_mode & S_IFMT) == S_IFSOCK
            let ownedByUs = existingStat.st_uid == Darwin.geteuid()
            guard isSocket && ownedByUs else {
                return .failure(.existingPathNotOwnedSocket)
            }
            _ = Darwin.unlink(socketPath)
        } else if errno != ENOENT {
            return .failure(.existingPathNotOwnedSocket)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else {
            return .failure(.invalidSocketPath)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: CChar.self, repeating: 0)
            for (i, b) in pathBytes.enumerated() {
                raw[i] = b
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.socketCreationFailed(errno)) }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            return .failure(.bindFailed(err))
        }

        // Set permissions to 0600 strictly BEFORE calling listen().
        guard Darwin.chmod(socketPath, 0o600) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return .failure(.chmodFailed(err))
        }

        guard Darwin.listen(fd, Int32(maxConcurrentClients)) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return .failure(.listenFailed(err))
        }

        self.listenFD = fd
        self.didBindSocket = true
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
        source.setEventHandler { [weak self] in
            self?.acceptOne()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
        return .success(())
    }

    private func stopOnQueue() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        if didBindSocket {
            didBindSocket = false
            _ = Darwin.unlink(socketPath)
        }
    }

    private func closeAllActiveClients() {
        // Each client task has SOLE ownership of `Darwin.close(fd)`.
        // Shutdown marks `stopped = true`, calls `Darwin.shutdown(fd, SHUT_RDWR)` INSIDE
        // `clientsLock` (so no fd can be closed and reused before `shutdown` runs), keeps each fd
        // registered until its task's deferred close runs, and cancels all client tasks.
        let tasks: [Task<Void, Never>] = clientsLock.withLock { reg in
            reg.stopped = true
            for fd in reg.activeFDs {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
            return Array(reg.activeTasks.values)
        }
        for task in tasks {
            task.cancel()
        }
    }

    private func acceptOne() {
        guard listenFD >= 0 else { return }
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }

        // Authenticate connecting peer UID via getpeereid against effective UID.
        var peerUID: uid_t = uid_t.max
        var peerGID: gid_t = gid_t.max
        guard Darwin.getpeereid(clientFD, &peerUID, &peerGID) == 0,
              peerUID == Darwin.geteuid()
        else {
            Darwin.close(clientFD)
            return
        }

        // Bound concurrent clients and reject after shutdown.
        let admitted = clientsLock.withLock { reg -> Bool in
            guard !reg.stopped, reg.activeFDs.count < maxConcurrentClients else {
                return false
            }
            reg.activeFDs.insert(clientFD)
            return true
        }
        guard admitted else {
            Darwin.close(clientFD)
            return
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let sec = Int(ioTimeoutSeconds)
        let usec = Int32(((ioTimeoutSeconds - Double(sec)) * 1_000_000.0).rounded())
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let handler = self.handler
        let timeoutNs = UInt64(ioTimeoutSeconds * 1_000_000_000.0)
        let clientsLock = self.clientsLock
        let task = Task.detached {
            // Client task holds sole ownership of the final `Darwin.close(clientFD)`.
            // Unregister under `clientsLock` before closing so `closeAllActiveClients()` can never
            // call `shutdown` on a reused descriptor number, while keeping `clientFD` registered
            // until the task has stopped all I/O and reaches its final close.
            defer {
                clientsLock.withLock { reg in
                    reg.activeTasks.removeValue(forKey: clientFD)
                    reg.activeFDs.remove(clientFD)
                }
                Darwin.close(clientFD)
            }
            let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ timeoutNs

            var reqData = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var gotNewline = false
            while reqData.count < 65_536 && !Task.isCancelled {
                if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                    return
                }
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n > 0 {
                    reqData.append(contentsOf: buf[0..<n])
                    if reqData.contains(UInt8(ascii: "\n")) {
                        gotNewline = true
                        break
                    }
                } else {
                    break
                }
            }
            guard gotNewline, !Task.isCancelled else { return }

            let outData = await handler(reqData)
            guard !Task.isCancelled else { return }
            let writeDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ timeoutNs
            outData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count && !Task.isCancelled {
                    if DispatchTime.now().uptimeNanoseconds >= writeDeadlineNs {
                        return
                    }
                    let n = Darwin.write(clientFD, base.advanced(by: written), raw.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }

        let shouldCancel = clientsLock.withLock { reg -> Bool in
            guard !reg.stopped, reg.activeFDs.contains(clientFD) else {
                _ = Darwin.shutdown(clientFD, SHUT_RDWR)
                return true
            }
            reg.activeTasks[clientFD] = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    public static func isOwnedPrivateDirectory(_ dirPath: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(dirPath, &st) == 0 else { return false }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        let ownedByUs = st.st_uid == Darwin.geteuid()
        let noGroupOrWorldBits = (st.st_mode & 0o077) == 0
        return isDir && ownedByUs && noGroupOrWorldBits
    }
}

/// Validates DEBUG screenshot destination paths so automation can only write `.png` files inside
/// an explicitly designated output directory (`MICLINK_DEBUG_SCREENSHOT_DIR`), rejecting path
/// traversal and symlinks.
public enum DebugScreenshotPathValidator {
    public static func validatedOutputURL(
        requestedPath: String,
        allowedDirectoryPath: String?
    ) -> URL? {
        guard let allowedDir = allowedDirectoryPath, !allowedDir.isEmpty else { return nil }
        guard !requestedPath.isEmpty else { return nil }

        // Ensure designated root exists and is a real directory.
        let allowedRoot = URL(fileURLWithPath: allowedDir, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var rootStat = stat()
        guard Darwin.lstat(allowedRoot.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR
        else {
            return nil
        }
        let rawTarget = URL(fileURLWithPath: requestedPath)
        let filename = rawTarget.lastPathComponent
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              filename.lowercased().hasSuffix(".png")
        else {
            return nil
        }

        let parent = rawTarget.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL

        let rootComps = allowedRoot.pathComponents
        let parentComps = parent.pathComponents
        guard parentComps.count >= rootComps.count,
              Array(parentComps.prefix(rootComps.count)) == rootComps
        else {
            return nil
        }

        let finalURL = parent.appendingPathComponent(filename, isDirectory: false)
        // Reject existing symlink at target path.
        var targetStat = stat()
        if Darwin.lstat(finalURL.path, &targetStat) == 0 {
            if (targetStat.st_mode & S_IFMT) == S_IFLNK {
                return nil
            }
        }
        return finalURL
    }
}
#endif
