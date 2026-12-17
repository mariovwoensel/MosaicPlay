import AppKit
import Foundation

@MainActor
enum MoveToApplicationsHelper {
    nonisolated static let suppressKey = "MosaicPlaySuppressMoveToApplications"

    struct Decision: Sendable {
        let shouldPrompt: Bool
        let isInApplications: Bool
        let isTranslocated: Bool
        let isDevWorkspace: Bool
    }

    /// Evaluates whether the app bundle at `bundlePath` should prompt the user to move to Applications.
    static func evaluate(bundlePath: String, suppressed: Bool? = nil) -> Decision {
        let isSuppressed = suppressed ?? UserDefaults.standard.bool(forKey: suppressKey)
        let normalized = (bundlePath as NSString).standardizingPath
        let homeApps = (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        let inSystemApps = normalized.hasPrefix("/Applications/")
        let inUserApps = normalized.hasPrefix(homeApps + "/")
        let isInApps = inSystemApps || inUserApps

        let isTranslocated = normalized.contains("/AppTranslocation/")

        let parentDir = (normalized as NSString).deletingLastPathComponent
        let fm = FileManager.default
        let isDevWorkspace =
            fm.fileExists(atPath: (parentDir as NSString).appendingPathComponent("Sources/main.swift")) &&
            fm.fileExists(atPath: (parentDir as NSString).appendingPathComponent("scripts/build.sh"))

        let shouldPrompt = !isInApps && !isSuppressed && normalized.hasSuffix(".app")
        return Decision(
            shouldPrompt: shouldPrompt,
            isInApplications: isInApps,
            isTranslocated: isTranslocated,
            isDevWorkspace: isDevWorkspace
        )
    }

    /// Resolves the target Applications directory (`/Applications` if writable, otherwise `~/Applications`).
    static func preferredApplicationsDirectory() -> URL {
        let fm = FileManager.default
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if fm.isWritableFile(atPath: systemApps.path) {
            return systemApps
        }
        let userApps = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Applications", isDirectory: true)
        try? fm.createDirectory(at: userApps, withIntermediateDirectories: true)
        return userApps
    }

    /// Always installs under the canonical `MosaicPlay.app` bundle name (even if unzipped as `MosaicPlay 2.app`).
    static func destinationURL(in targetDir: URL) -> URL {
        targetDir.appendingPathComponent("\(AppConstants.appName).app", isDirectory: true)
    }

    /// Prompts the user to move the app into Applications if launched from outside `/Applications` or `~/Applications`.
    /// Returns `true` if the app was moved and a relaunch was initiated (caller should defer normal startup unless `onRelaunchFailed` fires).
    @discardableResult
    static func promptAndMoveIfNeeded(
        appIcon: NSImage?,
        startupPaths: [String] = [],
        onRelaunchFailed: (@MainActor () -> Void)? = nil
    ) -> Bool {
        let bundleURL = Bundle.main.bundleURL
        let decision = evaluate(bundlePath: bundleURL.path)
        guard decision.shouldPrompt else { return false }

        let targetDir = preferredApplicationsDirectory()
        let appName = "\(AppConstants.appName).app"
        let destinationURL = destinationURL(in: targetDir)
        let alreadyExists = FileManager.default.fileExists(atPath: destinationURL.path)
        let targetName = (targetDir.path == "/Applications") ? "Applications" : "~/Applications"

        let alert = NSAlert()
        alert.alertStyle = .informational
        if let appIcon {
            alert.icon = appIcon
        }
        alert.messageText = "Move to \(targetName) folder?"
        if alreadyExists {
            alert.informativeText = "A copy of \(AppConstants.appName) is already in your \(targetName) folder. Moving this copy will replace it and keep in-app updates working smoothly."
        } else {
            alert.informativeText = "\(AppConstants.appName) can move itself to your \(targetName) folder so your Downloads stay tidy and in-app updates work smoothly."
        }
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Do Not Move")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do not ask again"

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if response != .alertFirstButtonReturn {
            if alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: suppressKey)
            }
            return false
        }

        do {
            try installBundle(from: bundleURL, to: destinationURL)
            relaunchInstalledApp(
                at: destinationURL,
                sourceURL: bundleURL,
                decision: decision,
                appIcon: appIcon,
                startupPaths: startupPaths,
                onRelaunchFailed: onRelaunchFailed
            )
            return true
        } catch {
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            if let appIcon { errAlert.icon = appIcon }
            errAlert.messageText = "Could not move \(AppConstants.appName)"
            errAlert.informativeText = "You can drag \(appName) into your Applications folder manually in Finder.\n\n(\(error.localizedDescription))"
            errAlert.addButton(withTitle: "OK")
            errAlert.runModal()
            return false
        }
    }

    private static func installBundle(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default

        // Stage into a sibling temp path first so the swap is clean and safe
        let stagingURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).installing-\(UUID().uuidString)", isDirectory: true)

        defer {
            if fm.fileExists(atPath: stagingURL.path) {
                try? fm.removeItem(at: stagingURL)
            }
        }

        // Copy using Apple's ditto to preserve symlinks, nested frameworks (Sparkle), and signatures identically
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = [sourceURL.path, stagingURL.path]
        let errPipe = Pipe()
        let errCollector = BoundedPipeCollector(limit: 32_768)
        proc.standardError = errPipe
        try proc.run()
        errCollector.startReading(from: errPipe)
        proc.waitUntilExit()
        let errData = errCollector.waitAndFinish()

        guard proc.terminationStatus == 0 else {
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Copy failed"
            throw NSError(domain: "MoveToApplications", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        // Clear quarantine so macOS doesn't translocate the installed copy
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", stagingURL.path]
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        // Atomically replace any existing copy in Applications so a failure never leaves the user without an app
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: stagingURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: stagingURL, to: destinationURL)
        }
    }

    private static func relaunchInstalledApp(
        at appURL: URL,
        sourceURL: URL,
        decision: Decision,
        appIcon: NSImage?,
        startupPaths: [String],
        onRelaunchFailed: (@MainActor () -> Void)?
    ) {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true

        let existingURLs = startupPaths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }

        let handleCompletion: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
            let errMsg = error?.localizedDescription
            Task { @MainActor in
                if let errMsg {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    if let appIcon { alert.icon = appIcon }
                    alert.messageText = "Could Not Relaunch \(AppConstants.appName)"
                    alert.informativeText = "\(AppConstants.appName) was copied to Applications, but macOS could not launch the new copy automatically (\(errMsg)). Continuing with this session."
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                    onRelaunchFailed?()
                    return
                }

                // Only move the original bundle to Trash after the installed copy confirmed launch
                let fm = FileManager.default
                if !decision.isTranslocated && !decision.isDevWorkspace && fm.isDeletableFile(atPath: sourceURL.path) {
                    try? fm.trashItem(at: sourceURL, resultingItemURL: nil)
                }
                NSApp.terminate(nil)
            }
        }

        if !existingURLs.isEmpty {
            NSWorkspace.shared.open(existingURLs, withApplicationAt: appURL, configuration: config, completionHandler: handleCompletion)
        } else {
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: handleCompletion)
        }
    }
}
