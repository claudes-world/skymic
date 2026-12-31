// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Darwin
import Foundation

/// User choice from the in-app uninstall confirmation dialog.
enum MacUninstallConfirmationChoice: Equatable, Sendable {
    case uninstall
    case cancel
}

/// Errors produced while preparing or opening the bundled uninstaller package.
enum MacUninstallError: LocalizedError, Equatable, Sendable {
    case missingBundledPackage
    case copyFailed(reason: String)
    case openFailed(reason: String)

    var errorDescription: String? {
        switch self {
        case .missingBundledPackage:
            return "The uninstaller package is missing from the SkyMic app bundle."
        case .copyFailed(let reason):
            return "Could not prepare the uninstaller package: \(reason)"
        case .openFailed(let reason):
            return "Could not open Installer: \(reason)"
        }
    }
}

/// Runs `block` from the main run loop, not from a main dispatch queue block. A modal dialog that
/// starts inside a main-queue block holds that queue until it closes, so the island would keep showing
/// an old mute state. From the run loop, the queue is still served while the dialog is open.
func performOnMainRunLoop(_ block: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.default]) {
        MainActor.assumeIsolated { block() }
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Injectable presentation seam for the confirmation and error dialogs.
@MainActor
protocol MacUninstallAlertPresenting: AnyObject {
    func presentConfirmation() -> MacUninstallConfirmationChoice
    func presentError(title: String, message: String)
}

/// Production AppKit alert presenter. The island never activates SkyMic; this is the one exception:
/// it activates SkyMic solely to show the modal confirmation
/// or error dialog so a user starting from the non-activating island menu can answer it.
@MainActor
final class AppKitUninstallAlertPresenter: MacUninstallAlertPresenting {
    private let activateApp: @MainActor () -> Void

    init(
        activateApp: @escaping @MainActor () -> Void = {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    ) {
        self.activateApp = activateApp
    }

    static func makeConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = MacUninstallerCopy.confirmTitle
        alert.informativeText = MacUninstallerCopy.confirmMessage
        // Cancel is added first as the safe default (Return) button; Uninstall is marked destructive
        // with no Return key equivalent so accidental Return never starts uninstallation.
        let cancelButton = alert.addButton(withTitle: MacUninstallerCopy.confirmCancelButton)
        cancelButton.keyEquivalent = "\r"
        let uninstallButton = alert.addButton(withTitle: MacUninstallerCopy.confirmUninstallButton)
        uninstallButton.keyEquivalent = ""
        uninstallButton.hasDestructiveAction = true
        return alert
    }

    static func makeErrorAlert(title: String, message: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        return alert
    }

    func presentConfirmation() -> MacUninstallConfirmationChoice {
        activateApp()
        let alert = Self.makeConfirmationAlert()
        return alert.runModal() == .alertSecondButtonReturn ? .uninstall : .cancel
    }

    func presentError(title: String, message: String) {
        activateApp()
        let alert = Self.makeErrorAlert(title: title, message: message)
        _ = alert.runModal()
    }
}

/// Injectable opener seam so unit tests never launch macOS Installer.
@MainActor
protocol MacUninstallPackageOpening: AnyObject {
    func openPackageWithInstaller(
        at url: URL,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    )
}

/// Production opener that launches the copied `.pkg` directly in macOS Installer
/// (`/System/Library/CoreServices/Installer.app`) without any shell fallback or helper.
@MainActor
final class WorkspaceInstallerPackageOpener: MacUninstallPackageOpening {
    static let installerBundleIdentifier = "com.apple.installer"
    static let fallbackInstallerURL = URL(
        fileURLWithPath: "/System/Library/CoreServices/Installer.app",
        isDirectory: true
    )

    func openPackageWithInstaller(
        at url: URL,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        let installerURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: Self.installerBundleIdentifier
        ) ?? Self.fallbackInstallerURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: installerURL,
            configuration: configuration
        ) { _, error in
            performOnMainRunLoop {
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }
}

/// Coordinates in-app macOS uninstallation using the bundled `SkyMic-Uninstaller.pkg`.
/// Copies the package out of `SkyMic.app/Contents/Resources/` into a new private `0700` folder
/// in the user's temporary directory before opening the copy in Installer, so the uninstaller
/// can remove `/Applications/SkyMic.app` while Installer is still reading the package.
@MainActor
final class MacUninstallerController {
    nonisolated static let bundledPackageFilename = "SkyMic-Uninstaller.pkg"
    nonisolated static let tempFolderPrefix = "SkyMic-Uninstaller-"

    typealias PackageCopier = @MainActor (_ sourceURL: URL, _ temporaryRoot: URL) throws -> URL

    private let packageURLProvider: @Sendable () -> URL?
    private let temporaryDirectoryURL: URL
    private let alertPresenter: any MacUninstallAlertPresenting
    private let packageOpener: any MacUninstallPackageOpening
    private let packageCopier: PackageCopier

    private(set) var isInProgress: Bool = false

    init(
        packageURLProvider: @escaping @Sendable () -> URL? = {
            MacUninstallerController.bundledPackageURL(in: .main)
        },
        temporaryDirectoryURL: URL = FileManager.default.temporaryDirectory,
        alertPresenter: (any MacUninstallAlertPresenting)? = nil,
        packageOpener: (any MacUninstallPackageOpening)? = nil,
        packageCopier: PackageCopier? = nil
    ) {
        self.packageURLProvider = packageURLProvider
        self.temporaryDirectoryURL = temporaryDirectoryURL
        self.alertPresenter = alertPresenter ?? AppKitUninstallAlertPresenter()
        self.packageOpener = packageOpener ?? WorkspaceInstallerPackageOpener()
        self.packageCopier = packageCopier ?? { source, tempRoot in
            try MacUninstallerController.copyPackageToPrivateTempDirectory(
                from: source,
                inside: tempRoot
            )
        }
    }

    var bundledPackageURL: URL? {
        packageURLProvider()
    }

    var isUninstallerAvailable: Bool {
        bundledPackageURL != nil
    }

    /// The only copy the uninstaller stops and removes (`skymic-pkg-helper.c`).
    nonisolated static let installedAppPath = "/Applications/SkyMic.app"

    /// Locates and validates `Contents/Resources/SkyMic-Uninstaller.pkg` inside the given bundle.
    /// A copy that runs from another folder gets no uninstall item: the uninstaller would remove the
    /// installed app and leave this copy running without its driver.
    nonisolated static func bundledPackageURL(
        in bundle: Bundle = .main,
        installedAppPath: String = MacUninstallerController.installedAppPath
    ) -> URL? {
        guard bundle.bundleURL.resolvingSymlinksInPath().path
            == URL(fileURLWithPath: installedAppPath).resolvingSymlinksInPath().path,
            let resourceURL = bundle.resourceURL
        else { return nil }
        return validatedRegularPackageURL(inResourceDirectory: resourceURL)
    }

    /// Validates that `SkyMic-Uninstaller.pkg` inside `resourcesURL` is an existing, non-empty
    /// regular file (rejecting symlinks, directories, and empty files).
    nonisolated static func validatedRegularPackageURL(inResourceDirectory resourcesURL: URL) -> URL? {
        let candidate = resourcesURL.appendingPathComponent(bundledPackageFilename, isDirectory: false)
        var st = stat()
        guard lstat(candidate.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else { return nil }
        return candidate
    }

    /// Copies `sourceURL` to a freshly created private `0700` directory inside `temporaryRoot`.
    /// Never follows a symlink at the source or destination path, and cleans up the partial file
    /// and folder if anything fails before returning.
    nonisolated static func copyPackageToPrivateTempDirectory(
        from sourceURL: URL,
        inside temporaryRoot: URL
    ) throws -> URL {
        let srcFD = open(sourceURL.path, O_RDONLY | O_NOFOLLOW)
        guard srcFD >= 0 else {
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(errno))
        }
        defer { close(srcFD) }

        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0 else {
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(errno))
        }
        guard (srcStat.st_mode & S_IFMT) == S_IFREG, srcStat.st_size > 0 else {
            throw MacUninstallError.copyFailed(reason: "Bundled uninstaller is not a regular file.")
        }

        let folderName = "\(tempFolderPrefix)\(UUID().uuidString)"
        let folderURL = temporaryRoot.appendingPathComponent(folderName, isDirectory: true)
        guard mkdir(folderURL.path, S_IRWXU) == 0 else {
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(errno))
        }

        let dirFD = open(folderURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            let err = errno
            _ = rmdir(folderURL.path)
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(err))
        }
        defer { close(dirFD) }

        guard fchmod(dirFD, S_IRWXU) == 0 else {
            let err = errno
            _ = rmdir(folderURL.path)
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(err))
        }

        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == getuid(),
              (dirStat.st_mode & 0o777) == S_IRWXU
        else {
            _ = rmdir(folderURL.path)
            throw MacUninstallError.copyFailed(reason: "Could not verify private temporary directory permissions.")
        }

        let destinationURL = folderURL.appendingPathComponent(bundledPackageFilename, isDirectory: false)
        let dstFD = open(
            destinationURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard dstFD >= 0 else {
            let err = errno
            _ = rmdir(folderURL.path)
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(err))
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copyError: Int32?

        readLoop: while true {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                while true {
                    let n = read(srcFD, base, rawBuf.count)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if bytesRead == 0 {
                break
            }
            if bytesRead < 0 {
                copyError = errno
                break
            }
            var offset = 0
            while offset < bytesRead {
                let written: Int = buffer.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress?.advanced(by: offset) else { return -1 }
                    while true {
                        let n = write(dstFD, base, bytesRead - offset)
                        if n < 0 && errno == EINTR { continue }
                        return n
                    }
                }
                if written <= 0 {
                    copyError = (written < 0) ? errno : EIO
                    break readLoop
                }
                offset += written
            }
        }

        let closeRC = close(dstFD)
        if copyError == nil && closeRC != 0 {
            copyError = errno
        }
        if let err = copyError {
            _ = unlink(destinationURL.path)
            _ = rmdir(folderURL.path)
            throw MacUninstallError.copyFailed(reason: posixErrorMessage(err))
        }

        return destinationURL
    }

    /// Removes a single copied package and its private `SkyMic-Uninstaller-*` folder when opening fails.
    nonisolated static func cleanupCopiedPackage(at copiedURL: URL) {
        let folderURL = copiedURL.deletingLastPathComponent()
        guard copiedURL.lastPathComponent == bundledPackageFilename,
              folderURL.lastPathComponent.hasPrefix(tempFolderPrefix)
        else {
            return
        }
        _ = unlink(copiedURL.path)
        _ = rmdir(folderURL.path)
    }

    /// Runs the full confirmation -> private-copy -> open-with-Installer flow.
    /// SkyMic stays running; the uninstaller itself stops SkyMic if the user proceeds in Installer.
    func requestUninstall(onCompleted: (@MainActor () -> Void)? = nil) {
        guard !isInProgress else { return }
        guard isUninstallerAvailable else {
            onCompleted?()
            return
        }

        isInProgress = true
        let choice = alertPresenter.presentConfirmation()
        guard choice == .uninstall else {
            isInProgress = false
            onCompleted?()
            return
        }

        guard let sourceURL = packageURLProvider() else {
            isInProgress = false
            alertPresenter.presentError(
                title: MacUninstallerCopy.errorTitle,
                message: MacUninstallError.missingBundledPackage.localizedDescription
            )
            onCompleted?()
            return
        }

        let copiedURL: URL
        do {
            copiedURL = try packageCopier(sourceURL, temporaryDirectoryURL)
        } catch {
            isInProgress = false
            alertPresenter.presentError(
                title: MacUninstallerCopy.errorTitle,
                message: error.localizedDescription
            )
            onCompleted?()
            return
        }

        packageOpener.openPackageWithInstaller(at: copiedURL) { [weak self] result in
            guard let self else { return }
            self.isInProgress = false
            if case .failure(let error) = result {
                Self.cleanupCopiedPackage(at: copiedURL)
                self.alertPresenter.presentError(
                    title: MacUninstallerCopy.errorTitle,
                    message: MacUninstallError.openFailed(reason: error.localizedDescription).localizedDescription
                )
            }
            onCompleted?()
        }
    }

    private nonisolated static func posixErrorMessage(_ code: Int32) -> String {
        if let cString = strerror(code) {
            return String(cString: cString)
        }
        return "POSIX error \(code)"
    }
}
