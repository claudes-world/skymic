// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// A local IPv4 address bound to a Darwin network interface.
public struct LocalInterfaceAddress: Equatable, Hashable, Sendable {
    public let name: String
    public let index: UInt32
    public let address: String
    public let isUpAndRunning: Bool
    public let isLoopback: Bool

    public init(
        name: String,
        index: UInt32,
        address: String,
        isUpAndRunning: Bool = true,
        isLoopback: Bool = false
    ) {
        self.name = name
        self.index = index
        self.address = address
        self.isUpAndRunning = isUpAndRunning
        self.isLoopback = isLoopback
    }
}

/// Supplies the host's current IPv4 network interfaces (abstracted for testing).
public protocol LocalInterfaceProvider: Sendable {
    func ipv4Interfaces() -> [LocalInterfaceAddress]
}

public extension LocalInterfaceProvider {
    /// Finds the active non-loopback `utun*` interface owning `address`.
    func tailscaleInterface(forIPv4 address: String) -> LocalInterfaceAddress? {
        guard TailscaleAddress.isTailscaleIPv4(address) else { return nil }
        return ipv4Interfaces()
            .filter {
                $0.address == address
                    && $0.isUpAndRunning
                    && !$0.isLoopback
                    && $0.index != 0
                    && TailscaleAddress.isTailscaleInterfaceName($0.name)
            }
            .sorted { ($0.index, $0.name) < ($1.index, $1.name) }
            .first
    }

    /// Lists all active non-loopback `utun*` interfaces with canonical `100.64.0.0/10` IPv4 addresses.
    func tailscaleIPv4Interfaces() -> [LocalInterfaceAddress] {
        ipv4Interfaces()
            .filter {
                $0.isUpAndRunning
                    && !$0.isLoopback
                    && $0.index != 0
                    && TailscaleAddress.isTailscaleInterfaceName($0.name)
                    && TailscaleAddress.isTailscaleIPv4($0.address)
            }
            .sorted { ($0.index, $0.name, $0.address) < ($1.index, $1.name, $1.address) }
    }
}

/// Queries live local IPv4 interfaces via POSIX `getifaddrs` and `if_nametoindex`.
public struct SystemLocalInterfaceProvider: LocalInterfaceProvider {
    public init() {}

    public func ipv4Interfaces() -> [LocalInterfaceAddress] {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(first) }

        var results: [LocalInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            let index = if_nametoindex(current.pointee.ifa_name)
            let flags = Int32(current.pointee.ifa_flags)
            let isUpAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            var sin = sockaddr_in()
            memcpy(&sin, addr, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = sin.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ipString = buffer.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }
            guard TailscaleAddress.parseCanonicalIPv4(ipString) != nil else {
                continue
            }

            results.append(
                LocalInterfaceAddress(
                    name: name,
                    index: index,
                    address: ipString,
                    isUpAndRunning: isUpAndRunning,
                    isLoopback: isLoopback
                )
            )
        }
        return results
    }
}
