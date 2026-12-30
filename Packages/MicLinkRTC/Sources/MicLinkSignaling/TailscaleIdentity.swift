// SPDX-License-Identifier: MIT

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
public struct TailscaleCLIIdentityProvider: TailscaleIdentityProvider {
    public static let defaultExecutablePaths: [String] = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/bin/tailscale",
    ]

    public let executablePaths: [String]
    public let timeoutSeconds: TimeInterval

    public init(
        executablePaths: [String] = Self.defaultExecutablePaths,
        timeoutSeconds: TimeInterval = 5.0
    ) {
        self.executablePaths = executablePaths
        self.timeoutSeconds = max(0.5, timeoutSeconds)
    }

    public func currentIdentity() async throws -> TailscaleIdentity {
        guard let executableURL = resolveExecutableURL() else {
            throw TailscaleIdentityError.cliNotFound
        }
        let output = try await runStatusCommand(executableURL: executableURL, timeout: timeoutSeconds)
        return try TailscaleStatusParser.parse(output)
    }

    private func resolveExecutableURL() -> URL? {
        let fm = FileManager.default
        for path in executablePaths where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/tailscale"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    private func runStatusCommand(executableURL: URL, timeout: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let stateQueue = DispatchQueue(label: "MicLinkSignaling.TailscaleCLI.State")
            let stdoutQueue = DispatchQueue(label: "MicLinkSignaling.TailscaleCLI.Stdout")
            let stderrQueue = DispatchQueue(label: "MicLinkSignaling.TailscaleCLI.Stderr")

            let process = Process()
            process.executableURL = executableURL
            process.arguments = ["status", "--json"]

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = FileHandle.nullDevice

            final class State: @unchecked Sendable {
                var stdout = Data()
                var stderr = Data()
                var terminationStatus: Int32 = -1
                var finished = false
                var timedOut = false
                var timer: DispatchSourceTimer?
            }
            let state = State()

            let complete: @Sendable (Result<Data, Error>) -> Void = { result in
                stateQueue.async {
                    guard !state.finished else { return }
                    state.finished = true
                    state.timer?.cancel()
                    state.timer = nil
                    continuation.resume(with: result)
                }
            }

            let timer = DispatchSource.makeTimerSource(queue: stateQueue)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                guard !state.finished else { return }
                state.timedOut = true
                state.finished = true
                state.timer?.cancel()
                state.timer = nil
                if process.isRunning {
                    process.terminate()
                }
                continuation.resume(throwing: TailscaleIdentityError.timedOut)
            }
            stateQueue.sync {
                state.timer = timer
            }
            timer.resume()

            let group = DispatchGroup()
            group.enter()
            process.terminationHandler = { proc in
                stateQueue.async {
                    state.terminationStatus = proc.terminationStatus
                    group.leave()
                }
            }

            do {
                try process.run()
            } catch {
                group.leave()
                complete(.failure(TailscaleIdentityError.executionFailed(error.localizedDescription)))
                return
            }

            // Close parent-side write handles so EOF is delivered as soon as the child exits.
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()

            group.enter()
            stdoutQueue.async {
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                try? stdoutPipe.fileHandleForReading.close()
                stateQueue.async {
                    state.stdout = data
                    group.leave()
                }
            }

            group.enter()
            stderrQueue.async {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                try? stderrPipe.fileHandleForReading.close()
                stateQueue.async {
                    state.stderr = Data(data.prefix(1024))
                    group.leave()
                }
            }

            group.notify(queue: stateQueue) {
                guard !state.finished else { return }
                if state.timedOut {
                    complete(.failure(TailscaleIdentityError.timedOut))
                } else if state.terminationStatus == 0 {
                    complete(.success(state.stdout))
                } else {
                    let reason = String(data: state.stderr, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = reason.isEmpty
                        ? "exit status \(state.terminationStatus)"
                        : "exit status \(state.terminationStatus): \(reason)"
                    complete(.failure(TailscaleIdentityError.executionFailed(msg)))
                }
            }
        }
    }
}
#endif
