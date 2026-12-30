// SPDX-License-Identifier: MIT

import Foundation

public enum CapturePermission: Equatable, Sendable {
    case undetermined
    case pending
    case granted
    case denied
}

/// Allowlisted error domains permitted in sanitized failure diagnostics.
/// Any domain outside this closed list is rejected so arbitrary error domains cannot carry
/// addresses, hostnames, paths, or secrets.
public enum CaptureErrorDomain: String, Equatable, Hashable, Codable, CaseIterable, Sendable {
    case osStatus = "NSOSStatusErrorDomain"
    case avFoundation = "AVFoundationErrorDomain"
    case cocoa = "NSCocoaErrorDomain"
    case posix = "NSPOSIXErrorDomain"
    case mach = "NSMachErrorDomain"
    case audioCapture = "MicLinkAudioCapture"

    /// Maps a raw domain string strictly against the allowlist; returns `nil` for any unknown domain.
    public init?(allowlisted rawDomain: String) {
        switch rawDomain {
        case "NSOSStatusErrorDomain", "OSStatus":
            self = .osStatus
        case "AVFoundationErrorDomain":
            self = .avFoundation
        case "NSCocoaErrorDomain":
            self = .cocoa
        case "NSPOSIXErrorDomain":
            self = .posix
        case "NSMachErrorDomain":
            self = .mach
        case "MicLinkAudioCapture",
             "MicCapture.MicrophoneCaptureError",
             "MicCapture.AudioUnitRunnerError":
            self = .audioCapture
        default:
            return nil
        }
    }

    /// Fixed diagnostic domain label (never free-form input).
    public var diagnosticName: String {
        switch self {
        case .osStatus: "OSStatus"
        case .avFoundation: "AVFoundation"
        case .cocoa: "Cocoa"
        case .posix: "POSIX"
        case .mach: "Mach"
        case .audioCapture: "AudioCapture"
        }
    }
}

/// Sanitized numeric error detail restricted strictly to an allowlisted domain and integer code.
/// Cannot carry arbitrary text, addresses, or secrets.
public struct CaptureErrorDetail: Equatable, Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let domain: CaptureErrorDomain
    public let code: Int

    public init(domain: CaptureErrorDomain, code: Int) {
        self.domain = domain
        self.code = code
    }

    /// Constructs a detail only if `rawDomain` is on `CaptureErrorDomain`'s allowlist.
    public init?(allowlistedDomain rawDomain: String, code: Int) {
        guard let domain = CaptureErrorDomain(allowlisted: rawDomain) else {
            return nil
        }
        self.domain = domain
        self.code = code
    }

    /// Extracts a sanitized `(domain, code)` pair from any `Error` using only its allowlisted
    /// `NSError.domain` and `NSError.code`. Never reads `localizedDescription`, `localizedFailureReason`,
    /// or arbitrary `userInfo` strings.
    public init?(error: Error) {
        let nsError = error as NSError
        if let domain = CaptureErrorDomain(allowlisted: nsError.domain) {
            self.domain = domain
            self.code = nsError.code
            return
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           let domain = CaptureErrorDomain(allowlisted: underlying.domain)
        {
            self.domain = domain
            self.code = underlying.code
            return
        }
        return nil
    }

    /// Compact sanitized diagnostic token (e.g. `"OSStatus:-10863"`).
    public var diagnosticToken: String {
        "\(domain.diagnosticName):\(code)"
    }

    public var description: String { diagnosticToken }
    public var debugDescription: String { diagnosticToken }
}

/// Finite categories for microphone capture start and runtime hardware failures.
/// Every category has fixed user-facing text and a fixed diagnostic token; no free-form text is stored.
public enum CaptureFailureCategory: String, Equatable, Hashable, Codable, CaseIterable, Sendable {
    case hardwareError = "hardware_error"
    case startFailed = "start_failed"
    case sessionActivationFailed = "session_activation_failed"
    case sessionBusy = "session_busy"
    case backgroundRefused = "background_refused"
    case foregroundRequired = "foreground_required"
    case noInputAvailable = "no_input_available"
    case audioUnitFailed = "audio_unit_failed"
    case callbacksStopped = "callbacks_stopped"

