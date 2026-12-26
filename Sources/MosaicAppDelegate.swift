import AppKit
import Foundation
import Sparkle
import SwiftUI

@MainActor
final class MosaicAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    var workspaces: [MosaicWorkspaceController] = []
    weak var lastActiveWorkspace: MosaicWorkspaceController?
    let layoutOrderModel: LayoutOrderModel
    let appIconModel: AppIconModel
    let displaySleepController = DisplaySleepController()
    var keepDisplayAwakeEnabled: Bool
    var skipIntervalSeconds: Double
    var updaterController: SPUStandardUpdaterController?
    var aboutWindow: NSWindow?
    var customizeLayoutsWindow: NSWindow?
    var appIconWindow: NSWindow?
    var layoutMenuRef: NSMenu?
    var pendingStartupPaths: [String] = []
    #if SMOKE_TEST
    var isSmokeTest: Bool = false
    #else
    let isSmokeTest: Bool = false
    #endif
    var availableUpdateVersion: String? = nil
    private var launchUpdateTask: Task<Void, Never>?

    private struct SavedWindowPreFocusState {
        weak var workspace: MosaicWorkspaceController?
        var wasGlobalPlaying: Bool
    }
    private var preFocusPlaybackSnapshots: [ObjectIdentifier: SavedWindowPreFocusState] = [:]

    init(isSmokeTest: Bool = false) {
        #if SMOKE_TEST
        self.isSmokeTest = isSmokeTest
        #endif
        let smoke = self.isSmokeTest
        self.layoutOrderModel = LayoutOrderModel(persistToDisk: !smoke)
        self.appIconModel = AppIconModel(persistToDisk: !smoke, isSmokeTest: smoke)
        self.keepDisplayAwakeEnabled = smoke ? true : DisplaySleepManager.isKeepAwakeEnabled()
        self.skipIntervalSeconds = smoke ? SkipIntervalStore.defaultSeconds : SkipIntervalStore.load()
        super.init()
        self.layoutOrderModel.onOrderChanged = { [weak self] in
            self?.handleLayoutOrderChanged()
        }
    }

    func workspaceDidBecomeActive(_ ws: MosaicWorkspaceController) {
        lastActiveWorkspace = ws
    }

    var activeWorkspace: MosaicWorkspaceController? {
        if let keyWin = NSApp.keyWindow,
           let match = workspaces.first(where: { $0.mainWindow === keyWin }) {
            return match
        }
        if let mainWin = NSApp.mainWindow,
           let match = workspaces.first(where: { $0.mainWindow === mainWin }) {
            return match
        }
        if let last = lastActiveWorkspace, workspaces.contains(where: { $0 === last }) {
            return last
        }
        return workspaces.last
    }

    // MARK: - Sparkle Updater

    func setupUpdater(start: Bool) {
        guard updaterController == nil else { return }
        updaterController = SPUStandardUpdaterController(
            startingUpdater: start,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    // MARK: - NSApplicationDelegate

    private var normalStartupCompleted = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        appIconModel.applySavedOnLaunch()
        if MoveToApplicationsHelper.promptIfNeeded(appIcon: appIconModel.currentImage ?? loadBundleAppIcon()) {
            return
        }
        completeNormalStartup()
    }

    private func completeNormalStartup() {
        guard !normalStartupCompleted else { return }
        normalStartupCompleted = true
        setupUpdater(start: true)
        buildMainMenu()

        let paths = pendingStartupPaths
        pendingStartupPaths.removeAll()
        let first = openNewWindow(withPaths: paths, activate: true)
        NSApp.activate(ignoringOtherApps: true)
        first.mainWindow?.makeKeyAndOrderFront(nil)
        scheduleLaunchUpdateCheckIfEnabled()
        if !isSmokeTest {
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                FFmpegTranscoder.pruneCache()
            }
        }
    }

    private func scheduleLaunchUpdateCheckIfEnabled() {
        guard !isSmokeTest, LaunchUpdateChecker.isCheckOnLaunchEnabled else { return }
        launchUpdateTask?.cancel()
        launchUpdateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard let newer = await LaunchUpdateChecker.checkOnce() else { return }
            guard !Task.isCancelled else { return }
            self.availableUpdateVersion = newer
            for ws in self.workspaces {
                ws.showAvailableUpdateBanner(version: newer)
            }
        }
    }

    func triggerUpdateCheckFromBanner() {
        menuCheckForUpdates(nil)
    }

    func dismissUpdateBannerAcrossWindows() {
        for ws in workspaces {
            ws.dismissUpdateBanner()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        for ws in workspaces {
            ws.updateUITimerState()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        for ws in workspaces {
            if ws.cursorHidden { ws.setCursorHidden(false) }
            ws.updateUITimerState()
        }
    }

    func applicationDidHide(_ notification: Notification) {
        refreshDisplaySleepAssertion()
        for ws in workspaces {
            ws.updateUITimerState()
        }
    }

    func applicationDidUnhide(_ notification: Notification) {
        refreshDisplaySleepAssertion()
        for ws in workspaces {
            ws.updateUITimerState()
        }
    }

    func refreshDisplaySleepAssertion() {
        let hasVisibleMedia: Bool
        if isSmokeTest {
            hasVisibleMedia = workspaces.contains { !$0.cleanedUp && !$0.loadedTiles.isEmpty }
        } else {
            hasVisibleMedia = !NSApp.isHidden && workspaces.contains { ws in
                guard !ws.cleanedUp, !ws.loadedTiles.isEmpty, let win = ws.mainWindow else { return false }
                return win.isVisible && !win.isMiniaturized
            }
        }
        displaySleepController.setPreventSleep(keepDisplayAwakeEnabled && hasVisibleMedia, isSmokeTest: isSmokeTest)
    }

    func setKeepDisplayAwakeEnabled(_ enabled: Bool, persist: Bool = true) {
        keepDisplayAwakeEnabled = enabled
        if persist && !isSmokeTest {
            DisplaySleepManager.setKeepAwakeEnabled(enabled)
        }
        refreshDisplaySleepAssertion()
    }

    func setSkipIntervalSeconds(_ seconds: Double, persist: Bool = true) {
        let clean = SkipIntervalStore.sanitize(seconds)
        skipIntervalSeconds = clean
        if persist && !isSmokeTest {
            SkipIntervalStore.save(clean)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = urls.map { $0.path }
        guard !paths.isEmpty else { return }
        if let ws = activeWorkspace, ws.mainWindow != nil && ws.rootNode != nil {
            ws.distributeVideosFromUI(paths, targetTileId: nil)
            NSApp.activate(ignoringOtherApps: true)
            ws.mainWindow?.makeKeyAndOrderFront(nil)
        } else if normalStartupCompleted {
            let ws = openNewWindow(withPaths: paths, activate: true)
            NSApp.activate(ignoringOtherApps: true)
            ws.mainWindow?.makeKeyAndOrderFront(nil)
        } else {
            pendingStartupPaths.append(contentsOf: paths)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let ws = activeWorkspace ?? workspaces.first, let win = ws.mainWindow {
                if win.isMiniaturized { win.deminiaturize(nil) }
                win.makeKeyAndOrderFront(nil)
            } else if normalStartupCompleted && !isSmokeTest {
                _ = openNewWindow(withPaths: [], activate: true)
            }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        displaySleepController.releaseImmediately()
        for ws in workspaces {
            ws.cleanupResources(saveWindowPrefs: workspaces.count == 1 || ws === activeWorkspace)
        }
        workspaces.removeAll()
    }

    // MARK: - Multi-Window Lifecycle

    @discardableResult
    func openNewWindow(withPaths paths: [String] = [], activate: Bool = true) -> MosaicWorkspaceController {
        let isAdditional = !workspaces.isEmpty
        let cascadeSource = isAdditional ? activeWorkspace : nil

        let ws = MosaicWorkspaceController(
            appDelegate: self,
            layoutOrderModel: layoutOrderModel,
            isSmokeTest: isSmokeTest
        )
        ws.buildMainWindow(cascadeFrom: cascadeSource)
        if !isSmokeTest {
            ws.startUITimer()
        }
        workspaces.append(ws)
        if activate {
            lastActiveWorkspace = ws
        }
        updateWindowTitles()

        if activate && !isSmokeTest {
            ws.mainWindow?.makeKeyAndOrderFront(nil)
        }
        if let newer = availableUpdateVersion {
            ws.showAvailableUpdateBanner(version: newer)
        }
        if !paths.isEmpty {
            ws.distributeVideosFromUI(paths, targetTileId: nil)
        }
        return ws
    }

    func exportAllWindowsGridDocument() -> MosaicPlayGridDocument? {
        guard !workspaces.isEmpty else { return nil }
        let entries: [ExportedWindowGridEntry] = workspaces.map { $0.exportWindowGridEntry() }
        guard let first = entries.first else { return nil }
        return MosaicPlayGridDocument(
            type: MosaicPlayDocumentType.grid,
            version: MosaicPlayDocumentType.currentVersion,
            activePreset: first.activePreset,
            globalFitMode: first.globalFitMode,
            gapPx: first.gapPx,
            globalRate: first.globalRate,
            layout: first.layout,
            tiles: first.tiles,
            videoPool: first.videoPool,
            window: first.window,
            windows: entries
        )
    }

    func applyImportedMultiWindowGrid(
        _ doc: MosaicPlayGridDocument,
        primaryWorkspace: MosaicWorkspaceController,
        existingPaths: Set<String>? = nil,
        hasFFmpegOverride: Bool? = nil
    ) throws -> (windowCount: Int, loadedCount: Int, missingPaths: [String], pendingByWorkspace: [(MosaicWorkspaceController, [PendingFFmpegGridTile])]) {
        let rawEntries = doc.windows ?? []
        let entries = Array(rawEntries.prefix(AppConstants.maxImportedWindows))
        guard !entries.isEmpty else {
            let single = try primaryWorkspace.applyImportedGrid(doc, existingPaths: existingPaths, hasFFmpegOverride: hasFFmpegOverride)
            return (1, single.loadedCount, single.missingPaths, single.ffmpegPendingTiles.isEmpty ? [] : [(primaryWorkspace, single.ffmpegPendingTiles)])
        }

        // Pre-validate every window's layout and tile IDs before modifying any existing grid or opening new windows
        var preparedEntries: [(ExportedWindowGridEntry, MosaicWorkspaceController.PreparedGridImport)] = []
        preparedEntries.reserveCapacity(entries.count)
        for entry in entries {
            let entryDoc = MosaicPlayGridDocument(
                type: MosaicPlayDocumentType.grid,
                version: MosaicPlayDocumentType.currentVersion,
                activePreset: entry.activePreset,
                globalFitMode: entry.globalFitMode,
                gapPx: entry.gapPx,
                globalRate: entry.globalRate,
                layout: entry.layout,
                tiles: entry.tiles,
                videoPool: entry.videoPool,
                window: entry.window,
                windows: nil
            )
            let prepared = try MosaicWorkspaceController.prepareGridImport(entryDoc)
            preparedEntries.append((entry, prepared))
        }

        var totalLoaded = 0
        var allMissing: [String] = []
        var pendingByWS: [(MosaicWorkspaceController, [PendingFFmpegGridTile])] = []

        for (idx, item) in preparedEntries.enumerated() {
            let (entry, prepared) = item
            let targetWS: MosaicWorkspaceController
            if idx == 0 {
                targetWS = primaryWorkspace
            } else {
                targetWS = openNewWindow(withPaths: [], activate: !isSmokeTest)
            }
            if let winCfg = entry.window {
                targetWS.applyImportedWindowFrame(winCfg)
            }
            let outcome = targetWS.applyPreparedGrid(prepared, existingPaths: existingPaths, hasFFmpegOverride: hasFFmpegOverride)
            totalLoaded += outcome.loadedCount
            allMissing.append(contentsOf: outcome.missingPaths)
            if !outcome.ffmpegPendingTiles.isEmpty {
                pendingByWS.append((targetWS, outcome.ffmpegPendingTiles))
            }
        }
        return (entries.count, totalLoaded, allMissing, pendingByWS)
    }

    // MARK: - Multi-Window Focus Playback Coordination

    func originalPreFocusGlobalPlaying(for ws: MosaicWorkspaceController) -> Bool? {
        preFocusPlaybackSnapshots[ObjectIdentifier(ws)]?.wasGlobalPlaying
    }

    func recordExplicitPlaybackChoice(for ws: MosaicWorkspaceController, playing: Bool) {
        let key = ObjectIdentifier(ws)
        if preFocusPlaybackSnapshots[key] != nil {
            preFocusPlaybackSnapshots[key] = SavedWindowPreFocusState(workspace: ws, wasGlobalPlaying: playing)
        }
    }

    func workspaceDidEnterFocus(_ entering: MosaicWorkspaceController) {
        for ws in workspaces where !ws.cleanedUp {
            let key = ObjectIdentifier(ws)
            if preFocusPlaybackSnapshots[key] == nil {
                let origPlaying = (ws === entering) ? ws.savedFocusGlobalPlaying : ws.globalPlaying
                preFocusPlaybackSnapshots[key] = SavedWindowPreFocusState(workspace: ws, wasGlobalPlaying: origPlaying)
            }
        }
        for other in workspaces where other !== entering && !other.cleanedUp {
            other.applyGlobalPlaybackState(playing: false)
        }
    }

    func workspaceDidExitFocus(_ exiting: MosaicWorkspaceController) {
        let remainingFocused = workspaces.contains { !$0.cleanedUp && $0.focusedTileId != nil }
        if remainingFocused {
            // Another window is still focused; keep this window paused until the last Focus ends
            if !exiting.cleanedUp && exiting.focusedTileId == nil {
                exiting.applyGlobalPlaybackState(playing: false)
            }
            return
        }

        let snapshots = preFocusPlaybackSnapshots
        preFocusPlaybackSnapshots.removeAll()
        for (_, entry) in snapshots {
            guard let ws = entry.workspace, !ws.cleanedUp, ws !== exiting else { continue }
            if entry.wasGlobalPlaying {
                ws.applyGlobalPlaybackState(playing: true, preserveIndividualPauses: true)
            }
        }
    }

    func workspaceDidClose(_ ws: MosaicWorkspaceController) {
        let wasLast = (workspaces.count <= 1)
        let hadFocus = (ws.focusedTileId != nil)
        ws.focusedTileId = nil
        ws.cleanupResources(saveWindowPrefs: wasLast)
        workspaces.removeAll { $0 === ws }
        preFocusPlaybackSnapshots.removeValue(forKey: ObjectIdentifier(ws))
        if hadFocus {
            workspaceDidExitFocus(ws)
        }
        if lastActiveWorkspace === ws {
            lastActiveWorkspace = workspaces.last
        }
        updateWindowTitles()
        refreshDisplaySleepAssertion()

        // Quit when the last remaining MosaicPlay workspace window is closed
        if workspaces.isEmpty && !isSmokeTest {
            NSApp.terminate(nil)
        }
    }

    private func updateWindowTitles() {
        if workspaces.count <= 1 {
            workspaces.first?.mainWindow?.title = AppConstants.appName
        } else {
            for (idx, ws) in workspaces.enumerated() {
                ws.mainWindow?.title = "\(AppConstants.appName) \(idx + 1)"
            }
        }
    }

    func handleLayoutOrderChanged() {
        rebuildLayoutMenu()
        for ws in workspaces {
            ws.syncLayoutOrder()
        }
    }

    // MARK: - Native Application Menu Bar

    func buildMainMenu() {
        let mainMenu = NSMenu(title: "MainMenu")

        func addItem(_ menu: NSMenu, title: String, action: Selector, key: String = "", mods: NSEvent.ModifierFlags? = nil, represented: Any? = nil, target: AnyObject? = self) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            if let mods { item.keyEquivalentModifierMask = mods }
            if let represented { item.representedObject = represented }
            menu.addItem(item)
        }

        // MosaicPlay menu
        let appItem = NSMenuItem(title: AppConstants.appName, action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: AppConstants.appName)
        addItem(appMenu, title: "About \(AppConstants.appName)", action: #selector(menuAbout))
        addItem(appMenu, title: "Check for Updates…", action: #selector(menuCheckForUpdates(_:)))
        addItem(appMenu, title: "Check for Updates on Launch", action: #selector(menuToggleCheckUpdatesOnLaunch))
        addItem(appMenu, title: "App Icon…", action: #selector(menuAppIcon))
        appMenu.addItem(.separator())
        addItem(appMenu, title: "Hide \(AppConstants.appName)", action: #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        addItem(appMenu, title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), key: "h", mods: [.command, .option], target: NSApp)
        appMenu.addItem(.separator())
        addItem(appMenu, title: "Quit \(AppConstants.appName)", action: #selector(menuQuit), key: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "File")
        addItem(fileMenu, title: "New Window", action: #selector(menuNewWindow), key: "n")
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Add Videos…", action: #selector(menuAddVideos))
        addItem(fileMenu, title: "Add Photos…", action: #selector(menuAddPhotos))
        addItem(fileMenu, title: "Add Folder…", action: #selector(menuAddFolder))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Save Grid…", action: #selector(menuSaveGrid))
        addItem(fileMenu, title: "Open Grid…", action: #selector(menuOpenGrid))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Export Settings…", action: #selector(menuExportSettings))
        addItem(fileMenu, title: "Import Settings…", action: #selector(menuImportSettings))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Clear All Videos", action: #selector(menuClearAllVideos))
        addItem(fileMenu, title: "Clear All Photos", action: #selector(menuClearAllPhotos))
        addItem(fileMenu, title: "Clear All Media", action: #selector(menuClearAllMedia))
        addItem(fileMenu, title: "FFmpeg Support…", action: #selector(menuFFmpegSupport))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Close Window", action: #selector(NSWindow.performClose(_:)), key: "w", target: nil)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Layout menu (populated dynamically from layoutOrderModel)
        let layoutItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        let layoutMenu = NSMenu(title: "Layout")
        self.layoutMenuRef = layoutMenu
        rebuildLayoutMenu()
        layoutItem.submenu = layoutMenu
        mainMenu.addItem(layoutItem)

        // Playback menu
        let playItem = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        let playMenu = NSMenu(title: "Playback")
        addItem(playMenu, title: "Play / Pause All (Space)", action: #selector(menuPlayPause))
        addItem(playMenu, title: "Restart All From 0:00 (R)", action: #selector(menuRestartAll))
        addItem(playMenu, title: "Mute / Unmute All (M)", action: #selector(menuMuteAll))
        playMenu.addItem(.separator())
        addItem(playMenu, title: "Skip Backward (←)", action: #selector(menuSkipBackward))
        addItem(playMenu, title: "Skip Forward (→)", action: #selector(menuSkipForward))
        let skipIntervalItem = NSMenuItem(title: "Skip Interval", action: nil, keyEquivalent: "")
        let skipMenu = NSMenu(title: "Skip Interval")
        for sec in SkipIntervalStore.presets {
            let label = sec == 1 ? "1 second" : "\(Int(sec)) seconds"
            addItem(skipMenu, title: label, action: #selector(menuSelectSkipInterval(_:)), represented: NSNumber(value: sec))
        }
        skipMenu.addItem(.separator())
        addItem(skipMenu, title: "Custom…", action: #selector(menuCustomSkipInterval))
        skipIntervalItem.submenu = skipMenu
        playMenu.addItem(skipIntervalItem)
        playMenu.addItem(.separator())
        addItem(playMenu, title: "Slower Speed ([)", action: #selector(menuSlower), key: "[")
        addItem(playMenu, title: "Faster Speed (])", action: #selector(menuFaster), key: "]")
        playMenu.addItem(.separator())
        addItem(playMenu, title: "Shuffle / Load From Media Pool (N)", action: #selector(menuShuffle))
        playItem.submenu = playMenu
        mainMenu.addItem(playItem)

        // View menu
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: "View")
        addItem(viewMenu, title: "Zoom In", action: #selector(menuZoomIn), key: "+")
        addItem(viewMenu, title: "Zoom Out", action: #selector(menuZoomOut), key: "-")
        addItem(viewMenu, title: "Reset Zoom to 100%", action: #selector(menuResetZoomOnly), key: "0")
        addItem(viewMenu, title: "Reset Zoom & Position", action: #selector(menuResetZoomPan))
        viewMenu.addItem(.separator())
        addItem(viewMenu, title: "Focus Active Video (S)", action: #selector(menuToggleFocus))
        addItem(viewMenu, title: "Toggle Floating Grid (P)", action: #selector(menuToggleFloatingGrid))
        addItem(viewMenu, title: "Toggle Fullscreen (F)", action: #selector(menuToggleFullScreen))
        addItem(viewMenu, title: "Pin / Auto-Hide Toolbar (T)", action: #selector(menuPinHUD))
        viewMenu.addItem(.separator())
        addItem(viewMenu, title: "Keep Display Awake", action: #selector(menuToggleKeepDisplayAwake))
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window menu (lists open MosaicPlay windows automatically)
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        addItem(windowMenu, title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), key: "m", target: nil)
        addItem(windowMenu, title: "Zoom", action: #selector(NSWindow.performZoom(_:)), target: nil)
        windowMenu.addItem(.separator())
        addItem(windowMenu, title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), target: NSApp)
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    func rebuildLayoutMenu() {
        guard let layoutMenu = layoutMenuRef else { return }
        layoutMenu.removeAllItems()

        func addPresetItem(_ preset: LayoutPreset) {
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(menuSelectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.image = preset.makeMenuIconImage()
            layoutMenu.addItem(item)
        }

        func addItem(title: String, action: Selector, symbol: String? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                img.isTemplate = true
                item.image = img
            }
            layoutMenu.addItem(item)
        }

        for preset in layoutOrderModel.topBarPresets {
            addPresetItem(preset)
        }
        layoutMenu.addItem(.separator())
        for preset in layoutOrderModel.menuPresets {
            addPresetItem(preset)
        }
        layoutMenu.addItem(.separator())
        addItem(title: "Split Active Tile Left / Right", action: #selector(menuSplitH))
        addItem(title: "Split Active Tile Top / Bottom", action: #selector(menuSplitV))
        addItem(title: "Reset All Split Ratios", action: #selector(menuResetSplits))
        addItem(title: "Reset to Default Layout", action: #selector(menuResetDefaultLayout))
        layoutMenu.addItem(.separator())
        addItem(title: "Toggle Seamless / Thin Borders (G)", action: #selector(menuToggleGap))
        addItem(title: "Toggle Fill / Fit Aspect (C)", action: #selector(menuToggleFit))
        layoutMenu.addItem(.separator())
        addItem(title: "Customize Layouts…", action: #selector(menuCustomizeLayouts), symbol: "slider.horizontal.3")
    }

    // MARK: - Menu Validation & Actions

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(menuCheckForUpdates(_:)) {
            if let newer = availableUpdateVersion {
                menuItem.title = "Update Available (\(newer))…"
            } else {
                menuItem.title = "Check for Updates…"
            }
            return updaterController?.updater.canCheckForUpdates ?? false
        }
        if menuItem.action == #selector(menuToggleCheckUpdatesOnLaunch) {
            menuItem.state = LaunchUpdateChecker.isCheckOnLaunchEnabled ? .on : .off
            return true
        }
        if menuItem.action == #selector(menuToggleKeepDisplayAwake) {
            menuItem.state = keepDisplayAwakeEnabled ? .on : .off
            return true
        }
        if menuItem.action == #selector(menuSkipBackward) {
            menuItem.title = "Skip Backward \(SkipIntervalStore.format(skipIntervalSeconds)) (←)"
            return activeWorkspace?.activeVideoTileId() != nil
        }
        if menuItem.action == #selector(menuSkipForward) {
            menuItem.title = "Skip Forward \(SkipIntervalStore.format(skipIntervalSeconds)) (→)"
            return activeWorkspace?.activeVideoTileId() != nil
        }
        if menuItem.action == #selector(menuSelectSkipInterval(_:)),
           let num = menuItem.representedObject as? NSNumber {
            menuItem.state = abs(num.doubleValue - skipIntervalSeconds) < 0.001 ? .on : .off
            return true
        }
        if menuItem.action == #selector(menuCustomSkipInterval) {
            let isCustom = !SkipIntervalStore.isPreset(skipIntervalSeconds)
            menuItem.title = isCustom
                ? "Custom (\(SkipIntervalStore.format(skipIntervalSeconds)))…"
                : "Custom…"
            menuItem.state = isCustom ? .on : .off
            return true
        }
        if menuItem.action == #selector(menuSelectPreset(_:)),
           let raw = menuItem.representedObject as? String {
            menuItem.state = (activeWorkspace?.activePreset?.rawValue == raw) ? .on : .off
            return activeWorkspace != nil
        }
        if menuItem.action == #selector(menuToggleFocus) {
            if let ws = activeWorkspace {
                menuItem.title = ws.focusedTileId != nil ? "Exit Focus (S)" : "Focus Active Video (S)"
                if ws.focusedTileId != nil { return true }
                if let tid = ws.activeTileId(), ws.tilesById[tid]?.filePath != nil { return true }
                return false
            }
            return false
        }
        return true
    }

    @objc private func menuAbout() { showAboutWindow() }
    @objc private func menuCheckForUpdates(_ sender: Any?) {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.setCursorHidden(false)
        updaterController?.checkForUpdates(sender)
    }
    @objc private func menuToggleCheckUpdatesOnLaunch() {
        let next = !LaunchUpdateChecker.isCheckOnLaunchEnabled
        LaunchUpdateChecker.setCheckOnLaunchEnabled(next)
        activeWorkspace?.showToast(next ? "Check for Updates on Launch: On" : "Check for Updates on Launch: Off")
    }
    @objc private func menuAppIcon() {
        showAppIconWindow()
    }

    @objc private func menuToggleKeepDisplayAwake() {
        let next = !keepDisplayAwakeEnabled
        setKeepDisplayAwakeEnabled(next, persist: true)
        activeWorkspace?.showToast(next ? "Keep Display Awake: On" : "Keep Display Awake: Off")
    }

    @objc private func menuQuit() {
        displaySleepController.releaseImmediately()
        for ws in workspaces {
            ws.cleanupResources(saveWindowPrefs: workspaces.count == 1 || ws === activeWorkspace)
        }
        workspaces.removeAll()
        NSApp.terminate(nil)
    }
    @objc private func menuNewWindow() {
        _ = openNewWindow(withPaths: [], activate: true)
    }
    @objc private func menuAddVideos() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.openFilePicker(forTileId: nil, kind: .videosOnly)
    }
    @objc private func menuAddPhotos() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.openFilePicker(forTileId: nil, kind: .photosOnly)
    }
    @objc private func menuAddFolder() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.openFilePicker(forTileId: nil, kind: .foldersOnly)
    }
    @objc private func menuSaveGrid() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.presentSaveGridPanel()
    }
    @objc private func menuOpenGrid() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.presentOpenGridPanel()
    }
    @objc private func menuExportSettings() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.presentExportSettingsPanel()
    }
    @objc private func menuImportSettings() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.presentImportSettingsPanel()
    }
    @objc private func menuClearAllVideos() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.clearAllVideos()
    }
    @objc private func menuClearAllPhotos() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.clearAllPhotos()
    }
    @objc private func menuClearAllMedia() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.clearAllMedia()
    }
    @objc private func menuFFmpegSupport() {
        let icon = loadBundleAppIcon()
        guard let ws = activeWorkspace else {
            Task { @MainActor in
                _ = await FFmpegDialog.showAsync(missingFormatHint: nil, appIcon: icon)
            }
            return
        }
        ws.wakeHUD()
        ws.modalOpen = true
        ws.setCursorHidden(false)
        Task { @MainActor [weak ws] in
            let configured = await FFmpegDialog.showAsync(missingFormatHint: nil, appIcon: icon)
            guard let ws, !ws.cleanedUp else { return }
            ws.modalOpen = false
            ws.lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
            if configured {
                ws.showToast("FFmpeg configured — all video formats enabled!")
            }
        }
    }
    @objc private func menuSplitH() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId() { _ = ws.splitTile(id, direction: .horizontal) }
    }
    @objc private func menuSplitV() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId() { _ = ws.splitTile(id, direction: .vertical) }
    }
    @objc private func menuResetSplits() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.resetAllSplits()
    }
    @objc private func menuResetDefaultLayout() {
        activeWorkspace?.resetToDefaultLayout()
    }
    @objc private func menuCustomizeLayouts() {
        showCustomizeLayoutsWindow()
    }
    @objc private func menuToggleGap() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleGapMode()
    }
    @objc private func menuToggleFit() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleGlobalFitMode()
    }
    @objc private func menuPlayPause() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleGlobalPlayPause()
    }
    @objc private func menuRestartAll() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.restartAllVideos()
    }
    @objc private func menuMuteAll() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleMuteAll()
    }
    @objc private func menuSkipBackward() {
        activeWorkspace?.skipActiveVideo(forward: false)
    }
    @objc private func menuSkipForward() {
        activeWorkspace?.skipActiveVideo(forward: true)
    }
    @objc private func menuSelectSkipInterval(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        setSkipIntervalSeconds(num.doubleValue, persist: true)
        activeWorkspace?.showToast("Skip Interval: \(SkipIntervalStore.format(skipIntervalSeconds))")
    }
    @objc private func menuCustomSkipInterval() {
        guard !isSmokeTest else { return }
        let ws = activeWorkspace
        ws?.modalOpen = true
        ws?.setCursorHidden(false)

        let alert = NSAlert()
        alert.alertStyle = .informational
        if let icon = appIconModel.currentImage ?? loadBundleAppIcon() {
            alert.icon = icon
        }
        alert.messageText = "Custom Skip Interval"
        alert.informativeText = "Enter how many seconds the Left and Right arrow keys skip (0.5 to 600):"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let cur = skipIntervalSeconds
        field.stringValue = abs(cur - cur.rounded()) < 0.001 ? "\(Int(cur.rounded()))" : String(format: "%.1f", cur)
        field.placeholderString = "5"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        ws?.modalOpen = false
        ws?.lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .alertFirstButtonReturn else { return }
        let raw = field.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let parsed = Double(raw), parsed.isFinite, parsed > 0 else {
            ws?.showToast("Enter a valid number of seconds")
            return
        }
        setSkipIntervalSeconds(parsed, persist: true)
        ws?.showToast("Skip Interval: \(SkipIntervalStore.format(skipIntervalSeconds))")
    }
    @objc private func menuSlower() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.stepGlobalRate(-1)
    }
    @objc private func menuFaster() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.stepGlobalRate(1)
    }
    @objc private func menuShuffle() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.shuffleFromPool()
    }
    @objc private func menuZoomIn() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId() { ws.zoomTile(id, delta: AppConstants.zoomStep) }
    }
    @objc private func menuZoomOut() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId() { ws.zoomTile(id, delta: -AppConstants.zoomStep) }
    }
    @objc private func menuResetZoomOnly() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId(), let t = ws.tilesById[id], t.filePath != nil, abs(t.zoom - 1.0) > 0.01 {
            ws.resetTileZoomOnly(id)
        }
    }
    @objc private func menuResetZoomPan() {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let id = ws.activeTileId() { ws.resetTileZoomPan(id) }
    }
    @objc private func menuToggleFocus() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleFocusTile()
    }
    @objc private func menuToggleFloatingGrid() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleFloatingGrid()
    }
    @objc private func menuToggleFullScreen() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.toggleFullScreenSafely()
    }
    @objc private func menuPinHUD() {
        activeWorkspace?.wakeHUD()
        activeWorkspace?.togglePinHUD()
    }
    @objc private func menuSelectPreset(_ sender: NSMenuItem) {
        guard let ws = activeWorkspace else { return }
        ws.wakeHUD()
        if let raw = sender.representedObject as? String, let preset = LayoutPreset(rawValue: raw) {
            ws.applyPreset(preset, announce: true)
        }
    }

    // MARK: - About & Customize Layouts Windows (SwiftUI)

    func loadBundleAppIcon() -> NSImage? {
        if let resPath = Bundle.main.resourcePath {
            let icnsPath = (resPath as NSString).appendingPathComponent("AppIcon.icns")
            if FileManager.default.fileExists(atPath: icnsPath),
               let img = NSImage(contentsOfFile: icnsPath) {
                return img
            }
        }
        return NSApp.applicationIconImage
    }

    func showAboutWindow() {
        activeWorkspace?.setCursorHidden(false)
        if let existing = aboutWindow {
            existing.center()
            if !isSmokeTest { existing.makeKeyAndOrderFront(nil) }
            return
        }

        let size = NSSize(width: 280, height: 234)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "About \(AppConstants.appName)"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .vibrantDark)
        win.isReleasedWhenClosed = false
        win.isMovableByWindowBackground = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true

        let aboutView = AboutMosaicPlayView(
            appIconModel: appIconModel,
            fallbackIcon: loadBundleAppIcon(),
            appName: AppConstants.appName,
            versionText: "Version \(AppConstants.appVersion)",
            subtitleText: "Built with Google Antigravity"
        )
        let host = NSHostingView(rootView: aboutView)
        host.safeAreaRegions = []
        host.frame = NSRect(origin: .zero, size: size)
        win.contentView = host
        win.center()

        aboutWindow = win
        if !isSmokeTest {
            win.makeKeyAndOrderFront(nil)
        }
    }

    func showCustomizeLayoutsWindow() {
        activeWorkspace?.closeLayoutsMenu()
        activeWorkspace?.setCursorHidden(false)
        if let existing = customizeLayoutsWindow {
            existing.center()
            if !isSmokeTest { existing.makeKeyAndOrderFront(nil) }
            return
        }

        let view = CustomizeLayoutsView(model: layoutOrderModel) { [weak self] in
            self?.customizeLayoutsWindow?.close()
        }
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        let fit = host.fittingSize
        let size = NSSize(width: 540, height: max(424, ceil(fit.height)))
        host.frame = NSRect(origin: .zero, size: size)

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Customize Layouts"
        win.delegate = self
        win.appearance = NSAppearance(named: .vibrantDark)
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.contentView = host
        win.center()

        customizeLayoutsWindow = win
        if !isSmokeTest {
            win.makeKeyAndOrderFront(nil)
        }
    }

    func showAppIconWindow() {
        activeWorkspace?.closeLayoutsMenu()
        activeWorkspace?.setCursorHidden(false)
        if let existing = appIconWindow {
            existing.center()
            if !isSmokeTest { existing.makeKeyAndOrderFront(nil) }
            return
        }

        let view = AppIconPickerView(model: appIconModel) { [weak self] in
            self?.appIconWindow?.close()
        }
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        let fit = host.fittingSize
        let size = NSSize(width: 590, height: max(254, ceil(fit.height)))
        host.frame = NSRect(origin: .zero, size: size)

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "App Icon"
        win.delegate = self
        win.appearance = NSAppearance(named: .vibrantDark)
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.contentView = host
        win.center()

        appIconWindow = win
        if !isSmokeTest {
            win.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - NSWindowDelegate (Auxiliary Windows)

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === customizeLayoutsWindow {
            layoutOrderModel.draggedPreset = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === customizeLayoutsWindow {
            layoutOrderModel.draggedPreset = nil
        }
    }
}
