// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Plain-language validation error for typed or pasted pairing input.
public enum PairingValidationError: Error, Equatable, Sendable {
    case nonASCII
    case emptyAddress
    case invalidAddress
    case notTailnetAddress
    case invalidPort
    case emptyCode
    case invalidCodeLength
    case invalidCodeCharacter
    case invalidPasteLine

    public init(coreError: PairingCodeError) {
        switch coreError {
        case .nonASCII:
            self = .nonASCII
        case .invalidEndpoint, .invalidIPv4:
            self = .invalidAddress
        case .notTailnetIPv4:
            self = .notTailnetAddress
        case .invalidPort:
            self = .invalidPort
        case .invalidCodeLength:
            self = .invalidCodeLength
        case .invalidCodeSymbol:
            self = .invalidCodeCharacter
        case .invalidPasteFormat:
            self = .invalidPasteLine
        case .randomFailure:
            self = .invalidCodeCharacter
        }
    }

    public var message: String {
        switch self {
        case .nonASCII:
            return "Use standard ASCII letters, numbers, dots, colons, spaces, and hyphens only."
        case .emptyAddress:
            return "Enter your Mac's Tailscale address, such as 100.100.42.8."
        case .invalidAddress:
            return "Enter a valid IPv4 address (for example, 100.100.42.8 or 100.100.42.8:47611)."
        case .notTailnetAddress:
            return "Use your Mac's Tailscale IPv4 address in the 100.64.0.0/10 range."
        case .invalidPort:
            return "Port must be a number from 1 to 65535 without leading zeros."
        case .emptyCode:
            return "Enter the 12-character pairing code shown on your Mac."
        case .invalidCodeLength:
            return "Enter all 12 characters of the pairing code shown on your Mac."
        case .invalidCodeCharacter:
            return "That code contains an invalid character. Check the code on your Mac (the letter U is not used)."
        case .invalidPasteLine:
            return "Paste the full line shown on your Mac: IPv4:port XXXX-XXXX-XXXX."
        }
    }
}

/// Validated pairing input ready for user address confirmation before connecting.
/// Never prints the pairing code in descriptions.
public struct ParsedPairingInput: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let endpoint: PairingEndpoint
    public let code: PairingCode
    public let usedDefaultPort: Bool

    public var description: String {
        "ParsedPairingInput(endpoint: \(endpoint.canonicalString), usedDefaultPort: \(usedDefaultPort), code: redacted)"
    }

    public var debugDescription: String { description }

    public init(endpoint: PairingEndpoint, code: PairingCode, usedDefaultPort: Bool) {
        self.endpoint = endpoint
        self.code = code
        self.usedDefaultPort = usedDefaultPort
    }
}

/// Clear terminal outcome of a pairing exchange.
public enum PairingResult: Equatable, Sendable {
    case paired(macName: String, endpoint: String)
    case pairedPendingMacConfirmation(macName: String, endpoint: String)
    case pairedMetadataUnavailable(endpoint: String, pendingMacConfirmation: Bool)
    case wrongCode
    case codeExpired
    case macBusy
    case macNotReachable(endpoint: String)
    case storageFailed
    case connectionInterrupted

    /// Maps a `MicLinkCore.PairingFailure` into the user-facing pairing result.
    public static func from(failure: PairingFailure, endpoint: String) -> PairingResult {
        switch failure {
        case .rejected(.failed), .badTag, .invalidKey:
            return .wrongCode
        case .rejected(.expiredOrNoCode), .expired:
            return .codeExpired
        case .rejected(.busy):
            return .macBusy
        case .rejected(.storage), .storageFailed:
            return .storageFailed
        case .timeout:
            return .macNotReachable(endpoint: endpoint)
        case .malformed, .cancelled:
            return .connectionInterrupted
        }
    }

    public var isSuccess: Bool {
        switch self {
        case .paired, .pairedPendingMacConfirmation:
            return true
        case .pairedMetadataUnavailable, .wrongCode, .codeExpired, .macBusy, .macNotReachable, .storageFailed, .connectionInterrupted:
            return false
        }
    }

    /// True when the new pairing credential was durably committed locally (even if follow-up metadata read failed).
    public var isCommitted: Bool {
        switch self {
        case .paired, .pairedPendingMacConfirmation, .pairedMetadataUnavailable:
            return true
        case .wrongCode, .codeExpired, .macBusy, .macNotReachable, .storageFailed, .connectionInterrupted:
            return false
        }
    }

    /// True when the primary action should retry reading committed metadata rather than returning to code entry.
    public var needsMetadataRetry: Bool {
        if case .pairedMetadataUnavailable = self { return true }
        return false
    }

