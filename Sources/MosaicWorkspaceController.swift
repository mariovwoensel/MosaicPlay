import AppKit
import AVFoundation
import CoreMedia
import QuartzCore
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom Window & Canvas Views

@MainActor
protocol MosaicWindowKeyHandler: AnyObject {
    func handleCommandKeyEquivalent(_ event: NSEvent) -> Bool
    func handleKeyDown(_ event: NSEvent)
}

@MainActor
final class MosaicWindow: NSWindow {
    weak var keyHandler: MosaicWindowKeyHandler?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let handler = keyHandler, handler.handleCommandKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        keyHandler?.handleKeyDown(event)
    }
}

@MainActor
protocol MosaicCanvasDelegate: AnyObject {
    func canvasMouseMoved()
    func canvasMouseEntered()
    func canvasMouseExited()
    func canvasReceivedDroppedPaths(_ paths: [String])
}

@MainActor
final class MosaicCanvasView: NSView {
    weak var delegate: MosaicCanvasDelegate?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func mouseMoved(with event: NSEvent) {
        delegate?.canvasMouseMoved()
    }

    override func mouseEntered(with event: NSEvent) {
        delegate?.canvasMouseEntered()
    }

    override func mouseExited(with event: NSEvent) {
        delegate?.canvasMouseExited()
    }