    /// Fixed user-facing message (never carries external strings, addresses, or secrets).
    public var displayText: String {
        switch self {
        case .hardwareError:
            "Audio hardware failure — tap Start to retry"
        case .startFailed:
            "Could not start microphone capture — tap Start to retry"
        case .sessionActivationFailed:
            "Could not activate the audio session — tap Start to retry"
        case .sessionBusy:
            "Another app is using the microphone — tap Start to retry"
        case .backgroundRefused:
            "Background microphone start was refused — open SkyMic and tap Start"
        case .foregroundRequired:
            "Open SkyMic to start the microphone"
        case .noInputAvailable:
            "No microphone input is available — tap Start to retry"
        case .audioUnitFailed:
            "Audio capture unit failed — tap Start to retry"
        case .callbacksStopped:
            "Microphone stopped delivering audio — tap Start to retry"
        }
    }

    /// Fixed snake_case token for sanitized diagnostics logs.
    public var diagnosticName: String {
        rawValue
    }
}

/// Structured, sanitized failure payload for `Event.startFailed`, `CaptureEvent.hardwareFailure`,
/// and `SenderTerminalReason.Failure`.
///
/// Holds only a finite `CaptureFailureCategory` (with fixed display text) and an optional
/// `CaptureErrorDetail` (allowlisted error domain + numeric code). Cannot hold arbitrary strings.
public struct CaptureFailure: Equatable, Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let category: CaptureFailureCategory
    public let detail: CaptureErrorDetail?

    public init(category: CaptureFailureCategory, detail: CaptureErrorDetail? = nil) {
        self.category = category
        self.detail = detail
    }

    /// Builds a sanitized failure from an arbitrary `Error`, discarding `localizedDescription`
    /// and any non-allowlisted error domain.
    public init(category: CaptureFailureCategory = .startFailed, error: Error) {
        self.category = category
        self.detail = CaptureErrorDetail(error: error)
    }

    /// Classifies an arbitrary `Error` into a finite `CaptureFailureCategory` and retains only an
    /// allowlisted `(domain, code)` pair — never `localizedDescription` or free-form text.
    public static func from(
        error: Error,
        defaultCategory: CaptureFailureCategory = .startFailed
    ) -> CaptureFailure {
        let detail = CaptureErrorDetail(error: error)
        let category = Self.classifyCategory(detail: detail, fallback: defaultCategory)
        return CaptureFailure(category: category, detail: detail)
    }

    private static func classifyCategory(
        detail: CaptureErrorDetail?,
        fallback: CaptureFailureCategory
    ) -> CaptureFailureCategory {
        guard let detail, detail.domain == .osStatus else {
            return fallback
        }
        switch detail.code {
        case 560_030_580,     // AVAudioSession.ErrorCode.isBusy ('!act')
             1_936_290_409:   // AVAudioSession.ErrorCode.siriIsRecording ('siri')
            return .sessionBusy
        case 561_145_187,     // AVAudioSession.ErrorCode.cannotStartRecording ('!rec')
             561_015_905,     // AVAudioSession.ErrorCode.cannotStartPlaying ('!pla')
             560_557_684,     // AVAudioSession.ErrorCode.cannotInterruptOthers ('!int')
             561_017_449:     // AVAudioSession.ErrorCode.insufficientPriority ('!pri')
            return .backgroundRefused
        case -10863, -10875, -10877, -10879, -10851:
            return .audioUnitFailed
        default:
            return fallback
        }
    }

    /// Fixed user-facing display text for this failure's category (never interpolates external text).
    public var displayText: String {
        category.displayText
    }

    /// Sanitized diagnostic string containing only the finite category name and optional
    /// allowlisted `(domain, code)` detail (e.g. `"audio_unit_failed (OSStatus:-10863)"`).
    public var diagnosticSummary: String {
        if let detail {
            return "\(category.diagnosticName) (\(detail.diagnosticToken))"
        }
        return category.diagnosticName
    }

    public var description: String { diagnosticSummary }
    public var debugDescription: String { diagnosticSummary }
}

/// Sanitized capture state reported into `SenderMachine` via `Event.capture`.
/// Preserves every `CaptureState` case name while replacing free-form strings with finite
/// categories (`CaptureFailure`) and allowlisted numeric error details (`CaptureErrorDetail`).
public enum CaptureEvent: Equatable, Sendable {
    case off
    case starting
    case recovering
    case running
    case permissionDenied
    case noInputAvailable
    case microphoneCoveredOrMuted
    case interrupted
    case needsForeground
    case needsUserStart
    case hardwareFailure(CaptureFailure)