    public var title: String {
        switch self {
        case .paired(let macName, _):
            return "Paired with \(macName)"
        case .pairedPendingMacConfirmation:
            return "Paired — Waiting for Mac"
        case .pairedMetadataUnavailable:
            return "Pairing Saved — Reload Needed"
        case .wrongCode:
            return "Wrong Pairing Code"
        case .codeExpired:
            return "Pairing Code Expired"
        case .macBusy:
            return "Mac Is Busy"
        case .macNotReachable:
            return "Mac Not Reachable"
        case .storageFailed:
            return "Could Not Save Pairing"
        case .connectionInterrupted:
            return "Pairing Did Not Finish"
        }
    }

    public var message: String {
        switch self {
        case .paired(let macName, _):
            return "Your device is paired with \(macName) over Tailscale. Tap Done, then tap Start whenever you want to send your microphone."
        case .pairedPendingMacConfirmation(let macName, _):
            return "This device saved the pairing for \(macName), but your Mac may not have confirmed it yet. Keep the app open on your Mac and tap Start here within 10 minutes to finish pairing. If it does not connect, open Pair Device on your Mac for a new code."
        case .pairedMetadataUnavailable(_, let pendingMacConfirmation):
            if pendingMacConfirmation {
                return "This device saved the pairing, but could not load it yet and your Mac may not have confirmed it. Tap Retry to finish loading. Then keep the app open on your Mac and tap Start within 10 minutes, or open Pair Device on your Mac for a new code."
            }
            return "This device saved your new pairing, but could not load it yet. Tap Retry to finish loading so you can tap Start."
        case .wrongCode:
            return "The code did not match the one shown on your Mac. Check the 12-character code and try again."
        case .codeExpired:
            return "Your Mac has no active pairing code, or its 10-minute code expired. Open Pair Device on your Mac for a new code."
        case .macBusy:
            return "Your Mac is already pairing with another device. Wait a moment and try again with the same code."
        case .macNotReachable(let endpoint):
            return "Could not connect to \(endpoint) over Tailscale. Check that Tailscale is connected on both devices, SkyMic is open on your Mac, and the address is right."
        case .storageFailed:
            return "SkyMic could not save the pairing to Keychain. Your previous pairing was kept. Try again."
        case .connectionInterrupted:
            return "The connection closed before pairing finished. Try pairing again."
        }
    }

    public var endpointDisplay: String? {
        switch self {
        case .paired(_, let endpoint),
             .pairedPendingMacConfirmation(_, let endpoint),
             .pairedMetadataUnavailable(let endpoint, _),
             .macNotReachable(let endpoint):
            return endpoint
        case .wrongCode, .codeExpired, .macBusy, .storageFailed, .connectionInterrupted:
            return nil
        }
    }

    public var tone: IndicatorTone {
        switch self {
        case .paired:
            return .live
        case .pairedPendingMacConfirmation, .pairedMetadataUnavailable:
            return .caution
        case .codeExpired, .macBusy, .connectionInterrupted:
            return .warning
        case .wrongCode, .macNotReachable, .storageFailed:
            return .critical
        }
    }

    public var symbolName: String {
        switch self {
        case .paired:
            return "checkmark.circle.fill"
        case .pairedPendingMacConfirmation:
            return "clock.badge.checkmark"
        case .pairedMetadataUnavailable:
            return "arrow.clockwise.circle.fill"
        case .wrongCode:
            return "xmark.circle.fill"
        case .codeExpired:
            return "clock.badge.exclamationmark"
        case .macBusy:
            return "hourglass"
        case .macNotReachable:
            return "network.slash"
        case .storageFailed:
            return "exclamationmark.octagon.fill"
        case .connectionInterrupted:
            return "exclamationmark.triangle.fill"
        }
    }

    public var primaryActionTitle: String {
        switch self {
        case .paired, .pairedPendingMacConfirmation:
            return "Done"
        case .pairedMetadataUnavailable:
            return "Retry"
        case .wrongCode, .macBusy, .storageFailed, .connectionInterrupted:
            return "Try Again"
        case .codeExpired:
            return "Enter New Code"
        case .macNotReachable:
            return "Check Address"
        }
    }

    public var diagnosticCaseName: String {
        switch self {
        case .paired: return "paired"
        case .pairedPendingMacConfirmation: return "pairedPendingMacConfirmation"
        case .pairedMetadataUnavailable: return "pairedMetadataUnavailable"
        case .wrongCode: return "wrongCode"
        case .codeExpired: return "codeExpired"
        case .macBusy: return "macBusy"
        case .macNotReachable: return "macNotReachable"
        case .storageFailed: return "storageFailed"
        case .connectionInterrupted: return "connectionInterrupted"
        }
    }
}

