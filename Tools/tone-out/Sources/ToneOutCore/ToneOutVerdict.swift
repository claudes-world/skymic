// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicOutput

public enum ToneOutExitCode {
    public static let verifiedPass: Int32 = 0
    public static let failed: Int32 = 1
    public static let usageOrSetupError: Int32 = 2
    /// Live output checks succeeded, but BlackHole input read-back was NOT executed.
    public static let readbackNotVerified: Int32 = 3
}

public enum ConverterVerificationResult: Equatable, Sendable {
    case skipped
    case passed
    case failed

    public var statusLine: String {
        switch self {
        case .skipped:
            return "skipped"
        case .passed:
            return "pass"
        case .failed:
            return "fail"
        }
    }
}

public struct ToneOutLiveVerdict: Equatable, Sendable {
    public let exitCode: Int32
    public let converterStatusLine: String
    public let readbackStatusLine: String
    public let verificationStatusLine: String

    public static func evaluate(
        allowMissing: Bool,
        deviceState: OutputState,
        boundUIDMatches: Bool,
        callbackCount: UInt64,
        renderErrorCount: UInt64,
        converterResult: ConverterVerificationResult,
        readbackEnabled: Bool,
        readbackPassed: Bool
    ) -> ToneOutLiveVerdict {
        let outputRunning: Bool
        let deviceMissing: Bool
        switch deviceState {
        case .running:
            outputRunning = true
            deviceMissing = false
        case .deviceMissing:
            outputRunning = false
            deviceMissing = true
        case .stopped, .starting, .failed:
            outputRunning = false
            deviceMissing = false
        }

        let converterStatus = converterResult.statusLine
        let readbackStatus = readbackEnabled
            ? (readbackPassed ? "pass" : "fail")
            : "read-back not verified"

        // An attempted converter verification failure ALWAYS exits 1, even with --allow-missing
        // and even if the device disappeared before shutdown.
        if converterResult == .failed {
            return ToneOutLiveVerdict(
                exitCode: ToneOutExitCode.failed,
                converterStatusLine: converterStatus,
                readbackStatusLine: readbackStatus,
                verificationStatusLine: readbackEnabled ? "fail" : "fail (read-back not verified)"
            )
        }

        // Explicitly requested read-back failure ALWAYS exits 1, even with --allow-missing.
        if readbackEnabled && !readbackPassed {
            return ToneOutLiveVerdict(
                exitCode: ToneOutExitCode.failed,
                converterStatusLine: converterStatus,
                readbackStatusLine: "fail",
                verificationStatusLine: "fail"
            )
        }

        // --allow-missing covers ONLY actual missing-device operation (deviceState == .deviceMissing)
        // when no render error, converter failure, or read-back failure occurred.
        // Skipped converter verification (no device rate observed) is preserved under this exemption.
        if allowMissing && deviceMissing {
            if renderErrorCount > 0 {
                return ToneOutLiveVerdict(
                    exitCode: ToneOutExitCode.failed,
                    converterStatusLine: converterStatus,
                    readbackStatusLine: readbackStatus,
                    verificationStatusLine: readbackEnabled ? "fail" : "fail (read-back not verified)"
                )
            }
            if readbackEnabled {
                return ToneOutLiveVerdict(
                    exitCode: ToneOutExitCode.verifiedPass,
                    converterStatusLine: converterStatus,
                    readbackStatusLine: "pass",
                    verificationStatusLine: "allow-missing (device missing; read-back verified)"
                )
            }
            return ToneOutLiveVerdict(
                exitCode: ToneOutExitCode.verifiedPass,
                converterStatusLine: converterStatus,
                readbackStatusLine: "read-back not verified",
                verificationStatusLine: "allow-missing (device missing)"
            )
        }

        let outputChecksPassed = outputRunning
            && boundUIDMatches
            && callbackCount > 0
            && renderErrorCount == 0
            && converterResult == .passed

        if readbackEnabled {
            if outputChecksPassed {
                return ToneOutLiveVerdict(
                    exitCode: ToneOutExitCode.verifiedPass,
                    converterStatusLine: converterStatus,
                    readbackStatusLine: "pass",
                    verificationStatusLine: "pass (read-back verified)"
                )
            } else {
                return ToneOutLiveVerdict(
                    exitCode: ToneOutExitCode.failed,
                    converterStatusLine: converterStatus,
                    readbackStatusLine: "pass",
                    verificationStatusLine: "fail"
                )
            }
        }

        // Read-back was NOT run: actual failures still fail with exit 1;
        // otherwise report incomplete verification with separate exit code 3 and
        // the exact phrase "read-back not verified".
        if !outputChecksPassed {
            return ToneOutLiveVerdict(
                exitCode: ToneOutExitCode.failed,
                converterStatusLine: converterStatus,
                readbackStatusLine: "read-back not verified",
                verificationStatusLine: "fail (read-back not verified)"
            )
        }

        return ToneOutLiveVerdict(
            exitCode: ToneOutExitCode.readbackNotVerified,
            converterStatusLine: converterStatus,
            readbackStatusLine: "read-back not verified",
            verificationStatusLine: "incomplete (read-back not verified — pass --verify-blackhole-input for full live acceptance)"
        )
    }
}