    /// Converts a `CaptureState` from `MicCapture` into a sanitized `CaptureEvent`, discarding
    /// any arbitrary text carried by `.hardwareFailure`, `.interrupted`, or `.microphoneCoveredOrMuted`.
    public init(sanitizing state: CaptureState, failure: CaptureFailure? = nil) {
        switch state {
        case .off: self = .off
        case .starting: self = .starting
        case .recovering: self = .recovering
        case .running: self = .running
        case .permissionDenied: self = .permissionDenied
        case .noInputAvailable: self = .noInputAvailable
        case .microphoneCoveredOrMuted: self = .microphoneCoveredOrMuted
        case .interrupted: self = .interrupted
        case .needsForeground: self = .needsForeground
        case .needsUserStart: self = .needsUserStart
        case .hardwareFailure:
            self = .hardwareFailure(failure ?? CaptureFailure(category: .hardwareError))
        }
    }

    /// Sanitized `CaptureState` representation stored on `MachineState.capture` (never carries raw strings).
    public var sanitizedCaptureState: CaptureState {
        switch self {
        case .off: .off
        case .starting: .starting
        case .recovering: .recovering
        case .running: .running
        case .permissionDenied: .permissionDenied
        case .noInputAvailable: .noInputAvailable
        case .microphoneCoveredOrMuted: .microphoneCoveredOrMuted("")
        case .interrupted: .interrupted("")
        case .needsForeground: .needsForeground
        case .needsUserStart: .needsUserStart
        case let .hardwareFailure(failure): .hardwareFailure(failure.displayText)
        }
    }
}

public enum TimerKind: Hashable, Sendable {
    case retry, open, negotiation, snapshot, report, audio, verify
    case answer, health, sender, drop, outputRetry, outputStop, recheck, muteConfirm
}

public struct Alarm: Hashable, Sendable {
    public let kind: TimerKind
    public let link: UUID?  // nil for run or service
    public let token, dueMs: UInt64
}

public enum LinkEvent: Sendable {
    case opened(Result<LinkBoundary, SignalFailure>)
    case created(Result<Void, SignalFailure>)
    case prepared(Result<Data, SignalFailure>)
    case negotiated(Result<Data, SignalFailure>)
    case applied(Result<Void, SignalFailure>)
    case answerReady(ticket: UUID, revision: UUID?, Result<Data, SignalFailure>)
    case transport(iceConnected: Bool, dtlsConnected: Bool, selected: LinkBoundary?)
    case channelOpen, control(Control), packets(UInt64)
    case closed(SignalFailure)
}

public enum LinkEffect: Equatable, Sendable {
    case open(device: DeviceID, revision: UUID)
    case create(LinkBoundary), prepare
    case negotiate(session: UUID, offer: Data), applyAnswer(Data)
    case answer(ticket: UUID, revision: UUID, offer: Data)
    case gate(Bool), send(Control), recheckBoundary, close
}

public enum Event: Sendable {
    case start(DeviceID, revision: UUID), stop, mute(Bool), settings(CaptureSettings)
    /// Actual app activity (`didBecomeActive` -> true, `willResignActive` / `didEnterBackground` -> false).
    case foreground(Bool), pathChanged
    /// Epoch-scoped microphone permission result answering `Effect.requestPermission(epoch)`.
    case permission(UInt64, granted: Bool)
    case capture(UInt64, CaptureEvent), startFailed(UInt64, CaptureFailure)
    case link(epoch: UInt64, id: UUID, LinkEvent)
    case fired(epoch: UInt64, Alarm)
    case boot(UInt16), sleep, wake, pairing(Bool), listenerFailed(UInt64)
    case credential(active: UUID?), storeFailed(String)
    case offer(id: UUID, ticket: UUID, peer: DeviceID, revision: UUID,
               session: UUID, boundary: LinkBoundary, sdp: Data)
    case cancelled(id: UUID, ticket: UUID)
    case replied(id: UUID, ticket: UUID, Result<Void, SignalFailure>)
    case listener(token: UInt64, ListenerState, invalidLinks: Set<UUID>)
    case output(token: UInt64, OutputState), deviceReturned
    /// Explicit BlackHole device presence observation (valid idle, active, asleep, and after wake).
    case blackHolePresent(Bool)
    /// Receiver-side user request to mute or unmute the iPad over the authenticated `ctl` channel.
    case requestMute(Bool)
    /// Sender-side request to publish the current authoritative `state` snapshot on `linkID` (for example
    /// answering a rejected remote Mac unmute) without changing `muted` or advancing `muteRevision`.
    case publishStateSnapshot(epoch: UInt64, linkID: UUID)
    /// Terminal shutdown event (both machines): releases all resources once and ignores every later event.
    case shutdown
}

