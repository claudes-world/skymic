// SPDX-License-Identifier: MIT

import Foundation
import MicLinkSignaling
import Network
import os

/// Snapshot of network status and active IPv4 interfaces used to suppress duplicate
/// `NWPathMonitor` callbacks whose interface/IPv4 topology did not change.
public struct NetworkPathSignature: Equatable, Sendable {
    public let status: NWPath.Status
    public let availableInterfaces: [String]
    public let ipv4Interfaces: [LocalInterfaceAddress]

    public init(path: NWPath, interfaceProvider: any LocalInterfaceProvider = SystemLocalInterfaceProvider()) {
        self.status = path.status
        self.availableInterfaces = path.availableInterfaces
            .map { "\($0.name):\($0.index)" }
            .sorted()
        self.ipv4Interfaces = interfaceProvider.ipv4Interfaces()
            .sorted { ($0.index, $0.address, $0.name) < ($1.index, $1.address, $1.name) }
    }
}

/// Shared `NWPathMonitor` wrapper that emits `onChange` only when `NetworkPathSignature`
/// actually changes after the initial baseline sample.
public final class DeduplicatingPathMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue: DispatchQueue
    private let lastSignatureLock = OSAllocatedUnfairLock<NetworkPathSignature?>(initialState: nil)
    private let stoppedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public init(label: String) {
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    deinit {
        stop()
    }

    public func start(onChange: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, !self.stoppedLock.withLock({ $0 }) else { return }
            let sig = NetworkPathSignature(path: path)
            let changed = self.lastSignatureLock.withLock { previous -> Bool in
                guard let prev = previous else {
                    previous = sig
                    return false
                }
                guard sig != prev else { return false }
                previous = sig
                return true
            }
            if changed {
                onChange()
            }
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        let shouldCancel = stoppedLock.withLock { stopped -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldCancel else { return }
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }
}
