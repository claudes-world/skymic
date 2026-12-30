// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
import os

/// One-shot async waiter for a synchronously enqueued framed write.
/// Cancelling a caller's `wait()` cancels ONLY the caller's wait; it does NOT overwrite or
/// cancel the underlying transport write's own resolution.
public final class EnqueuedWriteWaiter: Sendable {
    private struct State {
        var result: Result<Void, SignalFailure>?
        var continuation: CheckedContinuation<Result<Void, SignalFailure>, Never>?
        var callerCancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func resolve(_ result: Result<Void, SignalFailure>) {
        let cont: CheckedContinuation<Result<Void, SignalFailure>, Never>? = state.withLock { s in
            guard s.result == nil else { return nil }
            s.result = result
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(returning: result)
    }

    public func wait() async -> Result<Void, SignalFailure> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let immediate: Result<Void, SignalFailure>? = state.withLock { s in
                    if let r = s.result { return r }
                    if s.callerCancelled || Task.isCancelled {
                        s.callerCancelled = true
                        return .failure(.cancelled)
                    }
                    s.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Result<Void, SignalFailure>, Never>? = self.state.withLock { s in
                s.callerCancelled = true
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(returning: .failure(.cancelled))
        }
    }
}

/// Explicit outcome of an outbound TCP connect + boundary verification step.
/// Distinguishes explicit TCP refusal (`ECONNREFUSED` from `connect()` or `SO_ERROR`) from
/// transient local/network errors (`EHOSTUNREACH`, `ENETUNREACH`, `ENETDOWN`, `EADDRNOTAVAIL`,
/// `ETIMEDOUT`, socket creation/configuration failures, etc.) and hard boundary violations.
public enum SignalingConnectResult: Equatable, Sendable {
    /// TCP connected and positively verified against the Tailscale boundary.
    case connected(LinkBoundary)
    /// Explicit TCP refusal (`ECONNREFUSED`) returned by `connect()` or `SO_ERROR`.
    case refused
    /// Transient local or network failure; open attempt continues staggering until its deadline.
    /// `connectStarted` is `true` only when a TCP `connect()` actually began on a socket.
    case transient(connectStarted: Bool, failure: SignalFailure)
    /// Hard local/remote Tailscale boundary mismatch.
    case boundaryViolation
    /// Connection was locally cancelled or closed before completing.
    case cancelled(connectStarted: Bool)

    public var asBoundaryResult: Result<LinkBoundary, SignalFailure> {
        switch self {
        case .connected(let boundary):
            return .success(boundary)
        case .refused:
            return .failure(.unavailable)
        case .transient(_, let failure):
            return .failure(failure)
        case .boundaryViolation:
            return .failure(.boundaryViolation)
        case .cancelled:
            return .failure(.cancelled)
        }
    }

    public var didStartConnect: Bool {
        switch self {
        case .connected, .refused:
            return true
        case .transient(let started, _), .cancelled(let started):
            return started
        case .boundaryViolation:
            return false
        }
    }
}

/// Abstraction over a framed TCP stream (backed by interface-bound BSD sockets in production, mockable in unit tests).
public protocol SignalingConnection: AnyObject, Sendable {
    var connectionID: UUID { get }
    /// Remote IPv4 hint available immediately upon accept (before `startAndResolveBoundary`).
    var remoteIPv4Hint: String? { get }
    /// Snapshot indicating whether the underlying transport has already closed or failed.
    var isClosedSnapshot: Bool { get }

    /// Starts/verifies the connection and returns its positively verified `LinkBoundary`, or fails before `timeoutMs`.
    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure>

    /// Starts an outbound TCP connect + boundary verification and returns an explicit
    /// `SignalingConnectResult` separating `ECONNREFUSED` from transient failures.
    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult

    /// Reads one length-prefixed frame (`1...65536` bytes including type) under a single deadline
    /// that covers header + body (expires even after partial reads).
    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure>

    /// Writes one length-prefixed frame under `timeoutMs`. When `isFinal` is true, sends TCP FIN
    /// (`shutdown(SHUT_WR)`) so the peer reliably receives every byte before EOF.
    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure>

    /// Synchronously enqueues one length-prefixed frame write on the connection's serial transport queue
    /// (stopping any active disconnect watch first) without awaiting. `completion` is called once.
    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    )

    /// Installs the receive-based disconnect/unsolicited-byte watch on the connection's serial
    /// transport queue and awaits completion of its initial socket probe (`MSG_PEEK`).
    /// Returns `nil` when clean and armed, or `.cancelled`/`.malformed` if already closed/dirty.
    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure?

    /// Performs a serialized non-blocking final socket check (`MSG_PEEK`) right before transferring
    /// connection ownership to a held Offer ticket (or committing a reply).
    func checkLiveBeforeTicketTransfer() -> SignalFailure?

    /// Stops an active disconnect watch (called before sending a ticket reply).
    func stopDisconnectWatch()

    /// Closes the connection and cancels any in-flight wait/send timers immediately.
    func close()

    /// Closes the connection and awaits confirmation that any in-flight connect has terminated
    /// and its underlying socket descriptor has been closed.
    func closeAndWaitForDescriptorClosed() async
}

/// Low-level Darwin BSD socket helpers enforcing exact IPv4 address + `IP_BOUND_IF` interface binding
/// and positive post-accept / post-connect verification.
enum BSDSocketHelpers {
    static func makeSockAddrIn(address: String, port: UInt16) -> sockaddr_in? {
        guard let octets = TailscaleAddress.parseCanonicalOctets(address) else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let hostOrder = (UInt32(octets.0) << 24)
            | (UInt32(octets.1) << 16)
            | (UInt32(octets.2) << 8)
            | UInt32(octets.3)
        addr.sin_addr = in_addr(s_addr: hostOrder.bigEndian)
        return addr
    }

