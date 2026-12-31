// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import MicLinkCore
import Observation
import QuartzCore
import SwiftUI

// MARK: - Injectable Wave Ticker

@MainActor
protocol IslandWaveScheduling: AnyObject {
    var isRunning: Bool { get }
    var isLowRate: Bool { get }
    func start(lowRate: Bool, handler: @escaping @MainActor () -> Void)
    func stop()
}

@MainActor
final class DispatchIslandWaveScheduler: IslandWaveScheduling {
    private nonisolated(unsafe) var timer: DispatchSourceTimer?
    private(set) var isRunning: Bool = false
    private(set) var isLowRate: Bool = false

    deinit {
        timer?.cancel()
    }

    func start(lowRate: Bool, handler: @escaping @MainActor () -> Void) {
        timer?.cancel()
        isLowRate = lowRate
        isRunning = true

        let intervalNs = lowRate
            ? IslandWaveEngine.silentIdleTickIntervalNs
            : IslandWaveEngine.activeTickIntervalNs
        let leewayMs = lowRate ? 20 : 4

        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .milliseconds(leewayMs)
        )
        source.setEventHandler {
            MainActor.assumeIsolated {
                handler()
            }
        }
        timer = source
        source.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        isRunning = false
        isLowRate = false
    }
}

// MARK: - Non-Activating Borderless Floating NSPanel

/// Borderless floating `NSPanel` that NEVER becomes key or main, NEVER activates the host app,
/// stays visible across every Space and over full-screen apps, and passes clicks outside its
/// visible rounded contour through to underlying applications at the window level.
final class NonActivatingIslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func makeKey() {}
    override func makeKeyAndOrderFront(_ sender: Any?) {
        orderFrontRegardless()
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false
        // The mute button must stay clickable while a dialog (Uninstall SkyMic?) is open.
        worksWhenModal = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        level = .statusBar
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        title = "SkyMic Island"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        // Do NOT assign `ignoresMouseEvents = false` explicitly!
        // On macOS, calling `setIgnoresMouseEvents(false)` on a transparent borderless window
        // disables WindowServer's native alpha-0 pixel click-through and forces rectangular hit-testing.
        // Leaving it untouched with `isOpaque = false`, `backgroundColor = .clear`, and the rounded
        // `CAShapeLayer` mask allows WindowServer to pass both hovered AND direct jump-clicks at
        // transparent corners directly through to underlying apps.
    }
}

/// `NSHostingView` subclass allowing reliable single-click & drag activation inside a
/// non-activating `NSPanel` even while another app holds keyboard focus, capturing explicit
/// mute button intent at mouse-down, and strictly masking backing alpha to the
/// visible rounded contour for window-level click-through.
final class NonActivatingIslandHostingView<Content: View>: NSHostingView<Content> {
    var hitCornerRadius: CGFloat = IslandGeometryCalculator.smallCornerRadius {
        didSet {
            if abs(oldValue - hitCornerRadius) >= 0.1 {
                updateRoundedLayerMask()
            }
        }
    }
    var onLayoutSizeChanged: (@MainActor (CGSize) -> Void)?
    var viewState: FloatingIslandViewState?
    var interactionCallbacks: FloatingIslandCallbacks = .noop

    private enum TrackedMouseControl: Equatable {
        case none
        case mute
        case menu
        /// click began on a disabled or pending mute button; consume drag & release
        /// without collapsing the island or sending any request.
        case consumedDisabled
    }

    private var lastReportedFittingSize: CGSize = .zero
    private var mouseDownScreenPoint: NSPoint?
    private var activeControl: TrackedMouseControl = .none
    /// explicit mute target + link identity + mute revision captured when mouse-down began.
    private var pressedMuteRequest: ExplicitMuteRequest?
    private var didDrag: Bool = false
    private let maskLayer = CAShapeLayer()

    required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.mask = maskLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func layout() {
        super.layout()
        updateRoundedLayerMask()
        let fitted = fittingSize
        guard fitted.width.isFinite, fitted.height.isFinite, fitted.width > 10, fitted.height > 10 else {
            return
        }
        let rounded = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        if abs(rounded.width - lastReportedFittingSize.width) >= 1.0
            || abs(rounded.height - lastReportedFittingSize.height) >= 1.0
        {
            lastReportedFittingSize = rounded
            onLayoutSizeChanged?(rounded)
        }
    }