/// Step of the iPad pairing flow. Connecting is only reachable after confirming the destination address.
/// Redacts `codeText` and endpoint addresses from `description` / `debugDescription`.
public enum PairingStep: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case entry(
        addressText: String,
        codeText: String,
        validationError: PairingValidationError? = nil,
        pasteNotice: String? = nil
    )
    case confirmingDestination(
        endpoint: PairingEndpoint,
        usedDefaultPort: Bool
    )
    case connecting(endpoint: PairingEndpoint)
    case result(PairingResult)

    public var caseName: String {
        switch self {
        case .entry:
            return "entry"
        case .confirmingDestination:
            return "confirmingDestination"
        case .connecting:
            return "connecting"
        case .result(let r):
            if r.needsMetadataRetry {
                return "result_metadata_unavailable"
            }
            return r.isSuccess ? "result_success" : "result_failure"
        }
    }

    public var description: String {
        switch self {
        case .entry(_, _, let err, _):
            return "PairingStep.entry(code: redacted, error: \(err.map { "\($0)" } ?? "none"))"
        case .confirmingDestination(_, let usedDefaultPort):
            return "PairingStep.confirmingDestination(defaultPort: \(usedDefaultPort))"
        case .connecting:
            return "PairingStep.connecting"
        case .result(let r):
            if r.needsMetadataRetry {
                return "PairingStep.result(metadata_unavailable)"
            }
            return "PairingStep.result(\(r.isSuccess ? "success" : "failure"))"
        }
    }

    public var debugDescription: String { description }
}

/// Plain immutable model read by `PairingView`.
/// Redacts any entered code text from `description` and `debugDescription`.
public struct PairingFlowModel: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let step: PairingStep
    public let replacingMacName: String?

    public var description: String {
        switch step {
        case .entry(let address, _, let err, _):
            return "PairingFlowModel(step: entry(address: \(address), code: redacted, error: \(String(describing: err))))"
        case .confirmingDestination(let endpoint, let defaultPort):
            return "PairingFlowModel(step: confirmingDestination(\(endpoint.canonicalString), defaultPort: \(defaultPort)))"
        case .connecting(let endpoint):
            return "PairingFlowModel(step: connecting(\(endpoint.canonicalString)))"
        case .result(let result):
            return "PairingFlowModel(step: result(\(result)))"
        }
    }

    public var debugDescription: String { description }

    public init(step: PairingStep, replacingMacName: String? = nil) {
        self.step = step
        self.replacingMacName = replacingMacName
    }

    /// Parses the whole line that the Mac displays (`IPv4:port XXXX-XXXX-XXXX` or `IPv4 XXXX-XXXX-XXXX`)
    /// using `MicLinkCore.PairingPayload.parsePaste` without normalizing Unicode beforehand.
    public static func parseWholeLine(_ raw: String) -> Result<ParsedPairingInput, PairingValidationError> {
        do {
            let payload = try PairingPayload.parsePaste(raw, allowDefaultPort: true)
            let endpointSlice = raw.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).first
            let usedDefaultPort = !(endpointSlice?.contains(":") ?? false)
            return .success(ParsedPairingInput(
                endpoint: payload.endpoint,
                code: payload.code,
                usedDefaultPort: usedDefaultPort
            ))
        } catch let error as PairingCodeError {
            return .failure(PairingValidationError(coreError: error))
        } catch {
            return .failure(.invalidPasteLine)
        }
    }

    /// Validates separately typed address and pairing code fields via `MicLinkCore`.
    /// Rejects non-ASCII before any case folding and requires canonical tailnet IPv4 (`100.64.0.0/10`).
    public static func validateTyped(address: String, code: String) -> Result<ParsedPairingInput, PairingValidationError> {
        guard !address.isEmpty else {
            return .failure(.emptyAddress)
        }
        let endpoint: PairingEndpoint
        do {
            endpoint = try PairingEndpoint.parse(address, allowDefaultPort: true)
        } catch let error as PairingCodeError {
            return .failure(PairingValidationError(coreError: error))
        } catch {
            return .failure(.invalidAddress)
        }

        guard !code.isEmpty else {
            return .failure(.emptyCode)
        }
        let parsedCode: PairingCode
        do {
            parsedCode = try PairingCode.parse(code)
        } catch let error as PairingCodeError {
            return .failure(PairingValidationError(coreError: error))
        } catch {
            return .failure(.invalidCodeCharacter)
        }

        let usedDefaultPort = !address.contains(":")
        return .success(ParsedPairingInput(
            endpoint: endpoint,
            code: parsedCode,
            usedDefaultPort: usedDefaultPort
        ))
    }
}