public enum Effect: Equatable, Sendable {
    case requestPermission(UInt64)
    /// Checks current OS microphone permission status without presenting a second prompt (same epoch).
    /// Adapter answers with `Event.permission(epoch, granted:)` only if decided (`.granted` / `.denied`);
    /// `.undetermined` emits no event.
    case checkPermissionStatus(UInt64)
    case start(UInt64, CaptureSettings, muted: Bool), stop(UInt64)
    case retryCapture(UInt64), mute(UInt64, Bool), applySettings(UInt64, CaptureSettings)
    /// Validated remote mute/unmute request from Mac over an authenticated `ctl` channel.
    /// Routed synchronously on `SenderEffectRunner`'s serialized queue to the single authoritative mute owner.
    case remoteMuteRequest(epoch: UInt64, linkID: UUID, muted: Bool, observedMuteRev: UInt64)
    case link(epoch: UInt64, id: UUID, LinkEffect)
    case arm(epoch: UInt64, Alarm), cancel(epoch: UInt64, Alarm)
    /// Ticket reply without `session`; ticket-to-session metadata stays in the signalling adapter
    /// (bounded to outstanding tickets only, removed on first terminal reply/cancel/disconnect).
    case reply(id: UUID, ticket: UUID, Reply)
    case route(from: UUID?, to: UUID?)
    case listen(token: UInt64, port: UInt16?), cancelPairing
    case output(token: UInt64, run: Bool)
    case notify(String)
}

public struct Slot: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case opening, creating, preparing, negotiating, applying, answering
        case verifying, receiving, paused, stalled
    }
    public let id, session, revision: UUID
    public let peer: DeviceID
    public var phase: Phase
    public var ticket: UUID?
    public var boundary, selected: LinkBoundary?
    public var offer: Data?
    public var ice = false, dtls = false, channel = false, committed = false
    public var monitoring = false
    public var muted = false, chosen = false, output = false, healthy = false
    public var muteRevision: UInt64 = 0
    public var capture: String?
    public var rx: UInt64 = 0, baseline: UInt64 = 0
    public var sent: UInt64 = 0, seen: UInt64 = 0, ack: UInt64 = 0, proofFloor: UInt64 = 0
    public var sentAt: [UInt64: UInt64] = [:]
    public var lastAudio, lastReport, lastSnapshot, stalledSince: UInt64?
}

public struct MachineState: Equatable, Sendable {
    public var epoch: UInt64 = 0, nextToken: UInt64 = 1
    public var alarms: Set<Alarm> = []
    public var active, staged: Slot?
    public var revision: UUID?
    public var peer: DeviceID?
    public var wanted = false, foreground = false, muted = false, everConnected = false
    public var muteRevision: UInt64 = 0
    public var permission: CapturePermission = .undetermined
    public var captureStarted = false
    public var captureSettings: CaptureSettings = CaptureSettings()
    public var capture: CaptureState = .off
    public var seekingSince: UInt64?
    public var advisoryRetry = false
    public var refusals: [UUID: UInt64] = [:]
    public var asleep = false, pairing = false
    public var listener: ListenerState = .stopped
    public var port: UInt16 = 47611
    public var output: OutputState = .stopped
    public var blackHolePresent: Bool? = nil
    public var listenerToken: UInt64 = 0, outputToken: UInt64 = 0
    public var violations = 0
    public var message: String?
    public var isShutdown = false
    public init() {}
}

public protocol Machine {
    var state: MachineState { get }
    mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect]
}
