// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore

/// Canonical dotted-decimal IPv4 validation and local interface inspection.
public enum IPv4Address: Sendable {
    /// Returns true iff `string` is a canonical dotted-decimal IPv4 literal
    /// (four decimal octets 0...255, no leading zeros, no whitespace, no IPv6/hostnames).
    public static func isCanonical(_ string: String) -> Bool {
        let bytes = Array(string.utf8)
        guard !bytes.isEmpty, bytes.count <= 15 else { return false }

        var octets = 0
        var i = 0
        while i < bytes.count {
            if octets == 4 { return false }
            let start = i
            var value = 0
            while i < bytes.count, bytes[i] != UInt8(ascii: ".") {
                let b = bytes[i]
                guard b >= UInt8(ascii: "0"), b <= UInt8(ascii: "9") else { return false }
                value = value * 10 + Int(b - UInt8(ascii: "0"))
                if value > 255 { return false }
                i += 1
            }
            let len = i - start
            if len == 0 || len > 3 { return false }
            if len > 1 && bytes[start] == UInt8(ascii: "0") { return false }
            octets += 1
            if i < bytes.count {
                // Must be '.' and not trailing
                guard bytes[i] == UInt8(ascii: "."), i + 1 < bytes.count else { return false }
                i += 1
            }
        }
        return octets == 4
    }

    /// Returns true iff `string` is a canonical IPv4 address in 100.64.0.0/10 (Tailscale CGNAT).
    public static func isTailscaleCGNAT(_ string: String) -> Bool {
        guard let octets = parseOctets(string) else { return false }
        return octets.0 == 100 && (octets.1 >= 64 && octets.1 <= 127)
    }

    public static func parseOctets(_ string: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        guard isCanonical(string) else { return nil }
        let parts = string.split(separator: ".")
        guard parts.count == 4,
              let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else {
            return nil
        }
        return (a, b, c, d)
    }
}

/// Snapshot of an active local IPv4 interface binding.
public struct LocalInterfaceBinding: Equatable, Sendable {
    public let interfaceName: String
    public let interfaceIndex: UInt32
    public let address: String
    public let isUpAndRunning: Bool

    public init(interfaceName: String, interfaceIndex: UInt32, address: String, isUpAndRunning: Bool) {
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.address = address
        self.isUpAndRunning = isUpAndRunning
    }
}

/// Abstraction over local network interface verification so boundary checks
/// can be verified deterministically in tests as well as against `getifaddrs`.
public protocol BoundaryInterfaceChecking: Sendable {
    /// Returns true iff `localAddress` is currently bound to `interfaceIndex` and the interface is UP+RUNNING.
    func verify(localAddress: String, interfaceIndex: UInt32) -> Bool
}

/// Production interface checker backed by `getifaddrs` and `if_nametoindex`.
public struct SystemBoundaryInterfaceChecker: BoundaryInterfaceChecking, Sendable {
    public init() {}

    public func verify(localAddress: String, interfaceIndex: UInt32) -> Bool {
        guard interfaceIndex != 0, IPv4Address.isCanonical(localAddress) else { return false }
        return Self.listIPv4Bindings().contains { binding in
            binding.isUpAndRunning
                && binding.interfaceIndex == interfaceIndex
                && binding.address == localAddress
        }
    }

    /// Returns the interface index of the first UP+RUNNING interface owning `ipv4Address`.
    public static func interfaceIndex(forIPv4 ipv4Address: String) -> UInt32? {
        guard IPv4Address.isCanonical(ipv4Address) else { return nil }
        return listIPv4Bindings().first {
            $0.isUpAndRunning && $0.address == ipv4Address
        }?.interfaceIndex
    }

    /// Enumerates all IPv4 interface bindings via `getifaddrs`.
    public static func listIPv4Bindings() -> [LocalInterfaceBinding] {
        var rawHead: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&rawHead) == 0, let head = rawHead else { return [] }
        defer { freeifaddrs(head) }

        var result: [LocalInterfaceBinding] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        var addrBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))

        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  let namePtr = entry.pointee.ifa_name else {
                continue
            }

            let flags = Int32(entry.pointee.ifa_flags)
            let upAndRunning = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let index = if_nametoindex(namePtr)
            guard index != 0 else { continue }

            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &sin, &addrBuffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ipBytes = addrBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            guard let ip = String(bytes: ipBytes, encoding: .ascii),
                  IPv4Address.isCanonical(ip) else {
                continue
            }

            let ifName = String(cString: namePtr)
            result.append(LocalInterfaceBinding(
                interfaceName: ifName,
                interfaceIndex: index,
                address: ip,
                isUpAndRunning: upAndRunning
            ))
        }
        return result
    }
}