    static func formatIPv4(_ sinAddr: in_addr) -> String? {
        var addr = sinAddr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let ip = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        guard TailscaleAddress.parseCanonicalOctets(ip) != nil else { return nil }
        return ip
    }

    static func interfaceName(forIndex index: UInt32) -> String? {
        guard index != 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &buf) != nil else { return nil }
        return buf.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
    }

    static func configureSocketOptions(_ fd: Int32, reuseAddress: Bool = false) -> Bool {
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        if reuseAddress {
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                return false
            }
        }
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { return false }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        return true
    }

    /// Classifies an error code from `connect()` or `SO_ERROR` for
    /// ONLY `ECONNREFUSED` is `.refused`; `EHOSTUNREACH`, `ENETUNREACH`, `ENETDOWN`,
    /// `EADDRNOTAVAIL`, `ETIMEDOUT`, and all other non-refusal connect errors are `.transient`.
    static func classifyConnectError(_ err: Int32) -> SignalingConnectResult {
        switch err {
        case ECONNREFUSED:
            return .refused
        case ETIMEDOUT:
            return .transient(connectStarted: true, failure: .timeout)
        case EHOSTUNREACH, ENETUNREACH, ENETDOWN, EADDRNOTAVAIL:
            return .transient(connectStarted: true, failure: .unavailable)
        default:
            return .transient(connectStarted: true, failure: .unavailable)
        }
    }

    static func isTransientBindError(_ err: Int32) -> Bool {
        switch err {
        case EADDRNOTAVAIL, ENXIO, ENETDOWN, ENETUNREACH, EHOSTUNREACH, EADDRINUSE, ENOBUFS, ENOMEM, EAGAIN:
            return true
        default:
            return false
        }
    }

    static func isTransientInterfaceBindError(_ err: Int32) -> Bool {
        switch err {
        case ENETDOWN, ENXIO, EADDRNOTAVAIL, ENOBUFS, ENOMEM:
            return true
        default:
            return false
        }
    }

    /// Binds `fd` to the exact kernel interface index via `IP_BOUND_IF` and verifies the kernel accepted it
    /// and that the index maps to the exact expected `utun*` interface name.
    /// Returns `ENXIO` if the previously selected interface disappeared between enumeration and binding,
    /// or `EINVAL` on a verified interface mismatch or invalid interface parameters.
    static func bindSocketToInterface(
        _ fd: Int32,
        interfaceIndex: UInt32,
        expectedInterfaceName: String
    ) -> Int32? {
        guard interfaceIndex != 0,
              TailscaleAddress.isTailscaleInterfaceName(expectedInterfaceName)
        else {
            return EINVAL
        }

        guard let kernelName = interfaceName(forIndex: interfaceIndex) else {
            return ENXIO
        }

        guard kernelName == expectedInterfaceName else {
            return EINVAL
        }

        var idx = interfaceIndex
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return errno
        }

        guard let verified = getBoundInterfaceIndex(fd), verified == interfaceIndex else {
            return EINVAL
        }
        return nil
    }

    static func getBoundInterfaceIndex(_ fd: Int32) -> UInt32? {
        var idx: UInt32 = 0
        var len = socklen_t(MemoryLayout<UInt32>.size)
        guard getsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, &len) == 0,
              len == socklen_t(MemoryLayout<UInt32>.size)
        else {
            return nil
        }
        return idx
    }

    static func localEndpoint(_ fd: Int32) -> (address: String, port: UInt16)? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard rc == 0, storage.ss_family == sa_family_t(AF_INET) else { return nil }
        var sin = sockaddr_in()
        memcpy(&sin, &storage, MemoryLayout<sockaddr_in>.size)
        guard let ip = formatIPv4(sin.sin_addr) else { return nil }
        return (ip, UInt16(bigEndian: sin.sin_port))
    }

    static func peerEndpoint(_ fd: Int32) -> (address: String, port: UInt16)? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getpeername(fd, sa, &len)
            }
        }
        guard rc == 0, storage.ss_family == sa_family_t(AF_INET) else { return nil }
        var sin = sockaddr_in()
        memcpy(&sin, &storage, MemoryLayout<sockaddr_in>.size)
        guard let ip = formatIPv4(sin.sin_addr) else { return nil }
        return (ip, UInt16(bigEndian: sin.sin_port))
    }

    /// Positive boundary verification using kernel socket state (`getsockname`, `getpeername`, `IP_BOUND_IF`,
    /// `if_indextoname`) cross-checked with `LocalInterfaceProvider`. Never falls back when `IP_BOUND_IF` is 0 or mismatched.
    static func verifyConnectedBoundary(
        fd: Int32,
        expectedLocalAddress: String,
        expectedRemoteAddress: String?,
        expectedInterfaceName: String,
        expectedInterfaceIndex: UInt32,
        interfaceProvider: any LocalInterfaceProvider
    ) -> Result<LinkBoundary, SignalFailure> {
        guard let local = localEndpoint(fd),
              let peer = peerEndpoint(fd),
              local.address == expectedLocalAddress,
              TailscaleAddress.isTailscaleIPv4(local.address),
              TailscaleAddress.isTailscaleIPv4(peer.address)
        else {
            return .failure(.boundaryViolation)
        }

        if let expectedRemoteAddress, peer.address != expectedRemoteAddress {
            return .failure(.boundaryViolation)
        }

        guard let boundIndex = getBoundInterfaceIndex(fd),
              boundIndex != 0,
              boundIndex == expectedInterfaceIndex,
              let kernelIfName = interfaceName(forIndex: boundIndex),
              kernelIfName == expectedInterfaceName,
              TailscaleAddress.isTailscaleInterfaceName(kernelIfName)
        else {
            return .failure(.boundaryViolation)
        }

        guard let liveIface = interfaceProvider.tailscaleInterface(forIPv4: local.address),
              liveIface.index == boundIndex,
              liveIface.name == kernelIfName
        else {
            return .failure(.boundaryViolation)
        }

        return .success(
            LinkBoundary(
                local: local.address,
                remote: peer.address,
                index: boundIndex
            )
        )
    }
}

