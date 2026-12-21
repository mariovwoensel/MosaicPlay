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

    /// Canonical `MosaicPlay.app` destination path inside `targetDir`.
    static func destinationURL(in targetDir: URL) -> URL {
        targetDir.appendingPathComponent("\(AppConstants.appName).app", isDirectory: true)
    }

    /// Resolves the user-visible app bundle (or Downloads folder) to reveal in Finder so users never see
    /// a hidden `/private/var/folders/.../AppTranslocation/...` path.
    static func revealTargetURL(for bundleURL: URL, decision: Decision) -> URL? {
        let fm = FileManager.default
        if !decision.isTranslocated {
            return fm.fileExists(atPath: bundleURL.path) ? bundleURL : nil
        }

        let searchDirs = [
            fm.urls(for: .downloadsDirectory, in: .userDomainMask).first,
            fm.urls(for: .desktopDirectory, in: .userDomainMask).first
        ].compactMap { $0 }

        var candidates: [(url: URL, date: Date)] = []
        let canonicalPrefix = AppConstants.appName.lowercased()
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items {
                let lower = item.lastPathComponent.lowercased()
                guard lower.hasSuffix(".app") else { continue }
                let matchesBundleId = (Bundle(url: item)?.bundleIdentifier == AppConstants.bundleIdentifier)
                let matchesName = lower == "\(canonicalPrefix).app"
                    || lower.hasPrefix("\(canonicalPrefix) ")
                    || lower.hasPrefix("\(canonicalPrefix)-")
                    || lower.hasPrefix("\(canonicalPrefix)_")
                guard matchesBundleId || matchesName else {
                    continue
                }
                let mdate = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                candidates.append((item, mdate))
            }
        }
        if let newest = candidates.max(by: { $0.date < $1.date }) {
            return newest.url
        }
        if let downloads = searchDirs.first, fm.fileExists(atPath: downloads.path) {
            return downloads
        }
        return nil
    }

    /// Prompts the user to drag MosaicPlay into Applications in Finder when launched from outside `/Applications` or `~/Applications`.
    /// Returns `true` if the user chose "Show in Finder" and the temporary copy is quitting.
    @discardableResult
    static func promptIfNeeded(appIcon: NSImage?) -> Bool {
        let bundleURL = Bundle.main.bundleURL
        let decision = evaluate(bundlePath: bundleURL.path)
        guard decision.shouldPrompt else { return false }

        let alert = NSAlert()
        alert.alertStyle = .informational
        if let appIcon {
            alert.icon = appIcon
        }
        alert.messageText = "Move \(AppConstants.appName) to Applications"
        alert.informativeText = "Drag \(AppConstants.appName) into Applications to keep Downloads clean and ensure app updates work reliably."
        alert.addButton(withTitle: "Show in Finder")
        alert.addButton(withTitle: "Continue Anyway")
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

        let targetDir = preferredApplicationsDirectory()
        NSWorkspace.shared.open(targetDir)
        if let revealURL = revealTargetURL(for: bundleURL, decision: decision) {
            if revealURL.pathExtension.lowercased() == "app" {
                NSWorkspace.shared.activateFileViewerSelecting([revealURL])
            } else {
                NSWorkspace.shared.open(revealURL)
            }
        }
        NSApp.terminate(nil)
        return true
    }
}
