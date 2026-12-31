// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@MainActor
private final class FakeUninstallAlertPresenter: MacUninstallAlertPresenting {
    var nextChoice: MacUninstallConfirmationChoice = .cancel
    var onPresentConfirmation: (@MainActor () -> Void)?
    private(set) var confirmationCount: Int = 0
    private(set) var presentedErrors: [(title: String, message: String)] = []

    func presentConfirmation() -> MacUninstallConfirmationChoice {
        confirmationCount += 1
        onPresentConfirmation?()
        return nextChoice
    }

    func presentError(title: String, message: String) {
        presentedErrors.append((title: title, message: message))
    }
}

@MainActor
private final class FakeUninstallPackageOpener: MacUninstallPackageOpening {
    var nextResult: Result<Void, Error> = .success(())
    var onOpen: (@MainActor (URL) -> Void)?
    private(set) var openedURLs: [URL] = []

    func openPackageWithInstaller(
        at url: URL,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        openedURLs.append(url)
        onOpen?(url)
        completion(nextResult)
    }
}

final class MacUninstallerTests: XCTestCase {
    private func makeTempDirectory(label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-uninst-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDirectory(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - 1. Menu item hidden without package and shown with it (Mac menu bar + island menu)

    @MainActor
    func testUninstallMenuItemHiddenWithoutPackageAndShownWithPackageInBothMenus() throws {
        // Plain Xcode/test bundle must not ship an embedded uninstaller package.
        XCTAssertNil(MacUninstallerController.bundledPackageURL(in: .main))

        let root = try makeTempDirectory(label: "visibility")
        defer { removeTempDirectory(root) }
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let alertPresenter = FakeUninstallAlertPresenter()
        let packageOpener = FakeUninstallPackageOpener()
        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: root,
            alertPresenter: alertPresenter,
            packageOpener: packageOpener
        )

        // 1. Without package: hidden in both Mac menu bar popover and island's owned menu popover.
        XCTAssertFalse(controller.isUninstallerAvailable)
        let actionWhenMissing = MacAppComposer.makeUninstallAction(controller: controller)
        XCTAssertNil(actionWhenMissing)

        let actionsWithout = MacReceiverActions(
            onOpenDiagnostics: {},
            onOpenAbout: {},
            onUninstall: actionWhenMissing,
            onQuit: {}
        )
        let popoverWithout = MenuBarPopoverView(model: ReceiverStateCatalog.receivingLive, actions: actionsWithout)
        XCTAssertFalse(popoverWithout.showsUninstallMenuItem)
        XCTAssertEqual(
            popoverWithout.footerMenuItems.map(\.title),
            ["Diagnostics…", "About SkyMic…", "Quit SkyMic"]
        )

        let hostingWithout = NSHostingView(rootView: popoverWithout)
        hostingWithout.frame = NSRect(x: 0, y: 0, width: 332, height: 600)
        hostingWithout.layoutSubtreeIfNeeded()
        let heightWithout = hostingWithout.fittingSize.height

        let islandMenu = NonActivatingMenuPopoverController()
        defer { islandMenu.shutdown() }
        XCTAssertTrue(islandMenu.open(model: ReceiverStateCatalog.receivingLive, actions: actionsWithout))
        let islandMenuWithoutView = try XCTUnwrap(islandMenu.panel?.contentView)
        islandMenuWithoutView.layoutSubtreeIfNeeded()
        let islandHeightWithout = islandMenuWithoutView.fittingSize.height
        XCTAssertEqual(
            islandMenu.displayedFooterMenuItems.map(\.title),
            ["Diagnostics…", "About SkyMic…", "Quit SkyMic"],
            "Island menu must hide 'Uninstall SkyMic…' when package is absent"
        )

        // 2. Non-regular / empty files at the package path must also stay hidden.
        let pkgURL = resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        try Data().write(to: pkgURL)
        XCTAssertFalse(controller.isUninstallerAvailable, "Empty 0-byte file must not enable Uninstall")
        try FileManager.default.removeItem(at: pkgURL)

        let externalTarget = root.appendingPathComponent("outside.pkg")
        try Data("not-bundled".utf8).write(to: externalTarget)
        try FileManager.default.createSymbolicLink(at: pkgURL, withDestinationURL: externalTarget)
        XCTAssertFalse(controller.isUninstallerAvailable, "Symlink at bundle package path must not enable Uninstall")
        try FileManager.default.removeItem(at: pkgURL)

        // 3. With a valid regular package file: shown in both Mac menu bar menu and island's menu, near Quit.
        try Data("xar-fake-uninstaller-pkg".utf8).write(to: pkgURL)
        XCTAssertTrue(controller.isUninstallerAvailable)
        let actionWhenPresent = MacAppComposer.makeUninstallAction(
            controller: controller,
            beforePresenting: { islandMenu.close() },
            schedule: { block in block() }
        )
        XCTAssertNotNil(actionWhenPresent)

        let actionsWith = MacReceiverActions(
            onOpenDiagnostics: {},
            onOpenAbout: {},
            onUninstall: actionWhenPresent,
            onQuit: {}
        )
        let popoverWith = MenuBarPopoverView(model: ReceiverStateCatalog.receivingLive, actions: actionsWith)
        XCTAssertTrue(popoverWith.showsUninstallMenuItem)
        XCTAssertEqual(
            popoverWith.footerMenuItems.map(\.title),
            ["Diagnostics…", "About SkyMic…", "Uninstall SkyMic…", "Quit SkyMic"]
        )

        let hostingWith = NSHostingView(rootView: popoverWith)
        hostingWith.frame = NSRect(x: 0, y: 0, width: 332, height: 640)
        hostingWith.layoutSubtreeIfNeeded()
        let heightWith = hostingWith.fittingSize.height
        XCTAssertGreaterThan(heightWith, heightWithout + 12.0, "Adding Uninstall row must increase menu height")

        islandMenu.update(model: ReceiverStateCatalog.receivingLive, actions: actionsWith)
        let islandMenuWithView = try XCTUnwrap(islandMenu.panel?.contentView)
        islandMenuWithView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(islandMenuWithView.fittingSize.height, islandHeightWithout + 12.0)
        XCTAssertEqual(
            islandMenu.displayedFooterMenuItems.map(\.title),
            ["Diagnostics…", "About SkyMic…", "Uninstall SkyMic…", "Quit SkyMic"],
            "Island menu must show 'Uninstall SkyMic…' near Quit when package is present"
        )

        // Clicking Uninstall from the island menu closes the non-activating menu panel before confirming.
        XCTAssertTrue(islandMenu.isVisible)
        let uninstallItem = try XCTUnwrap(
            islandMenu.displayedFooterMenuItems.first(where: { $0.title == MacUninstallerCopy.menuItemTitle })
        )
        uninstallItem.action()
        XCTAssertFalse(islandMenu.isVisible, "Clicking Uninstall from island menu must close island menu first")
        XCTAssertEqual(alertPresenter.confirmationCount, 1)
        XCTAssertTrue(packageOpener.openedURLs.isEmpty)
    }

    // MARK: - 2. Confirmation dialog copy and safe Cancel default

    @MainActor
    func testConfirmationAlertCopyAndSafeCancelDefault() {
        let alert = AppKitUninstallAlertPresenter.makeConfirmationAlert()
        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.messageText, "Uninstall SkyMic?")
        XCTAssertEqual(
            alert.informativeText,
            "This removes the SkyMic app and its audio driver. macOS asks for your password. Sound stops for a few seconds."
        )
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Uninstall"])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r", "Cancel must be the safe Return default button")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "", "Uninstall must never trigger on Return")
        XCTAssertTrue(alert.buttons[1].hasDestructiveAction, "Uninstall button should carry destructive styling")
    }

    // MARK: - 3. Cancel does nothing

    @MainActor
    func testCancelDoesNothing() throws {
        let root = try makeTempDirectory(label: "cancel")
        defer { removeTempDirectory(root) }
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        let tempRoot = root.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let pkgURL = resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        try Data("xar-payload".utf8).write(to: pkgURL)

        let alertPresenter = FakeUninstallAlertPresenter()
        alertPresenter.nextChoice = .cancel
        let packageOpener = FakeUninstallPackageOpener()

        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: tempRoot,
            alertPresenter: alertPresenter,
            packageOpener: packageOpener
        )

        var completed = false
        controller.requestUninstall {
            completed = true
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(alertPresenter.confirmationCount, 1)
        XCTAssertTrue(alertPresenter.presentedErrors.isEmpty)
        XCTAssertTrue(packageOpener.openedURLs.isEmpty, "Cancel must never open anything")
        let tempItems = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertTrue(tempItems.isEmpty, "Cancel must not copy or create any temp folder; found \(tempItems)")
        XCTAssertFalse(controller.isInProgress)
    }

    // MARK: - 4. Confirm copies to private 0700 folder then opens the copy (never bundle, never real Installer)

    @MainActor
    func testConfirmCopiesToPrivate0700TempFolderThenOpensCopy() throws {
        let root = try makeTempDirectory(label: "confirm")
        defer { removeTempDirectory(root) }
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        let tempRoot = root.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // Multi-chunk (>64 KiB) deterministic payload to exercise the full read/write copy loop.
        var payloadBytes = [UInt8]()
        payloadBytes.reserveCapacity(96 * 1024)
        for i in 0..<(96 * 1024) {
            payloadBytes.append(UInt8((i * 31 + 7) & 0xFF))
        }
        let payload = Data(payloadBytes)
        let pkgURL = resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        try payload.write(to: pkgURL)

        var eventOrder: [String] = []
        let alertPresenter = FakeUninstallAlertPresenter()
        alertPresenter.nextChoice = .uninstall
        alertPresenter.onPresentConfirmation = {
            eventOrder.append("confirm")
        }

        let packageOpener = FakeUninstallPackageOpener()
        var openedDataWhileSourceDeleted: Data?
        var folderModeAtOpen: mode_t = 0
        var folderOwnerAtOpen: uid_t = 0
        var fileModeAtOpen: mode_t = 0

        packageOpener.onOpen = { openedURL in
            eventOrder.append("open")
            var dirStat = stat()
            if lstat(openedURL.deletingLastPathComponent().path, &dirStat) == 0 {
                folderModeAtOpen = dirStat.st_mode & 0o777
                folderOwnerAtOpen = dirStat.st_uid
            }
            var fileStat = stat()
            if lstat(openedURL.path, &fileStat) == 0 {
                fileModeAtOpen = fileStat.st_mode & 0o777
            }
            // Simulate the uninstaller removing SkyMic.app while Installer still reads the temp copy.
            try? FileManager.default.removeItem(at: pkgURL)
            openedDataWhileSourceDeleted = try? Data(contentsOf: openedURL)
        }

        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: tempRoot,
            alertPresenter: alertPresenter,
            packageOpener: packageOpener,
            packageCopier: { source, destRoot in
                eventOrder.append("copy")
                return try MacUninstallerController.copyPackageToPrivateTempDirectory(
                    from: source,
                    inside: destRoot
                )
            }
        )

        var completed = false
        controller.requestUninstall {
            completed = true
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(eventOrder, ["confirm", "copy", "open"], "Must confirm, finish copy, then open copy")
        XCTAssertEqual(alertPresenter.confirmationCount, 1)
        XCTAssertTrue(alertPresenter.presentedErrors.isEmpty)
        XCTAssertEqual(packageOpener.openedURLs.count, 1)

        let openedURL = try XCTUnwrap(packageOpener.openedURLs.first)
        XCTAssertNotEqual(
            openedURL.standardizedFileURL,
            pkgURL.standardizedFileURL,
            "Must NEVER open the package from inside the app bundle"
        )
        XCTAssertEqual(openedURL.lastPathComponent, MacUninstallerController.bundledPackageFilename)
        let privateFolder = openedURL.deletingLastPathComponent()
        XCTAssertEqual(
            privateFolder.deletingLastPathComponent().standardizedFileURL,
            tempRoot.standardizedFileURL,
            "Copy must live inside a new folder in the user's temporary directory"
        )
        XCTAssertEqual(folderModeAtOpen, 0o700, "Private temporary folder must have mode 0700")
        XCTAssertEqual(folderOwnerAtOpen, getuid(), "Private temporary folder must be owned by current user")
        XCTAssertEqual(fileModeAtOpen, 0o600, "Copied package inside private folder must have mode 0600")
        XCTAssertEqual(
            openedDataWhileSourceDeleted,
            payload,
            "Copied package must remain complete and byte-identical even after original bundle package is deleted"
        )
        XCTAssertFalse(controller.isInProgress)

        // Restore source and confirm a second run creates a fresh private folder (never reuses old one).
        try payload.write(to: pkgURL)
        packageOpener.onOpen = nil
        controller.requestUninstall()
        XCTAssertEqual(packageOpener.openedURLs.count, 2)
        XCTAssertNotEqual(
            packageOpener.openedURLs[0].deletingLastPathComponent().standardizedFileURL,
            packageOpener.openedURLs[1].deletingLastPathComponent().standardizedFileURL,
            "Each uninstall run must create a new private temporary folder"
        )
    }

    // MARK: - 5. Copy failure shows short error with reason and opens nothing

    @MainActor
    func testCopyFailureShowsErrorWithReasonAndOpensNothing() throws {
        let root = try makeTempDirectory(label: "copyfail")
        defer { removeTempDirectory(root) }
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        let pkgURL = resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        try Data("xar-payload".utf8).write(to: pkgURL)

        // Nonexistent temp root causes real POSIX mkdir to fail with ENOENT.
        let missingTempRoot = root.appendingPathComponent("does-not-exist", isDirectory: true)

        let alertPresenter = FakeUninstallAlertPresenter()
        alertPresenter.nextChoice = .uninstall
        let packageOpener = FakeUninstallPackageOpener()

        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: missingTempRoot,
            alertPresenter: alertPresenter,
            packageOpener: packageOpener
        )

        var completed = false
        controller.requestUninstall {
            completed = true
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(alertPresenter.confirmationCount, 1)
        XCTAssertTrue(packageOpener.openedURLs.isEmpty, "Copy failure must NEVER call opener")
        XCTAssertEqual(alertPresenter.presentedErrors.count, 1)
        let presented = try XCTUnwrap(alertPresenter.presentedErrors.first)
        XCTAssertEqual(presented.title, MacUninstallerCopy.errorTitle)
        XCTAssertTrue(
            presented.message.contains("No such file or directory"),
            "Error alert must include failure reason; got: \(presented.message)"
        )
        XCTAssertFalse(controller.isInProgress)

        // Also test bundled package disappearing right after user clicks Uninstall.
        let validTempRoot = root.appendingPathComponent("ValidTemp", isDirectory: true)
        try FileManager.default.createDirectory(at: validTempRoot, withIntermediateDirectories: true)
        let disappearingPresenter = FakeUninstallAlertPresenter()
        disappearingPresenter.nextChoice = .uninstall
        disappearingPresenter.onPresentConfirmation = {
            try? FileManager.default.removeItem(at: pkgURL)
        }
        let disappearingOpener = FakeUninstallPackageOpener()
        let controller2 = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: validTempRoot,
            alertPresenter: disappearingPresenter,
            packageOpener: disappearingOpener
        )
        controller2.requestUninstall()
        XCTAssertTrue(disappearingOpener.openedURLs.isEmpty)
        XCTAssertEqual(disappearingPresenter.presentedErrors.count, 1)
        XCTAssertTrue(
            disappearingPresenter.presentedErrors[0].message.contains("missing"),
            "Missing package after confirmation must show clear error"
        )
    }

    // MARK: - 6. Opener failure shows short error with reason and cleans up temporary copy

    @MainActor
    func testOpenFailureShowsErrorWithReasonAndCleansUpTempCopy() throws {
        let root = try makeTempDirectory(label: "openfail")
        defer { removeTempDirectory(root) }
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        let tempRoot = root.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let pkgURL = resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        try Data("xar-payload".utf8).write(to: pkgURL)

        let alertPresenter = FakeUninstallAlertPresenter()
        alertPresenter.nextChoice = .uninstall
        let packageOpener = FakeUninstallPackageOpener()
        packageOpener.nextResult = .failure(
            NSError(
                domain: "SkyMicTest",
                code: 99,
                userInfo: [NSLocalizedDescriptionKey: "Installer is unavailable"]
            )
        )

        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            temporaryDirectoryURL: tempRoot,
            alertPresenter: alertPresenter,
            packageOpener: packageOpener
        )

        var completed = false
        controller.requestUninstall {
            completed = true
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(packageOpener.openedURLs.count, 1)
        XCTAssertEqual(alertPresenter.presentedErrors.count, 1)
        XCTAssertEqual(alertPresenter.presentedErrors[0].title, MacUninstallerCopy.errorTitle)
        XCTAssertTrue(
            alertPresenter.presentedErrors[0].message.contains("Installer is unavailable"),
            "Open failure must surface the reason; got: \(alertPresenter.presentedErrors[0].message)"
        )
        let leftover = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertTrue(leftover.isEmpty, "Unused temp copy should be cleaned up on open failure; found \(leftover)")
        XCTAssertFalse(controller.isInProgress)
    }

    // MARK: - 6. An open dialog must not freeze the mute state or the island's mute button

    @MainActor
    func testMainQueueKeepsRunningWhileConfirmationDialogIsOpen() throws {
        let resourcesDir = try makeTempDirectory(label: "modal-res")
        defer { removeTempDirectory(resourcesDir) }
        try Data([1]).write(
            to: resourcesDir.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        )
        let presenter = FakeUninstallAlertPresenter()
        let controller = MacUninstallerController(
            packageURLProvider: {
                MacUninstallerController.validatedRegularPackageURL(inResourceDirectory: resourcesDir)
            },
            alertPresenter: presenter,
            packageOpener: FakeUninstallPackageOpener()
        )
        var stateUpdateRan = false
        var stateUpdateRanWhileOpen = false
        let closed = expectation(description: "dialog closed")
        presenter.onPresentConfirmation = {
            DispatchQueue.main.async { stateUpdateRan = true }
            // Stands in for NSAlert.runModal(): a nested run loop on the main thread.
            let limit = Date().addingTimeInterval(2)
            while !stateUpdateRan, Date() < limit {
                RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05))
            }
            stateUpdateRanWhileOpen = stateUpdateRan
            closed.fulfill()
        }
        let action = try XCTUnwrap(MacAppComposer.makeUninstallAction(controller: controller))
        action()
        wait(for: [closed], timeout: 10)
        XCTAssertTrue(stateUpdateRanWhileOpen, "Mute state updates must reach the island while the dialog is open")
    }

    @MainActor
    func testIslandPanelStaysClickableWhileDialogIsOpen() {
        let panel = NonActivatingIslandPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertTrue(panel.worksWhenModal)
    }

    // MARK: - 7. Only the installed copy offers uninstall

    @MainActor
    func testCopyOutsideApplicationsOffersNoUninstall() throws {
        let root = try makeTempDirectory(label: "copy")
        defer { removeTempDirectory(root) }
        let app = root.appendingPathComponent("SkyMic.app", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data([1]).write(
            to: resources.appendingPathComponent(MacUninstallerController.bundledPackageFilename)
        )
        let info: [String: Any] = ["CFBundleIdentifier": "test.skymic.copy", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))

        XCTAssertNil(MacUninstallerController.bundledPackageURL(in: bundle))
        XCTAssertNotNil(MacUninstallerController.bundledPackageURL(in: bundle, installedAppPath: app.path))
    }
}