/// Ref-counted descriptor holder ensuring `Darwin.close(fd)` executes only after every
/// `DispatchSource` registered on `fd` has fired its cancel handler, even if the owning
/// connection or listener deallocates first. Accessed exclusively on its owner's serial queue.
final class OwnedSocketFD: @unchecked Sendable {
    var fd: Int32
    var activeSources: Int = 0
    var closeRequested: Bool = false
    private var onClosedCallbacks: [() -> Void] = []

    init(_ fd: Int32) {
        self.fd = fd
    }

    var isClosed: Bool { fd < 0 }

    func whenClosed(_ callback: @escaping () -> Void) {
        if fd < 0 {
            callback()
        } else {
            onClosedCallbacks.append(callback)
        }
    }

    func requestClose() {
        guard !closeRequested else { return }
        closeRequested = true
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        closeIfReady()
    }

    func sourceDidCancel() {
        activeSources -= 1
        closeIfReady()
    }

    private func closeIfReady() {
        if closeRequested && activeSources == 0 && fd >= 0 {
            Darwin.close(fd)
            fd = -1
            let callbacks = onClosedCallbacks
            onClosedCallbacks.removeAll()
            for cb in callbacks {
                cb()
            }
        }
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

/// Internal syscall hooks allowing deterministic unit testing of BSD connect/SO_ERROR/socket/bind
/// error classification without touching the kernel network stack. Production code always uses `.live`.
internal struct BSDSocketOps: Sendable {
    var makeSocket: @Sendable () -> (fd: Int32, err: Int32)
    var configureOptions: @Sendable (Int32) -> Bool
    var bindInterface: @Sendable (Int32, UInt32, String) -> Int32?
    var bindLocal: @Sendable (Int32, sockaddr_in) -> (rc: Int32, err: Int32)
    var connectRemote: @Sendable (Int32, sockaddr_in) -> (rc: Int32, err: Int32)
    var readSOError: @Sendable (Int32) -> (rc: Int32, soError: Int32)
    var verifyBoundary: @Sendable (Int32, String, String?, String, UInt32, any LocalInterfaceProvider) -> Result<LinkBoundary, SignalFailure>
    var sendBytes: @Sendable (Int32, UnsafeRawPointer, Int) -> (sent: Int, err: Int32) = BSDSocketOps.liveSendBytes

    static let liveSendBytes: @Sendable (Int32, UnsafeRawPointer, Int) -> (sent: Int, err: Int32) = { fd, ptr, len in
        let n = Darwin.send(fd, ptr, len, 0)
        return (n, n < 0 ? errno : 0)
    }

    static let live = BSDSocketOps(
        makeSocket: {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            return (fd, fd >= 0 ? 0 : errno)
        },
        configureOptions: { fd in
            BSDSocketHelpers.configureSocketOptions(fd)
        },
        bindInterface: { fd, index, name in
            BSDSocketHelpers.bindSocketToInterface(fd, interfaceIndex: index, expectedInterfaceName: name)
        },
        bindLocal: { fd, localSin in
            var sin = localSin
            let rc = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            return (rc, rc == 0 ? 0 : errno)
        },
        connectRemote: { fd, remoteSin in
            var sin = remoteSin
            let rc = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            return (rc, rc == 0 ? 0 : errno)
        },
        readSOError: { fd in
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            let rc = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
            return (rc, soError)
        },
        verifyBoundary: { fd, local, remote, ifName, ifIndex, provider in
            BSDSocketHelpers.verifyConnectedBoundary(
                fd: fd,
                expectedLocalAddress: local,
                expectedRemoteAddress: remote,
                expectedInterfaceName: ifName,
                expectedInterfaceIndex: ifIndex,
                interfaceProvider: provider
            )
        }
    )
}

/// Concrete BSD-socket framed TCP connection bound via `IP_BOUND_IF` to an exact `utun*` interface index.
/// Every callback and deadline timer is serialized on `core.queue` and scoped to `(connectionID, waitToken)`.
/// Destruction-safe: dropping `BSDFramedConnection` without calling `close()` asynchronously cancels and
/// balances any suspended `DispatchSource`s while retaining `OwnedSocketFD` until cancellation completes.
public final class BSDFramedConnection: SignalingConnection, @unchecked Sendable {
    public let connectionID: UUID
    public let remoteIPv4Hint: String?

    private let core: ConnectionCore

    public var isClosedSnapshot: Bool {
        core.isClosedSnapshot
    }

    /// Wraps an already-accepted non-blocking TCP socket descriptor. Takes ownership of `acceptedFD`.
    public convenience init(
        acceptedFD: Int32,
        expectedLocalAddress: String,
        expectedInterfaceName: String,
        expectedInterfaceIndex: UInt32,
        remoteIPv4Hint: String?,
        connectionID: UUID = UUID()
    ) {
        self.init(
            acceptedFD: acceptedFD,
            expectedLocalAddress: expectedLocalAddress,
            expectedInterfaceName: expectedInterfaceName,
            expectedInterfaceIndex: expectedInterfaceIndex,
            remoteIPv4Hint: remoteIPv4Hint,
            connectionID: connectionID,
            socketOps: .live,
            queue: nil
        )
    }

    internal init(
        acceptedFD: Int32,
        expectedLocalAddress: String,
        expectedInterfaceName: String,
        expectedInterfaceIndex: UInt32,
        remoteIPv4Hint: String?,
        connectionID: UUID = UUID(),
        socketOps: BSDSocketOps,
        queue: DispatchQueue? = nil,
        clock: any SignalingClock = ContinuousSignalingClock()
    ) {
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteIPv4Hint
        self.core = ConnectionCore(
            connectionID: connectionID,
            expectedLocalAddress: expectedLocalAddress,
            expectedInterfaceName: expectedInterfaceName,
            expectedInterfaceIndex: expectedInterfaceIndex,
            initialMode: .accepted(fd: acceptedFD),
            ownedFD: acceptedFD >= 0 ? OwnedSocketFD(acceptedFD) : nil,
            socketOps: socketOps,
            queue: queue,
            clock: clock
        )
    }

    /// Prepares an outbound TCP connection that will bind `expectedLocalAddress` + `IP_BOUND_IF = expectedInterfaceIndex`
    /// before connecting to `remoteAddress:remotePort`.
    public convenience init(
        outboundLocalAddress: String,
        expectedInterfaceName: String,
        expectedInterfaceIndex: UInt32,
        remoteAddress: String,
        remotePort: UInt16,
        connectionID: UUID = UUID()
    ) {
        self.init(
            outboundLocalAddress: outboundLocalAddress,
            expectedInterfaceName: expectedInterfaceName,
            expectedInterfaceIndex: expectedInterfaceIndex,
            remoteAddress: remoteAddress,
            remotePort: remotePort,
            connectionID: connectionID,
            socketOps: .live
        )
    }

    internal init(
        outboundLocalAddress: String,
        expectedInterfaceName: String,
        expectedInterfaceIndex: UInt32,
        remoteAddress: String,
        remotePort: UInt16,
        connectionID: UUID = UUID(),
        socketOps: BSDSocketOps
    ) {
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteAddress
        self.core = ConnectionCore(
            connectionID: connectionID,
            expectedLocalAddress: outboundLocalAddress,
            expectedInterfaceName: expectedInterfaceName,
            expectedInterfaceIndex: expectedInterfaceIndex,
            initialMode: .outbound(remoteAddress: remoteAddress, remotePort: remotePort),
            ownedFD: nil,
            socketOps: socketOps
        )
    }

    deinit {
        core.close()
    }

    public func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        await connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider).asBoundaryResult
    }

