// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import MicLinkCore
import MicLinkSignaling

/// Public value type describing an issued pairing code without exposing internal `MicLinkCore` initializers.
public struct IssuedPairingCode: Equatable, Sendable {
    public let token: UInt64
    public let code: PairingCode
    public let expiresAtMs: UInt64

    public init(token: UInt64, code: PairingCode, expiresAtMs: UInt64) {
        self.token = token
        self.code = code
        self.expiresAtMs = expiresAtMs
    }
}

/// Narrow protocol for pairing code issue/cancel operations, injectable for unit tests.
public protocol MacPairingCodeControlling: Sendable {
    func issuePairingCode() async throws -> IssuedPairingCode
    func cancelPairingCode() async
}

extension CoreCredentialExecutor: MacPairingCodeControlling {
    public func issuePairingCode() async throws -> IssuedPairingCode {
        let info = try issuePairingCode(explicitCode: nil)
        return IssuedPairingCode(token: info.token, code: info.code, expiresAtMs: info.expiresAtMs)
    }
}

/// Manages the Mac pairing sheet presentation, active pairing code token/expiry, pending revision
/// association, and serialized issue/cancel operations against `CoreCredentialExecutor`.
@MainActor
public final class MacPairingCoordinator {
    private let codeController: any MacPairingCodeControlling
    private let clock: any MonotonicClock
    private let onSheetChanged: @MainActor (PairingSheetModel) -> Void
    private let onPairingActiveChanged: @MainActor (Bool) -> Void
    private let onDismissWindowRequested: @MainActor () -> Void
    private let successAutoDismissDelayMs: UInt64

    public private(set) var pairingSheet: PairingSheetModel = PairingSheetModel(status: .unavailable("Checking Tailscale…"))
    public private(set) var isSheetVisible: Bool = false
    public private(set) var activeCodeToken: UInt64?
    public private(set) var activeCodeFormatted: String?
    public private(set) var activeCodeExpiresAtMs: UInt64?
    public private(set) var stagedPendingRevision: UUID?

    private var pairingGeneration: UInt64 = 0
    private var isIssuingCode: Bool = false
    private var pairingActiveNotified: Bool = false
    private var copiedToClipboard: Bool = false
    private var revokedCodeTokens: Set<UInt64> = []
    private var autoDismissTask: Task<Void, Never>?
    private var operationChain: Task<Void, Never>?

    public init(
        codeController: any MacPairingCodeControlling,
        clock: any MonotonicClock,
        onSheetChanged: @escaping @MainActor (PairingSheetModel) -> Void,
        onPairingActiveChanged: @escaping @MainActor (Bool) -> Void,
        onDismissWindowRequested: @escaping @MainActor () -> Void = {},
        successAutoDismissDelayMs: UInt64 = 1_500
    ) {
        self.codeController = codeController
        self.clock = clock
        self.onSheetChanged = onSheetChanged
        self.onPairingActiveChanged = onPairingActiveChanged
        self.onDismissWindowRequested = onDismissWindowRequested
        self.successAutoDismissDelayMs = successAutoDismissDelayMs
    }

    deinit {
        autoDismissTask?.cancel()
    }

