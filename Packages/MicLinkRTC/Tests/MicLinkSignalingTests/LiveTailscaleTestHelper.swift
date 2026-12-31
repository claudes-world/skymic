// SPDX-License-Identifier: MIT

#if os(macOS)
import Foundation
import MicLinkSignaling
import XCTest

/// Resolved live Tailscale identity and matching local `utun*` interface for macOS integration tests.
struct LiveTailscaleEnvironment: Sendable {
    let identity: TailscaleIdentity
    let interface: LocalInterfaceAddress

    /// Returns a copy of `identity` with `selfAddress` included in `peerAddresses` for same-host loopback tests.
    var selfAllowedIdentity: TailscaleIdentity {
        var peers = identity.peerAddresses
        peers.insert(identity.selfAddress)
        return TailscaleIdentity(selfAddress: identity.selfAddress, peerAddresses: peers)!
    }
}

/// Resolves the local Mac's live Tailscale identity and matching `utun*` interface,
/// or throws `XCTSkip` with a clear reason when the Tailscale CLI is unavailable or Tailscale is not running.
func requireLiveTailscale(
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> LiveTailscaleEnvironment {
    let identity: TailscaleIdentity
    do {
        identity = try await TailscaleCLIIdentityProvider(timeoutSeconds: isSlowMachine ? 15.0 : 5.0).currentIdentity()
    } catch let error as TailscaleIdentityError {
        switch error {
        case .cliNotFound:
            throw XCTSkip("Live Tailscale test skipped: tailscale CLI not found", file: file, line: line)
        case .notRunning(let state):
            throw XCTSkip("Live Tailscale test skipped: Tailscale is not running (\(state))", file: file, line: line)
        case .missingSelfIPv4:
            throw XCTSkip("Live Tailscale test skipped: Tailscale has no local IPv4 address", file: file, line: line)
        case .executionFailed(let detail):
            throw XCTSkip("Live Tailscale test skipped: tailscale status failed (\(detail))", file: file, line: line)
        case .timedOut:
            throw XCTSkip("Live Tailscale test skipped: tailscale status timed out", file: file, line: line)
        case .invalidJSON:
            throw error
        }
    }

    guard let interface = SystemLocalInterfaceProvider().tailscaleInterface(forIPv4: identity.selfAddress) else {
        throw XCTSkip(
            "Live Tailscale test skipped: no active local utun interface matching \(identity.selfAddress)",
            file: file,
            line: line
        )
    }

    return LiveTailscaleEnvironment(identity: identity, interface: interface)
}
#endif