    func updateRoundedLayerMask() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        let radius = min(hitCornerRadius, min(bounds.width, bounds.height) * 0.5)
        let path = CGPath(
            roundedRect: bounds,
            cornerWidth: max(0, radius),
            cornerHeight: max(0, radius),
            transform: nil
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = bounds
        maskLayer.path = path
        if layer?.mask !== maskLayer {
            layer?.mask = maskLayer
        }
        CATransaction.commit()
    }

    func isLocalPointInsideRoundedContour(_ localPoint: NSPoint) -> Bool {
        guard bounds.contains(localPoint) else { return false }
        let radius = min(hitCornerRadius, min(bounds.width, bounds.height) * 0.5)
        let path = CGPath(
            roundedRect: bounds,
            cornerWidth: max(0, radius),
            cornerHeight: max(0, radius),
            transform: nil
        )
        return path.contains(localPoint)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard isLocalPointInsideRoundedContour(localPoint) else {
            return nil
        }
        // Claim all clicks inside the rounded island shape directly so non-activating first clicks
        // are handled deterministically without activating SkyMic or stealing focus.
        return self
    }

    private func swiftUIPoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return isFlipped ? local : CGPoint(x: local.x, y: bounds.height - local.y)
    }

    private func control(at swiftUIPt: CGPoint) -> IslandPressedControl {
        guard let state = viewState, state.isExpanded else { return .none }
        let regions = state.hitRegions
        if !regions.muteButtonRect.isEmpty, regions.muteButtonRect.contains(swiftUIPt) {
            return .mute
        }
        if !regions.menuButtonRect.isEmpty, regions.menuButtonRect.contains(swiftUIPt) {
            return .menu
        }
        // Fallback deterministic hit test for the 48 pt bottom action bar before first preference flush.
        let actionTopY = bounds.height - 12.0 - 48.0
        let actionBottomY = bounds.height - 12.0
        if swiftUIPt.y >= actionTopY && swiftUIPt.y <= actionBottomY {
            let menuMinX = bounds.width - 12.0 - 48.0
            if swiftUIPt.x >= menuMinX && swiftUIPt.x <= bounds.width - 12.0 {
                return .menu
            }
            if swiftUIPt.x >= 12.0 && swiftUIPt.x <= menuMinX - 8.0 {
                return .mute
            }
        }
        return .none
    }

    override func mouseDown(with event: NSEvent) {
        let pt = swiftUIPoint(for: event)
        mouseDownScreenPoint = NSEvent.mouseLocation
        didDrag = false
        pressedMuteRequest = nil
        let hitControl = control(at: pt)

        if hitControl == .mute {
            if let ctrl = viewState?.model.muteControl, ctrl.canToggle, !ctrl.isPending {
                // Capture the explicit displayed action, link ID, and mute revision at press begin!
                activeControl = .mute
                pressedMuteRequest = ctrl.explicitRequest
                viewState?.pressedControl = .mute
            } else {
                // disabled or pending mute button consumes the click without collapsing.
                activeControl = .consumedDisabled
                viewState?.pressedControl = .none
            }
        } else if hitControl == .menu {
            activeControl = .menu
            viewState?.pressedControl = .menu
        } else {
            activeControl = .none
            viewState?.pressedControl = .none
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownScreenPoint else { return }
        switch activeControl {
        case .consumedDisabled:
            return
        case .mute:
            let pt = swiftUIPoint(for: event)
            viewState?.pressedControl = (control(at: pt) == .mute) ? .mute : .none
            return
        case .menu:
            let pt = swiftUIPoint(for: event)
            viewState?.pressedControl = (control(at: pt) == .menu) ? .menu : .none
            return
        case .none:
            break
        }
        let cur = NSEvent.mouseLocation
        let dx = abs(cur.x - start.x)
        let dy = abs(cur.y - start.y)
        if !didDrag && (dx >= 4.0 || dy >= 4.0) {
            didDrag = true
            interactionCallbacks.onDragBegan()
        }
        if didDrag {
            interactionCallbacks.onDragMoved()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = swiftUIPoint(for: event)
        let pressed = activeControl
        let capturedMuteRequest = pressedMuteRequest
        let wasDrag = didDrag
        mouseDownScreenPoint = nil
        activeControl = .none
        pressedMuteRequest = nil
        didDrag = false
        viewState?.pressedControl = .none

        if wasDrag {
            interactionCallbacks.onDragEnded()
            return
        }

        switch pressed {
        case .mute:
            if control(at: pt) == .mute, let capturedMuteRequest {
                interactionCallbacks.onRequestMute(capturedMuteRequest)
            }
        case .menu:
            if control(at: pt) == .menu {
                interactionCallbacks.onOpenMenuBar()
            }
        case .consumedDisabled:
            break
        case .none:
            let local = convert(event.locationInWindow, from: nil)
            if isLocalPointInsideRoundedContour(local) {
                interactionCallbacks.onToggleExpanded()
            }
        }
    }
}

// MARK: - Owned Non-Activating Menu Popover Panel

@MainActor
@Observable
final class NonActivatingMenuPopoverState {
    var model: MacReceiverModel
    var actions: MacReceiverActions

    init(model: MacReceiverModel = MacReceiverModel(), actions: MacReceiverActions = .noop) {
        self.model = model
        self.actions = actions
    }
}

private struct NonActivatingMenuPopoverContentView: View {
    let state: NonActivatingMenuPopoverState

    var body: some View {
        MenuBarPopoverView(model: state.model, actions: state.actions)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
    }
}

/// `NSHostingView` for the owned non-activating menu popover so controls inside the popover
/// (such as "Show island") respond on first click without activating SkyMic.
private final class NonActivatingPopoverHostingView<Content: View>: NSHostingView<Content> {
    var onLayoutSizeChanged: (@MainActor (CGSize) -> Void)?
    private var lastReportedSize: CGSize = .zero

    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func layout() {
        super.layout()
        let fitted = fittingSize
        guard fitted.width.isFinite, fitted.height.isFinite, fitted.width > 100, fitted.height > 80 else {
            return
        }
        let rounded = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        if abs(rounded.width - lastReportedSize.width) >= 1.0
            || abs(rounded.height - lastReportedSize.height) >= 1.0
        {
            lastReportedSize = rounded
            onLayoutSizeChanged?(rounded)
        }
    }
}

/// Borderless non-activating `NSPanel` hosting `MenuBarPopoverView` when opened from the island's
/// menu button. Never calls `NSApplication.shared.activate`, never becomes key or main, and never
/// steals keyboard focus from the active application.
@MainActor
final class NonActivatingMenuPopoverController {
    private let state = NonActivatingMenuPopoverState()
    private let screenProvider: @MainActor () -> NSScreen?
    private(set) var panel: NonActivatingIslandPanel?
    private var hostingView: NonActivatingPopoverHostingView<NonActivatingMenuPopoverContentView>?
    private nonisolated(unsafe) var globalMouseMonitor: Any?
    private nonisolated(unsafe) var localMouseMonitor: Any?
    private var anchorPoint: NSPoint?
    private var isShutDown: Bool = false
    private var isRepositioning: Bool = false
    var onVisibilityChanged: (@MainActor (Bool) -> Void)?

    init(screenProvider: @escaping @MainActor () -> NSScreen? = { FloatingIslandController.menuBarScreen() }) {
        self.screenProvider = screenProvider
    }

    deinit {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    var displayedFooterMenuItems: [MenuBarPopoverView.FooterMenuItem] {
        MenuBarPopoverView(model: state.model, actions: state.actions).footerMenuItems
    }

    func update(model: MacReceiverModel, actions: MacReceiverActions) {
        guard !isShutDown else { return }
        let modelChanged = (state.model != model)
        if modelChanged {
            state.model = model
        }
        state.actions = actions
        if isVisible && modelChanged {
            repositionPanel()
        }
    }

    /// Opens the non-activating popover (or keeps it visible and updates position) without activating the app.
    @discardableResult
    func open(
        model: MacReceiverModel,
        actions: MacReceiverActions,
        preferredAnchorScreenPoint: NSPoint? = nil
    ) -> Bool {
        guard !isShutDown else { return false }
        let wasVisible = isVisible
        if state.model != model {
            state.model = model
        }
        state.actions = actions
        anchorPoint = preferredAnchorScreenPoint ?? Self.statusBarButtonAnchorPoint()

        let panel = ensurePanelCreated()
        repositionPanel()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        installOutsideClickMonitors()
        if !wasVisible {
            onVisibilityChanged?(true)
        }
        return true
    }

    func close() {
        let wasVisible = isVisible
        removeOutsideClickMonitors()
        panel?.orderOut(nil)
        if wasVisible {
            onVisibilityChanged?(false)
        }
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        removeOutsideClickMonitors()
        panel?.orderOut(nil)
        panel?.contentView = nil
        hostingView = nil
        panel = nil
    }

    private func ensurePanelCreated() -> NonActivatingIslandPanel {
        if let panel {
            return panel
        }
        let rootView = NonActivatingMenuPopoverContentView(state: state)
        let hosting = NonActivatingPopoverHostingView(rootView: rootView)
        hosting.onLayoutSizeChanged = { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.repositionPanel()
        }
        hosting.layoutSubtreeIfNeeded()
        let size = measuredSize(for: hosting)
        let frame = computeFrame(for: size)
        let panel = NonActivatingIslandPanel(contentRect: frame)
        panel.title = "SkyMic Menu"
        panel.level = .statusBar
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.hostingView = hosting
        self.panel = panel
        return panel
    }

    private func measuredSize(for hosting: NSHostingView<NonActivatingMenuPopoverContentView>) -> CGSize {
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let width: CGFloat = (fitted.width.isFinite && fitted.width >= 280) ? ceil(fitted.width) : 332.0
        let height: CGFloat = (fitted.height.isFinite && fitted.height >= 160) ? ceil(fitted.height) : 440.0
        return CGSize(width: width, height: height)
    }

    private func computeFrame(for size: CGSize) -> NSRect {
        let screen = screenProvider()
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        let topY = min(visible.maxY - 6.0, (anchorPoint?.y ?? visible.maxY) - 6.0)
        let originY = max(visible.minY + 8.0, topY - size.height)

        let preferredCenterX = anchorPoint?.x ?? (visible.maxX - size.width * 0.5 - 12.0)
        let rawOriginX = preferredCenterX - size.width * 0.5
        let minX = visible.minX + 8.0
        let maxX = max(minX, visible.maxX - 8.0 - size.width)
        let originX = min(max(rawOriginX, minX), maxX).rounded()
        return NSRect(x: originX, y: originY.rounded(), width: size.width.rounded(), height: size.height.rounded())
    }

    private func repositionPanel() {
        guard let panel, let hosting = hostingView else { return }
        let size = measuredSize(for: hosting)
        let target = computeFrame(for: size)
        if panel.frame != target {
            panel.setFrame(target, display: true)
            panel.invalidateShadow()
        }
    }

    private func installOutsideClickMonitors() {
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.closeIfClickOutside(mouseLocation: NSEvent.mouseLocation)
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self else { return event }
                if event.window !== self.panel {
                    self.close()
                }
                return event
            }
        }
    }

    private func removeOutsideClickMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func closeIfClickOutside(mouseLocation: NSPoint) {
        guard isVisible, let panel else { return }
        if !panel.frame.contains(mouseLocation) {
            close()
        }
    }

    /// Locates the status bar button's screen anchor read-only without clicking or activating the app.
    private static func statusBarButtonAnchorPoint() -> NSPoint? {
        for win in NSApplication.shared.windows {
            guard let contentView = win.contentView,
                  let statusButton = findStatusBarButton(in: contentView)
            else {
                continue
            }
            let rectInWindow = statusButton.convert(statusButton.bounds, to: nil)
            let screenRect = win.convertToScreen(rectInWindow)
            if screenRect.width > 1 && screenRect.height > 1 {
                return NSPoint(x: screenRect.midX, y: screenRect.minY)
            }
        }
        return nil
    }

    private static func findStatusBarButton(in view: NSView) -> NSStatusBarButton? {
        if let btn = view as? NSStatusBarButton {
            return btn
        }
        for child in view.subviews {
            if let found = findStatusBarButton(in: child) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Floating Island Controller

/// Manages the lifecycle, positioning, dragging, click-outside collapse, window-level corner
/// click-through, screen-change tracking, Reduce Motion support, and <= 30 Hz conditional
/// real-audio wave sampling for the SkyMic Mac island.
@MainActor
final class FloatingIslandController {
    static let horizontalRatioDefaultsKey = "do.claude.skymic.mac.islandHorizontalRatio"
    static let showIslandDefaultsKey = "do.claude.skymic.mac.showIsland"

    private let levelProvider: @Sendable () -> Float
    private let onRequestMute: @MainActor (ExplicitMuteRequest) -> Void
    private let onOpenMenuBar: @MainActor () -> Void
    private let defaults: UserDefaults
    private let screenProvider: @MainActor () -> NSScreen?
    private let waveScheduler: any IslandWaveScheduling

    let viewState: FloatingIslandViewState
    private(set) var panel: NonActivatingIslandPanel?
    private var hostingView: NonActivatingIslandHostingView<FloatingIslandView>?
    private(set) var isEnabled: Bool
    private(set) var horizontalRatio: Double

    private var waveEngine = IslandWaveEngine()
    private(set) var waveRedrawCount: UInt64 = 0
    private(set) var waveTickCount: UInt64 = 0
    /// counters verifying unchanged snapshots perform zero model assignments or layout/geometry passes.
    private(set) var modelAssignmentCount: UInt64 = 0
    private(set) var repositionMeasureCount: UInt64 = 0
    private(set) var frameApplyCount: UInt64 = 0

    private var dragStartMouseX: CGFloat?
    private var dragStartOriginX: CGFloat?

    private nonisolated(unsafe) var globalMouseMonitor: Any?
    private nonisolated(unsafe) var localMouseMonitor: Any?
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private var isShutDown: Bool = false
    private var isRepositioning: Bool = false

    init(
        levelProvider: @escaping @Sendable () -> Float,
        onRequestMute: @escaping @MainActor (ExplicitMuteRequest) -> Void,
        onOpenMenuBar: @escaping @MainActor () -> Void,
        defaults: UserDefaults = .standard,
        initialEnabled: Bool? = nil,
        screenProvider: @escaping @MainActor () -> NSScreen? = { FloatingIslandController.menuBarScreen() },
        waveScheduler: (any IslandWaveScheduling)? = nil
    ) {
        self.levelProvider = levelProvider
        self.onRequestMute = onRequestMute
        self.onOpenMenuBar = onOpenMenuBar
        self.defaults = defaults
        self.screenProvider = screenProvider
        self.waveScheduler = waveScheduler ?? DispatchIslandWaveScheduler()

        if let initialEnabled {
            self.isEnabled = initialEnabled
        } else if defaults.object(forKey: Self.showIslandDefaultsKey) != nil {
            self.isEnabled = defaults.bool(forKey: Self.showIslandDefaultsKey)
        } else {
            self.isEnabled = true
        }

        if defaults.object(forKey: Self.horizontalRatioDefaultsKey) != nil {
            let stored = defaults.double(forKey: Self.horizontalRatioDefaultsKey)
            self.horizontalRatio = min(max(stored.isFinite ? stored : IslandGeometryCalculator.defaultHorizontalRatio, 0.0), 1.0)
        } else {
            self.horizontalRatio = IslandGeometryCalculator.defaultHorizontalRatio
        }

        self.viewState = FloatingIslandViewState(
            model: IslandModel.from(MacReceiverModel()),
            isExpanded: false,
            waveBars: Array(repeating: 0.0, count: IslandWaveEngine.barCount),
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )

        installObservers()
    }

    deinit {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        let wsNC = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsNC.removeObserver(obs)
        }
    }

    // MARK: - Public API

    var isPanelVisible: Bool {
        panel?.isVisible == true
    }

    var isExpanded: Bool {
        viewState.isExpanded
    }

    var isWaveTickerRunning: Bool {
        waveScheduler.isRunning
    }

    var isWaveTickerLowRate: Bool {
        waveScheduler.isLowRate
    }

    func setEnabled(_ enabled: Bool) {
        guard !isShutDown else { return }
        let changed = (isEnabled != enabled)
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.showIslandDefaultsKey)
        if changed {
            reconcileVisibilityAndTimer(animated: false, repositionIfAlreadyVisible: false)
        }
    }

    func update(model receiverModel: MacReceiverModel) {
        guard !isShutDown else { return }
        let next = IslandModel.from(receiverModel)
        let prev = viewState.model
        let visualChanged = (prev != next)
        let shouldShow = isEnabled && next.isVisible

        // skip unchanged model assignments and geometry measurement completely.
        if !visualChanged {
            if isPanelVisible == shouldShow {
                reconcileWaveTimer(shouldShowPanel: shouldShow)
                return
            }
            reconcileVisibilityAndTimer(animated: false, repositionIfAlreadyVisible: false)
            return
        }

        viewState.model = next
        modelAssignmentCount &+= 1

        if !next.isVisible {
            if viewState.isExpanded {
                viewState.isExpanded = false
                removeOutsideClickMonitors()
            }
            reconcileVisibilityAndTimer(animated: false, repositionIfAlreadyVisible: false)
            return
        }

        let needsRepositionIfVisible = Self.hasLayoutAffectingChange(from: prev, to: next, isExpanded: viewState.isExpanded)
        reconcileVisibilityAndTimer(animated: false, repositionIfAlreadyVisible: needsRepositionIfVisible)
    }

    private static func hasLayoutAffectingChange(
        from prev: IslandModel,
        to next: IslandModel,
        isExpanded: Bool
    ) -> Bool {
        if prev.visualState != next.visualState { return true }
        guard isExpanded else { return false }
        return prev.deviceName != next.deviceName
            || prev.statusTitle != next.statusTitle
            || prev.statusBadge != next.statusBadge
            || prev.statusSubtitle != next.statusSubtitle
            || prev.isReplacementInProgress != next.isReplacementInProgress
            || prev.muteControl.errorMessage != next.muteControl.errorMessage
            || prev.muteControl.disabledReason != next.muteControl.disabledReason
            || prev.muteControl.canToggle != next.muteControl.canToggle
    }

    func setExpanded(_ expanded: Bool, animated: Bool = true) {
        guard !isShutDown else { return }
        guard viewState.model.isVisible && isEnabled else {
            viewState.isExpanded = false
            removeOutsideClickMonitors()
            return
        }
        guard viewState.isExpanded != expanded else { return }
        viewState.isExpanded = expanded
        viewState.pressedControl = .none
        if !expanded {
            viewState.hitRegions = IslandHitRegions()
        }
        hostingView?.hitCornerRadius = expanded
            ? IslandGeometryCalculator.largeCornerRadius
            : IslandGeometryCalculator.smallCornerRadius

        if expanded {
            installOutsideClickMonitors()
        } else {
            removeOutsideClickMonitors()
        }

        repositionPanel(animated: animated && !viewState.reduceMotion)
        if !animated {
            hostingView?.layoutSubtreeIfNeeded()
            hostingView?.updateRoundedLayerMask()
            panel?.layoutIfNeeded()
            panel?.displayIfNeeded()
        }
    }

    func toggleExpanded() {
        setExpanded(!viewState.isExpanded, animated: true)
    }

    func setHorizontalRatio(_ ratio: Double, persist: Bool = true) {
        guard !isShutDown else { return }
        let clamped = min(max(ratio.isFinite ? ratio : IslandGeometryCalculator.defaultHorizontalRatio, 0.0), 1.0)
        horizontalRatio = clamped
        if persist {
            defaults.set(clamped, forKey: Self.horizontalRatioDefaultsKey)
        }
        if isPanelVisible {
            repositionPanel(animated: false)
        }
    }

    func handleScreenParametersChanged() {
        guard !isShutDown, isPanelVisible else { return }
        repositionPanel(animated: false)
        panel?.orderFrontRegardless()
    }

    /// Invokes the explicit mute request path using either a press-time captured `ExplicitMuteRequest`
    /// or the currently displayed button's explicit target.
    func triggerMuteAction(_ explicitRequest: ExplicitMuteRequest? = nil) {
        guard !isShutDown else { return }
        if let explicitRequest {
            onRequestMute(explicitRequest)
            return
        }
        let ctrl = viewState.model.muteControl
        guard ctrl.canToggle, !ctrl.isPending else { return }
        onRequestMute(ctrl.explicitRequest)
    }

    /// Invokes the non-activating menu-bar popover open action path.
    func triggerOpenMenuBarAction() {
        guard !isShutDown else { return }
        setExpanded(false, animated: false)
        onOpenMenuBar()
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        stopWaveTimer()
        removeOutsideClickMonitors()
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        notificationObservers.removeAll()
        let wsNC = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsNC.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        panel?.orderOut(nil)
        panel?.contentView = nil
        hostingView = nil
        panel = nil
    }

    // MARK: - Screen Resolution

    /// Returns the screen containing the macOS menu bar (AppKit guarantees `screens[0]` / origin `(0, 0)`).
    static func menuBarScreen(from screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary
        }
        return screens.first ?? NSScreen.main
    }

    // MARK: - Panel Creation, Visibility & Positioning

    private func ensurePanelCreated() -> NonActivatingIslandPanel {
        if let panel {
            return panel
        }
        let callbacks = FloatingIslandCallbacks(
            onToggleExpanded: { [weak self] in self?.toggleExpanded() },
            onRequestMute: { [weak self] req in self?.triggerMuteAction(req) },
            onOpenMenuBar: { [weak self] in self?.triggerOpenMenuBarAction() },
            onDragBegan: { [weak self] in self?.handleDragBegan() },
            onDragMoved: { [weak self] in self?.handleDragMoved() },
            onDragEnded: { [weak self] in self?.handleDragEnded() }
        )
        let rootView = FloatingIslandView(
            viewState: viewState,
            callbacks: callbacks,
            handlesPointerEventsInHost: true
        )
        let hosting = NonActivatingIslandHostingView(rootView: rootView)
        hosting.viewState = viewState
        hosting.interactionCallbacks = callbacks
        hosting.hitCornerRadius = viewState.isExpanded
            ? IslandGeometryCalculator.largeCornerRadius
            : IslandGeometryCalculator.smallCornerRadius
        hosting.onLayoutSizeChanged = { [weak self] _ in
            guard let self, self.isPanelVisible, self.dragStartMouseX == nil, !self.isRepositioning else { return }
            self.repositionPanel(animated: false)
        }

        let initialSize = measuredTargetSize(for: hosting)
        let initialFrame = computeTargetFrame(for: initialSize)
        let panel = NonActivatingIslandPanel(contentRect: initialFrame)
        hosting.frame = NSRect(origin: .zero, size: initialFrame.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.updateRoundedLayerMask()
        panel.contentView = hosting

        self.hostingView = hosting
        self.panel = panel
        return panel
    }

    private func reconcileVisibilityAndTimer(animated: Bool, repositionIfAlreadyVisible: Bool) {
        let shouldShow = isEnabled && viewState.model.isVisible

        if shouldShow {
            let panel = ensurePanelCreated()
            let wasVisible = panel.isVisible
            if !wasVisible || repositionIfAlreadyVisible {
                repositionPanel(animated: animated)
            }
            if !wasVisible {
                panel.orderFrontRegardless()
            }
        } else {
            if let panel, panel.isVisible {
                panel.orderOut(nil)
            }
            removeOutsideClickMonitors()
            if viewState.isExpanded {
                viewState.isExpanded = false
            }
        }

        reconcileWaveTimer(shouldShowPanel: shouldShow)
    }

    private func measuredTargetSize(for hosting: NSHostingView<FloatingIslandView>) -> CGSize {
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        if viewState.isExpanded {
            let w = IslandGeometryCalculator.largeWidth
            let fallbackH = estimatedExpandedHeight(for: viewState.model)
            // When @Observable just flipped `isExpanded` synchronously, `fittingSize.height` may still
            // report the prior 32 pt small height until SwiftUI commits its next layout pass.
            let measuredH = (fitted.height.isFinite && fitted.height >= 100.0) ? fitted.height : fallbackH
            return CGSize(width: w, height: ceil(measuredH))
        } else {
            let fallbackW = estimatedCompactWidth(for: viewState.model)
            let measuredW = (fitted.width.isFinite && fitted.width >= 60.0 && fitted.width < 260.0) ? fitted.width : fallbackW
            return CGSize(width: ceil(measuredW), height: IslandGeometryCalculator.smallHeight)
        }
    }

    private func estimatedCompactWidth(for model: IslandModel) -> CGFloat {
        switch model.visualState {
        case .live:
            return 90.0
        case .muted:
            return 98.0
        case .muteUnknown:
            return 172.0
        case .paused:
            return 102.0
        case .reconnecting(isInitialConnect: true):
            return 124.0
        case .reconnecting(isInitialConnect: false):
            return 138.0
        case .outputProblem:
            return 118.0
        case .hidden:
            return 90.0
        }
    }

    private func estimatedExpandedHeight(for model: IslandModel) -> CGFloat {
        let hasNotice = model.muteControl.errorMessage != nil
            || (!model.muteControl.canToggle && model.muteControl.disabledReason != nil)
        if hasNotice {
            return 154.0
        }
        switch model.visualState {
        case .live(impaired: true), .muteUnknown, .paused, .reconnecting, .outputProblem:
            return model.statusSubtitle != nil ? 156.0 : 124.0
        case .live(impaired: false):
            return model.isReplacementInProgress ? 148.0 : 124.0
        case .muted, .hidden:
            return 124.0
        }
    }

    private func computeTargetFrame(for panelSize: CGSize) -> NSRect {
        guard let screen = screenProvider() else {
            return NSRect(origin: NSPoint(x: 400, y: 800), size: panelSize)
        }
        return IslandGeometryCalculator.panelFrame(
            panelSize: panelSize,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            horizontalRatio: horizontalRatio
        )
    }

    private func repositionPanel(animated: Bool) {
        guard !isRepositioning, let panel, let hosting = hostingView else { return }
        isRepositioning = true
        defer { isRepositioning = false }
        repositionMeasureCount &+= 1
        let targetSize = measuredTargetSize(for: hosting)
        let targetFrame = computeTargetFrame(for: targetSize)

        guard panel.frame != targetFrame else { return }
        frameApplyCount &+= 1

        if animated && !viewState.reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.hostingView?.updateRoundedLayerMask()
                    self?.panel?.invalidateShadow()
                }
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            hosting.updateRoundedLayerMask()
            panel.invalidateShadow()
        }
    }

    // MARK: - Top-Edge Horizontal Dragging

    private func handleDragBegan() {
        guard let panel else { return }
        dragStartMouseX = NSEvent.mouseLocation.x
        dragStartOriginX = panel.frame.origin.x
    }

    private func handleDragMoved() {
        guard let panel,
              let startMouseX = dragStartMouseX,
              let startOriginX = dragStartOriginX,
              let screen = screenProvider()
        else {
            return
        }
        let deltaX = NSEvent.mouseLocation.x - startMouseX
        let proposedX = startOriginX + deltaX
        let clampedX = IslandGeometryCalculator.clampedOriginX(
            proposedX,
            panelWidth: panel.frame.width,
            visibleFrame: screen.visibleFrame
        )
        let lockedY = panel.frame.origin.y
        panel.setFrameOrigin(NSPoint(x: clampedX, y: lockedY))
    }

    private func handleDragEnded() {
        defer {
            dragStartMouseX = nil
            dragStartOriginX = nil
        }
        guard let panel, let screen = screenProvider() else { return }
        let ratio = IslandGeometryCalculator.horizontalRatio(
            forOriginX: panel.frame.origin.x,
            panelWidth: panel.frame.width,
            visibleFrame: screen.visibleFrame
        )
        horizontalRatio = ratio
        defaults.set(ratio, forKey: Self.horizontalRatioDefaultsKey)
    }

    // MARK: - Click-Outside Collapse Monitors

    private func installOutsideClickMonitors() {
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.collapseIfClickOutsidePanel(mouseLocation: NSEvent.mouseLocation)
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self else { return event }
                if event.window !== self.panel {
                    self.setExpanded(false, animated: true)
                }
                return event
            }
        }
    }

    private func removeOutsideClickMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func collapseIfClickOutsidePanel(mouseLocation: NSPoint) {
        guard viewState.isExpanded, let panel else { return }
        if !panel.frame.contains(mouseLocation) {
            setExpanded(false, animated: true)
        }
    }

    // MARK: - <= 30 Hz Conditional Real-Audio Wave Timer

    private func reconcileWaveTimer(shouldShowPanel: Bool) {
        let shouldSample = shouldShowPanel && viewState.model.showsLiveWaves
        if !shouldSample {
            stopWaveTimer()
            let resetRes = waveEngine.reset()
            if resetRes.didChange {
                viewState.waveBars = resetRes.bars
                waveRedrawCount &+= 1
            }
            return
        }

        if !waveScheduler.isRunning {
            startWaveTimer(lowRate: false)
        }
    }

    private func startWaveTimer(lowRate: Bool) {
        waveScheduler.start(lowRate: lowRate) { [weak self] in
            self?.handleWaveTick()
        }
    }

    private func stopWaveTimer() {
        waveScheduler.stop()
    }

    private func handleWaveTick() {
        guard !isShutDown, isEnabled, isPanelVisible, viewState.model.showsLiveWaves else {
            stopWaveTimer()
            return
        }
        waveTickCount &+= 1

        let dbfs = levelProvider()
        let result = waveEngine.ingest(dbfs: dbfs, active: true)
        if result.didChange {
            viewState.waveBars = result.bars
            waveRedrawCount &+= 1
        }

        // Back off to a 10 Hz atomic silence poll while completely flat, and snap back to 30 Hz
        // immediately on the first non-silent sample so silence causes zero redraws and near-zero CPU.
        if result.isSilent && waveEngine.consecutiveSilentTicks >= 8 {
            if !waveScheduler.isLowRate {
                startWaveTimer(lowRate: true)
            }
        } else if !result.isSilent && waveScheduler.isLowRate {
            startWaveTimer(lowRate: false)
        }
    }

    // MARK: - System Observers (Screen Changes, Spaces, Reduce Motion)

    private func installObservers() {
        let nc = NotificationCenter.default
        notificationObservers.append(
            nc.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleScreenParametersChanged()
                }
            }
        )

        let wsNC = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsNC.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleScreenParametersChanged()
                }
            }
        )
        workspaceObservers.append(
            wsNC.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.viewState.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                }
            }
        )
    }
}