    public func openPairing(endpoint: String?, replacingDeviceName: String?) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        isSheetVisible = true
        copiedToClipboard = false
        if endpoint != nil {
            notifyPairingActiveIfNeeded(true)
        }
        issueNewCode(endpoint: endpoint, replacingDeviceName: replacingDeviceName)
    }

    public func issueNewCode(endpoint: String?, replacingDeviceName: String?) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        pairingGeneration &+= 1
        let expectedGen = pairingGeneration
        copiedToClipboard = false
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        stagedPendingRevision = nil

        guard let endpoint else {
            isIssuingCode = false
            notifyPairingActiveIfNeeded(false)
            setSheet(
                PairingSheetModel(
                    status: .unavailable("Tailscale listener is not active. Connect Tailscale and try again."),
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
            enqueueSerialized { [weak self] in
                guard let self, self.pairingGeneration == expectedGen else { return }
                await self.codeController.cancelPairingCode()
            }
            return
        }

        // Always restore the machine's pairing-active flag when regenerating after expiry/sleep/failure.
        if isSheetVisible {
            notifyPairingActiveIfNeeded(true)
        }
        isIssuingCode = true

        enqueueSerialized { [weak self] in
            guard let self else { return }
            guard self.pairingGeneration == expectedGen, self.isSheetVisible else {
                if self.pairingGeneration == expectedGen {
                    self.isIssuingCode = false
                }
                return
            }
            do {
                let info = try await self.codeController.issuePairingCode()
                // Generation check after suspension: if closed, slept, forgotten, or superseded while issuing,
                // cancel the newly issued code if no newer generation replaced it and never repopulate UI.
                guard self.pairingGeneration == expectedGen, self.isSheetVisible else {
                    if !self.isSheetVisible || self.activeCodeToken == nil {
                        await self.codeController.cancelPairingCode()
                    }
                    return
                }
                if self.revokedCodeTokens.remove(info.token) != nil {
                    self.isIssuingCode = false
                    self.notifyPairingActiveIfNeeded(false)
                    self.setSheet(
                        PairingSheetModel(
                            status: .failed("Pairing code was cancelled when the paired device was removed. Generate a new code to pair again."),
                            replacingDeviceName: nil,
                            copiedToClipboard: false
                        )
                    )
                    return
                }
                self.isIssuingCode = false
                self.activeCodeToken = info.token
                self.activeCodeFormatted = info.code.formatted
                self.activeCodeExpiresAtMs = info.expiresAtMs
                self.updateCountdown(endpoint: endpoint, replacingDeviceName: replacingDeviceName)
            } catch {
                guard self.pairingGeneration == expectedGen, self.isSheetVisible else { return }
                self.isIssuingCode = false
                self.activeCodeToken = nil
                self.activeCodeFormatted = nil
                self.activeCodeExpiresAtMs = nil
                self.notifyPairingActiveIfNeeded(false)
                self.setSheet(
                    PairingSheetModel(
                        status: .failed("Could not create pairing code."),
                        replacingDeviceName: replacingDeviceName,
                        copiedToClipboard: false
                    )
                )
            }
        }
    }

    public func copyPairingText(_ text: String) {
        guard case .active = pairingSheet.status else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedToClipboard = true
        setSheet(
            PairingSheetModel(
                status: pairingSheet.status,
                replacingDeviceName: pairingSheet.replacingDeviceName,
                copiedToClipboard: true
            )
        )
    }

    /// Idempotent cancellation routed from Close button, native title-bar close, Cmd+W, and `.onDisappear`.
    public func closePairing() {
        let needsCancellation = isSheetVisible || pairingActiveNotified || activeCodeToken != nil || activeCodeFormatted != nil || stagedPendingRevision != nil || isIssuingCode || autoDismissTask != nil
        guard needsCancellation else { return }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        let wasShowingSuccess: Bool
        if case .succeeded = pairingSheet.status {
            wasShowingSuccess = true
        } else {
            wasShowingSuccess = false
        }
        pairingGeneration &+= 1
        let closeGen = pairingGeneration
        isSheetVisible = false
        isIssuingCode = false
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        stagedPendingRevision = nil
        copiedToClipboard = false
        if !wasShowingSuccess {
            setSheet(
                PairingSheetModel(
                    status: .unavailable("Pairing closed."),
                    replacingDeviceName: nil,
                    copiedToClipboard: false
                )
            )
        }
        notifyPairingActiveIfNeeded(false)

        enqueueSerialized { [weak self] in
            guard let self else { return }
            // Only cancel if no newer openPairing reopened the sheet after this close.
            guard self.pairingGeneration == closeGen || !self.isSheetVisible else { return }
            await self.codeController.cancelPairingCode()
        }
    }

    public func handleCodeExpired(codeToken: UInt64, replacingDeviceName: String?) {
        guard let currentToken = activeCodeToken, currentToken == codeToken else { return }
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        copiedToClipboard = false
        if isSheetVisible {
            setSheet(
                PairingSheetModel(
                    status: .expired,
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
            notifyPairingActiveIfNeeded(false)
        }
    }

    public func handleCodeVoided(codeToken: UInt64, replacingDeviceName: String?) {
        guard let currentToken = activeCodeToken, currentToken == codeToken else { return }
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        copiedToClipboard = false
        if isSheetVisible {
            setSheet(
                PairingSheetModel(
                    status: .failed("Pairing code was cancelled after too many failed attempts. Generate a new code to try again."),
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
            notifyPairingActiveIfNeeded(false)
        }
    }

    /// Called when the Mac consumes its active code and stages a pending credential.
    /// Requires the consumed `codeToken` to match `activeCodeToken` before clearing the sheet or
    /// associating `stagedPendingRevision`, so a delayed notification from an earlier code A cannot
    /// clobber a newly regenerated code B.
    public func handleStagedPending(codeToken: UInt64, revision: UUID, replacingDeviceName: String?) {
        guard let currentToken = activeCodeToken, currentToken == codeToken else { return }
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        copiedToClipboard = false
        stagedPendingRevision = revision
        if isSheetVisible {
            setSheet(
                PairingSheetModel(
                    status: .pendingConfirmation,
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
        }
    }

    /// Called when a previously staged pending credential expires without promotion.
    public func handlePendingExpired(revision: UUID, replacingDeviceName: String?) {
        guard stagedPendingRevision == revision else { return }
        stagedPendingRevision = nil
        if isSheetVisible && activeCodeToken == nil && !isIssuingCode {
            setSheet(
                PairingSheetModel(
                    status: .expired,
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
            notifyPairingActiveIfNeeded(false)
        }
    }

    /// Called when a pending credential is promoted to active.
    /// Associates promotion strictly with `stagedPendingRevision` so an earlier attempt's delayed
    /// promotion NEVER clears a newer presentation. On a matching promotion, displays a clear
    /// `.succeeded` state briefly and then automatically dismisses the actual pairing window.
    public func handlePromoted(revision: UUID, deviceName: String? = nil) {
        guard let currentStaged = stagedPendingRevision, currentStaged == revision else {
            return
        }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        pairingGeneration &+= 1
        let dismissGen = pairingGeneration
        isIssuingCode = false
        stagedPendingRevision = nil
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        copiedToClipboard = false
        notifyPairingActiveIfNeeded(false)
        setSheet(
            PairingSheetModel(
                status: .succeeded(deviceName: deviceName),
                replacingDeviceName: nil,
                copiedToClipboard: false
            )
        )
        guard isSheetVisible else { return }
        let delayMs = successAutoDismissDelayMs
        autoDismissTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
            }
            guard let self, !Task.isCancelled, self.pairingGeneration == dismissGen, self.isSheetVisible else {
                return
            }
            self.autoDismissTask = nil
            self.isSheetVisible = false
            self.onDismissWindowRequested()
        }
    }

    /// Updates the device name displayed on the active `.succeeded` state once summary metadata arrives.
    public func updateSucceededDeviceName(_ name: String?) {
        guard isSheetVisible, case .succeeded = pairingSheet.status, let name, !name.isEmpty else {
            return
        }
        setSheet(
            PairingSheetModel(
                status: .succeeded(deviceName: name),
                replacingDeviceName: nil,
                copiedToClipboard: false
            )
        )
    }

    /// Invalidates any visible code or in-flight issuance immediately when the Mac sleeps,
    /// ensuring wake never resumes the countdown for a code the listener/executor invalidated.
    public func handleSleep(replacingDeviceName: String?) {
        let hadState = isSheetVisible || pairingActiveNotified || activeCodeToken != nil || activeCodeFormatted != nil || stagedPendingRevision != nil || isIssuingCode || autoDismissTask != nil
        guard hadState else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        let wasShowingSuccess: Bool
        if case .succeeded = pairingSheet.status {
            wasShowingSuccess = true
        } else {
            wasShowingSuccess = false
        }
        pairingGeneration &+= 1
        isIssuingCode = false
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        stagedPendingRevision = nil
        copiedToClipboard = false
        notifyPairingActiveIfNeeded(false)
        if wasShowingSuccess {
            isSheetVisible = false
            onDismissWindowRequested()
            return
        }
        if isSheetVisible {
            setSheet(
                PairingSheetModel(
                    status: .failed("Pairing code was cancelled when this Mac went to sleep. Generate a new code to try again."),
                    replacingDeviceName: replacingDeviceName,
                    copiedToClipboard: false
                )
            )
        }
    }

    /// Invalidates a visible code or pending staging ONLY when the forget/revoke transaction
    /// actually cancelled that code token or cleared that staged pending revision, so a delayed
    /// `onForgot` from before a fresh code was issued never wipes the newer presentation.
    public func handleForgot(
        revision: UUID,
        cancelledCodeToken: UInt64?,
        invalidatedRevisions: [UUID]
    ) {
        if let cancelledCodeToken {
            revokedCodeTokens.insert(cancelledCodeToken)
            if revokedCodeTokens.count > 64 {
                let cutoff = revokedCodeTokens.max().map { $0 > 64 ? $0 - 64 : 0 } ?? 0
                revokedCodeTokens = revokedCodeTokens.filter { $0 >= cutoff }
            }
        }
        let invalidatedSet = Set(invalidatedRevisions).union([revision])
        let matchedActiveCode = (activeCodeToken != nil && cancelledCodeToken == activeCodeToken)
        let matchedPending = stagedPendingRevision.map { invalidatedSet.contains($0) } ?? false
        guard matchedActiveCode || matchedPending else { return }

        pairingGeneration &+= 1
        isIssuingCode = false
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        stagedPendingRevision = nil
        copiedToClipboard = false
        notifyPairingActiveIfNeeded(false)
        if isSheetVisible {
            setSheet(
                PairingSheetModel(
                    status: .failed("Pairing code was cancelled when the paired device was removed. Generate a new code to pair again."),
                    replacingDeviceName: nil,
                    copiedToClipboard: false
                )
            )
        }
    }

    public func updateCountdown(endpoint: String, replacingDeviceName: String?) {
        guard isSheetVisible,
              let code = activeCodeFormatted,
              let expiresAtMs = activeCodeExpiresAtMs,
              let currentToken = activeCodeToken
        else {
            return
        }
        let now = clock.nowMs()
        if now >= expiresAtMs {
            handleCodeExpired(codeToken: currentToken, replacingDeviceName: replacingDeviceName)
            return
        }
        let remainingSec = Int(((expiresAtMs - now) + 999) / 1_000)
        setSheet(
            PairingSheetModel(
                status: .active(endpoint: endpoint, code: code, remainingSeconds: remainingSec),
                replacingDeviceName: replacingDeviceName,
                copiedToClipboard: copiedToClipboard
            )
        )
    }

    /// Awaits all queued issue/cancel executor operations (for deterministic tests and debug automation).
    public func drainPendingOperations() async {
        while let current = operationChain {
            await current.value
            if operationChain == current {
                break
            }
        }
    }

    #if DEBUG
    func openPairingAndWaitForDebug(endpoint: String, replacingDeviceName: String?) async throws -> IssuedPairingCode {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        isSheetVisible = true
        copiedToClipboard = false
        pairingGeneration &+= 1
        let expectedGen = pairingGeneration
        isIssuingCode = true
        activeCodeToken = nil
        activeCodeFormatted = nil
        activeCodeExpiresAtMs = nil
        stagedPendingRevision = nil
        notifyPairingActiveIfNeeded(true)

        await drainPendingOperations()
        let info = try await codeController.issuePairingCode()
        guard pairingGeneration == expectedGen, isSheetVisible else {
            if pairingGeneration == expectedGen {
                isIssuingCode = false
            }
            if !isSheetVisible {
                await codeController.cancelPairingCode()
            }
            throw CancellationError()
        }
        isIssuingCode = false
        activeCodeToken = info.token
        activeCodeFormatted = info.code.formatted
        activeCodeExpiresAtMs = info.expiresAtMs
        updateCountdown(endpoint: endpoint, replacingDeviceName: replacingDeviceName)
        return info
    }
    #endif

    private func notifyPairingActiveIfNeeded(_ active: Bool) {
        guard pairingActiveNotified != active else { return }
        pairingActiveNotified = active
        onPairingActiveChanged(active)
    }

    private func enqueueSerialized(_ work: @escaping @MainActor () async -> Void) {
        let previous = operationChain
        operationChain = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func setSheet(_ next: PairingSheetModel) {
        pairingSheet = next
        onSheetChanged(next)
    }
}
