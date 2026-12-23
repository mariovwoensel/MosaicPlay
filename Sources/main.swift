import AppKit
import Foundation

@MainActor
private func runApp() -> Never {
    let args = Array(CommandLine.arguments.dropFirst())
    let app = NSApplication.shared

    #if SMOKE_TEST
    if args.contains("--smoke-test") {
        let appDelegate = MosaicAppDelegate(isSmokeTest: true)
        let controller = MosaicWorkspaceController(
            appDelegate: appDelegate,
            layoutOrderModel: appDelegate.layoutOrderModel,
            isSmokeTest: true
        )
        var snapshotDir: String?
        var videoPaths: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--smoke-test" {
                i += 1
            } else if arg == "--snapshot-dir", i + 1 < args.count {
                snapshotDir = args[i + 1]
                i += 2
            } else if !arg.hasPrefix("-") {
                videoPaths.append(arg)
                i += 1
            } else {
                i += 1
            }
        }
        let code = controller.runSmokeTest(appDelegate: appDelegate, videoPaths: videoPaths, snapshotDir: snapshotDir)
        exit(code)
    }
    #endif

    let appDelegate = MosaicAppDelegate(isSmokeTest: false)

    // Collect any media file paths passed directly on launch (skip Finder -psn_* flags)
    for arg in args where !arg.hasPrefix("-") {
        if FileManager.default.fileExists(atPath: arg) {
            appDelegate.pendingStartupPaths.append(arg)
        }
    }

    app.delegate = appDelegate
    withExtendedLifetime(appDelegate) {
        app.run()
    }
    exit(0)
}

MainActor.assumeIsolated {
    runApp()
}