    private func extractDroppedPaths(from sender: NSDraggingInfo) -> [String] {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls.filter { $0.isFileURL }.map { $0.standardizedFileURL.path }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractDroppedPaths(from: sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractDroppedPaths(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = extractDroppedPaths(from: sender)
        guard !paths.isEmpty else { return false }
        delegate?.canvasReceivedDroppedPaths(paths)
        return true
    }
}

// MARK: - Divider Drag State

struct ActiveDividerDrag {
    let splitId: String
    let node: LayoutNode
    let parentRect: TopDownRect
}

// MARK: - Main Workspace Controller

@MainActor
final class MosaicWorkspaceController: NSObject,
    NSApplicationDelegate,
    NSWindowDelegate,
    NSMenuItemValidation,
    MosaicWindowKeyHandler,
    MosaicCanvasDelegate,
    MosaicDividerDelegate,
    VideoTileDelegate {

    // Core UI
    var mainWindow: MosaicWindow?
    var aboutWindow: NSWindow?
    var canvasView: MosaicCanvasView?
    var toolbarHost: NSHostingView<FloatingToolbarView>?
    var toastHost: NSHostingView<ToastHUDView>?
    var updaterController: SPUStandardUpdaterController?

    let toolbarHUD = ToolbarHUDState()
    let toastHUD = ToastHUDState()

    // Tree & child controllers
    var rootNode: LayoutNode?
    var tilesById: [String: VideoTileController] = [:]
    var dividersById: [String: MosaicDividerView] = [:]
    var layoutLeafRects: [String: TopDownRect] = [:]
    var layoutDividerRects: [String: DividerLayoutInfo] = [:]

    // Global playback & layout state
    var activePreset: LayoutPreset? = .threeCol
    var globalFitMode: FitMode = .fill
    var gapPx: CGFloat = 0
    var globalPlaying: Bool = true
    var globalRate: Float = 1.0
    var videoPool: [String] = []

    // Interaction state
    var selectedTileId: String?
    var hoveredTileId: String?
    var hoveredDividerId: String?
    var scrubbingTileId: String?
    var activeDividerDrag: ActiveDividerDrag?
    var panningTileId: String?

    // HUD / cursor auto-hide state
    var hudPinned: Bool = false
    var toolbarVisible: Bool = true
    var modalOpen: Bool = false
    var cursorHidden: Bool = false
    var manualHideActive: Bool = false
    var manualHideMousePt: CGPoint = .zero
    var lastMousePt: CGPoint = CGPoint(x: -1, y: -1)
    var lastMouseMoveTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    var toastExpireTime: TimeInterval = 0

    // Window sizing & lifecycle state
    var isFullScreen: Bool = false
    var transitioningFullScreen: Bool = false
    var isFloatingGrid: Bool = false
    var savedNormalFrameBeforeFloatingGrid: NSRect?
    var lastFloatingGridFrame: NSRect?
    var pendingEnterFloatingGridAfterExitFullScreen: Bool = false
    var windowFrameSaveWorkItem: DispatchWorkItem?
    var lastWindowedFrame: SavedRect?
    var lastWindowedMaximized: Bool = true
    var pendingStartupPaths: [String] = []
    var uiTimer: Timer?
    var cleanedUp: Bool = false
    var isSmokeTest: Bool = false

    // MARK: - NSApplicationDelegate

    func setupUpdater(start: Bool) {
        guard updaterController == nil else { return }
        updaterController = SPUStandardUpdaterController(
            startingUpdater: start,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if MoveToApplicationsHelper.promptAndMoveIfNeeded(appIcon: loadBundleAppIcon(), startupPaths: pendingStartupPaths) {
            return
        }
        setupUpdater(start: true)
        buildMainMenu()
        buildMainWindow()
        startUITimer()
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)

        if !pendingStartupPaths.isEmpty {
            let paths = pendingStartupPaths
            pendingStartupPaths.removeAll()
            distributeVideos(paths, targetTileId: nil)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = urls.map { $0.path }
        guard !paths.isEmpty else { return }
        if mainWindow != nil && rootNode != nil {
            distributeVideos(paths, targetTileId: nil)
            NSApp.activate(ignoringOtherApps: true)
            mainWindow?.makeKeyAndOrderFront(nil)
        } else {
            pendingStartupPaths.append(contentsOf: paths)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupResources()
    }

    // MARK: - Main Window & HUD Setup

    func buildMainWindow() {
        let initialRect = resolveInitialWindowFrame(savedOverride: nil)
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

        let win = MosaicWindow(
            contentRect: initialRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        win.keyHandler = self
        win.delegate = self
        win.title = AppConstants.appName
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.backgroundColor = .black
        win.minSize = NSSize(width: 520, height: 360)
        win.collectionBehavior = [.fullScreenPrimary]
        win.acceptsMouseMovedEvents = true
        win.appearance = NSAppearance(named: .vibrantDark)

        let canvas = MosaicCanvasView(frame: NSRect(origin: .zero, size: initialRect.size))
        canvas.delegate = self
        canvas.autoresizingMask = [.width, .height]
        win.contentView = canvas

        self.mainWindow = win
        self.canvasView = canvas

        buildHUDViews()
        applyPreset(.threeCol, announce: false)
        captureCurrentWindowFrame()
    }

    private func buildHUDViews() {
        guard let canvasView else { return }

        let actions = FloatingToolbarActions(
            onAdd: { [weak self] in self?.wakeHUD(); self?.openFilePicker(forTileId: nil, foldersOnly: false) },
            onPlayPause: { [weak self] in self?.wakeHUD(); self?.toggleGlobalPlayPause() },
            onRestart: { [weak self] in self?.wakeHUD(); self?.restartAllVideos() },
            onMuteAll: { [weak self] in self?.wakeHUD(); self?.toggleMuteAll() },
            onSelectPreset: { [weak self] preset in self?.wakeHUD(); self?.applyPreset(preset, announce: true) },
            onToggleFit: { [weak self] in self?.wakeHUD(); self?.toggleGlobalFitMode() },
            onToggleGap: { [weak self] in self?.wakeHUD(); self?.toggleGapMode() },
            onShuffle: { [weak self] in self?.wakeHUD(); self?.shuffleFromPool() },
            onToggleFloatingGrid: { [weak self] in self?.wakeHUD(); self?.toggleFloatingGrid() },
            onToggleFullScreen: { [weak self] in self?.wakeHUD(); self?.toggleFullScreenSafely() }
        )

        let tbHost = NSHostingView(rootView: FloatingToolbarView(hud: toolbarHUD, actions: actions))
        tbHost.safeAreaRegions = []
        tbHost.wantsLayer = true
        tbHost.layer?.backgroundColor = NSColor.clear.cgColor
        tbHost.layer?.isOpaque = false
        let tbFit = tbHost.fittingSize
        tbHost.frame = NSRect(x: 0, y: 0, width: max(520, ceil(tbFit.width)), height: 48)
        canvasView.addSubview(tbHost)
        self.toolbarHost = tbHost

        let tHost = NSHostingView(rootView: ToastHUDView(toast: toastHUD))
        tHost.safeAreaRegions = []
        tHost.wantsLayer = true
        tHost.layer?.backgroundColor = NSColor.clear.cgColor
        tHost.layer?.isOpaque = false
        tHost.frame = NSRect(x: 0, y: 26, width: 200, height: 34)
        tHost.isHidden = true
        canvasView.addSubview(tHost)
        self.toastHost = tHost
    }

    func startUITimer() {
        uiTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !NSApp.isActive && !self.isFloatingGrid {
                    if self.cursorHidden { self.setCursorHidden(false) }
                    return
                }
                self.refreshHoverState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        uiTimer = timer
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
        addItem(fileMenu, title: "Add Videos…", action: #selector(menuOpenFiles))
        addItem(fileMenu, title: "Open Folder of Videos…", action: #selector(menuOpenFolder))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Clear All Videos", action: #selector(menuClearAll))
        addItem(fileMenu, title: "FFmpeg Video Support…", action: #selector(menuFFmpegSupport))
        fileMenu.addItem(.separator())
        addItem(fileMenu, title: "Close Window", action: #selector(NSWindow.performClose(_:)), key: "w", target: nil)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Layout menu
        let layoutItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        let layoutMenu = NSMenu(title: "Layout")
        for preset in LayoutPreset.allCases {
            addItem(layoutMenu, title: preset.menuTitle, action: #selector(menuSelectPreset(_:)), represented: preset.rawValue)
        }
        layoutMenu.addItem(.separator())
        addItem(layoutMenu, title: "Split Active Tile Left / Right", action: #selector(menuSplitH))
        addItem(layoutMenu, title: "Split Active Tile Top / Bottom", action: #selector(menuSplitV))
        addItem(layoutMenu, title: "Reset All Split Ratios", action: #selector(menuResetSplits))
        addItem(layoutMenu, title: "Reset to Default Layout", action: #selector(menuResetDefaultLayout))
        layoutMenu.addItem(.separator())
        addItem(layoutMenu, title: "Toggle Seamless / Thin Borders (G)", action: #selector(menuToggleGap))
        addItem(layoutMenu, title: "Toggle Fill / Fit Aspect (C)", action: #selector(menuToggleFit))
        layoutItem.submenu = layoutMenu
        mainMenu.addItem(layoutItem)

        // Playback menu
        let playItem = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        let playMenu = NSMenu(title: "Playback")
        addItem(playMenu, title: "Play / Pause All (Space)", action: #selector(menuPlayPause))
        addItem(playMenu, title: "Restart All From 0:00 (R)", action: #selector(menuRestartAll))
        addItem(playMenu, title: "Mute / Unmute All (M)", action: #selector(menuMuteAll))
        playMenu.addItem(.separator())
        addItem(playMenu, title: "Slower Speed ([)", action: #selector(menuSlower), key: "[")
        addItem(playMenu, title: "Faster Speed (])", action: #selector(menuFaster), key: "]")
        playMenu.addItem(.separator())
        addItem(playMenu, title: "Shuffle / Load From Video Pool (N)", action: #selector(menuShuffle))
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
        addItem(viewMenu, title: "Toggle Floating Grid (P)", action: #selector(menuToggleFloatingGrid))
        addItem(viewMenu, title: "Toggle Fullscreen (F)", action: #selector(menuToggleFullScreen))
        addItem(viewMenu, title: "Pin / Auto-Hide Toolbar (H)", action: #selector(menuPinHUD))
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Menu Selectors

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(menuCheckForUpdates(_:)) {
            return updaterController?.updater.canCheckForUpdates ?? false
        }
        return true
    }

    @objc private func menuAbout()            { showAboutWindow() }
    @objc private func menuCheckForUpdates(_ sender: Any?) {
        wakeHUD()
        setCursorHidden(false)
        updaterController?.checkForUpdates(sender)
    }
    @objc private func menuQuit()             { cleanupAndTerminate() }
    @objc private func menuOpenFiles()        { wakeHUD(); openFilePicker(forTileId: nil, foldersOnly: false) }
    @objc private func menuOpenFolder()       { wakeHUD(); openFilePicker(forTileId: nil, foldersOnly: true) }
    @objc private func menuClearAll()         { wakeHUD(); clearAllVideos() }
    @objc private func menuFFmpegSupport()    {
        wakeHUD()
        modalOpen = true
        setCursorHidden(false)
        let configured = FFmpegDialog.show(missingFormatHint: nil, appIcon: loadBundleAppIcon())
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
        if configured {
            showToast("FFmpeg configured — all video formats enabled!")
        }
    }
    @objc private func menuSplitH()           { wakeHUD(); if let id = activeTileId() { _ = splitTile(id, direction: .horizontal) } }
    @objc private func menuSplitV()           { wakeHUD(); if let id = activeTileId() { _ = splitTile(id, direction: .vertical) } }
    @objc private func menuResetSplits()      { wakeHUD(); resetAllSplits() }
    @objc private func menuResetDefaultLayout() {
        wakeHUD()
        applyPreset(.threeCol, announce: false)
        showToast("Reset to Default Layout (3 Columns)")
    }
    @objc private func menuToggleGap()        { wakeHUD(); toggleGapMode() }
    @objc private func menuToggleFit()        { wakeHUD(); toggleGlobalFitMode() }
    @objc private func menuPlayPause()        { wakeHUD(); toggleGlobalPlayPause() }
    @objc private func menuRestartAll()       { wakeHUD(); restartAllVideos() }
    @objc private func menuMuteAll()          { wakeHUD(); toggleMuteAll() }
    @objc private func menuSlower()           { wakeHUD(); stepGlobalRate(-1) }
    @objc private func menuFaster()           { wakeHUD(); stepGlobalRate(1) }
    @objc private func menuShuffle()          { wakeHUD(); shuffleFromPool() }
    @objc private func menuZoomIn()           { wakeHUD(); if let id = activeTileId() { zoomTile(id, delta: AppConstants.zoomStep) } }
    @objc private func menuZoomOut()          { wakeHUD(); if let id = activeTileId() { zoomTile(id, delta: -AppConstants.zoomStep) } }
    @objc private func menuResetZoomOnly()    { wakeHUD(); if let id = activeTileId(), let t = tilesById[id], t.filePath != nil, abs(t.zoom - 1.0) > 0.01 { resetTileZoomOnly(id) } }
    @objc private func menuResetZoomPan()     { wakeHUD(); if let id = activeTileId() { resetTileZoomPan(id) } }
    @objc private func menuToggleFloatingGrid() { wakeHUD(); toggleFloatingGrid() }
    @objc private func menuToggleFullScreen()   { wakeHUD(); toggleFullScreenSafely() }
    @objc private func menuPinHUD()           { wakeHUD(); togglePinHUD() }

    @objc private func menuSelectPreset(_ sender: NSMenuItem) {
        wakeHUD()
        if let raw = sender.representedObject as? String, let preset = LayoutPreset(rawValue: raw) {
            applyPreset(preset, announce: true)
        }
    }

    // MARK: - About Window (SwiftUI)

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
        setCursorHidden(false)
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
            appIcon: loadBundleAppIcon(),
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

    // MARK: - Keyboard Handling

    func handleCommandKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        guard flags.contains(.command) else { return false }
        let hasOpt = flags.contains(.option)
        let hasShift = flags.contains(.shift)
        let ch = event.charactersIgnoringModifiers ?? ""
        let raw = event.characters ?? ""

        if !hasOpt && (ch == "+" || ch == "=" || raw == "+") {
            if let tid = activeTileId() { zoomTile(tid, delta: AppConstants.zoomStep) }
            return true
        }
        if !hasOpt && (ch == "-" || ch == "_" || raw == "-") {
            if let tid = activeTileId() { zoomTile(tid, delta: -AppConstants.zoomStep) }
            return true
        }
        if !hasOpt && !hasShift && (ch == "0" || raw == "0") {
            if let tid = activeTileId(), let tile = tilesById[tid], tile.filePath != nil, abs(tile.zoom - 1.0) > 0.01 {
                resetTileZoomOnly(tid)
            }
            return true
        }
        return false
    }

    func handleKeyDown(_ event: NSEvent) {
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return }
        let ch = (event.charactersIgnoringModifiers ?? "").lowercased()
        let keyCode = event.keyCode

        switch ch {
        case " ":
            toggleGlobalPlayPause()
        case "f":
            toggleFullScreenSafely()
        case "p":
            toggleFloatingGrid()
        case "m":
            toggleMuteAll()
        case "c":
            toggleGlobalFitMode()
        case "r":
            restartAllVideos()
        case "g":
            toggleGapMode()
        case "h":
            togglePinHUD()
        case "n":
            shuffleFromPool()
        case "[":
            stepGlobalRate(-1)
        case "]":
            stepGlobalRate(1)
        default:
            if keyCode == 51 || keyCode == 117 {
                if let tid = activeTileId() { removeOrClearTile(tid) }
            } else if keyCode == 53 {
                if isFullScreen {
                    mainWindow?.toggleFullScreen(nil)
                } else {
                    hudPinned = false
                    setToolbarVisible(false)
                }
            }
        }
    }

    // MARK: - Tree, Tiles & Dividers Layout Engine

    func createTile(_ tileId: String) -> VideoTileController {
        let ctrl = VideoTileController(id: tileId, delegate: self)
        tilesById[tileId] = ctrl
        canvasView?.addSubview(ctrl.view)
        return ctrl
    }

    func syncDividersWithTree() {
        let splits = BSPTree.collectSplits(rootNode)
        var keep = Set<String>()
        for split in splits {
            keep.insert(split.id)
            if let existing = dividersById[split.id] {
                existing.node = split
            } else {
                let div = MosaicDividerView(node: split, delegate: self)
                dividersById[split.id] = div
                canvasView?.addSubview(div)
            }
        }
        for (id, div) in dividersById where !keep.contains(id) {
            div.removeFromSuperview()
            dividersById.removeValue(forKey: id)
        }
        maintainZOrder()
    }

    func maintainZOrder() {
        guard let canvasView else { return }
        for div in dividersById.values {
            div.removeFromSuperview()
            canvasView.addSubview(div)
        }
        if let toolbarHost {
            toolbarHost.removeFromSuperview()
            canvasView.addSubview(toolbarHost)
        }
        if let toastHost {
            toastHost.removeFromSuperview()
            canvasView.addSubview(toastHost)
        }
    }

    func layoutAll() {
        guard let canvasView, let rootNode else { return }
        let W = canvasView.bounds.width.rounded()
        let H = canvasView.bounds.height.rounded()
        guard W > 0, H > 0 else { return }

        var leafRects: [String: TopDownRect] = [:]
        var dividerRects: [String: DividerLayoutInfo] = [:]
        BSPTree.computeLayout(
            node: rootNode,
            rect: TopDownRect(x: 0, y: 0, w: W, h: H),
            gapPx: gapPx,
            leafRects: &leafRects,
            dividerRects: &dividerRects
        )
        layoutLeafRects = leafRects
        layoutDividerRects = dividerRects

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (leafId, rect) in leafRects {
            let tile = tilesById[leafId] ?? createTile(leafId)
            let nsRect = rect.toAppKitRect(parentHeight: H)
            tile.view.frame = nsRect
            tile.layoutSubviews(width: nsRect.width, height: nsRect.height)
        }

        for (splitId, info) in dividerRects {
            guard let div = dividersById[splitId] else { continue }
            let nsRect = info.hitRect.toAppKitRect(parentHeight: H)
            div.updateGeometry(frame: nsRect, direction: info.direction)
        }

        if let toolbarHost {
            toolbarHost.layoutSubtreeIfNeeded()
            if isFloatingGrid {
                let naturalW = ceil(toolbarHost.fittingSize.width)
                let tbW = min(max(naturalW, 150), max(150, W - 16))
                let tbH: CGFloat = 40
                let tbX = ((W - tbW) * 0.5).rounded()
                let tbY = max(8, H - tbH - 10)
                toolbarHost.frame = NSRect(x: tbX, y: tbY, width: tbW, height: tbH)
            } else {
                let naturalW = ceil(toolbarHost.fittingSize.width)
                let tbW = max(naturalW, 520)
                let tbH: CGFloat = 48
                let clampedW = min(tbW, max(200, W - 24))
                let centeredX = ((W - clampedW) * 0.5).rounded()
                let minLeftX: CGFloat = isFullScreen ? 12 : 82
                let tbX = max(minLeftX, min(centeredX, W - clampedW - 12))
                let tbY = H - tbH - 14
                toolbarHost.frame = NSRect(x: tbX, y: tbY, width: clampedW, height: tbH)
            }
        }

        positionToastHost()

        CATransaction.commit()
    }

    func updateToolbarHUD() {
        let loaded = loadedTiles
        toolbarHUD.isPlaying = globalPlaying
        toolbarHUD.hasLoadedVideos = !loaded.isEmpty
        toolbarHUD.anyUnmuted = loaded.contains { !$0.muted }
        toolbarHUD.activePreset = activePreset
        toolbarHUD.globalFitMode = globalFitMode
        toolbarHUD.hasGap = gapPx > 0
        toolbarHUD.hasPool = videoPool.count > 1
        toolbarHUD.isFullScreen = isFullScreen
        toolbarHUD.isFloatingGrid = isFloatingGrid
    }

    func setToolbarVisible(_ visible: Bool) {
        toolbarVisible = visible
        toolbarHost?.isHidden = !visible
        if !visible {
            toolbarHUD.hoveredItemId = nil
        }
    }

    func positionToastHost() {
        guard let toastHost, let canvasView else { return }
        let W = canvasView.bounds.width
        let H = canvasView.bounds.height
        guard W > 0, H > 0 else { return }

        toastHost.layoutSubtreeIfNeeded()
        let fit = toastHost.fittingSize
        let maxW = max(100, min(580, W - 24))
        let pillW = min(max(100, ceil(fit.width)), maxW)
        let pillH: CGFloat = 34

        // Position exact 10pt below the floating top bar (matching the 10pt gap between tile hover controls & progress bar)
        let barBottomY: CGFloat = toolbarHost?.frame.minY ?? (H - (isFloatingGrid ? 50 : 62))
        let barMidX: CGFloat = toolbarHost?.frame.midX ?? (W * 0.5)
        let rawX = (barMidX - pillW * 0.5).rounded()
        let x = min(max(12, rawX), max(12, W - pillW - 12))
        let y = max(12, (barBottomY - 10 - pillH).rounded())
        toastHost.frame = NSRect(x: x, y: y, width: pillW, height: pillH)
    }

    func showToast(_ text: String, duration: TimeInterval = 2.2) {
        guard let toastHost else { return }
        toastHUD.message = text
        positionToastHost()
        toastHost.isHidden = false
        toastExpireTime = Date().timeIntervalSinceReferenceDate + duration
    }

    // MARK: - Floating Grid Mode (Whole-Grid Always-on-Top PiP)

    func toggleFullScreenSafely() {
        if isFloatingGrid {
            exitFloatingGrid(animate: false)
        }
        mainWindow?.toggleFullScreen(nil)
    }

    func defaultFloatingGridSize(for preset: LayoutPreset?) -> NSSize {
        switch preset {
        case .threeCol:    return NSSize(width: 420, height: 255)
        case .onePlusTwo:  return NSSize(width: 440, height: 270)
        case .onePlusFour: return NSSize(width: 480, height: 300)
        case .fourCol:     return NSSize(width: 490, height: 240)
        case .twoByTwo:    return NSSize(width: 390, height: 300)
        case .threeByTwo:  return NSSize(width: 480, height: 315)
        case .fourByTwo:   return NSSize(width: 540, height: 320)
        case nil:          return NSSize(width: 440, height: 270)
        }
    }

    func toggleFloatingGrid() {
        if isFloatingGrid {
            exitFloatingGrid(animate: !isSmokeTest)
        } else {
            enterFloatingGrid(animate: !isSmokeTest)
        }
    }

    func enterFloatingGrid(animate: Bool = true) {
        guard let win = mainWindow, !isFloatingGrid else { return }
        if isFullScreen {
            pendingEnterFloatingGridAfterExitFullScreen = true
            win.toggleFullScreen(nil)
            return
        }

        savedNormalFrameBeforeFloatingGrid = win.frame
        captureCurrentWindowFrame()

        isFloatingGrid = true
        hoveredTileId = nil
        for tile in tilesById.values {
            tile.applyHoverVisual(false)
        }

        win.standardWindowButton(.closeButton)?.isHidden = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true

        win.minSize = NSSize(width: 240, height: 150)
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let visible = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetFrame: NSRect
        if let prev = lastFloatingGridFrame {
            let w = min(max(240, prev.width), visible.width - 24)
            let h = min(max(150, prev.height), visible.height - 24)
            let x = min(max(prev.origin.x, visible.minX + 12), visible.maxX - w - 12)
            let y = min(max(prev.origin.y, visible.minY + 12), visible.maxY - h - 12)
            targetFrame = NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
        } else {
            let defSz = defaultFloatingGridSize(for: activePreset)
            let w = min(defSz.width, visible.width - 48)
            let h = min(defSz.height, visible.height - 48)
            let x = (visible.maxX - w - 24).rounded()
            let y = (visible.minY + 24).rounded()
            targetFrame = NSRect(x: x, y: y, width: w, height: h)
        }

        updateToolbarHUD()
        win.setFrame(targetFrame, display: true, animate: animate)
        lastFloatingGridFrame = targetFrame
        layoutAll()
        setToolbarVisible(true)
        showToast("Floating Grid • Drag to move • P to expand", duration: 2.6)
    }

    func exitFloatingGrid(animate: Bool = true) {
        guard let win = mainWindow, isFloatingGrid else { return }
        lastFloatingGridFrame = win.frame
        isFloatingGrid = false

        win.level = .normal
        win.collectionBehavior = [.fullScreenPrimary]
        win.minSize = NSSize(width: 520, height: 360)

        win.standardWindowButton(.closeButton)?.isHidden = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = false
        win.standardWindowButton(.zoomButton)?.isHidden = false

        let restoreFrame = savedNormalFrameBeforeFloatingGrid ?? resolveInitialWindowFrame(savedOverride: nil)
        toastHost?.isHidden = true
        toastExpireTime = 0
        updateToolbarHUD()
        win.setFrame(restoreFrame, display: true, animate: animate)
        layoutAll()
        refreshHoverState()
    }

    // MARK: - Core Actions

    func activeTileId() -> String? {
        if let h = hoveredTileId, tilesById[h] != nil { return h }
        if let s = selectedTileId, tilesById[s] != nil { return s }
        return BSPTree.collectLeaves(rootNode).first
    }

    func findLargestTileId() -> String? {
        layoutLeafRects.max(by: { $0.value.area < $1.value.area })?.key
    }

    func applyPreset(_ preset: LayoutPreset, announce: Bool) {
        let oldLeaves = BSPTree.collectLeaves(rootNode)
        var filledIds: [String] = []
        var emptyIds: [String] = []
        for id in oldLeaves {
            if tilesById[id]?.filePath != nil { filledIds.append(id) }
            else { emptyIds.append(id) }
        }
        let orderedReuse = filledIds + emptyIds

        rootNode = BSPTree.buildPresetTree(preset, reuseIds: orderedReuse)
        activePreset = preset

        let newLeaves = Set(BSPTree.collectLeaves(rootNode))
        for id in newLeaves where tilesById[id] == nil {
            _ = createTile(id)
        }
        for (id, tile) in tilesById where !newLeaves.contains(id) {
            tile.destroy()
            tilesById.removeValue(forKey: id)
            clearInteractionRefs(forTileId: id)
        }

        syncDividersWithTree()
        layoutAll()
        for tile in tilesById.values { tile.updateControlsUI() }
        updateToolbarHUD()

        if announce {
            showToast("Layout: \(preset.menuTitle)")
        }
    }

    private func clearInteractionRefs(forTileId tileId: String) {
        if selectedTileId == tileId { selectedTileId = nil }
        if hoveredTileId == tileId { hoveredTileId = nil }
        if scrubbingTileId == tileId { scrubbingTileId = nil }
        if panningTileId == tileId { panningTileId = nil }
    }

    @discardableResult
    func splitTile(_ tileId: String, direction: SplitDirection) -> VideoTileController? {
        guard let root = rootNode else { return nil }
        if BSPTree.collectLeaves(root).count >= AppConstants.maxTiles {
            showToast("Maximum \(AppConstants.maxTiles) simultaneous tiles reached")
            return nil
        }
        let res = BSPTree.splitLeaf(in: root, targetId: tileId, direction: direction)
        guard let newLeafId = res.newLeafId else { return nil }
        rootNode = res.root
        activePreset = nil
        let created = createTile(newLeafId)
        syncDividersWithTree()
        layoutAll()
        for t in tilesById.values { t.updateControlsUI() }
        updateToolbarHUD()
        return created
    }

    func removeOrClearTile(_ tileId: String) {
        guard let root = rootNode, let tile = tilesById[tileId] else { return }
        let leaves = BSPTree.collectLeaves(root)
        if leaves.count <= 1 {
            tile.unloadVideo()
            tile.updateControlsUI()
            updateToolbarHUD()
            showToast("Cleared tile")
            return
        }

        let res = BSPTree.removeLeaf(in: root, targetId: tileId)
        guard res.removed else { return }
        rootNode = res.root
        activePreset = nil

        tile.destroy()
        tilesById.removeValue(forKey: tileId)
        clearInteractionRefs(forTileId: tileId)

        syncDividersWithTree()
        layoutAll()
        for t in tilesById.values { t.updateControlsUI() }
        updateToolbarHUD()
    }

    func swapTiles(_ idA: String, _ idB: String) {
        guard idA != idB, tilesById[idA] != nil, tilesById[idB] != nil else { return }
        BSPTree.swapLeafIds(in: rootNode, idA: idA, idB: idB)
        layoutAll()
        showToast("Swapped tiles")
    }

    func promoteTileOrTogglePlay(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        if let largestId = findLargestTileId(),
           largestId != tileId,
           let rSelf = layoutLeafRects[tileId],
           let rLarge = layoutLeafRects[largestId],
           rLarge.area > rSelf.area * 1.15 {
            swapTiles(tileId, largestId)
            showToast("Moved to largest tile")
        } else {
            toggleTilePlayPause(tileId)
        }
    }

    func updateAllPlayback() {
        for tile in tilesById.values {
            guard tile.player != nil else { continue }
            if globalPlaying && !tile.individuallyPaused {
                tile.play()
            } else {
                tile.pause()
            }
            tile.updateControlsUI()
        }
        updateToolbarHUD()
    }

    func toggleGlobalPlayPause() {
        let loaded = loadedTiles
        if loaded.isEmpty {
            openFilePicker(forTileId: nil, foldersOnly: false)
            return
        }
        globalPlaying.toggle()
        if globalPlaying && loaded.allSatisfy({ $0.individuallyPaused }) {
            for t in loaded { t.individuallyPaused = false }
        }
        updateAllPlayback()
        showToast(globalPlaying ? "Playing All" : "Paused All")
    }

    func toggleTilePlayPause(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.player != nil else { return }
        if !globalPlaying {
            globalPlaying = true
            for t in tilesById.values where t.filePath != nil && t.id != tileId {
                t.individuallyPaused = true
            }
            tile.individuallyPaused = false
        } else {
            tile.individuallyPaused.toggle()
        }
        updateAllPlayback()
    }

    func restartAllVideos() {
        let loaded = loadedTiles
        guard !loaded.isEmpty else { return }
        for t in loaded {
            t.seek(to: 0, exact: true)
            t.individuallyPaused = false
        }
        globalPlaying = true
        updateAllPlayback()
        showToast("Restarted All Videos in Sync")
    }

    func toggleMuteAll() {
        let loaded = loadedTiles
        guard !loaded.isEmpty else { return }
        let anyUnmuted = loaded.contains { !$0.muted }
        for t in loaded {
            t.muted = anyUnmuted
            t.player?.isMuted = anyUnmuted
            t.updateControlsUI()
        }
        updateToolbarHUD()
        showToast(anyUnmuted ? "All Videos Muted" : "All Videos Unmuted")
    }

    func toggleTileMute(_ tileId: String) {
        guard let tile = tilesById[tileId], let player = tile.player else { return }
        tile.muted.toggle()
        player.isMuted = tile.muted
        for t in tilesById.values { t.updateControlsUI() }
        updateToolbarHUD()
    }

    func soloTileAudio(_ tileId: String) {
        guard let target = tilesById[tileId], target.player != nil, let path = target.filePath else { return }
        for t in loadedTiles {
            t.muted = (t.id != tileId)
            t.player?.isMuted = t.muted
            t.updateControlsUI()
        }
        updateToolbarHUD()
        showToast("Solo Audio: \((path as NSString).lastPathComponent)")
    }

    func zoomTile(_ tileId: String, delta: CGFloat) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        selectedTileId = tileId
        let oldZ = tile.zoom
        var newZ = min(max(((oldZ + delta) * 100).rounded() / 100, AppConstants.minZoom), AppConstants.maxZoom)
        if abs(newZ - 1.0) < 0.03 { newZ = 1.0 }
        let ratio = newZ / max(0.01, oldZ)
        tile.zoom = newZ
        tile.panX *= ratio
        tile.panY *= ratio
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast("Zoom: \(Int((newZ * 100).rounded()))%\(newZ == 1.0 ? " (Default)" : "")")
    }

    func pinchZoomTile(_ tileId: String, factor: CGFloat) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        selectedTileId = tileId
        let oldZ = tile.zoom
        var newZ = min(max(oldZ * factor, AppConstants.minZoom), AppConstants.maxZoom)
        if abs(newZ - 1.0) < 0.015 { newZ = 1.0 }
        let ratio = newZ / max(0.01, oldZ)
        tile.zoom = newZ
        tile.panX *= ratio
        tile.panY *= ratio
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast("Zoom: \(Int((newZ * 100).rounded()))%", duration: 1.0)
    }

    func resetTileZoomOnly(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        tile.zoom = 1.0
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast("Zoom: 100%")
    }

    func resetTilePan(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        tile.panX = 0
        tile.panY = 0
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast("Video Centered")
    }

    func resetTileZoomPan(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.filePath != nil else { return }
        tile.zoom = 1.0
        tile.panX = 0
        tile.panY = 0
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast("Reset Zoom & Position (100%)")
    }

    func toggleGlobalFitMode() {
        globalFitMode = (globalFitMode == .fill) ? .fit : .fill
        for tile in tilesById.values {
            tile.fitMode = nil
            tile.panX = 0
            tile.panY = 0
            tile.updateVideoFrame()
            tile.updateControlsUI()
        }
        updateToolbarHUD()
        showToast(globalFitMode == .fill ? "Aspect: Fill Edge-to-Edge (Crop)" : "Aspect: Fit Whole Video (No Crop)")
    }

    func toggleTileFitMode(_ tileId: String) {
        guard let tile = tilesById[tileId] else { return }
        let next: FitMode = (tile.effectiveFitMode == .fill) ? .fit : .fill
        tile.fitMode = next
        tile.panX = 0
        tile.panY = 0
        tile.updateVideoFrame()
        tile.updateControlsUI()
        showToast(next == .fill ? "Tile: Fill (Crop) • Centered" : "Tile: Fit Whole Video • Centered")
    }

    func setTileFitMode(_ tileId: String, mode: FitMode) {
        guard let tile = tilesById[tileId] else { return }
        tile.fitMode = mode
        tile.panX = 0
        tile.panY = 0
        tile.updateVideoFrame()
        tile.updateControlsUI()
    }

    func setTileRate(_ tileId: String, rate: Float) {
        guard let tile = tilesById[tileId] else { return }
        tile.rate = rate
        if tile.player != nil && globalPlaying && !tile.individuallyPaused {
            tile.play()
        }
        showToast("Tile Speed: \(rate)×")
    }

    func stepGlobalRate(_ delta: Int) {
        let curIdx = AppConstants.speedSteps.firstIndex(of: globalRate) ?? 2
        let nextIdx = min(max(curIdx + delta, 0), AppConstants.speedSteps.count - 1)
        globalRate = AppConstants.speedSteps[nextIdx]
        for tile in tilesById.values {
            tile.rate = globalRate
            if tile.player != nil && globalPlaying && !tile.individuallyPaused {
                tile.play()
            }
        }
        showToast("Playback Speed: \(globalRate)×")
    }

    func toggleGapMode() {
        gapPx = (gapPx == 0) ? 2 : 0
        layoutAll()
        updateToolbarHUD()
        showToast(gapPx == 0 ? "Seamless Edge-to-Edge" : "Thin Divider Borders")
    }

    func resetAllSplits() {
        BSPTree.resetRatios(in: rootNode)
        layoutAll()
        showToast("Reset All Divider Sizes")
    }

    func togglePinHUD() {
        hudPinned.toggle()
        setToolbarVisible(hudPinned || loadedTiles.isEmpty)
        showToast(hudPinned ? "Toolbar Pinned Visible" : "Toolbar Auto-Hide Enabled")
    }

    func clearAllVideos() {
        for t in tilesById.values {
            t.unloadVideo()
            t.updateControlsUI()
        }
        updateToolbarHUD()
        showToast("Cleared all videos")
    }

    func addToVideoPool(_ paths: [String]) {
        var existing = Set(videoPool)
        for p in paths where videoPool.count < 2000 && existing.insert(p).inserted {
            videoPool.append(p)
        }
        updateToolbarHUD()
    }

    func shuffleFromPool() {
        if videoPool.isEmpty {
            openFilePicker(forTileId: nil, foldersOnly: true)
            return
        }
        let hasFFmpeg = FFmpegTranscoder.locateFFmpeg() != nil
        let playablePool = videoPool.filter { path in
            FileManager.default.fileExists(atPath: path) &&
            (!MediaFiles.requiresFFmpeg(path) || hasFFmpeg || FFmpegTranscoder.cachedPlayableURL(for: path) != nil)
        }
        guard !playablePool.isEmpty else {
            showToast("Install optional FFmpeg to shuffle these videos", duration: 3.0)
            return
        }
        let existingLoaded = loadedTiles
        let allExistingMuted = !existingLoaded.isEmpty && existingLoaded.allSatisfy { $0.muted }

        let leaves = BSPTree.collectLeaves(rootNode)
        let shuffled = playablePool.shuffled()
        let count = min(leaves.count, shuffled.count)
        for i in 0..<count {
            if let tile = tilesById[leaves[i]] {
                tile.loadVideo(path: shuffled[i], muted: allExistingMuted ? true : (i > 0))
            }
        }
        globalPlaying = true
        updateAllPlayback()
        refreshHoverState()
        showToast("Shuffled \(count) video\(count == 1 ? "" : "s") from pool (\(playablePool.count) total)")
    }

    // MARK: - Smart Multi-Video Loading & File Picker

    func distributeVideos(_ rawPaths: [String], targetTileId: String?) {
        let allPaths = MediaFiles.expandVideoPaths(rawPaths)
        guard !allPaths.isEmpty else {
            showToast("No supported videos found")
            return
        }

        // Check if any selected files need optional external FFmpeg
        let ffmpegNeeded = allPaths.filter { MediaFiles.requiresFFmpeg($0) && FFmpegTranscoder.cachedPlayableURL(for: $0) == nil }
        var paths = allPaths

        if !ffmpegNeeded.isEmpty && FFmpegTranscoder.locateFFmpeg() == nil {
            let exts = Array(Set(ffmpegNeeded.map { ".\(($0 as NSString).pathExtension.lowercased())" })).sorted().joined(separator: ", ")
            if !isSmokeTest {
                modalOpen = true
                setCursorHidden(false)
                let newlyConfigured = FFmpegDialog.show(missingFormatHint: exts, appIcon: loadBundleAppIcon())
                modalOpen = false
                lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
                if newlyConfigured {
                    showToast("FFmpeg configured — loading videos…")
                } else {
                    paths = allPaths.filter { !MediaFiles.requiresFFmpeg($0) || FFmpegTranscoder.cachedPlayableURL(for: $0) != nil }
                    if paths.isEmpty {
                        showToast("Install optional FFmpeg to play \(exts)", duration: 3.0)
                        return
                    }
                }
            } else {
                paths = allPaths.filter { !MediaFiles.requiresFFmpeg($0) || FFmpegTranscoder.cachedPlayableURL(for: $0) != nil }
                if paths.isEmpty { return }
            }
        }

        addToVideoPool(paths)

        let existingLoaded = loadedTiles
        let allExistingMuted = !existingLoaded.isEmpty && existingLoaded.allSatisfy { $0.muted }
        let hadAnyUnmuted = existingLoaded.contains { !$0.muted }

        if paths.count == 1, let tid = targetTileId, let tile = tilesById[tid] {
            let keepMuted = tile.filePath != nil ? tile.muted : allExistingMuted
            tile.loadVideo(path: paths[0], muted: keepMuted)
            globalPlaying = true
            updateAllPlayback()
            refreshHoverState()
            return
        }

        let leaves = BSPTree.collectLeaves(rootNode)
        var slots: [String] = []
        var used = Set<String>()

        if let tid = targetTileId, tilesById[tid] != nil {
            slots.append(tid)
            used.insert(tid)
        }
        for id in leaves where !used.contains(id) {
            if tilesById[id]?.filePath == nil {
                slots.append(id)
                used.insert(id)
            }
        }

        var needed = min(paths.count, AppConstants.maxTiles) - slots.count
        while needed > 0 && BSPTree.collectLeaves(rootNode).count < AppConstants.maxTiles {
            guard let bigId = findLargestTileId() ?? BSPTree.collectLeaves(rootNode).first else { break }
            let r = layoutLeafRects[bigId]
            let dir: SplitDirection = (r != nil && r!.w >= r!.h) ? .horizontal : .vertical
            guard let created = splitTile(bigId, direction: dir) else { break }
            slots.append(created.id)
            used.insert(created.id)
            needed -= 1
        }

        if slots.count < min(paths.count, AppConstants.maxTiles) {
            for id in BSPTree.collectLeaves(rootNode) where !used.contains(id) && slots.count < paths.count {
                slots.append(id)
                used.insert(id)
            }
        }

        let loadCount = min(paths.count, slots.count)
        for i in 0..<loadCount {
            guard let tile = tilesById[slots[i]] else { continue }
            let shouldMute = allExistingMuted ? true : ((paths.count > 1) ? (hadAnyUnmuted || i > 0) : false)
            tile.loadVideo(path: paths[i], muted: shouldMute)
        }

        globalPlaying = true
        updateAllPlayback()
        refreshHoverState()

        if paths.count > loadCount {
            showToast("Loaded \(loadCount) of \(paths.count) videos (press N to shuffle rest • M for all audio)", duration: 3.2)
        } else if loadCount > 1 && !hadAnyUnmuted && !allExistingMuted {
            showToast("Playing \(loadCount) videos • Tile 1 audio active (M to unmute all)", duration: 2.8)
        } else {
            showToast("Loaded \(loadCount) video\(loadCount == 1 ? "" : "s")")
        }
    }

    func openFilePicker(forTileId targetTileId: String?, foldersOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !foldersOnly
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = foldersOnly ? "Choose Folder of Videos" : "Choose Videos"
        panel.prompt = "Load"

        if !foldersOnly {
            panel.allowedContentTypes = MediaFiles.allowedOpenPanelContentTypes()
        }

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK else { return }
        let picked = panel.urls.map { $0.path }
        if !picked.isEmpty {
            distributeVideos(picked, targetTileId: targetTileId)
        }
    }

    // MARK: - Divider Magnetic Video-Dimension Snapping

    func computeVideoSnap(for splitNode: LayoutNode, parentRect: TopDownRect, rawRatio: CGFloat) -> VideoSnapResult? {
        let isHoriz = splitNode.direction == .horizontal
        let avail = max(1, (isHoriz ? parentRect.w : parentRect.h) - gapPx)
        var candidates: [VideoSnapResult] = []

        var firstBorder: [(id: String, frac: CGFloat)] = []
        BSPTree.collectBorderLeaves(node: splitNode.first, direction: splitNode.direction, atEndEdge: true, fraction: 1.0, out: &firstBorder)
        for entry in firstBorder {
            guard let tile = tilesById[entry.id],
                  tile.filePath != nil,
                  let lr = layoutLeafRects[entry.id],
                  entry.frac > 0.01 else { continue }
            let aspect = tile.videoAspect > 0 ? tile.videoAspect : (9.0 / 16.0)
            let idealPx = isHoriz ? (lr.h * aspect) : (lr.w / aspect)
            let neededFirst = idealPx / entry.frac
            let snapR = neededFirst / avail
            if snapR >= AppConstants.minRatio && snapR <= AppConstants.maxRatio {
                candidates.append(VideoSnapResult(ratio: snapR, label: isHoriz ? "Video Width" : "Video Height"))
            }
        }

        var secondBorder: [(id: String, frac: CGFloat)] = []
        BSPTree.collectBorderLeaves(node: splitNode.second, direction: splitNode.direction, atEndEdge: false, fraction: 1.0, out: &secondBorder)
        for entry in secondBorder {
            guard let tile = tilesById[entry.id],
                  tile.filePath != nil,
                  let lr = layoutLeafRects[entry.id],
                  entry.frac > 0.01 else { continue }
            let aspect = tile.videoAspect > 0 ? tile.videoAspect : (9.0 / 16.0)
            let idealPx = isHoriz ? (lr.h * aspect) : (lr.w / aspect)
            let neededSecond = idealPx / entry.frac
            let snapR = (avail - neededSecond) / avail
            if snapR >= AppConstants.minRatio && snapR <= AppConstants.maxRatio {
                candidates.append(VideoSnapResult(ratio: snapR, label: isHoriz ? "Video Width" : "Video Height"))
            }
        }

        var best: VideoSnapResult?
        var bestDist = AppConstants.videoSnapPx + 0.001
        for c in candidates {
            let distPx = abs(rawRatio - c.ratio) * avail
            if distPx <= AppConstants.videoSnapPx && distPx < bestDist {
                bestDist = distPx
                best = c
            }
        }
        return best
    }

    // MARK: - MosaicDividerDelegate

    var isManualHideActive: Bool { manualHideActive }

    func dividerDidHover(_ splitId: String, entered: Bool) {
        guard let div = dividersById[splitId] else { return }
        if entered {
            hoveredDividerId = splitId
            if div.node.direction == .horizontal {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.resizeUpDown.set()
            }
            div.updateAppearance(hovered: true, dragging: false)
        } else {
            if hoveredDividerId == splitId { hoveredDividerId = nil }
            if activeDividerDrag == nil {
                NSCursor.arrow.set()
                div.updateAppearance(hovered: false, dragging: false)
            }
        }
    }

    func dividerDidDoubleClick(_ splitId: String) {
        guard let div = dividersById[splitId] else { return }
        div.node.ratio = div.node.defaultRatio
        layoutAll()
        let p = Int((div.node.ratio * 100).rounded())
        showToast("Reset Split to \(p)% / \(100 - p)%")
    }

    func dividerDidBeginDrag(_ splitId: String) {
        guard let div = dividersById[splitId], let info = layoutDividerRects[splitId] else { return }
        activeDividerDrag = ActiveDividerDrag(splitId: splitId, node: div.node, parentRect: info.parentRect)
        div.updateAppearance(hovered: true, dragging: true)
        if div.node.direction == .horizontal {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.resizeUpDown.set()
        }
    }

    func dividerDidDrag(_ splitId: String, event: NSEvent) {
        guard let drag = activeDividerDrag else { return }
        let td = convertWindowPointToCanvasTopDown(event.locationInWindow)
        let pr = drag.parentRect

        var rawRatio = drag.node.direction == .horizontal
            ? (td.x - pr.x) / max(1, pr.w)
            : (td.y - pr.y) / max(1, pr.h)

        var snapLabel: String?
        if event.modifierFlags.contains(.shift) {
            let snaps: [CGFloat] = [0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75]
            var snapped = (rawRatio * 20).rounded() / 20
            for s in snaps where abs(rawRatio - s) < 0.025 {
                snapped = s
                break
            }
            rawRatio = snapped
        } else if let vSnap = computeVideoSnap(for: drag.node, parentRect: pr, rawRatio: rawRatio) {
            rawRatio = vSnap.ratio
            snapLabel = vSnap.label
        }

        drag.node.ratio = min(max(rawRatio, AppConstants.minRatio), AppConstants.maxRatio)
        dividersById[drag.splitId]?.updateAppearance(hovered: true, dragging: true, snapped: snapLabel != nil)
        layoutAll()

        let p1 = Int((drag.node.ratio * 100).rounded())
        if let snapLabel {
            showToast("\(p1)%  |  \(100 - p1)%  •  Snapped to \(snapLabel)", duration: 1.5)
        } else {
            showToast("\(p1)%  |  \(100 - p1)%  (Hold ⇧ to snap % • Double-click to reset)", duration: 1.5)
        }
    }

    func dividerDidEndDrag(_ splitId: String) {
        guard let drag = activeDividerDrag else { return }
        activeDividerDrag = nil
        let stillHovered = hoveredDividerId == drag.splitId
        dividersById[drag.splitId]?.updateAppearance(hovered: stillHovered, dragging: false)
        if !stillHovered {
            NSCursor.arrow.set()
        }
    }

    // MARK: - Hover, Auto-Hide & Cursor Synchronization

    func setCursorHidden(_ shouldHide: Bool) {
        if isSmokeTest {
            cursorHidden = shouldHide
            return
        }
        guard shouldHide != cursorHidden else { return }
        NSCursor.setHiddenUntilMouseMoves(shouldHide)
        cursorHidden = shouldHide
    }

    func wakeHUD() {
        manualHideActive = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
        setCursorHidden(false)
        refreshHoverState()
    }

    func hideAllOverlaysImmediately(atTopDown tdPt: CGPoint) {
        hudPinned = false
        manualHideActive = true
        manualHideMousePt = tdPt
        lastMouseMoveTime = 0

        for tile in tilesById.values {
            tile.applyHoverVisual(false)
        }
        hoveredTileId = nil

        for div in dividersById.values {
            div.updateAppearance(hovered: false, dragging: false)
        }
        hoveredDividerId = nil

        setToolbarVisible(false)
        setCursorHidden(true)
    }

    private func isPoint(_ pt: CGPoint, in rect: NSRect, margin: CGFloat) -> Bool {
        pt.x >= rect.minX - margin && pt.x <= rect.maxX + margin &&
        pt.y >= rect.minY - margin && pt.y <= rect.maxY + margin
    }

    func isPointOverActiveTileControls(_ tdPt: CGPoint) -> Bool {
        guard let tid = hoveredTileId,
              let tile = tilesById[tid],
              let tileRect = layoutLeafRects[tid],
              tile.filePath != nil else { return false }

        let localPt = CGPoint(x: tdPt.x - tileRect.x, y: tileRect.h - (tdPt.y - tileRect.y))
        if !tile.hoverTopBar.isHidden && isPoint(localPt, in: tile.hoverTopBar.frame, margin: 6) {
            return true
        }
        if !tile.hoverBottomBar.isHidden && isPoint(localPt, in: tile.hoverBottomBar.frame, margin: 6) {
            return true
        }
        return false
    }

    func refreshHoverState(overrideWindowMousePt: NSPoint? = nil, forceAppActive: Bool? = nil) {
        guard let mainWindow, let canvasView else { return }
        let W = canvasView.bounds.width
        let H = canvasView.bounds.height

        let winPt = overrideWindowMousePt ?? mainWindow.mouseLocationOutsideOfEventStream
        let localPt = canvasView.convert(winPt, from: nil)
        let insideWindow = localPt.x >= 0 && localPt.x <= W && localPt.y >= 0 && localPt.y <= H
        let tdPt = CGPoint(x: localPt.x, y: H - localPt.y)
        let now = Date().timeIntervalSinceReferenceDate

        if manualHideActive {
            let moved = hypot(tdPt.x - manualHideMousePt.x, tdPt.y - manualHideMousePt.y)
            if insideWindow && moved > 4 {
                manualHideActive = false
                lastMousePt = tdPt
                lastMouseMoveTime = now
            } else if !insideWindow {
                manualHideActive = false
                setCursorHidden(false)
            } else if moved > 0.5 && cursorHidden && !isSmokeTest {
                // macOS unhides setHiddenUntilMouseMoves on a 1px nudge; keep cursor synced until intentional wake (>4px)
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        } else if insideWindow && (abs(tdPt.x - lastMousePt.x) > 0.5 || abs(tdPt.y - lastMousePt.y) > 0.5) {
            lastMousePt = tdPt
            lastMouseMoveTime = now
        }

        let loadedCount = loadedTiles.count

        let overToolbar = toolbarVisible && insideWindow && (toolbarHost != nil) &&
            isPoint(localPt, in: toolbarHost!.frame, margin: 8)
        let overTileControls = !manualHideActive && insideWindow && !overToolbar &&
            isPointOverActiveTileControls(tdPt)
        let overAnyControl = overToolbar || overTileControls

        // Never hide controls, cursor, or tooltips while the cursor is resting on them
        if overAnyControl && !manualHideActive {
            lastMouseMoveTime = now
        }

        let idleElapsed = now - lastMouseMoveTime
        let isIdleHidden = manualHideActive || (
            !overAnyControl && loadedCount > 0 && globalPlaying && !hudPinned &&
            !modalOpen && activeDividerDrag == nil && scrubbingTileId == nil &&
            panningTileId == nil && idleElapsed > AppConstants.autoHideDelay
        )

        let newHoveredTile: String? = (!isFloatingGrid && insideWindow && !isIdleHidden && !overToolbar && activeDividerDrag == nil && panningTileId == nil)
            ? hitTestTile(atTopDown: tdPt)
            : nil

        if newHoveredTile != hoveredTileId {
            let prevId = hoveredTileId
            hoveredTileId = newHoveredTile
            if let prevId { tilesById[prevId]?.applyHoverVisual(false) }
            if let newHoveredTile { tilesById[newHoveredTile]?.applyHoverVisual(true) }
        } else if let tid = newHoveredTile, let tile = tilesById[tid], tile.filePath != nil {
            // If a video just finished loading/converting while the cursor was already inside this tile, reveal hover controls immediately
            if tile.loadingOverlay.isHidden && (tile.hoverTopBar.isHidden || tile.hoverBottomBar.isHidden) {
                tile.applyHoverVisual(true)
            } else {
                tile.updateScrubVisual()
            }
        }

        // Guarantee no divider line ever gets stuck visible when idle, hidden, or pointer moved away
        if activeDividerDrag == nil {
            for (sid, div) in dividersById {
                let overDiv: Bool
                if insideWindow && !isIdleHidden && !overToolbar && !overTileControls,
                   let info = layoutDividerRects[sid] {
                    overDiv = info.hitRect.contains(tdPt)
                } else {
                    overDiv = false
                }
                if !overDiv {
                    div.updateAppearance(hovered: false, dragging: false)
                    if hoveredDividerId == sid { hoveredDividerId = nil }
                }
            }
        }

        let nearTop = insideWindow && tdPt.y <= 92
        let shouldShowToolbar: Bool
        if isFloatingGrid {
            shouldShowToolbar = !manualHideActive && (
                overToolbar || loadedCount == 0 || hudPinned || !globalPlaying ||
                (insideWindow && !isIdleHidden)
            )
        } else {
            shouldShowToolbar = !manualHideActive && (
                overToolbar || loadedCount == 0 || hudPinned || !globalPlaying ||
                (nearTop && !isIdleHidden) ||
                (insideWindow && idleElapsed < AppConstants.autoHideDelay && tdPt.y <= 116)
            )
        }
        if shouldShowToolbar != toolbarVisible {
            setToolbarVisible(shouldShowToolbar)
        }

        // Hide cursor at the exact same moment as the progress bar & hover controls
        let appActive = forceAppActive ?? (NSApp.isActive && mainWindow.isKeyWindow)
        let shouldHideCursor = isIdleHidden && !overAnyControl && insideWindow && appActive && !toolbarVisible
        setCursorHidden(shouldHideCursor)

        if let toastHost, !toastHost.isHidden, now > toastExpireTime, activeDividerDrag == nil {
            toastHost.isHidden = true
        }
    }

    // MARK: - MosaicCanvasDelegate

    func canvasMouseMoved() {
        if manualHideActive { refreshHoverState() } else { wakeHUD() }
    }

    func canvasMouseEntered() {
        if manualHideActive { refreshHoverState() } else { wakeHUD() }
    }

    func canvasMouseExited() {
        refreshHoverState()
    }

    func canvasReceivedDroppedPaths(_ paths: [String]) {
        distributeVideos(paths, targetTileId: nil)
    }

    // MARK: - VideoTileDelegate

    var totalTileCount: Int { BSPTree.collectLeaves(rootNode).count }

    var loadedTiles: [VideoTileController] {
        BSPTree.collectLeaves(rootNode).compactMap { id in
            guard let t = tilesById[id], t.filePath != nil else { return nil }
            return t
        }
    }

    func canvasSize() -> CGSize {
        canvasView?.bounds.size ?? .zero
    }

    func convertWindowPointToCanvasAppKit(_ winPt: NSPoint) -> NSPoint {
        canvasView?.convert(winPt, from: nil) ?? winPt
    }

    func convertWindowPointToCanvasTopDown(_ winPt: NSPoint) -> CGPoint {
        let local = convertWindowPointToCanvasAppKit(winPt)
        let h = canvasSize().height
        return CGPoint(x: local.x, y: h - local.y)
    }

    func performWindowDrag(with event: NSEvent) {
        mainWindow?.performDrag(with: event)
    }

    func hitTestTile(atTopDown point: CGPoint) -> String? {
        let orderedLeaves = BSPTree.collectLeaves(rootNode)
        // Use half-open bounds first so shared 1px edges between seamless tiles never flicker
        for id in orderedLeaves {
            if let rect = layoutLeafRects[id], rect.containsHalfOpen(point) {
                return id
            }
        }
        // Fallback to closed bounds for the far right / bottom canvas edge
        for id in orderedLeaves {
            if let rect = layoutLeafRects[id], rect.contains(point) {
                return id
            }
        }
        return nil
    }

    func tileController(for id: String) -> VideoTileController? {
        tilesById[id]
    }

    func tileDidSelect(_ tileId: String) { selectedTileId = tileId }
    func tileDidRequestFilePicker(_ tileId: String) { wakeHUD(); openFilePicker(forTileId: tileId, foldersOnly: false) }
    func tileDidClickPlayPause(_ tileId: String) { wakeHUD(); toggleTilePlayPause(tileId) }
    func tileDidClickMute(_ tileId: String) { wakeHUD(); toggleTileMute(tileId) }
    func tileDidClickSolo(_ tileId: String) { wakeHUD(); soloTileAudio(tileId) }
    func tileDidZoom(_ tileId: String, delta: CGFloat) { wakeHUD(); zoomTile(tileId, delta: delta) }
    func tileDidPinchZoom(_ tileId: String, factor: CGFloat) { pinchZoomTile(tileId, factor: factor) }
    func tileDidResetZoomOnly(_ tileId: String) { wakeHUD(); resetTileZoomOnly(tileId) }
    func tileDidResetPan(_ tileId: String) { wakeHUD(); resetTilePan(tileId) }
    func tileDidToggleFit(_ tileId: String) { wakeHUD(); toggleTileFitMode(tileId) }
    func tileDidSplit(_ tileId: String, direction: SplitDirection) { wakeHUD(); _ = splitTile(tileId, direction: direction) }
    func tileDidRequestClose(_ tileId: String) { wakeHUD(); removeOrClearTile(tileId) }
    func tileDidDoubleClick(_ tileId: String) { promoteTileOrTogglePlay(tileId) }
    func tileDidSwap(_ sourceId: String, with targetId: String) { swapTiles(sourceId, targetId) }
    func tileDidReceiveDroppedPaths(_ paths: [String], on tileId: String) { distributeVideos(paths, targetTileId: tileId) }
    func tileDidSingleClickToHide(atTopDown point: CGPoint) { hideAllOverlaysImmediately(atTopDown: point) }
    func tileDidBeginPan(_ tileId: String) { panningTileId = tileId; manualHideActive = false; setCursorHidden(false) }
    func tileDidEndPan(_ tileId: String) { if panningTileId == tileId { panningTileId = nil } }
    func tileDidWakeHUD() { wakeHUD() }
    func tileDidUpdateScrubState() { refreshHoverState() }
    func tileDidUpdateToolbar() { updateToolbarHUD() }
    func tileDidShowToast(_ message: String) { showToast(message) }
    func tileDidRequestExitFloatingGrid() { wakeHUD(); exitFloatingGrid(animate: !isSmokeTest) }

    // MARK: - Tile Right-Click Context Menu

    func tileDidRightClick(_ tileId: String, event: NSEvent) {
        guard let tile = tilesById[tileId] else { return }
        selectedTileId = tileId

        let menu = NSMenu(title: "Tile Actions")
        menu.autoenablesItems = false

        func add(_ title: String, tag: String, enabled: Bool = true, checked: Bool = false) {
            let item = NSMenuItem(title: title, action: #selector(handleContextMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tag
            item.isEnabled = enabled
            if checked { item.state = .on }
            menu.addItem(item)
        }

        if isFloatingGrid {
            add("Exit Floating Grid", tag: "\(tileId)|exitFloatingGrid")
            let layoutSubItem = NSMenuItem(title: "Switch Grid Layout", action: nil, keyEquivalent: "")
            let layoutSub = NSMenu(title: "Switch Grid Layout")
            for preset in LayoutPreset.allCases {
                let pi = NSMenuItem(title: preset.menuTitle, action: #selector(menuSelectPreset(_:)), keyEquivalent: "")
                pi.target = self
                pi.representedObject = preset.rawValue
                if activePreset == preset { pi.state = .on }
                layoutSub.addItem(pi)
            }
            layoutSubItem.submenu = layoutSub
            menu.addItem(layoutSubItem)
            menu.addItem(.separator())
        }

        add(tile.filePath != nil ? "Replace Video…" : "Choose Video…", tag: "\(tileId)|pick")

        if tile.filePath != nil {
            let isPlayingThis = globalPlaying && !tile.individuallyPaused
            add(isPlayingThis ? "Pause This Video" : "Play This Video", tag: "\(tileId)|playpause")
            add("Restart This Video", tag: "\(tileId)|restart")
            menu.addItem(.separator())

            add(tile.muted ? "Unmute Audio" : "Mute Audio", tag: "\(tileId)|mute")
            add("Solo Audio (Mute Others)", tag: "\(tileId)|solo")
            menu.addItem(.separator())

            let fit = tile.effectiveFitMode
            add("Fill Tile (Crop to Edge)", tag: "\(tileId)|setfit|fill", checked: fit == .fill)
            add("Fit Whole Video (No Crop)", tag: "\(tileId)|setfit|fit", checked: fit == .fit)
            menu.addItem(.separator())

            let isZoomed = abs(tile.zoom - 1.0) > 0.01
            let isPanned = abs(tile.panX) > 0.5 || abs(tile.panY) > 0.5
            add("Zoom In (⌘+)", tag: "\(tileId)|zoomIn")
            add("Zoom Out (⌘-)", tag: "\(tileId)|zoomOut")
            add("Reset Zoom to 100% (⌘0)", tag: "\(tileId)|resetZoomOnly", enabled: isZoomed)
            add("Center Video (Reset Position)", tag: "\(tileId)|resetPan", enabled: isPanned)
            add("Reset Zoom & Position", tag: "\(tileId)|resetZoom", enabled: isZoomed || isPanned)

            let speedItem = NSMenuItem(title: "Playback Speed", action: nil, keyEquivalent: "")
            let speedSub = NSMenu(title: "Playback Speed")
            for sp in AppConstants.speedSteps {
                let si = NSMenuItem(title: "\(sp)×", action: #selector(handleContextMenuAction(_:)), keyEquivalent: "")
                si.target = self
                si.representedObject = "\(tileId)|speed|\(sp)"
                if abs(tile.rate - sp) < 0.01 { si.state = .on }
                speedSub.addItem(si)
            }
            speedItem.submenu = speedSub
            menu.addItem(speedItem)
        }

        menu.addItem(.separator())
        let canSplit = totalTileCount < AppConstants.maxTiles
        add("Split Left / Right", tag: "\(tileId)|splitH", enabled: canSplit)
        add("Split Top / Bottom", tag: "\(tileId)|splitV", enabled: canSplit)

        if tile.filePath != nil, let largestId = findLargestTileId(), largestId != tileId {
            add("Swap With Largest Tile", tag: "\(tileId)|promote")
        }
        add("Reset All Split Sizes", tag: "\(tileId)|resetSplits")

        menu.addItem(.separator())
        if tile.filePath != nil {
            add("Clear Video", tag: "\(tileId)|clear")
        }
        add("Remove Tile", tag: "\(tileId)|close", enabled: totalTileCount > 1)

        modalOpen = true
        setCursorHidden(false)
        NSMenu.popUpContextMenu(menu, with: event, for: tile.view)
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
    }

    @objc private func handleContextMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        wakeHUD()
        let parts = raw.split(separator: "|").map(String.init)
        guard parts.count >= 2 else { return }
        let tileId = parts[0]
        let cmd = parts[1]
        let arg = parts.count >= 3 ? parts[2] : ""

        switch cmd {
        case "exitFloatingGrid": exitFloatingGrid(animate: !isSmokeTest)
        case "pick":             openFilePicker(forTileId: tileId, foldersOnly: false)
        case "playpause":     toggleTilePlayPause(tileId)
        case "restart":
            if let t = tilesById[tileId] {
                t.seek(to: 0, exact: true)
                t.individuallyPaused = false
                updateAllPlayback()
            }
        case "mute":          toggleTileMute(tileId)
        case "solo":          soloTileAudio(tileId)
        case "setfit":
            if let m = FitMode(rawValue: arg) { setTileFitMode(tileId, mode: m) }
        case "zoomIn":        zoomTile(tileId, delta: AppConstants.zoomStep)
        case "zoomOut":       zoomTile(tileId, delta: -AppConstants.zoomStep)
        case "resetZoomOnly": resetTileZoomOnly(tileId)
        case "resetPan":      resetTilePan(tileId)
        case "resetZoom":     resetTileZoomPan(tileId)
        case "speed":
            if let sp = Float(arg) { setTileRate(tileId, rate: sp) }
        case "splitH":        _ = splitTile(tileId, direction: .horizontal)
        case "splitV":        _ = splitTile(tileId, direction: .vertical)
        case "promote":
            if let big = findLargestTileId(), big != tileId { swapTiles(tileId, big) }
        case "resetSplits":   resetAllSplits()
        case "clear":
            if let t = tilesById[tileId] {
                t.unloadVideo()
                t.updateControlsUI()
                updateToolbarHUD()
            }
        case "close":         removeOrClearTile(tileId)
        default: break
        }
    }

    // MARK: - Window Sizing Persistence

    private var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppConstants.appName, isDirectory: true)
    }

    private var windowPrefsURL: URL { appSupportDir.appendingPathComponent("window.json") }

    func allVisibleScreenRects() -> [SavedRect] {
        let screens = NSScreen.screens
        if !screens.isEmpty {
            return screens.map { sc in
                let vf = sc.visibleFrame
                return SavedRect(x: Double(vf.origin.x.rounded()), y: Double(vf.origin.y.rounded()), w: Double(vf.width.rounded()), h: Double(vf.height.rounded()))
            }
        }
        return [mainVisibleScreenRect()]
    }

    func mainVisibleScreenRect() -> SavedRect {
        if let vf = NSScreen.main?.visibleFrame {
            return SavedRect(x: Double(vf.origin.x.rounded()), y: Double(vf.origin.y.rounded()), w: Double(vf.width.rounded()), h: Double(vf.height.rounded()))
        }
        return SavedRect(x: 100, y: 100, w: 1280, h: 800)
    }

    func isFrameMaximized(_ frame: SavedRect, on screen: SavedRect) -> Bool {
        abs(frame.w - screen.w) <= 10 &&
        abs(frame.h - screen.h) <= 10 &&
        abs(frame.x - screen.x) <= 10 &&
        abs(frame.y - screen.y) <= 10
    }

    func captureCurrentWindowFrame() {
        guard !isSmokeTest, let win = mainWindow, !isFullScreen, !transitioningFullScreen else { return }
        if isFloatingGrid {
            lastFloatingGridFrame = win.frame
            return
        }
        let f = win.frame
        let rect = SavedRect(x: Double(f.origin.x.rounded()), y: Double(f.origin.y.rounded()), w: Double(f.width.rounded()), h: Double(f.height.rounded()))
        guard rect.w >= 400, rect.h >= 300 else { return }

        let refScreen: SavedRect
        if let vf = win.screen?.visibleFrame {
            refScreen = SavedRect(x: Double(vf.origin.x.rounded()), y: Double(vf.origin.y.rounded()), w: Double(vf.width.rounded()), h: Double(vf.height.rounded()))
        } else {
            refScreen = mainVisibleScreenRect()
        }
        lastWindowedFrame = rect
        lastWindowedMaximized = isFrameMaximized(rect, on: refScreen)
    }

    func scheduleSaveWindowFramePrefs() {
        guard !isSmokeTest else { return }
        captureCurrentWindowFrame()
        windowFrameSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.saveWindowFramePrefs()
            }
        }
        windowFrameSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    func saveWindowFramePrefs() {
        guard !isSmokeTest else { return }
        windowFrameSaveWorkItem?.cancel()
        windowFrameSaveWorkItem = nil
        captureCurrentWindowFrame()
        guard let frame = lastWindowedFrame else { return }
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            let prefs = SavedWindowPrefs(version: 1, isMaximized: lastWindowedMaximized, frame: frame)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(prefs)
            try data.write(to: windowPrefsURL, options: .atomic)
        } catch {}
    }

    func loadWindowFramePrefs() -> SavedWindowPrefs? {
        guard let data = try? Data(contentsOf: windowPrefsURL) else { return nil }
        return try? JSONDecoder().decode(SavedWindowPrefs.self, from: data)
    }

    func resolveInitialWindowFrame(savedOverride: SavedWindowPrefs?) -> NSRect {
        let mainVF = mainVisibleScreenRect()
        let saved = savedOverride ?? (isSmokeTest ? nil : loadWindowFramePrefs())

        guard let saved, !saved.isMaximized else {
            return NSRect(x: mainVF.x, y: mainVF.y, width: mainVF.w, height: mainVF.h)
        }

        let sf = saved.frame
        guard sf.x.isFinite, sf.y.isFinite, sf.w.isFinite, sf.h.isFinite, sf.w > 0, sf.h > 0 else {
            return NSRect(x: mainVF.x, y: mainVF.y, width: mainVF.w, height: mainVF.h)
        }
        var w = max(520.0, sf.w.rounded())
        var h = max(360.0, sf.h.rounded())
        var x = sf.x.rounded()
        var y = sf.y.rounded()

        let screens = allVisibleScreenRects()
        var bestScreen = mainVF
        var bestOverlap = -1.0
        for sc in screens {
            let ox = max(0, min(x + w, sc.x + sc.w) - max(x, sc.x))
            let oy = max(0, min(y + h, sc.y + sc.h) - max(y, sc.y))
            let area = ox * oy
            if area > bestOverlap {
                bestOverlap = area
                bestScreen = sc
            }
        }

        w = min(w, bestScreen.w)
        h = min(h, bestScreen.h)
        x = min(max(x, bestScreen.x), bestScreen.x + bestScreen.w - w)
        y = min(max(y, bestScreen.y), bestScreen.y + bestScreen.h - h)
        return NSRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        layoutAll()
        captureCurrentWindowFrame()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        layoutAll()
        saveWindowFramePrefs()
    }

    func windowDidMove(_ notification: Notification) {
        scheduleSaveWindowFramePrefs()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        saveWindowFramePrefs()
        transitioningFullScreen = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        isFullScreen = true
        layoutAll()
        updateToolbarHUD()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        isFullScreen = false
        layoutAll()
        updateToolbarHUD()
        captureCurrentWindowFrame()
        if pendingEnterFloatingGridAfterExitFullScreen {
            pendingEnterFloatingGridAfterExitFullScreen = false
            enterFloatingGrid(animate: !isSmokeTest)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        setCursorHidden(false)
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, let main = mainWindow, closing !== main {
            return
        }
        cleanupAndTerminate()
    }

    // MARK: - Cleanup

    func cleanupResources() {
        guard !cleanedUp else { return }
        cleanedUp = true
        setCursorHidden(false)
        saveWindowFramePrefs()
        uiTimer?.invalidate()
        uiTimer = nil
        for tile in tilesById.values {
            tile.unloadVideo()
        }
    }

    func cleanupAndTerminate() {
        cleanupResources()
        NSApp.terminate(nil)
    }

    // MARK: - Automated Smoke Test & Snapshot Exporter

    func runSmokeTest(videoPaths: [String], snapshotDir: String? = nil) -> Int32 {
        isSmokeTest = true
        NSApp.setActivationPolicy(.prohibited)
        buildMainMenu()
        buildMainWindow()
        guard let mainWindow, let canvasView else {
            fputs("{\"ok\":false,\"error\":\"mainWindow failed to initialize\"}\n", stderr)
            return 1
        }

        // Helper to test whether an NSColor is neutral white/gray (NOT blue/cyan)
        func isNeutralNotBlue(_ color: NSColor?) -> Bool {
            guard let c = color?.usingColorSpace(.sRGB) else { return false }
            let diffRG = abs(c.redComponent - c.greenComponent)
            let diffGB = abs(c.greenComponent - c.blueComponent)
            return diffRG < 0.05 && diffGB < 0.05 && c.redComponent > 0.7
        }

        var checks: [String: Bool] = [:]

        // 1. Default layout is 3 Columns, 7 presets (no 1+2v), 3 Columns is leftmost
        checks["default_layout_is_3col"] = (activePreset == .threeCol && BSPTree.collectLeaves(rootNode).count == 3)
        checks["layout_3col_is_leftmost_preset"] = (LayoutPreset.allCases.first == .threeCol)
        checks["preset_count_is_7"] = (LayoutPreset.allCases.count == 7)

        // 2. Menu Bar checks: Hide Others (⌥⌘H) + About MosaicPlay
        let appSubmenu = NSApp.mainMenu?.item(at: 0)?.submenu
        let hideOthersItem = appSubmenu?.item(withTitle: "Hide Others")
        checks["menu_has_hide_others_opt_cmd_h"] = (
            hideOthersItem != nil &&
            hideOthersItem?.keyEquivalent == "h" &&
            hideOthersItem?.keyEquivalentModifierMask.contains(.command) == true &&
            hideOthersItem?.keyEquivalentModifierMask.contains(.option) == true
        )
        checks["menu_has_about_mosaicplay"] = (appSubmenu?.item(withTitle: "About \(AppConstants.appName)") != nil)
        checks["menu_has_check_for_updates"] = (appSubmenu?.item(withTitle: "Check for Updates…") != nil)

        // 2b. Sparkle 2 Updater configuration (manual-only + Ed25519 key + GitHub Releases feed)
        setupUpdater(start: false)
        var updaterStarted = false
        if let updater = updaterController?.updater {
            do {
                try updater.start()
                updaterStarted = true
            } catch {
                updaterStarted = false
            }
            checks["sparkle_updater_started"] = updaterStarted
            checks["sparkle_feed_url_github"] = (updater.feedURL?.absoluteString == "https://github.com/mariovwoensel/MosaicPlay/releases/latest/download/appcast.xml")
            checks["sparkle_auto_checks_disabled"] = (updater.automaticallyChecksForUpdates == false)
            checks["sparkle_auto_downloads_disabled"] = (updater.automaticallyDownloadsUpdates == false)
            checks["sparkle_allows_auto_updates_disabled"] = (updater.allowsAutomaticUpdates == false)
            checks["sparkle_system_profile_disabled"] = (updater.sendsSystemProfile == false)
            checks["sparkle_can_check_for_updates"] = updater.canCheckForUpdates
        }
        checks["sparkle_ed25519_public_key_embedded"] = (
            (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) == "z3c1hPeez91O2kLMY7I8emkZns43MwW4VI/AnnO05yg="
        )

        // 3. About MosaicPlay SwiftUI window
        showAboutWindow()
        checks["about_window_created"] = (aboutWindow != nil && aboutWindow?.title == "About MosaicPlay")
        checks["about_window_version_13_1"] = (AppConstants.appVersion == "13.1")

        // 3a. Sparkle Base.lproj strings patched to comma ("available, you have")
        if let fwBundle = Bundle(identifier: "org.sparkle-project.Sparkle") ??
            Bundle(path: (Bundle.main.privateFrameworksPath ?? "") + "/Sparkle.framework"),
           let strPath = fwBundle.path(forResource: "Sparkle", ofType: "strings", inDirectory: nil, forLocalization: "Base"),
           let dict = NSDictionary(contentsOfFile: strPath) as? [String: String] {
            let promptVal = dict["%@ %@ is now available—you have %@. Would you like to download it now?"] ?? ""
            checks["sparkle_prompt_uses_comma_not_dash"] = (promptVal.contains("available, you have") && !promptVal.contains("available—you have"))
        } else {
            checks["sparkle_prompt_uses_comma_not_dash"] = false
        }

        // 3a. Optional FFmpeg Support checks
        let fileSubmenu = NSApp.mainMenu?.item(withTitle: "File")?.submenu
        checks["menu_file_has_ffmpeg_support"] = (fileSubmenu?.item(withTitle: "FFmpeg Video Support…") != nil)
        checks["media_native_extensions_recognized"] = (
            MediaFiles.isSupportedVideoPath("/tmp/a.mp4") && !MediaFiles.requiresFFmpeg("/tmp/a.mp4") &&
            MediaFiles.isSupportedVideoPath("/tmp/b.mov") && !MediaFiles.requiresFFmpeg("/tmp/b.mov") &&
            MediaFiles.isSupportedVideoPath("/tmp/c.m4v") && !MediaFiles.requiresFFmpeg("/tmp/c.m4v") &&
            MediaFiles.isSupportedVideoPath("/tmp/d.3gp") && !MediaFiles.requiresFFmpeg("/tmp/d.3gp")
        )
        checks["media_ffmpeg_extensions_recognized"] = (
            MediaFiles.isSupportedVideoPath("/tmp/a.mkv") && MediaFiles.requiresFFmpeg("/tmp/a.mkv") &&
            MediaFiles.isSupportedVideoPath("/tmp/b.webm") && MediaFiles.requiresFFmpeg("/tmp/b.webm") &&
            MediaFiles.isSupportedVideoPath("/tmp/c.avi") && MediaFiles.requiresFFmpeg("/tmp/c.avi") &&
            MediaFiles.isSupportedVideoPath("/tmp/d.wmv") && MediaFiles.requiresFFmpeg("/tmp/d.wmv") &&
            MediaFiles.isSupportedVideoPath("/tmp/e.flv") && MediaFiles.requiresFFmpeg("/tmp/e.flv") &&
            MediaFiles.isSupportedVideoPath("/tmp/f.ts") && MediaFiles.requiresFFmpeg("/tmp/f.ts")
        )
        checks["media_rejects_non_video_files"] = (
            !MediaFiles.isSupportedVideoPath("/tmp/readme.txt") &&
            !MediaFiles.isSupportedVideoPath("/tmp/photo.jpg") &&
            !MediaFiles.isSupportedVideoPath("/tmp/.DS_Store")
        )
        let ck1 = FFmpegTranscoder.cacheKey(for: "/tmp/sample_clip.webm")
        let ck2 = FFmpegTranscoder.cacheKey(for: "/tmp/sample_clip.webm")
        let ckNorm = FFmpegTranscoder.cacheKey(for: "/tmp/./sample_clip.webm")
        checks["ffmpeg_cache_key_deterministic"] = (ck1.count == 32 && ck1 == ck2)
        checks["ffmpeg_cache_key_normalizes_path"] = (ck1 == ckNorm)
        checks["open_panel_allows_extended_formats"] = (MediaFiles.allowedOpenPanelContentTypes().count >= 10)

        // 3b. Move to Applications decision logic
        let dApps = MoveToApplicationsHelper.evaluate(bundlePath: "/Applications/MosaicPlay.app", suppressed: false)
        let dUserApps = MoveToApplicationsHelper.evaluate(bundlePath: "\(NSHomeDirectory())/Applications/MosaicPlay.app", suppressed: false)
        let dDownloads = MoveToApplicationsHelper.evaluate(bundlePath: "\(NSHomeDirectory())/Downloads/MosaicPlay.app", suppressed: false)
        let dSuppressed = MoveToApplicationsHelper.evaluate(bundlePath: "\(NSHomeDirectory())/Downloads/MosaicPlay.app", suppressed: true)
        let dTranslocated = MoveToApplicationsHelper.evaluate(bundlePath: "/private/var/folders/xx/yy/d/AppTranslocation/1234/d/MosaicPlay.app", suppressed: false)
        checks["move_to_apps_skips_system_applications"] = (!dApps.shouldPrompt && dApps.isInApplications)
        checks["move_to_apps_skips_user_applications"] = (!dUserApps.shouldPrompt && dUserApps.isInApplications)
        checks["move_to_apps_prompts_from_downloads"] = (dDownloads.shouldPrompt && !dDownloads.isInApplications)
        checks["move_to_apps_respects_do_not_ask_again"] = (!dSuppressed.shouldPrompt)
        checks["move_to_apps_detects_app_translocation"] = (dTranslocated.shouldPrompt && dTranslocated.isTranslocated)
        checks["move_to_apps_normalizes_bundle_name"] = (
            MoveToApplicationsHelper.destinationURL(in: URL(fileURLWithPath: "/Applications")).lastPathComponent == "MosaicPlay.app"
        )

        // 3c. Audit Fix #3: expandVideoPaths safely handles symlink loops without crashing
        let symRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mp-symtest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: symRoot, withIntermediateDirectories: true)
        let loopLink = symRoot.appendingPathComponent("loop")
        try? FileManager.default.createSymbolicLink(atPath: loopLink.path, withDestinationPath: symRoot.path)
        let symRes = MediaFiles.expandVideoPaths([symRoot.path])
        try? FileManager.default.removeItem(at: symRoot)
        checks["expand_video_paths_survives_symlink_loop"] = symRes.isEmpty

        // Check View -> Reset Zoom to 100% (⌘0) and verify all 7 removed shortcuts are cleared (v12.0)
        let viewSubmenu = NSApp.mainMenu?.item(withTitle: "View")?.submenu
        let resetZoomMenuItem = viewSubmenu?.item(withTitle: "Reset Zoom to 100%")
        checks["menu_view_reset_zoom_cmd_0"] = (
            resetZoomMenuItem != nil &&
            resetZoomMenuItem?.keyEquivalent == "0" &&
            resetZoomMenuItem?.keyEquivalentModifierMask == [.command]
        )
        let layoutSubmenu = NSApp.mainMenu?.item(withTitle: "Layout")?.submenu
        checks["menu_file_removed_reopen_last_session"] = (fileSubmenu?.item(withTitle: "Reopen Last Session") == nil)
        checks["removed_shortcuts_file_menu"] = (
            fileSubmenu?.item(withTitle: "Add Videos…")?.keyEquivalent == "" &&
            fileSubmenu?.item(withTitle: "Open Folder of Videos…")?.keyEquivalent == ""
        )
        checks["floating_grid_menu_item_present"] = (viewSubmenu?.item(withTitle: "Toggle Floating Grid (P)") != nil)
        checks["removed_shortcuts_layout_menu"] = (
            LayoutPreset.allCases.allSatisfy { layoutSubmenu?.item(withTitle: $0.menuTitle)?.keyEquivalent == "" } &&
            layoutSubmenu?.item(withTitle: "Split Active Tile Left / Right")?.keyEquivalent == "" &&
            layoutSubmenu?.item(withTitle: "Split Active Tile Top / Bottom")?.keyEquivalent == "" &&
            layoutSubmenu?.item(withTitle: "Reset All Split Ratios")?.keyEquivalent == ""
        )
        checks["menu_layout_has_reset_to_default_layout"] = (layoutSubmenu?.item(withTitle: "Reset to Default Layout") != nil)
        checks["menu_layout_clear_preset_names"] = (
            LayoutPreset.onePlusTwo.menuTitle == "1 Big + 2 Columns" &&
            LayoutPreset.onePlusFour.menuTitle == "1 Big + 2×2 Grid" &&
            LayoutPreset.threeByTwo.menuTitle == "3×2 Grid" &&
            LayoutPreset.fourByTwo.menuTitle == "4×2 Grid"
        )
        checks["removed_shortcuts_view_menu"] = (
            viewSubmenu?.item(withTitle: "Reset Zoom & Position")?.keyEquivalent == "" &&
            viewSubmenu?.item(withTitle: "Toggle Fullscreen (F)")?.keyEquivalent == ""
        )
        // Verify pressing '1' no longer changes layout preset from 3 Columns, and ⌃G/⌥G are ignored
        if let keyOne = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18
        ) {
            handleKeyDown(keyOne)
            checks["removed_shortcut_digit_1_does_not_switch_preset"] = (activePreset == .threeCol)
        }
        if let ctrlG = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "g", charactersIgnoringModifiers: "g", isARepeat: false, keyCode: 5
        ) {
            let gapBefore = gapPx
            handleKeyDown(ctrlG)
            checks["keydown_ignores_control_modifier"] = (gapPx == gapBefore)
        }
        // Verify ⌥⌘0 no longer triggers Reset Zoom & Position
        if let optCmdZero = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 29
        ) {
            checks["removed_shortcut_opt_cmd_0_ignored"] = (handleCommandKeyEquivalent(optCmdZero) == false)
        }

        // 4. Window initial frame logic (maximized vs custom remembered)
        let mainVF = mainVisibleScreenRect()
        let fDefault = resolveInitialWindowFrame(savedOverride: nil)
        checks["window_default_maximizes_visible_frame"] = (
            abs(fDefault.width - mainVF.w) <= 2 && abs(fDefault.height - mainVF.h) <= 2
        )
        let customSaved = SavedWindowPrefs(version: 1, isMaximized: false, frame: SavedRect(x: mainVF.x + 80, y: mainVF.y + 60, w: 960, h: 640))
        let fCustom = resolveInitialWindowFrame(savedOverride: customSaved)
        checks["window_restores_custom_size"] = (abs(fCustom.width - 960) <= 2 && abs(fCustom.height - 640) <= 2)
        let nanSaved = SavedWindowPrefs(version: 1, isMaximized: false, frame: SavedRect(x: 100, y: 100, w: .nan, h: .infinity))
        let fNan = resolveInitialWindowFrame(savedOverride: nanSaved)
        checks["window_rejects_non_finite_size"] = (fNan.width.isFinite && fNan.height.isFinite && abs(fNan.width - mainVF.w) <= 2)

        // 5. Seamless 3 Columns zero 1px black seam across screen widths
        var zeroSeamAllWidths = true
        for testW in [1280, 1440, 1470, 1512, 1680, 1728, 1920, 2056, 2560] {
            var lr: [String: TopDownRect] = [:]
            var dr: [String: DividerLayoutInfo] = [:]
            let tree3 = BSPTree.buildPresetTree(.threeCol, reuseIds: ["a", "b", "c"])
            BSPTree.computeLayout(node: tree3, rect: TopDownRect(x: 0, y: 0, w: CGFloat(testW), h: 900), gapPx: 0, leafRects: &lr, dividerRects: &dr)
            let ra = lr["a"]!.toAppKitRect(parentHeight: 900)
            let rb = lr["b"]!.toAppKitRect(parentHeight: 900)
            let rc = lr["c"]!.toAppKitRect(parentHeight: 900)
            if ra.maxX != rb.minX || rb.maxX != rc.minX || rc.maxX != CGFloat(testW) {
                zeroSeamAllWidths = false
            }
        }
        checks["seamless_3col_zero_seam_all_widths"] = zeroSeamAllWidths

        // 6. Toolbar SwiftUI 48pt all-icon bar fits cleanly without clipping + toast positioned exact 10pt below top bar
        let tbW = toolbarHost?.frame.width ?? 0
        let tbH = toolbarHost?.frame.height ?? 0
        checks["swiftui_toolbar_48pt_and_clean_width"] = (tbH == 48 && tbW >= 540 && tbW <= 800)

        showToast("Toast Spacing Check")
        if let tbFrame = toolbarHost?.frame, let toastFrame = toastHost?.frame {
            let toastGap = tbFrame.minY - toastFrame.maxY
            checks["toast_positioned_10pt_below_top_bar"] = (abs(toastGap - 10) <= 1)
        } else {
            checks["toast_positioned_10pt_below_top_bar"] = false
        }

        // 7. Load videos & verify AVFoundation + metadata + player layer
        mainWindow.setFrame(NSRect(x: 0, y: 0, width: 1440, height: 900), display: false)
        layoutAll()
        if !videoPaths.isEmpty {
            distributeVideos(videoPaths, targetTileId: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        }

        let leaves = BSPTree.collectLeaves(rootNode)
        let firstTile = leaves.first.flatMap { tilesById[$0] }
        checks["videos_loaded_into_tiles"] = (videoPaths.isEmpty || loadedTiles.count == min(videoPaths.count, AppConstants.maxTiles))
        checks["player_layer_attached"] = (firstTile?.playerLayer != nil)

        // Verify AVQueuePlayer + AVPlayerLooper real duration & seek on non-layer player (sandbox safe)
        if let firstPath = videoPaths.first {
            let testAsset = AVURLAsset(url: URL(fileURLWithPath: firstPath))
            let testItem = AVPlayerItem(asset: testAsset)
            let testQ = AVQueuePlayer()
            let testLooper = AVPlayerLooper(player: testQ, templateItem: testItem)
            var loadedDur: Double = 0
            let sem = DispatchSemaphore(value: 0)
            Task {
                if let d = try? await testAsset.load(.duration) {
                    loadedDur = CMTimeGetSeconds(d)
                }
                sem.signal()
            }
            let deadline = Date().addingTimeInterval(1.0)
            while sem.wait(timeout: .now()) == .timedOut && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            testQ.seek(to: CMTime(seconds: min(0.5, max(0, loadedDur * 0.25)), preferredTimescale: 600))
            testLooper.disableLooping()
            checks["avfoundation_async_duration_valid"] = (loadedDur > 0)
        }

        // 8. Tile layout: both bottom bars 48pt full-width (Option B), 10px gap, Replace Video swap icon, grouped separators
        if let tile = firstTile, tile.filePath != nil {
            tile.applyHoverVisual(true)
            let pillGap = tile.hoverTopBar.frame.minY - tile.hoverBottomBar.frame.maxY
            checks["hover_pill_10px_above_progress_bar"] = (abs(pillGap - 10) <= 1)
            checks["tile_bottom_bars_both_48pt_full_width"] = (
                abs(tile.hoverTopBar.frame.height - 48) <= 1 &&
                abs(tile.hoverBottomBar.frame.height - 48) <= 1 &&
                abs(tile.hoverTopBar.frame.width - tile.hoverBottomBar.frame.width) <= 1 &&
                abs(tile.hoverTopBar.frame.minX - tile.hoverBottomBar.frame.minX) <= 1
            )
            checks["replace_video_uses_swap_square_symbol"] = (VideoTileController.replaceVideoSymbol == "arrow.left.arrow.right.square")
            let visibleSeps = tile.hoverPillSeps.filter { !$0.isHidden }.count
            checks["hover_pill_grouped_with_separators"] = (visibleSeps >= 3)

            // 8b. Bug fix: hover controls appear immediately if video loads while cursor is already in that tile
            if let tileRectPre = layoutLeafRects[tile.id] {
                let insideTileWinPt = NSPoint(
                    x: tileRectPre.x + tileRectPre.w * 0.5,
                    y: canvasView.bounds.height - (tileRectPre.y + tileRectPre.h * 0.5)
                )
                manualHideActive = false
                hoveredTileId = tile.id
                tile.hoverTopBar.isHidden = true
                tile.hoverBottomBar.isHidden = true
                lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
                refreshHoverState(overrideWindowMousePt: insideTileWinPt, forceAppActive: true)
                checks["hover_controls_appear_when_video_loads_under_cursor"] = (!tile.hoverTopBar.isHidden && !tile.hoverBottomBar.isHidden)
            }

            // 9. Zoom in, Zoom out, AND v7.0 REQUIREMENT: Reset Zoom button NEVER turns blue!
            let tintDefault = tile.btnResetZoom.contentTintColor
            checks["reset_zoom_btn_neutral_at_100pct"] = isNeutralNotBlue(tintDefault)

            zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
            let tintZoomedIn = tile.btnResetZoom.contentTintColor
            checks["zoom_in_to_140pct"] = (abs(tile.zoom - 1.4) < 0.02)
            checks["reset_zoom_btn_NOT_blue_when_zoomed_in"] = isNeutralNotBlue(tintZoomedIn)
            checks["zoom_in_btn_highlights_cyan"] = ((tile.btnZoomIn.contentTintColor?.usingColorSpace(.sRGB)?.blueComponent ?? 0) > 0.9)

            // Snapshot hovered tile while zoomed in to visually verify Reset Zoom is NOT blue!
            if let snapDir = snapshotDir {
                setToolbarVisible(true)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                saveViewSnapshot(tile.view, to: "\(snapDir)/tile_hovered_zoomed.png")
                if let tb = toolbarHost { saveViewSnapshot(tb, to: "\(snapDir)/toolbar_swiftui.png") }
                if let aboutContent = aboutWindow?.contentView { saveViewSnapshot(aboutContent, to: "\(snapDir)/about_swiftui.png") }
            }

            zoomTile(tile.id, delta: -AppConstants.zoomStep * 3) // 80%
            let tintZoomedOut = tile.btnResetZoom.contentTintColor
            checks["zoom_out_to_80pct"] = (abs(tile.zoom - 0.8) < 0.02)
            checks["reset_zoom_btn_NOT_blue_when_zoomed_out"] = isNeutralNotBlue(tintZoomedOut)

            // v8.0 REQUIREMENT: ⌘0 resets zoom to 100% when zoomed in or out (without resetting custom splits!)
            if let root = rootNode, root.kind == .split {
                root.ratio = 0.45
            }
            if let cmdZero = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: mainWindow.windowNumber,
                context: nil,
                characters: "0",
                charactersIgnoringModifiers: "0",
                isARepeat: false,
                keyCode: 29
            ) {
                // Currently zoomed out to 80% -> ⌘0 resets to 100%
                _ = mainWindow.performKeyEquivalent(with: cmdZero)
                checks["cmd_0_resets_zoomed_out_to_100pct"] = (abs(tile.zoom - 1.0) < 0.01)
                checks["cmd_0_preserves_custom_splits"] = (abs((rootNode?.ratio ?? 0) - 0.45) < 0.01)

                // Zoom in to 140%, single-click hide overlays, then press ⌘0 -> resets to 100%
                zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
                hideAllOverlaysImmediately(atTopDown: CGPoint(x: 200, y: 200))
                _ = mainWindow.performKeyEquivalent(with: cmdZero)
                checks["cmd_0_resets_zoomed_in_to_100pct_even_when_hidden"] = (abs(tile.zoom - 1.0) < 0.01)
            }
            if let root = rootNode, root.kind == .split {
                root.ratio = root.defaultRatio
                layoutAll()
            }

            // Pan + resetZoomOnly preserves pan + resetPan preserves zoom + Fit resets pan
            zoomTile(tile.id, delta: AppConstants.zoomStep * 3) // 140%
            tile.panX = 10
            tile.panY = -10
            tile.updateVideoFrame()
            tile.updateControlsUI()
            let savedPanX = tile.panX
            resetTileZoomOnly(tile.id)
            checks["reset_zoom_only_restores_100pct"] = (abs(tile.zoom - 1.0) < 0.01)
            checks["reset_zoom_only_preserves_pan"] = (abs(tile.panX - savedPanX) < 1.0)

            zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
            resetTilePan(tile.id)
            checks["reset_pan_centers_video"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1)
            checks["reset_pan_preserves_zoom"] = (abs(tile.zoom - 1.4) < 0.02)

            tile.panX = 24; tile.panY = 18; tile.updateVideoFrame()
            toggleTileFitMode(tile.id)
            checks["tile_fit_toggle_resets_pan_to_center"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1)

            tile.panX = 24; tile.panY = 18; tile.updateVideoFrame()
            toggleGlobalFitMode()
            checks["global_fit_toggle_resets_pan_to_center"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1)
            toggleGlobalFitMode() // restore fill

            // 10. Single-click instant hide + cursor lockstep
            hideAllOverlaysImmediately(atTopDown: CGPoint(x: 200, y: 200))
            checks["single_click_hides_toolbar_controls_and_cursor"] = (
                !toolbarVisible && tile.hoverTopBar.isHidden && tile.hoverBottomBar.isHidden && cursorHidden
            )

            // 11. Hovering on tile controls NEVER hides even after idle elapsed > 2.2s
            manualHideActive = false
            hoveredTileId = tile.id
            tile.applyHoverVisual(true)
            let tileRect = layoutLeafRects[tile.id]!
            let pillCenterLocal = CGPoint(x: tile.hoverTopBar.frame.midX, y: tile.hoverTopBar.frame.midY)
            let winPtOverPill = NSPoint(x: tileRect.x + pillCenterLocal.x, y: (canvasView.bounds.height - (tileRect.y + tileRect.h)) + pillCenterLocal.y)
            lastMousePt = CGPoint(x: winPtOverPill.x, y: canvasView.bounds.height - winPtOverPill.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0 // simulate 10s idle
            refreshHoverState(overrideWindowMousePt: winPtOverPill, forceAppActive: true)
            checks["controls_never_hide_when_cursor_on_them"] = (!tile.hoverTopBar.isHidden && !cursorHidden)

            // 12. Idle on bare video area hides progress bar + controls + cursor together
            let bareWinPt = NSPoint(x: tileRect.x + tileRect.w * 0.5, y: canvasView.bounds.height - (tileRect.y + tileRect.h * 0.35))
            lastMousePt = CGPoint(x: bareWinPt.x, y: canvasView.bounds.height - bareWinPt.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0
            refreshHoverState(overrideWindowMousePt: bareWinPt, forceAppActive: true)
            checks["idle_hides_controls_and_cursor_together"] = (tile.hoverBottomBar.isHidden && tile.hoverTopBar.isHidden && cursorHidden)

            // 13. Magnetic divider snap to video aspect width
            if let root = rootNode, root.kind == .split, let divInfo = layoutDividerRects[root.id] {
                tile.videoAspect = 9.0 / 16.0
                let idealW = tileRect.h * (9.0 / 16.0)
                let idealRatio = idealW / divInfo.parentRect.w
                let nearRatio = idealRatio + (4.0 / divInfo.parentRect.w)
                let farRatio = idealRatio + (24.0 / divInfo.parentRect.w)
                let snappedNear = computeVideoSnap(for: root, parentRect: divInfo.parentRect, rawRatio: nearRatio)
                let snappedFar = computeVideoSnap(for: root, parentRect: divInfo.parentRect, rawRatio: farRatio)
                checks["divider_snaps_within_10px_of_video_width"] = (snappedNear != nil && abs(snappedNear!.ratio - idealRatio) < 0.001)
                checks["divider_detaches_freely_beyond_10px"] = (snappedFar == nil)
            }
        }

        // 14. Presets preserve loaded videos + 1 Big + 2x2 Grid places first video in BIG left tile + Reset to Default Layout works
        let countBefore = loadedTiles.count
        let firstLoadedId = BSPTree.collectLeaves(rootNode).first { tilesById[$0]?.filePath != nil }
        applyPreset(.onePlusFour, announce: false)
        checks["preset_1plus4_has_5_tiles_and_preserves_videos"] = (totalTileCount == 5 && loadedTiles.count == countBefore)
        if let firstLoadedId {
            checks["preset_1plus4_places_first_video_in_big_left_tile"] = (findLargestTileId() == firstLoadedId)
        }
        // Close down to 1 single tile and verify Reset to Default Layout brings back 3 Columns
        while BSPTree.collectLeaves(rootNode).count > 1 {
            if let lastId = BSPTree.collectLeaves(rootNode).last {
                removeOrClearTile(lastId)
            }
        }
        let downToOne = (totalTileCount == 1)
        menuResetDefaultLayout()
        checks["reset_to_default_layout_restores_3col_from_1_tile"] = (downToOne && activePreset == .threeCol && totalTileCount == 3)

        if let id0 = BSPTree.collectLeaves(rootNode).first {
            let newT = splitTile(id0, direction: .vertical)
            checks["split_tile_increases_count"] = (newT != nil && totalTileCount == 4)
            if let nid = newT?.id {
                removeOrClearTile(nid)
                checks["remove_tile_restores_count"] = (totalTileCount == 3)
            }
        }

        // 15. Deterministic half-open hitTest on seamless tile boundary
        gapPx = 0
        applyPreset(.threeCol, announce: false)
        let boundaryLeaves = BSPTree.collectLeaves(rootNode)
        if boundaryLeaves.count == 3,
           let r0 = layoutLeafRects[boundaryLeaves[0]],
           let r1 = layoutLeafRects[boundaryLeaves[1]] {
            let edgeX = r0.x + r0.w
            let leftHit = hitTestTile(atTopDown: CGPoint(x: edgeX - 1, y: r0.y + 100))
            let exactHit = hitTestTile(atTopDown: CGPoint(x: edgeX, y: r1.y + 100))
            checks["hit_test_tile_deterministic_on_seamless_boundary"] = (leftHit == boundaryLeaves[0] && exactHit == boundaryLeaves[1])
        } else {
            checks["hit_test_tile_deterministic_on_seamless_boundary"] = false
        }

        // 16. Muted-wall bug fix (vampjon): adding or shuffling videos while all videos are muted keeps new videos muted
        if videoPaths.count >= 2 {
            distributeVideos(videoPaths, targetTileId: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            if loadedTiles.contains(where: { !$0.muted }) {
                toggleMuteAll()
            }
            let allMutedStart = !loadedTiles.isEmpty && loadedTiles.allSatisfy { $0.muted }
            let leavesMute = BSPTree.collectLeaves(rootNode)
            if leavesMute.count >= 2, let tTarget = tilesById[leavesMute[1]] {
                tTarget.unloadVideo()
                distributeVideos([videoPaths[1]], targetTileId: tTarget.id)
                let singleTileStayedMuted = (tTarget.muted == true)

                tTarget.unloadVideo()
                distributeVideos([videoPaths[1]], targetTileId: nil)
                let globalAddStayedMuted = (tTarget.muted == true)

                shuffleFromPool()
                let shuffleStayedMuted = !loadedTiles.isEmpty && loadedTiles.allSatisfy { $0.muted }
                checks["muted_wall_new_video_starts_muted"] = (allMutedStart && singleTileStayedMuted && globalAddStayedMuted && shuffleStayedMuted)
            } else {
                checks["muted_wall_new_video_starts_muted"] = false
            }
        }

        // 17. Floating Grid (Whole-Grid Always-on-Top PiP)
        let normalFrameBefore = mainWindow.frame
        enterFloatingGrid(animate: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        layoutAll()
        let fgToolbarW = toolbarHost?.frame.width ?? 0
        let fgToolbarH = toolbarHost?.frame.height ?? 0
        let fgEnteredOk = (
            isFloatingGrid &&
            mainWindow.level == .floating &&
            mainWindow.standardWindowButton(.closeButton)?.isHidden == true &&
            mainWindow.minSize == NSSize(width: 240, height: 150) &&
            fgToolbarH == 40 &&
            fgToolbarW >= 145 && fgToolbarW <= 220 &&
            toastHost?.isHidden == false &&
            toastHUD.message.contains("Floating Grid")
        )
        checks["floating_grid_enters_floating_level_and_compact_40pt_hud"] = fgEnteredOk

        if let snapDir = snapshotDir, let tb = toolbarHost {
            setToolbarVisible(true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            saveViewSnapshot(tb, to: "\(snapDir)/floating_grid_hud.png")
        }

        // Esc must NOT exit Floating Grid (only P expands)
        if let escEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ) {
            handleKeyDown(escEvent)
            checks["floating_grid_esc_does_not_exit"] = isFloatingGrid
        }

        // Switching all 7 layouts works inside Floating Grid
        var fgLayoutsOk = true
        for preset in LayoutPreset.allCases {
            applyPreset(preset, announce: false)
            let expected = BSPTree.collectLeaves(BSPTree.buildPresetTree(preset, reuseIds: [])).count
            if !isFloatingGrid || totalTileCount != expected {
                fgLayoutsOk = false
                break
            }
        }
        applyPreset(.threeCol, announce: false)
        checks["floating_grid_switches_all_7_layouts"] = fgLayoutsOk

        // Pressing P exits Floating Grid cleanly with NO exit toast and restores normal frame
        if let keyP = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "p", charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35
        ) {
            handleKeyDown(keyP)
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            checks["floating_grid_p_exits_cleanly_without_toast"] = (
                !isFloatingGrid &&
                mainWindow.level == .normal &&
                mainWindow.standardWindowButton(.closeButton)?.isHidden == false &&
                mainWindow.minSize == NSSize(width: 520, height: 360) &&
                abs(mainWindow.frame.width - normalFrameBefore.width) <= 2 &&
                abs(mainWindow.frame.height - normalFrameBefore.height) <= 2 &&
                toastHost?.isHidden == true
            )
        }

        // 18. Unplayable video file unloads cleanly and shows toast instead of silent black tile
        let corruptURL = FileManager.default.temporaryDirectory.appendingPathComponent("mp-corrupt-\(UUID().uuidString).mp4")
        try? Data("not-a-valid-mp4-video-stream".utf8).write(to: corruptURL)
        if let testLeafId = BSPTree.collectLeaves(rootNode).last, let testTile = tilesById[testLeafId] {
            toastHost?.isHidden = true
            testTile.loadVideo(path: corruptURL.path, muted: true)
            let deadline = Date().addingTimeInterval(2.5)
            while testTile.filePath != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
            checks["unplayable_video_unloads_instead_of_black_tile"] = (testTile.filePath == nil && toastHost?.isHidden == false)
        } else {
            checks["unplayable_video_unloads_instead_of_black_tile"] = false
        }
        try? FileManager.default.removeItem(at: corruptURL)

        cleanupResources()

        let allPassed = checks.values.allSatisfy { $0 }
        let failed = checks.filter { !$0.value }.keys.sorted()
        let report: [String: Any] = [
            "ok": allPassed,
            "version": AppConstants.appVersion,
            "passed": checks.values.filter { $0 }.count,
            "total": checks.count,
            "failed": failed
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            print(jsonStr)
        }
        return allPassed ? 0 : 1
    }

    private func saveViewSnapshot(_ view: NSView, to path: String) {
        view.layoutSubtreeIfNeeded()
        let b = view.bounds
        guard b.width > 0, b.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: b) else { return }
        view.cacheDisplay(in: b, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path), options: [])
        }
    }
}