    public func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        await core.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
    }

    public func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        await core.readFrame(timeoutMs: timeoutMs)
    }

    public func writeFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64
    ) async -> Result<Void, SignalFailure> {
        await core.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
    }

    public func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        core.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs, completion: completion)
    }

    public func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        await core.startDisconnectWatch(onEvent: onEvent)
    }

    public func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        core.checkLiveBeforeTicketTransfer()
    }

    public func stopDisconnectWatch() {
        core.stopDisconnectWatch()
    }

    public func close() {
        core.close()
    }

    public func closeAndWaitForDescriptorClosed() async {
        await core.closeAndWaitForDescriptorClosed()
    }

    private final class ConnectionCore: @unchecked Sendable {
        enum Mode {
            case accepted(fd: Int32)
            case outbound(remoteAddress: String, remotePort: UInt16)
        }

        private enum ReadPhase {
            case header
            case payload(expectedLength: Int)
        }

        private struct ReadState {
            let token: UInt64
            var phase: ReadPhase
            var buffer: Data
            let deadlineMs: UInt64
        }

        private struct WriteState {
            let token: UInt64
            let data: Data
            var offset: Int
            let isFinal: Bool
            let deadlineMs: UInt64
        }

        private static func computeDeadlineMs(clock: any SignalingClock, timeoutMs: UInt64) -> UInt64 {
            let clamped = min(timeoutMs, 86_400_000)
            let (sum, overflow) = clock.nowMs().addingReportingOverflow(clamped)
            return overflow ? UInt64.max : sum
        }

        private let expectedLocalAddress: String
        private let expectedInterfaceName: String
        private let expectedInterfaceIndex: UInt32
        private let initialMode: Mode
        private let socketOps: BSDSocketOps
        private let queue: DispatchQueue
        private let clock: any SignalingClock
        private let closedFlag = OSAllocatedUnfairLock(initialState: false)
        private let writePermitLock = OSAllocatedUnfairLock(initialState: true)

        var isClosedSnapshot: Bool {
            closedFlag.withLock { $0 }
        }

        private var hasWritePermit: Bool {
            writePermitLock.withLock { $0 }
        }

        private func revokeWritePermit() {
            writePermitLock.withLock { $0 = false }
        }

        // State below is accessed exclusively on `queue`.
        private var ownedFD: OwnedSocketFD?
        private var closingFD: OwnedSocketFD?
        private var descriptorClosedWaiters: [() -> Void] = []
        private var fd: Int32 { ownedFD?.fd ?? -1 }
        private var readSource: DispatchSourceRead?
        private var readSourceActive = false
        private var writeSource: DispatchSourceWrite?
        private var writeSourceActive = false

        private var isClosed = false
        private var isStarted = false
        private var didStartConnect = false
        private var nextToken: UInt64 = 0

        private var connectToken: UInt64?
        private var connectDeadlineTask: Task<Void, Never>?
        private var connectContinuation: CheckedContinuation<SignalingConnectResult, Never>?
        private var connectInterfaceProvider: (any LocalInterfaceProvider)?
        private var connectExpectedRemote: String?

        private var readState: ReadState?
        private var readDeadlineTask: Task<Void, Never>?
        private var readContinuation: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?

        private var writeState: WriteState?
        private var writeDeadlineTask: Task<Void, Never>?
        private var writeCompletion: (@Sendable (Result<Void, SignalFailure>) -> Void)?

        private var watchToken: UInt64?
        private var watchHandler: (@Sendable (SignalFailure) -> Void)?

        init(
            connectionID: UUID,
            expectedLocalAddress: String,
            expectedInterfaceName: String,
            expectedInterfaceIndex: UInt32,
            initialMode: Mode,
            ownedFD: OwnedSocketFD?,
            socketOps: BSDSocketOps,
            queue: DispatchQueue? = nil,
            clock: any SignalingClock = ContinuousSignalingClock()
        ) {
            self.expectedLocalAddress = expectedLocalAddress
            self.expectedInterfaceName = expectedInterfaceName
            self.expectedInterfaceIndex = expectedInterfaceIndex
            self.initialMode = initialMode
            self.ownedFD = ownedFD
            self.socketOps = socketOps
            self.queue = queue ?? DispatchQueue(label: "MicLinkSignaling.BSDConn.\(connectionID.uuidString)")
            self.clock = clock
        }

        func connectAndResolveBoundary(
            timeoutMs: UInt64,
            interfaceProvider: any LocalInterfaceProvider
        ) async -> SignalingConnectResult {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async {
                        guard !self.isClosed, !self.isStarted else {
                            continuation.resume(returning: .cancelled(connectStarted: self.didStartConnect))
                            return
                        }
                        self.isStarted = true
                        self.nextToken &+= 1
                        let token = self.nextToken
                        self.connectToken = token
                        self.connectContinuation = continuation
                        self.connectInterfaceProvider = interfaceProvider

                        switch self.initialMode {
                        case .accepted:
                            guard self.fd >= 0 else {
                                self.finishConnectOnQueue(
                                    token: token,
                                    result: .transient(connectStarted: false, failure: .unavailable),
                                    closeAfter: true
                                )
                                return
                            }
                            let boundaryResult = self.socketOps.verifyBoundary(
                                self.fd,
                                self.expectedLocalAddress,
                                nil,
                                self.expectedInterfaceName,
                                self.expectedInterfaceIndex,
                                interfaceProvider
                            )
                            switch boundaryResult {
                            case .success(let boundary):
                                self.finishConnectOnQueue(token: token, result: .connected(boundary), closeAfter: false)
                            case .failure:
                                self.finishConnectOnQueue(token: token, result: .boundaryViolation, closeAfter: true)
                            }

                        case .outbound(let remoteAddress, let remotePort):
                            self.connectExpectedRemote = remoteAddress
                            self.startOutboundConnectOnQueue(
                                token: token,
                                remoteAddress: remoteAddress,
                                remotePort: remotePort,
                                timeoutMs: timeoutMs,
                                interfaceProvider: interfaceProvider
                            )
                        }
                    }
                }
            } onCancel: {
                self.close()
            }
        }

        func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
            let deadlineMs = Self.computeDeadlineMs(clock: clock, timeoutMs: timeoutMs)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async {
                        guard !self.isClosed, self.isStarted, self.fd >= 0, self.readContinuation == nil else {
                            continuation.resume(returning: .failure(.cancelled))
                            return
                        }
                        guard self.clock.nowMs() < deadlineMs else {
                            self.closeOnQueue(failure: .cancelled)
                            continuation.resume(returning: .failure(.timeout))
                            return
                        }
                        self.stopDisconnectWatchOnQueue()

                        self.nextToken &+= 1
                        let token = self.nextToken
                        self.readState = ReadState(token: token, phase: .header, buffer: Data(capacity: 4), deadlineMs: deadlineMs)
                        self.readContinuation = continuation

                        let clockRef = self.clock
                        self.readDeadlineTask = Task<Void, Never> { [weak self] in
                            do { try await clockRef.sleep(untilMs: deadlineMs) } catch { return }
                            guard let self else { return }
                            self.queue.async {
                                guard self.readState?.token == token, !self.isClosed else { return }
                                self.finishReadOnQueue(token: token, result: .failure(.timeout), closeAfter: true)
                            }
                        }

                        self.drainReadOnQueue()
                    }
                }
            } onCancel: {
                self.close()
            }
        }

        func writeFrame(
            _ frame: WireFrame,
            isFinal: Bool,
            timeoutMs: UInt64
        ) async -> Result<Void, SignalFailure> {
            let waiter = EnqueuedWriteWaiter()
            return await withTaskCancellationHandler {
                enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { result in
                    waiter.resolve(result)
                }
                return await waiter.wait()
            } onCancel: {
                self.close()
            }
        }

        func enqueueWriteFrame(
            _ frame: WireFrame,
            isFinal: Bool,
            timeoutMs: UInt64,
            completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
        ) {
            let wireData: Data
            do {
                wireData = try FrameCodec.encode(frame)
            } catch {
                completion(.failure(.malformed))
                return
            }
            guard hasWritePermit else {
                completion(.failure(.cancelled))
                return
            }
            let deadlineMs = Self.computeDeadlineMs(clock: clock, timeoutMs: timeoutMs)
            queue.async {
                guard self.hasWritePermit, !self.isClosed, self.isStarted, self.fd >= 0, self.writeCompletion == nil else {
                    completion(.failure(.cancelled))
                    return
                }
                guard self.clock.nowMs() < deadlineMs else {
                    self.closeOnQueue(failure: .cancelled)
                    completion(.failure(.timeout))
                    return
                }
                self.stopDisconnectWatchOnQueue()
                self.nextToken &+= 1
                let token = self.nextToken
                self.writeState = WriteState(token: token, data: wireData, offset: 0, isFinal: isFinal, deadlineMs: deadlineMs)
                self.writeCompletion = completion

                let clockRef = self.clock
                self.writeDeadlineTask = Task<Void, Never> { [weak self] in
                    do { try await clockRef.sleep(untilMs: deadlineMs) } catch { return }
                    guard let self else { return }
                    self.queue.async {
                        guard self.writeState?.token == token, !self.isClosed else { return }
                        self.finishWriteOnQueue(token: token, result: .failure(.timeout), closeAfter: true)
                    }
                }

                self.drainWriteOnQueue()
            }
        }

        func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !self.isClosed, self.isStarted, self.fd >= 0, self.readContinuation == nil else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    self.nextToken &+= 1
                    self.watchToken = self.nextToken
                    self.watchHandler = onEvent
                    let immediateFailure = self.probeSocketForWatchOnQueue(notifyHandler: false)
                    continuation.resume(returning: immediateFailure)
                }
            }
        }

        func checkLiveBeforeTicketTransfer() -> SignalFailure? {
            queue.sync {
                self.probeSocketForWatchOnQueue(notifyHandler: false)
            }
        }

        func stopDisconnectWatch() {
            queue.async {
                self.stopDisconnectWatchOnQueue()
            }
        }

        func close() {
            closedFlag.withLock { $0 = true }
            revokeWritePermit()
            queue.async {
                self.closeOnQueue(failure: .cancelled)
            }
        }

        func closeAndWaitForDescriptorClosed() async {
            closedFlag.withLock { $0 = true }
            revokeWritePermit()
            await withCheckedContinuation { continuation in
                queue.async {
                    self.closeAndNotifyOnQueue(failure: .cancelled) {
                        continuation.resume()
                    }
                }
            }
        }

        private func closeAndNotifyOnQueue(
            failure: SignalFailure,
            completion: @escaping () -> Void
        ) {
            closeOnQueue(failure: failure)
            if closingFD == nil || closingFD?.isClosed == true {
                closingFD = nil
                completion()
            } else {
                descriptorClosedWaiters.append(completion)
            }
        }

        private func handleDescriptorClosedOnQueue(_ box: OwnedSocketFD) {
            if closingFD === box {
                closingFD = nil
            }
            guard closingFD == nil else { return }
            let waiters = descriptorClosedWaiters
            descriptorClosedWaiters.removeAll()
            for waiter in waiters {
                waiter()
            }
        }

    // MARK: - Queue-confined outbound connect

    private func startOutboundConnectOnQueue(
        token: UInt64,
        remoteAddress: String,
        remotePort: UInt16,
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) {
        guard let localSin = BSDSocketHelpers.makeSockAddrIn(address: expectedLocalAddress, port: 0),
              let remoteSin = BSDSocketHelpers.makeSockAddrIn(address: remoteAddress, port: remotePort)
        else {
            finishConnectOnQueue(token: token, result: .boundaryViolation, closeAfter: true)
            return
        }

        let (sock, _) = socketOps.makeSocket()
        guard sock >= 0 else {
            finishConnectOnQueue(
                token: token,
                result: .transient(connectStarted: false, failure: .unavailable),
                closeAfter: true
            )
            return
        }
        self.ownedFD = OwnedSocketFD(sock)

        guard socketOps.configureOptions(sock) else {
            finishConnectOnQueue(
                token: token,
                result: .transient(connectStarted: false, failure: .unavailable),
                closeAfter: true
            )
            return
        }

        if let boundErr = socketOps.bindInterface(sock, expectedInterfaceIndex, expectedInterfaceName) {
            let outcome: SignalingConnectResult = BSDSocketHelpers.isTransientInterfaceBindError(boundErr)
                ? .transient(connectStarted: false, failure: .unavailable)
                : .boundaryViolation
            finishConnectOnQueue(token: token, result: outcome, closeAfter: true)
            return
        }

        let (bindRC, bindErr) = socketOps.bindLocal(sock, localSin)
        guard bindRC == 0 else {
            let outcome: SignalingConnectResult = BSDSocketHelpers.isTransientBindError(bindErr)
                ? .transient(connectStarted: false, failure: .unavailable)
                : .boundaryViolation
            finishConnectOnQueue(token: token, result: outcome, closeAfter: true)
            return
        }

        let deadlineMs = Self.computeDeadlineMs(clock: clock, timeoutMs: timeoutMs)
        let clockRef = self.clock
        connectDeadlineTask = Task<Void, Never> { [weak self] in
            do { try await clockRef.sleep(untilMs: deadlineMs) } catch { return }
            guard let self else { return }
            self.queue.async {
                guard self.connectToken == token, !self.isClosed else { return }
                self.finishConnectOnQueue(
                    token: token,
                    result: .transient(connectStarted: self.didStartConnect, failure: .timeout),
                    closeAfter: true
                )
            }
        }

        didStartConnect = true
        let (connectRC, connectErr) = socketOps.connectRemote(sock, remoteSin)

        if connectRC == 0 {
            completeOutboundConnectOnQueue()
        } else if connectErr == EINPROGRESS {
            ensureWriteSourceListening()
        } else {
            finishConnectOnQueue(
                token: token,
                result: BSDSocketHelpers.classifyConnectError(connectErr),
                closeAfter: true
            )
        }
    }

    private func completeOutboundConnectOnQueue() {
        guard let token = connectToken,
              let provider = connectInterfaceProvider,
              !isClosed,
              fd >= 0
        else {
            suspendWriteSource()
            return
        }

        suspendWriteSource()

        let (rc, soError) = socketOps.readSOError(fd)
        guard rc == 0 else {
            finishConnectOnQueue(
                token: token,
                result: .transient(connectStarted: true, failure: .unavailable),
                closeAfter: true
            )
            return
        }
        guard soError == 0 else {
            finishConnectOnQueue(
                token: token,
                result: BSDSocketHelpers.classifyConnectError(soError),
                closeAfter: true
            )
            return
        }

        let boundaryResult = socketOps.verifyBoundary(
            fd,
            expectedLocalAddress,
            connectExpectedRemote,
            expectedInterfaceName,
            expectedInterfaceIndex,
            provider
        )
        switch boundaryResult {
        case .success(let boundary):
            finishConnectOnQueue(token: token, result: .connected(boundary), closeAfter: false)
        case .failure:
            finishConnectOnQueue(token: token, result: .boundaryViolation, closeAfter: true)
        }
    }

    // MARK: - Queue-confined read / write / watch engines

    private func drainReadOnQueue() {
        guard var current = readState, !isClosed, fd >= 0 else {
            suspendReadSource()
            return
        }

        var scratch = [UInt8](repeating: 0, count: 16_384)
        while true {
            guard clock.nowMs() < current.deadlineMs else {
                readState = current
                suspendReadSource()
                finishReadOnQueue(token: current.token, result: .failure(.timeout), closeAfter: true)
                return
            }
            let target: Int
            switch current.phase {
            case .header:
                target = 4
            case .payload(let expectedLength):
                target = expectedLength
            }

            let remaining = target - current.buffer.count
            if remaining <= 0 {
                if advanceCompletedReadPhaseOnQueue(&current) {
                    return
                }
                continue
            }

            let toRead = min(remaining, scratch.count)
            let n = scratch.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, toRead, 0)
            }

            if n > 0 {
                current.buffer.append(contentsOf: scratch.prefix(n))
                if current.buffer.count == target {
                    if advanceCompletedReadPhaseOnQueue(&current) {
                        return
                    }
                }
                continue
            }

            if n == 0 {
                let hadBytes: Bool
                switch current.phase {
                case .header: hadBytes = !current.buffer.isEmpty
                case .payload: hadBytes = true
                }
                readState = current
                suspendReadSource()
                finishReadOnQueue(
                    token: current.token,
                    result: .failure(hadBytes ? .malformed : .cancelled),
                    closeAfter: true
                )
                return
            }

            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                readState = current
                ensureReadSourceListening()
                return
            }

            readState = current
            suspendReadSource()
            finishReadOnQueue(token: current.token, result: .failure(.unavailable), closeAfter: true)
            return
        }
    }

    /// Returns `true` if the frame read finished (success or failure), `false` to keep reading payload.
    private func advanceCompletedReadPhaseOnQueue(_ current: inout ReadState) -> Bool {
        switch current.phase {
        case .header:
            guard current.buffer.count == 4 else {
                suspendReadSource()
                finishReadOnQueue(token: current.token, result: .failure(.malformed), closeAfter: true)
                return true
            }
            let rawLength: UInt32 = current.buffer.withUnsafeBytes { raw in
                let b0 = UInt32(raw[0]) << 24
                let b1 = UInt32(raw[1]) << 16
                let b2 = UInt32(raw[2]) << 8
                let b3 = UInt32(raw[3])
                return b0 | b1 | b2 | b3
            }
            guard rawLength >= UInt32(Timing.minFrameLength),
                  rawLength <= UInt32(Timing.maxFrameLength)
            else {
                suspendReadSource()
                finishReadOnQueue(token: current.token, result: .failure(.malformed), closeAfter: true)
                return true
            }
            current.phase = .payload(expectedLength: Int(rawLength))
            current.buffer = Data(capacity: Int(rawLength))
            return false

        case .payload(let expectedLength):
            guard current.buffer.count == expectedLength, !current.buffer.isEmpty else {
                suspendReadSource()
                finishReadOnQueue(token: current.token, result: .failure(.malformed), closeAfter: true)
                return true
            }
            let frameType = current.buffer[current.buffer.startIndex]
            let body = Data(current.buffer.dropFirst())
            let frame = WireFrame(rawType: frameType, body: body)
            suspendReadSource()
            finishReadOnQueue(token: current.token, result: .success(frame), closeAfter: false)
            return true
        }
    }

    private func drainWriteOnQueue() {
        guard var current = writeState, !isClosed, fd >= 0 else {
            suspendWriteSource()
            return
        }

        enum SendAttempt {
            case revoked
            case sent(Int)
            case failed(Int32)
        }

        let data = current.data
        let isFinal = current.isFinal
        let deadlineMs = current.deadlineMs
        let fdSnapshot = fd
        let sendBytes = socketOps.sendBytes

        while current.offset < data.count {
            guard clock.nowMs() < deadlineMs else {
                writeState = current
                suspendWriteSource()
                finishWriteOnQueue(token: current.token, result: .failure(.timeout), closeAfter: true)
                return
            }
            let offset = current.offset
            let attempt: SendAttempt = writePermitLock.withLock { permitted in
                guard permitted, !closedFlag.withLock({ $0 }) else { return .revoked }
                let (sent, err) = data.withUnsafeBytes { raw in
                    sendBytes(
                        fdSnapshot,
                        raw.baseAddress!.advanced(by: offset),
                        data.count - offset
                    )
                }
                if sent > 0 {
                    return .sent(sent)
                }
                return .failed(sent < 0 ? err : EIO)
            }
            switch attempt {
            case .revoked:
                writeState = current
                suspendWriteSource()
                finishWriteOnQueue(token: current.token, result: .failure(.cancelled), closeAfter: true)
                return
            case .sent(let sent):
                current.offset += sent
                continue
            case .failed(let err):
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    writeState = current
                    ensureWriteSourceListening()
                    return
                }
                writeState = current
                suspendWriteSource()
                finishWriteOnQueue(token: current.token, result: .failure(.unavailable), closeAfter: true)
                return
            }
        }

        guard clock.nowMs() < deadlineMs else {
            writeState = current
            suspendWriteSource()
            finishWriteOnQueue(token: current.token, result: .failure(.timeout), closeAfter: true)
            return
        }
        let stillPermitted = writePermitLock.withLock { permitted -> Bool in
            guard permitted, !closedFlag.withLock({ $0 }) else { return false }
            if isFinal {
                _ = Darwin.shutdown(fdSnapshot, SHUT_WR)
            }
            return true
        }
        suspendWriteSource()
        if !stillPermitted {
            finishWriteOnQueue(token: current.token, result: .failure(.cancelled), closeAfter: true)
            return
        }
        finishWriteOnQueue(token: current.token, result: .success(()), closeAfter: false)
    }

    private func probeSocketForWatchOnQueue(notifyHandler: Bool) -> SignalFailure? {
        guard !isClosed, fd >= 0 else {
            if readState == nil { suspendReadSource() }
            return .cancelled
        }

        var probe: UInt8 = 0
        while true {
            let n = Darwin.recv(fd, &probe, 1, MSG_PEEK)
            if n > 0 {
                let handler = watchHandler
                stopDisconnectWatchOnQueue()
                closeOnQueue(failure: .malformed)
                if notifyHandler { handler?(.malformed) }
                return .malformed
            }
            if n == 0 {
                let handler = watchHandler
                stopDisconnectWatchOnQueue()
                closeOnQueue(failure: .cancelled)
                if notifyHandler { handler?(.cancelled) }
                return .cancelled
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                if watchToken != nil {
                    ensureReadSourceListening()
                }
                return nil
            }
            let handler = watchHandler
            stopDisconnectWatchOnQueue()
            closeOnQueue(failure: .cancelled)
            if notifyHandler { handler?(.cancelled) }
            return .cancelled
        }
    }

    // MARK: - DispatchSource lifecycle

    private func ensureReadSourceListening() {
        guard !isClosed, let box = ownedFD, box.fd >= 0 else { return }
        if readSource == nil {
            let source = DispatchSource.makeReadSource(fileDescriptor: box.fd, queue: queue)
            box.activeSources += 1
            source.setEventHandler { [weak self] in
                self?.handleReadableOnQueue()
            }
            source.setCancelHandler {
                box.sourceDidCancel()
            }
            readSource = source
            readSourceActive = true
            source.resume()
        } else if !readSourceActive {
            readSourceActive = true
            readSource?.resume()
        }
    }

    private func suspendReadSource() {
        guard let source = readSource, readSourceActive else { return }
        readSourceActive = false
        source.suspend()
    }

    private func ensureWriteSourceListening() {
        guard !isClosed, let box = ownedFD, box.fd >= 0 else { return }
        if writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: box.fd, queue: queue)
            box.activeSources += 1
            source.setEventHandler { [weak self] in
                self?.handleWritableOnQueue()
            }
            source.setCancelHandler {
                box.sourceDidCancel()
            }
            writeSource = source
            writeSourceActive = true
            source.resume()
        } else if !writeSourceActive {
            writeSourceActive = true
            writeSource?.resume()
        }
    }

    private func suspendWriteSource() {
        guard let source = writeSource, writeSourceActive else { return }
        writeSourceActive = false
        source.suspend()
    }

    private func handleReadableOnQueue() {
        guard !isClosed, fd >= 0 else {
            suspendReadSource()
            return
        }
        if readState != nil {
            drainReadOnQueue()
        } else if watchToken != nil {
            _ = probeSocketForWatchOnQueue(notifyHandler: true)
        } else {
            suspendReadSource()
        }
    }

    private func handleWritableOnQueue() {
        guard !isClosed, fd >= 0 else {
            suspendWriteSource()
            return
        }
        if connectToken != nil {
            completeOutboundConnectOnQueue()
        } else if writeState != nil {
            drainWriteOnQueue()
        } else {
            suspendWriteSource()
        }
    }

    private func stopDisconnectWatchOnQueue() {
        watchToken = nil
        watchHandler = nil
        if readState == nil {
            suspendReadSource()
        }
    }

    private func finishConnectOnQueue(
        token: UInt64,
        result: SignalingConnectResult,
        closeAfter: Bool
    ) {
        guard connectToken == token else { return }
        connectToken = nil
        connectDeadlineTask?.cancel()
        connectDeadlineTask = nil
        connectInterfaceProvider = nil
        connectExpectedRemote = nil
        let cont = connectContinuation
        connectContinuation = nil
        if closeAfter {
            closeAndNotifyOnQueue(failure: .cancelled) {
                cont?.resume(returning: result)
            }
        } else {
            cont?.resume(returning: result)
        }
    }

    private func finishReadOnQueue(
        token: UInt64,
        result: Result<WireFrame, SignalFailure>,
        closeAfter: Bool
    ) {
        guard readState?.token == token else { return }
        readState = nil
        readDeadlineTask?.cancel()
        readDeadlineTask = nil
        let cont = readContinuation
        readContinuation = nil
        if closeAfter {
            closeOnQueue(failure: .cancelled)
        }
        cont?.resume(returning: result)
    }

    private func finishWriteOnQueue(
        token: UInt64,
        result: Result<Void, SignalFailure>,
        closeAfter: Bool
    ) {
        guard writeState?.token == token else { return }
        writeState = nil
        writeDeadlineTask?.cancel()
        writeDeadlineTask = nil
        let completion = writeCompletion
        writeCompletion = nil
        if closeAfter {
            closeOnQueue(failure: .cancelled)
        }
        completion?(result)
    }

    private func closeOnQueue(failure: SignalFailure) {
        guard !isClosed else { return }
        revokeWritePermit()
        isClosed = true
        closedFlag.withLock { $0 = true }

        connectDeadlineTask?.cancel()
        connectDeadlineTask = nil
        connectToken = nil
        connectInterfaceProvider = nil
        connectExpectedRemote = nil
        let pendingConnect = connectContinuation
        connectContinuation = nil

        readDeadlineTask?.cancel()
        readDeadlineTask = nil
        readState = nil
        let pendingRead = readContinuation
        readContinuation = nil

        writeDeadlineTask?.cancel()
        writeDeadlineTask = nil
        writeState = nil
        let pendingWrite = writeCompletion
        writeCompletion = nil

        watchToken = nil
        watchHandler = nil

        if let box = ownedFD {
            ownedFD = nil
            closingFD = box
            box.whenClosed { [weak self] in
                self?.handleDescriptorClosedOnQueue(box)
            }
            box.requestClose()
            if let rSrc = readSource {
                readSource = nil
                rSrc.cancel()
                if !readSourceActive {
                    readSourceActive = true
                    rSrc.resume()
                }
            }
            if let wSrc = writeSource {
                writeSource = nil
                wSrc.cancel()
                if !writeSourceActive {
                    writeSourceActive = true
                    wSrc.resume()
                }
            }
        } else if closingFD == nil {
            let waiters = descriptorClosedWaiters
            descriptorClosedWaiters.removeAll()
            for waiter in waiters {
                waiter()
            }
        }

        pendingConnect?.resume(returning: .cancelled(connectStarted: didStartConnect))
        pendingRead?.resume(returning: .failure(failure))
        pendingWrite?(.failure(failure))
    }
    }
}
