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

struct SavedFocusTileState {
    let muted: Bool
    let individuallyPaused: Bool
    let fitMode: FitMode?
    let panX: CGFloat
    let panY: CGFloat
}

struct PoolAddResult: Sendable {
    let added: Int
    let duplicates: Int
    let rejectedAtCap: Int
}

private struct ClassifiedImportBatch: Sendable {
    let allPaths: [String]
    let playableWithoutFFmpeg: [String]
    let missingFFmpegExts: [String]
}

// MARK: - Main Workspace Controller (One Per Open Window)

@MainActor
final class MosaicWorkspaceController: NSObject,
    NSWindowDelegate,
    MosaicWindowKeyHandler,
    MosaicCanvasDelegate,
    MosaicDividerDelegate,
    VideoTileDelegate {

    weak var appDelegate: MosaicAppDelegate?
    let layoutOrderModel: LayoutOrderModel

    // Core UI
    var mainWindow: MosaicWindow?
    var canvasView: MosaicCanvasView?
    var toolbarHost: NSHostingView<FloatingToolbarView>?
    var layoutsMenuHost: NSHostingView<LayoutsDropdownView>?
    var toastHost: NSHostingView<ToastHUDView>?
    var updateBannerHost: NSHostingView<UpdateBannerView>?

    let toolbarHUD = ToolbarHUDState()
    let toastHUD = ToastHUDState()
    let updateBanner = UpdateBannerState()

    // Tree & child controllers
    var rootNode: LayoutNode? {
        didSet {
            cachedLeafIds = BSPTree.collectLeaves(rootNode)
        }
    }
    private(set) var cachedLeafIds: [String] = []
    var tilesById: [String: VideoTileController] = [:]
    var dividersById: [String: MosaicDividerView] = [:]
    var layoutLeafRects: [String: TopDownRect] = [:]
    var layoutDividerRects: [String: DividerLayoutInfo] = [:]

    // Global playback & layout state
    var activePreset: LayoutPreset? = LayoutPreset.defaultPreset
    var globalFitMode: FitMode = .fill
    var gapPx: CGFloat = 0
    var globalPlaying: Bool = true
    var globalRate: Float = 1.0
    var videoPool: [String] = []

    // Focus mode state (S to toggle single-tile focus; defaults to Fit Whole Video)
    var focusedTileId: String? = nil
    var savedFocusStates: [String: SavedFocusTileState] = [:]
    var savedFocusGlobalPlaying: Bool = true
    var focusGlobalFitChanged: Bool = false
    var savedFocusWasInFloatingGrid: Bool = false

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
    var layoutsMenuOpen: Bool = false
    var modalOpen: Bool = false
    var cursorHidden: Bool = false
    var manualHideActive: Bool = false
    var manualHideMousePt: CGPoint = .zero
    var awaitingCursorMoveAfterFullScreenSwitch: Bool = false
    var fullScreenSwitchMousePt: CGPoint = .zero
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
    var uiTimer: Timer?
    private var uiTimerInterval: TimeInterval = 0
    var activeSpaceObserver: NSObjectProtocol?
    var cleanedUp: Bool = false
    #if SMOKE_TEST
    var isSmokeTest: Bool = false
    #else
    let isSmokeTest: Bool = false
    #endif

    // Background import & shuffle lifecycle guards
    private var importEpoch: UInt64 = 0
    private var importSequence: UInt64 = 0
    private var shuffleEpoch: UInt64 = 0
    private var playbackEpoch: UInt64 = 0
    private var tileLoadEpochs: [String: UInt64] = [:]
    private var tilePlaybackEpochs: [String: UInt64] = [:]
    private var reservedTileRequests: [String: UInt64] = [:]
    private var activeImportTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingShuffleTask: Task<Void, Never>?

    init(
        appDelegate: MosaicAppDelegate? = nil,
        layoutOrderModel: LayoutOrderModel? = nil,
        isSmokeTest: Bool = false
    ) {
        self.appDelegate = appDelegate
        let resolvedOrder = layoutOrderModel ?? LayoutOrderModel(persistToDisk: false)
        self.layoutOrderModel = resolvedOrder
        #if SMOKE_TEST
        self.isSmokeTest = isSmokeTest
        #endif
        super.init()
        self.toolbarHUD.orderedPresets = resolvedOrder.orderedPresets
        self.toolbarHUD.activePreset = LayoutPreset.defaultPreset
    }

    // MARK: - Main Window & HUD Setup

    func buildMainWindow(cascadeFrom sourceWorkspace: MosaicWorkspaceController? = nil) {
        var initialRect = resolveInitialWindowFrame(savedOverride: nil)
        if let srcWS = sourceWorkspace, let src = srcWS.mainWindow {
            let vf = src.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? initialRect
            let sf: NSRect
            let isSrcMax: Bool
            if srcWS.isFloatingGrid {
                if let normalBefore = srcWS.savedNormalFrameBeforeFloatingGrid {
                    sf = normalBefore
                    isSrcMax = abs(sf.width - vf.width) <= 12 && abs(sf.height - vf.height) <= 12
                } else {
                    sf = initialRect
                    isSrcMax = srcWS.lastWindowedMaximized
                }
            } else if srcWS.isFullScreen || srcWS.transitioningFullScreen {
                if srcWS.lastWindowedMaximized {
                    sf = vf
                    isSrcMax = true
                } else if let saved = srcWS.lastWindowedFrame {
                    sf = NSRect(x: saved.x, y: saved.y, width: saved.w, height: saved.h)
                    isSrcMax = false
                } else {
                    sf = vf
                    isSrcMax = true
                }
            } else {
                sf = src.frame
                isSrcMax = abs(sf.width - vf.width) <= 12 && abs(sf.height - vf.height) <= 12
            }
            if isSrcMax {
                // Match the default maximized size when the active window is maximized
                initialRect = NSRect(x: vf.minX.rounded(), y: vf.minY.rounded(), width: vf.width.rounded(), height: vf.height.rounded())
            } else {
                // Match the custom size the user chose for the main window
                let w = min(max(860, sf.width), vf.width)
                let h = min(max(420, sf.height), vf.height)
                let x = min(max(sf.origin.x + 28, vf.minX), vf.maxX - w)
                let y = min(max(sf.origin.y - 28, vf.minY), vf.maxY - h)
                initialRect = NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
            }
        }

        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

        let win = MosaicWindow(
            contentRect: initialRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        win.keyHandler = self
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.title = AppConstants.appName
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.backgroundColor = .black
        win.minSize = NSSize(width: 860, height: 420)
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
        applyPreset(LayoutPreset.defaultPreset, announce: false)
        captureCurrentWindowFrame()
    }

    private func buildHUDViews() {
        guard let canvasView else { return }

        let actions = FloatingToolbarActions(
            onAdd: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.openFilePicker(forTileId: nil, kind: .allMedia) },
            onPlayPause: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleGlobalPlayPause() },
            onRestart: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.restartAllVideos() },
            onMuteAll: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleMuteAll() },
            onSelectPreset: { [weak self] preset in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.applyPreset(preset, announce: true) },
            onToggleLayoutsMenu: { [weak self] in self?.wakeHUD(); self?.toggleLayoutsMenu() },
            onToggleFit: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleGlobalFitMode() },
            onToggleGap: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleGapMode() },
            onShuffle: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.shuffleFromPool() },
            onToggleFloatingGrid: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleFloatingGrid() },
            onToggleFullScreen: { [weak self] in self?.closeLayoutsMenu(); self?.wakeHUD(); self?.toggleFullScreenSafely() }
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

        let ddView = LayoutsDropdownView(
            hud: toolbarHUD,
            onSelectPreset: { [weak self] preset in
                self?.closeLayoutsMenu()
                self?.wakeHUD()
                self?.applyPreset(preset, announce: true)
            },
            onOpenCustomize: { [weak self] in
                self?.closeLayoutsMenu()
                self?.appDelegate?.showCustomizeLayoutsWindow()
            }
        )
        let ddHost = NSHostingView(rootView: ddView)
        ddHost.safeAreaRegions = []
        ddHost.wantsLayer = true
        ddHost.layer?.backgroundColor = NSColor.clear.cgColor
        ddHost.layer?.isOpaque = false
        let ddFit = ddHost.fittingSize
        ddHost.frame = NSRect(x: 0, y: 0, width: 248, height: max(200, ceil(ddFit.height)))
        ddHost.isHidden = true
        canvasView.addSubview(ddHost)
        self.layoutsMenuHost = ddHost

        let tHost = NSHostingView(rootView: ToastHUDView(toast: toastHUD))
        tHost.safeAreaRegions = []
        tHost.wantsLayer = true
        tHost.layer?.backgroundColor = NSColor.clear.cgColor
        tHost.layer?.isOpaque = false
        tHost.frame = NSRect(x: 0, y: 26, width: 200, height: 34)
        tHost.isHidden = true
        canvasView.addSubview(tHost)
        self.toastHost = tHost

        let uHost = NSHostingView(rootView: UpdateBannerView(
            banner: updateBanner,
            onUpdate: { [weak self] in
                self?.appDelegate?.triggerUpdateCheckFromBanner()
            },
            onDismiss: { [weak self] in
                self?.appDelegate?.dismissUpdateBannerAcrossWindows()
            }
        ))
        uHost.safeAreaRegions = []
        uHost.wantsLayer = true
        uHost.layer?.backgroundColor = NSColor.clear.cgColor
        uHost.layer?.isOpaque = false
        uHost.frame = NSRect(x: 0, y: 26, width: 280, height: 36)
        uHost.isHidden = true
        canvasView.addSubview(uHost)
        self.updateBannerHost = uHost
    }

    func startUITimer() {
        if !isSmokeTest, activeSpaceObserver == nil {
            activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.cleanedUp, self.isFullScreen else { return }
                    self.armFullScreenSwipeQuietMode()
                }
            }
        }
        updateUITimerState()
    }

    func desiredUITimerInterval() -> TimeInterval {
        guard !isSmokeTest, !cleanedUp, let win = mainWindow else { return 0 }
        if !win.isVisible || win.isMiniaturized { return 0 }

        let toastVisible = (toastHost?.isHidden == false)
        if isFloatingGrid {
            let activeOrBusy = NSApp.isActive || toastVisible || toolbarVisible || hoveredTileId != nil || activeDividerDrag != nil
            return activeOrBusy ? 0.1 : 0.25
        }

        if !NSApp.isActive || !win.isKeyWindow {
            return toastVisible ? 0.1 : 0
        }

        if toastVisible ||
           hoveredTileId != nil ||
           hoveredDividerId != nil ||
           activeDividerDrag != nil ||
           scrubbingTileId != nil ||
           panningTileId != nil ||
           layoutsMenuOpen {
            return 0.1
        }

        // Keep ticking while waiting for HUD/cursor auto-hide to complete, then stop once idle-hidden.
        let overlaysSuppressed = manualHideActive || awaitingCursorMoveAfterFullScreenSwitch
        if !overlaysSuppressed && hasLoadedMedia && globalPlaying && !hudPinned && !modalOpen {
            let idleElapsed = Date().timeIntervalSinceReferenceDate - lastMouseMoveTime
            if idleElapsed <= AppConstants.autoHideDelay + 0.15 || toolbarVisible {
                return 0.1
            }
        }

        return 0
    }

    func updateUITimerState() {
        let interval = desiredUITimerInterval()
        if interval <= 0 {
            if uiTimer != nil {
                uiTimer?.invalidate()
                uiTimer = nil
                uiTimerInterval = 0
            }
            return
        }
        if uiTimer != nil && abs(uiTimerInterval - interval) < 0.001 {
            return
        }
        uiTimer?.invalidate()
        uiTimerInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.cleanedUp else { return }
                if !NSApp.isActive && !self.isFloatingGrid {
                    if self.cursorHidden { self.setCursorHidden(false) }
                    let now = Date().timeIntervalSinceReferenceDate
                    if let toastHost = self.toastHost, !toastHost.isHidden, now > self.toastExpireTime, self.activeDividerDrag == nil {
                        toastHost.isHidden = true
                        self.syncUpdateBannerVisibility()
                    }
                    self.updateUITimerState()
                    return
                }
                self.refreshHoverState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        uiTimer = timer
    }

    func syncLayoutOrder() {
        toolbarHUD.orderedPresets = layoutOrderModel.orderedPresets
        layoutAll()
    }

    func resetToDefaultLayout() {
        closeLayoutsMenu()
        wakeHUD()
        applyPreset(LayoutPreset.defaultPreset, announce: false)
        showToast("Reset to Default Layout (\(LayoutPreset.defaultPreset.menuTitle))")
    }

    @objc private func contextSelectPreset(_ sender: NSMenuItem) {
        closeLayoutsMenu()
        wakeHUD()
        if let raw = sender.representedObject as? String, let preset = LayoutPreset(rawValue: raw) {
            applyPreset(preset, announce: true)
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
        let allowRepeat = (keyCode == 123 || keyCode == 124 || ch == "[" || ch == "]")
        if event.isARepeat && !allowRepeat { return }

        switch ch {
        case " ":
            toggleGlobalPlayPause()
        case "f":
            toggleFullScreenSafely()
        case "p":
            toggleFloatingGrid()
        case "s":
            toggleFocusTile()
        case "m":
            toggleMuteAll()
        case "c":
            toggleGlobalFitMode()
        case "r":
            restartAllVideos()
        case "g":
            toggleGapMode()
        case "t":
            togglePinHUD()
        case "n":
            shuffleFromPool()
        case "[":
            stepGlobalRate(-1)
        case "]":
            stepGlobalRate(1)
        default:
            if keyCode == 123 {
                skipActiveVideo(forward: false)
            } else if keyCode == 124 {
                skipActiveVideo(forward: true)
            } else if keyCode == 53 {
                if layoutsMenuOpen {
                    closeLayoutsMenu()
                } else if isFullScreen {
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
        cachedLeafIds = BSPTree.collectLeaves(rootNode)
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
        if let drag = activeDividerDrag, !keep.contains(drag.splitId) {
            cancelActiveDividerDrag()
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
        if let updateBannerHost {
            updateBannerHost.removeFromSuperview()
            canvasView.addSubview(updateBannerHost)
        }
        if let layoutsMenuHost {
            layoutsMenuHost.removeFromSuperview()
            canvasView.addSubview(layoutsMenuHost)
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

        if let fid = focusedTileId, tilesById[fid] != nil {
            for (leafId, tile) in tilesById {
                if leafId == fid {
                    tile.view.isHidden = false
                    tile.view.frame = NSRect(x: 0, y: 0, width: W, height: H)
                    tile.layoutSubviews(width: W, height: H)
                } else {
                    tile.view.isHidden = true
                }
            }
            for div in dividersById.values {
                div.isHidden = true
            }
        } else {
            let orderedLeaves = cachedLeafIds
            for leafId in orderedLeaves {
                guard let rect = leafRects[leafId] else { continue }
                let tile = tilesById[leafId] ?? createTile(leafId)
                tile.view.isHidden = false
                let nsRect = rect.toAppKitRect(parentHeight: H)
                // In seamless mode (gapPx == 0), extend interior edges by 1pt underneath the adjacent sibling
                // so Retina/scaled-display compositing never exposes a 1px black canvas hairline between columns/rows.
                let bleedR: CGFloat = (gapPx == 0 && nsRect.maxX < W) ? 1 : 0
                let bleedB: CGFloat = (gapPx == 0 && nsRect.minY > 0) ? 1 : 0
                tile.view.frame = NSRect(
                    x: nsRect.minX,
                    y: nsRect.minY - bleedB,
                    width: nsRect.width + bleedR,
                    height: nsRect.height + bleedB
                )
                tile.layoutSubviews(width: nsRect.width, height: nsRect.height, bleedRight: bleedR, bleedBottom: bleedB)
            }

            for (splitId, info) in dividerRects {
                guard let div = dividersById[splitId] else { continue }
                div.isHidden = false
                let nsRect = info.hitRect.toAppKitRect(parentHeight: H)
                div.updateGeometry(frame: nsRect, direction: info.direction)
            }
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
                let minLeftX: CGFloat = isFullScreen ? 12 : 82
                let maxAllowedW = max(160, W - minLeftX - 12)
                let tbW = max(naturalW, 480)
                let tbH: CGFloat = 48
                let clampedW = min(tbW, maxAllowedW)
                let centeredX = ((W - clampedW) * 0.5).rounded()
                let tbX = max(minLeftX, min(centeredX, W - clampedW - 12))
                let tbY = H - tbH - 14
                toolbarHost.frame = NSRect(x: tbX, y: tbY, width: clampedW, height: tbH)
            }
        }

        positionLayoutsMenuHost()
        positionToastHost()
        positionUpdateBannerHost()

        CATransaction.commit()
    }

    func updateToolbarHUD() {
        let relevantTiles: [VideoTileController]
        if let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil {
            relevantTiles = [focused]
        } else {
            relevantTiles = loadedTiles
        }
        let videoRelevant = relevantTiles.filter { !$0.isImage }
        toolbarHUD.isPlaying = globalPlaying && (videoRelevant.isEmpty ? true : videoRelevant.contains { !$0.individuallyPaused })
        toolbarHUD.hasLoadedVideos = !videoRelevant.isEmpty
        toolbarHUD.anyUnmuted = videoRelevant.contains { !$0.muted }
        toolbarHUD.activePreset = activePreset
        toolbarHUD.orderedPresets = layoutOrderModel.orderedPresets
        toolbarHUD.isLayoutsMenuOpen = layoutsMenuOpen
        toolbarHUD.globalFitMode = globalFitMode
        toolbarHUD.hasGap = gapPx > 0
        toolbarHUD.hasPool = videoPool.count > 1
        toolbarHUD.isFullScreen = isFullScreen
        toolbarHUD.isFloatingGrid = isFloatingGrid
        appDelegate?.refreshDisplaySleepAssertion()
        updateUITimerState()
    }

    func setToolbarVisible(_ visible: Bool) {
        toolbarVisible = visible
        toolbarHost?.isHidden = !visible
        if !visible {
            toolbarHUD.hoveredItemId = nil
            closeLayoutsMenu()
        }
    }

    func positionLayoutsMenuHost() {
        guard let layoutsMenuHost, let canvasView else { return }
        let W = canvasView.bounds.width
        let H = canvasView.bounds.height
        guard W > 0, H > 0 else { return }

        layoutsMenuHost.layoutSubtreeIfNeeded()
        let fit = layoutsMenuHost.fittingSize
        let menuW: CGFloat = min(max(248, ceil(fit.width)), max(180, W - 24))
        let barFrame = toolbarHost?.frame ?? NSRect(x: (W - 640) * 0.5, y: H - 62, width: 640, height: 48)
        let maxAvailH = max(120, barFrame.minY - 16)
        let menuH: CGFloat = min(max(120, ceil(fit.height)), maxAvailH)

        // Align dropdown neatly beneath the Dynamic Wireframe button at the right end of the layout group
        let rightControlsSpan: CGFloat = 232
        let anchorRightX = barFrame.maxX - rightControlsSpan
        let rawX = (anchorRightX - menuW * 0.5).rounded()
        let x = min(max(12, rawX), max(12, W - menuW - 12))
        let y = max(8, (barFrame.minY - 8 - menuH).rounded())
        layoutsMenuHost.frame = NSRect(x: x, y: y, width: menuW, height: menuH)
    }

    func toggleLayoutsMenu() {
        if layoutsMenuOpen {
            closeLayoutsMenu()
        } else {
            openLayoutsMenu()
        }
    }

    func openLayoutsMenu() {
        guard !isFloatingGrid else { return }
        layoutsMenuOpen = true
        toolbarHUD.isLayoutsMenuOpen = true
        setToolbarVisible(true)
        positionLayoutsMenuHost()
        layoutsMenuHost?.isHidden = false
        toastHost?.isHidden = true
        updateUITimerState()
    }

    func closeLayoutsMenu() {
        guard layoutsMenuOpen || (layoutsMenuHost?.isHidden == false) else { return }
        layoutsMenuOpen = false
        toolbarHUD.isLayoutsMenuOpen = false
        layoutsMenuHost?.isHidden = true
        updateUITimerState()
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
        updateBannerHost?.isHidden = true
        updateUITimerState()
    }

    func positionUpdateBannerHost() {
        guard let updateBannerHost, let canvasView else { return }
        let W = canvasView.bounds.width
        let H = canvasView.bounds.height
        guard W > 0, H > 0 else { return }

        updateBannerHost.layoutSubtreeIfNeeded()
        let fit = updateBannerHost.fittingSize
        let maxW = max(160, min(520, W - 24))
        let pillW = min(max(180, ceil(fit.width)), maxW)
        let pillH: CGFloat = 36

        let barBottomY: CGFloat = toolbarHost?.frame.minY ?? (H - (isFloatingGrid ? 50 : 62))
        let barMidX: CGFloat = toolbarHost?.frame.midX ?? (W * 0.5)
        let rawX = (barMidX - pillW * 0.5).rounded()
        let x = min(max(12, rawX), max(12, W - pillW - 12))
        let y = max(12, (barBottomY - 10 - pillH).rounded())
        updateBannerHost.frame = NSRect(x: x, y: y, width: pillW, height: pillH)
    }

    func showAvailableUpdateBanner(version: String) {
        updateBanner.availableVersion = version
        updateBanner.dismissed = false
        positionUpdateBannerHost()
        syncUpdateBannerVisibility()
    }

    func dismissUpdateBanner() {
        updateBanner.dismissed = true
        updateBannerHost?.isHidden = true
    }

    func syncUpdateBannerVisibility() {
        guard let updateBannerHost else { return }
        let toastShowing = (toastHost?.isHidden == false)
        let shouldShow = updateBanner.shouldShow && !isFloatingGrid && !layoutsMenuOpen && !toastShowing && toolbarVisible
        if shouldShow {
            positionUpdateBannerHost()
        }
        updateBannerHost.isHidden = !shouldShow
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
        case .single:            return NSSize(width: 360, height: 220)
        case .twoCol:            return NSSize(width: 390, height: 265)
        case .twoRows:           return NSSize(width: 380, height: 320)
        case .threeCol:          return NSSize(width: 420, height: 255)
        case .onePlusTwo:        return NSSize(width: 440, height: 270)
        case .onePlusTwoStacked: return NSSize(width: 440, height: 275)
        case .onePlusFour:       return NSSize(width: 480, height: 300)
        case .centerStage:       return NSSize(width: 460, height: 270)
        case .cinemaThree:       return NSSize(width: 460, height: 315)
        case .centerCockpit:     return NSSize(width: 500, height: 300)
        case .fourCol:           return NSSize(width: 490, height: 240)
        case .twoByTwo:          return NSSize(width: 390, height: 300)
        case .threeByTwo:        return NSSize(width: 480, height: 315)
        case .fourByTwo:         return NSSize(width: 540, height: 320)
        case .threeByThree:      return NSSize(width: 480, height: 360)
        case .sixByTwo:          return NSSize(width: 600, height: 320)
        case nil:                return NSSize(width: 440, height: 270)
        }
    }

    func toggleFloatingGrid() {
        if isFloatingGrid {
            exitFloatingGrid(animate: !isSmokeTest)
        } else {
            enterFloatingGrid(animate: !isSmokeTest)
        }
    }

    func enterFloatingGrid(animate: Bool = true, announce: Bool = true) {
        guard let win = mainWindow, !isFloatingGrid else { return }
        if isFullScreen {
            pendingEnterFloatingGridAfterExitFullScreen = true
            win.toggleFullScreen(nil)
            return
        }

        savedNormalFrameBeforeFloatingGrid = win.frame
        captureCurrentWindowFrame()

        isFloatingGrid = true
        cancelActiveInteractions()
        closeLayoutsMenu()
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
        if announce {
            showToast("Floating Grid • Drag to move • P to expand", duration: 2.6)
        }
    }

    func exitFloatingGrid(animate: Bool = true) {
        guard let win = mainWindow, isFloatingGrid else { return }
        lastFloatingGridFrame = win.frame
        isFloatingGrid = false

        win.level = .normal
        win.collectionBehavior = [.fullScreenPrimary]
        win.minSize = NSSize(width: 860, height: 420)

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

    // MARK: - Single-Video Focus Mode (S)

    func toggleFocusTile(_ tileId: String? = nil) {
        if focusedTileId != nil {
            exitFocusMode(announce: true)
            return
        }
        var resolvedId = tileId
        if resolvedId == nil, isFloatingGrid, let mainWindow, let canvasView {
            let winPt = mainWindow.mouseLocationOutsideOfEventStream
            let localPt = canvasView.convert(winPt, from: nil)
            let W = canvasView.bounds.width
            let H = canvasView.bounds.height
            if localPt.x >= 0, localPt.x <= W, localPt.y >= 0, localPt.y <= H {
                let tdPt = CGPoint(x: localPt.x, y: H - localPt.y)
                if let hitId = hitTestTile(atTopDown: tdPt), tilesById[hitId]?.filePath != nil {
                    resolvedId = hitId
                }
            }
        }
        guard let tid = resolvedId ?? activeTileId(),
              let tile = tilesById[tid],
              tile.filePath != nil else {
            return
        }
        enterFocusMode(tileId: tid)
    }

    func enterFocusMode(tileId: String) {
        guard let target = tilesById[tileId], target.filePath != nil else { return }
        let enteredFromPiP = isFloatingGrid
        if enteredFromPiP {
            exitFloatingGrid(animate: !isSmokeTest)
        }
        cancelPendingShuffle()
        cancelActiveInteractions()
        closeLayoutsMenu()

        if focusedTileId != nil {
            exitFocusMode(announce: false, restoreFloatingGrid: false)
        }

        savedFocusWasInFloatingGrid = enteredFromPiP
        savedFocusGlobalPlaying = appDelegate?.originalPreFocusGlobalPlaying(for: self) ?? globalPlaying
        focusGlobalFitChanged = false
        savedFocusStates.removeAll()
        for tile in tilesById.values {
            savedFocusStates[tile.id] = SavedFocusTileState(
                muted: tile.muted,
                individuallyPaused: tile.individuallyPaused,
                fitMode: tile.fitMode,
                panX: tile.panX,
                panY: tile.panY
            )
        }

        focusedTileId = tileId
        selectedTileId = tileId

        for tile in tilesById.values where tile.id != tileId {
            tile.muted = true
            tile.player?.isMuted = true
            tile.individuallyPaused = true
            tile.pause()
            tile.applyHoverVisual(false)
            tile.view.isHidden = true
        }
        for div in dividersById.values {
            div.isHidden = true
        }

        target.view.isHidden = false
        // Default Focus mode to Fit Whole Video (centered, nothing cropped)
        target.fitMode = .fit
        target.panX = 0
        target.panY = 0
        if !target.isImage {
            target.muted = false
            target.player?.isMuted = false
            globalPlaying = true
            target.individuallyPaused = false
            target.play()
        }

        // Pause videos across all other open MosaicPlay windows while Focus mode is active
        appDelegate?.workspaceDidEnterFocus(self)

        layoutAll()
        target.updateVideoFrame()
        target.updateControlsUI()
        updateToolbarHUD()
        refreshHoverState()

        showToast("Focus Activated")
    }

    func exitFocusMode(announce: Bool = false, restoreFloatingGrid: Bool? = nil) {
        guard let prevFocusedId = focusedTileId else { return }
        let shouldRestorePiP = (restoreFloatingGrid ?? announce) && savedFocusWasInFloatingGrid
        savedFocusWasInFloatingGrid = false
        focusedTileId = nil
        globalPlaying = savedFocusGlobalPlaying

        for tile in tilesById.values {
            tile.view.isHidden = false
            if let saved = savedFocusStates[tile.id] {
                if !tile.isImage {
                    tile.muted = saved.muted
                    tile.player?.isMuted = saved.muted
                    tile.individuallyPaused = saved.individuallyPaused
                }
                if tile.id == prevFocusedId && !focusGlobalFitChanged {
                    tile.fitMode = saved.fitMode
                    tile.panX = saved.panX
                    tile.panY = saved.panY
                }
            }
        }
        savedFocusStates.removeAll()
        focusGlobalFitChanged = false

        for div in dividersById.values {
            div.isHidden = false
        }

        updateAllPlayback()
        restoreOtherWindowsPausedByFocus()
        layoutAll()
        for tile in tilesById.values {
            tile.updateVideoFrame()
            tile.updateControlsUI()
        }
        refreshHoverState()

        if shouldRestorePiP && !isFloatingGrid {
            enterFloatingGrid(animate: !isSmokeTest, announce: false)
            if announce {
                showToast("Returned to Floating Grid")
            }
        } else if announce {
            showToast("Returned to Grid")
        }
    }

    func restoreOtherWindowsPausedByFocus() {
        appDelegate?.workspaceDidExitFocus(self)
    }

    // MARK: - Core Actions

    func activeTileId() -> String? {
        if let f = focusedTileId, tilesById[f] != nil { return f }
        if let h = hoveredTileId, tilesById[h] != nil { return h }
        if let s = selectedTileId, tilesById[s] != nil { return s }
        return cachedLeafIds.first
    }

    func activeVideoTileId() -> String? {
        func isLoadedVideo(_ id: String?) -> Bool {
            guard let id, let t = tilesById[id] else { return false }
            return t.filePath != nil && !t.isImage
        }
        if let f = focusedTileId {
            return isLoadedVideo(f) ? f : nil
        }
        if isLoadedVideo(hoveredTileId) { return hoveredTileId }
        if isLoadedVideo(selectedTileId) { return selectedTileId }
        return cachedLeafIds.first { isLoadedVideo($0) }
    }

    @discardableResult
    func skipActiveVideo(forward: Bool) -> Double? {
        guard let tid = activeVideoTileId(), let tile = tilesById[tid] else { return nil }
        let step = appDelegate?.skipIntervalSeconds ?? SkipIntervalStore.load()
        let delta = forward ? step : -step
        guard let newTime = tile.skip(bySeconds: delta) else { return nil }
        let sign = forward ? "+" : "-"
        showToast("\(sign)\(SkipIntervalStore.format(step)) • \(MediaFiles.formatTime(newTime))", duration: 1.4)
        return newTime
    }

    func findLargestTileId() -> String? {
        let ordered = BSPTree.collectLeaves(rootNode)
        return ordered.max { a, b in
            let areaA = layoutLeafRects[a]?.area ?? 0
            let areaB = layoutLeafRects[b]?.area ?? 0
            return areaA < areaB
        }
    }

    func applyPreset(_ preset: LayoutPreset, announce: Bool) {
        cancelPendingShuffle()
        cancelActiveInteractions()
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        closeLayoutsMenu()

        let oldLeaves = BSPTree.collectLeaves(rootNode)
        var filledIds: [String] = []
        var emptyIds: [String] = []
        for id in oldLeaves {
            if tilesById[id]?.filePath != nil { filledIds.append(id) }
            else { emptyIds.append(id) }
        }
        // Keep the current hero (largest) loaded tile first so switching between hero layouts preserves the main video
        if let bigId = findLargestTileId(),
           let bigIdx = filledIds.firstIndex(of: bigId),
           bigIdx > 0,
           let bigArea = layoutLeafRects[bigId]?.area,
           let firstArea = layoutLeafRects[filledIds[0]]?.area,
           bigArea > firstArea * 1.15 {
            filledIds.remove(at: bigIdx)
            filledIds.insert(bigId, at: 0)
        }
        let orderedReuse = filledIds + emptyIds

        rootNode = BSPTree.buildPresetTree(preset, reuseIds: orderedReuse)
        activePreset = preset

        let newLeaves = Set(BSPTree.collectLeaves(rootNode))
        for id in newLeaves where tilesById[id] == nil {
            _ = createTile(id)
        }
        for (id, tile) in tilesById where !newLeaves.contains(id) {
            bumpTileLoadEpoch(id)
            tile.destroy()
            tilesById.removeValue(forKey: id)
            tileLoadEpochs.removeValue(forKey: id)
            tilePlaybackEpochs.removeValue(forKey: id)
            reservedTileRequests.removeValue(forKey: id)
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
        cancelPendingShuffle()
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        guard let root = rootNode else { return nil }
        if BSPTree.collectLeaves(root).count >= AppConstants.maxTiles {
            showToast("Maximum \(AppConstants.maxTiles) simultaneous tiles reached")
            return nil
        }
        if let rect = layoutLeafRects[tileId] {
            let minSplitW: CGFloat = 160
            let minSplitH: CGFloat = 120
            if (direction == .horizontal && rect.w < minSplitW) || (direction == .vertical && rect.h < minSplitH) {
                showToast("Tile too small to split further")
                return nil
            }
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
        cancelPendingShuffle()
        if focusedTileId == tileId {
            exitFocusMode(announce: false)
        }
        guard let root = rootNode, let tile = tilesById[tileId] else { return }
        bumpTileLoadEpoch(tileId)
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
        tileLoadEpochs.removeValue(forKey: tileId)
        tilePlaybackEpochs.removeValue(forKey: tileId)
        reservedTileRequests.removeValue(forKey: tileId)
        clearInteractionRefs(forTileId: tileId)

        syncDividersWithTree()
        layoutAll()
        for t in tilesById.values { t.updateControlsUI() }
        updateToolbarHUD()
    }

    func swapTiles(_ idA: String, _ idB: String) {
        guard idA != idB, tilesById[idA] != nil, tilesById[idB] != nil else { return }
        cancelPendingShuffle()
        bumpTileLoadEpoch(idA)
        bumpTileLoadEpoch(idB)
        let targetHadVideo = (tilesById[idB]?.filePath != nil)
        BSPTree.swapLeafIds(in: rootNode, idA: idA, idB: idB)
        cachedLeafIds = BSPTree.collectLeaves(rootNode)
        layoutAll()
        showToast(targetHadVideo ? "Swapped tiles" : "Moved video")
    }

    func updateAllPlayback() {
        for tile in tilesById.values {
            guard tile.player != nil else { continue }
            if focusedTileId != nil && tile.id != focusedTileId {
                tile.pause()
                continue
            }
            if globalPlaying && !tile.individuallyPaused {
                tile.play()
            } else {
                tile.pause()
            }
            tile.updateControlsUI()
        }
        updateToolbarHUD()
    }

    func handleFocusedTilePlayPauseIfNeeded() -> Bool {
        guard let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil else {
            return false
        }
        if focused.isImage {
            return true
        }
        playbackEpoch &+= 1
        tilePlaybackEpochs[fid, default: 0] &+= 1
        focused.individuallyPaused.toggle()
        if !focused.individuallyPaused {
            globalPlaying = true
            focused.play()
        } else {
            focused.pause()
        }
        focused.updateControlsUI()
        updateToolbarHUD()
        showToast(focused.individuallyPaused ? "Paused" : "Playing")
        return true
    }

    func isEffectivelyPlayingAnyVideo() -> Bool {
        if let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil {
            return !focused.isImage && globalPlaying && !focused.individuallyPaused
        }
        let loadedVideos = loadedTiles.filter { !$0.isImage }
        return globalPlaying && loadedVideos.contains { !$0.individuallyPaused }
    }

    func applyGlobalPlaybackState(playing: Bool, preserveIndividualPauses: Bool = false) {
        if let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil {
            if focused.isImage { return }
            playbackEpoch &+= 1
            tilePlaybackEpochs[fid, default: 0] &+= 1
            focused.individuallyPaused = !playing
            if playing {
                globalPlaying = true
                focused.play()
            } else {
                globalPlaying = false
                focused.pause()
            }
            focused.updateControlsUI()
            updateToolbarHUD()
            return
        }

        let loadedVideos = loadedTiles.filter { !$0.isImage }
        guard !loadedVideos.isEmpty else {
            globalPlaying = playing
            updateToolbarHUD()
            return
        }

        playbackEpoch &+= 1
        if !playing {
            globalPlaying = false
        } else {
            globalPlaying = true
            if !preserveIndividualPauses {
                for t in loadedVideos where t.individuallyPaused {
                    t.individuallyPaused = false
                    tilePlaybackEpochs[t.id, default: 0] &+= 1
                }
            }
        }
        updateAllPlayback()
    }

    func toggleGlobalPlayPause() {
        if handleFocusedTilePlayPauseIfNeeded() {
            return
        }
        let loaded = loadedTiles
        if loaded.isEmpty {
            openFilePicker(forTileId: nil, kind: .allMedia)
            return
        }
        let loadedVideos = loaded.filter { !$0.isImage }
        if loadedVideos.isEmpty {
            return
        }
        let targetPlaying = !isEffectivelyPlayingAnyVideo()
        applyGlobalPlaybackState(playing: targetPlaying)
        appDelegate?.recordExplicitPlaybackChoice(for: self, playing: targetPlaying)
        showToast(targetPlaying ? "Playing All" : "Paused All")
    }

    func toggleTilePlayPause(_ tileId: String) {
        guard let tile = tilesById[tileId], tile.filePath != nil, !tile.isImage else { return }
        playbackEpoch &+= 1
        if !globalPlaying {
            globalPlaying = true
            for t in tilesById.values where t.filePath != nil && !t.isImage && t.id != tileId {
                t.individuallyPaused = true
                tilePlaybackEpochs[t.id, default: 0] &+= 1
            }
            tile.individuallyPaused = false
            tilePlaybackEpochs[tileId, default: 0] &+= 1
        } else {
            tile.individuallyPaused.toggle()
            tilePlaybackEpochs[tileId, default: 0] &+= 1
        }
        updateAllPlayback()
    }

    func restartAllVideos() {
        if let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil, !focused.isImage {
            playbackEpoch &+= 1
            tilePlaybackEpochs[fid, default: 0] &+= 1
            focused.seek(to: 0, exact: true)
            focused.individuallyPaused = false
            globalPlaying = true
            focused.play()
            focused.updateControlsUI()
            updateToolbarHUD()
            showToast("Restarted Video")
            return
        }
        let loaded = loadedTiles.filter { !$0.isImage }
        guard !loaded.isEmpty else { return }
        playbackEpoch &+= 1
        for t in loaded {
            t.seek(to: 0, exact: true)
            t.individuallyPaused = false
            tilePlaybackEpochs[t.id, default: 0] &+= 1
        }
        globalPlaying = true
        updateAllPlayback()
        showToast("Restarted All Videos")
    }

    func toggleMuteAll() {
        if let fid = focusedTileId, let focused = tilesById[fid], focused.filePath != nil, !focused.isImage {
            focused.muted.toggle()
            focused.player?.isMuted = focused.muted
            focused.updateControlsUI()
            updateToolbarHUD()
            showToast(focused.muted ? "Muted" : "Unmuted")
            return
        }
        let loaded = loadedTiles.filter { !$0.isImage }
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
        guard let tile = tilesById[tileId], tile.filePath != nil, !tile.isImage else { return }
        tile.muted.toggle()
        tile.player?.isMuted = tile.muted
        for t in tilesById.values { t.updateControlsUI() }
        updateToolbarHUD()
    }

    func soloTileAudio(_ tileId: String) {
        guard let target = tilesById[tileId], !target.isImage, let path = target.filePath else { return }
        for t in loadedTiles where !t.isImage {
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
        if focusedTileId != nil {
            focusGlobalFitChanged = true
        }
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
        updateAllPlayback()
        showToast("Tile Speed: \(rate)×")
    }

    func stepGlobalRate(_ delta: Int) {
        let curIdx = AppConstants.speedSteps.firstIndex(of: globalRate) ?? 2
        let nextIdx = min(max(curIdx + delta, 0), AppConstants.speedSteps.count - 1)
        globalRate = AppConstants.speedSteps[nextIdx]
        for tile in tilesById.values {
            tile.rate = globalRate
        }
        updateAllPlayback()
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

    private func bumpTileLoadEpoch(_ tileId: String) {
        tileLoadEpochs[tileId, default: 0] &+= 1
    }

    private func cancelPendingShuffle() {
        shuffleEpoch &+= 1
        pendingShuffleTask?.cancel()
        pendingShuffleTask = nil
    }

    private func nextImportSequence() -> UInt64 {
        importSequence &+= 1
        return importSequence
    }

    private func releaseTileReservation(tileId: String, sequence: UInt64) {
        if reservedTileRequests[tileId] == sequence {
            reservedTileRequests.removeValue(forKey: tileId)
        }
    }

    private func shouldStartTilePaused(
        _ tileId: String,
        capturedTilePlaybackEpochs: [String: UInt64]
    ) -> Bool {
        guard let tile = tilesById[tileId] else { return false }
        let currentEpoch = tilePlaybackEpochs[tileId] ?? 0
        let capturedEpoch = capturedTilePlaybackEpochs[tileId] ?? 0
        return currentEpoch != capturedEpoch && tile.individuallyPaused
    }

    private func cancelPendingImports(bumpEpoch: Bool) {
        if bumpEpoch {
            importEpoch &+= 1
            reservedTileRequests.removeAll()
        }
        cancelPendingShuffle()
        let tasks = activeImportTasks.values
        activeImportTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    func clearAllVideos() {
        cancelPendingImports(bumpEpoch: true)
        if let fid = focusedTileId, let t = tilesById[fid], !t.isImage {
            exitFocusMode(announce: false)
        }
        for (id, t) in tilesById where t.filePath != nil && !t.isImage {
            bumpTileLoadEpoch(id)
            t.unloadVideo()
            t.updateControlsUI()
        }
        videoPool.removeAll { MediaFiles.isSupportedVideoPath($0) }
        updateToolbarHUD()
        showToast("Cleared All Videos")
    }

    func clearAllPhotos() {
        cancelPendingImports(bumpEpoch: true)
        if let fid = focusedTileId, let t = tilesById[fid], t.isImage {
            exitFocusMode(announce: false)
        }
        for (id, t) in tilesById where t.filePath != nil && t.isImage {
            bumpTileLoadEpoch(id)
            t.unloadVideo()
            t.updateControlsUI()
        }
        videoPool.removeAll { MediaFiles.isStaticImagePath($0) }
        updateToolbarHUD()
        showToast("Cleared All Photos")
    }

    func clearAllMedia() {
        cancelPendingImports(bumpEpoch: true)
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        for (id, t) in tilesById {
            bumpTileLoadEpoch(id)
            t.unloadVideo()
            t.updateControlsUI()
        }
        videoPool.removeAll()
        updateToolbarHUD()
        showToast("Cleared All Media")
    }

    @discardableResult
    func addToVideoPool(_ paths: [String]) -> PoolAddResult {
        var existing = Set(videoPool)
        var added = 0
        var duplicates = 0
        var rejectedAtCap = 0
        for p in paths {
            if !existing.insert(p).inserted {
                duplicates += 1
            } else if videoPool.count < 2000 {
                videoPool.append(p)
                added += 1
            } else {
                rejectedAtCap += 1
            }
        }
        updateToolbarHUD()
        return PoolAddResult(added: added, duplicates: duplicates, rejectedAtCap: rejectedAtCap)
    }

    func shuffleFromPool() {
        if videoPool.isEmpty {
            openFilePicker(forTileId: nil, foldersOnly: true)
            return
        }
        cancelPendingShuffle()
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        let hasFFmpeg = FFmpegTranscoder.locateFFmpeg() != nil
        let capturedPlaybackEpoch = playbackEpoch
        let targetLeaves = BSPTree.collectLeaves(rootNode)
        let capturedTilePlaybackEpochs = Dictionary(uniqueKeysWithValues: targetLeaves.map { ($0, tilePlaybackEpochs[$0] ?? 0) })
        if videoPool.count > 40 && !isSmokeTest {
            let snapshotPool = videoPool
            let capturedImportEpoch = importEpoch
            let capturedShuffleEpoch = shuffleEpoch
            let capturedLeafEpochs = Dictionary(uniqueKeysWithValues: targetLeaves.map { ($0, tileLoadEpochs[$0] ?? 0) })
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let playablePool = snapshotPool.filter { path in
                    guard !Task.isCancelled else { return false }
                    return FileManager.default.fileExists(atPath: path) &&
                        (!MediaFiles.requiresFFmpeg(path) || hasFFmpeg || FFmpegTranscoder.hasCachedPlayableFile(for: path))
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.shuffleEpoch == capturedShuffleEpoch {
                        self.pendingShuffleTask = nil
                    }
                    guard !self.cleanedUp,
                          !Task.isCancelled,
                          self.importEpoch == capturedImportEpoch,
                          self.shuffleEpoch == capturedShuffleEpoch else {
                        return
                    }
                    let currentLeaves = BSPTree.collectLeaves(self.rootNode)
                    guard currentLeaves == targetLeaves,
                          currentLeaves.allSatisfy({ (self.tileLoadEpochs[$0] ?? 0) == capturedLeafEpochs[$0] }) else {
                        return
                    }
                    self.applyShuffledPlayablePool(
                        playablePool,
                        hasFFmpeg: hasFFmpeg,
                        capturedPlaybackEpoch: capturedPlaybackEpoch,
                        capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
                    )
                }
            }
            pendingShuffleTask = task
            return
        }
        let playablePool = videoPool.filter { path in
            FileManager.default.fileExists(atPath: path) &&
            (!MediaFiles.requiresFFmpeg(path) || hasFFmpeg || FFmpegTranscoder.hasCachedPlayableFile(for: path))
        }
        applyShuffledPlayablePool(
            playablePool,
            hasFFmpeg: hasFFmpeg,
            capturedPlaybackEpoch: capturedPlaybackEpoch,
            capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
        )
    }

    private func applyShuffledPlayablePool(
        _ playablePool: [String],
        hasFFmpeg: Bool,
        capturedPlaybackEpoch: UInt64,
        capturedTilePlaybackEpochs: [String: UInt64]
    ) {
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        guard !playablePool.isEmpty else {
            let needsFFmpeg = !hasFFmpeg && videoPool.contains { MediaFiles.requiresFFmpeg($0) }
            showToast(
                needsFFmpeg
                    ? "Install FFmpeg to shuffle these videos"
                    : "No available videos found in shuffle pool",
                duration: 3.0
            )
            return
        }
        let existingVideos = loadedTiles.filter { !$0.isImage }
        let allExistingMuted = !existingVideos.isEmpty && existingVideos.allSatisfy { $0.muted }
        let shouldStayPaused = (playbackEpoch != capturedPlaybackEpoch && !globalPlaying)

        let leaves = BSPTree.collectLeaves(rootNode)
        let shuffled = playablePool.shuffled()
        let count = min(leaves.count, shuffled.count)
        var assignedAudioInShuffle = false
        for i in 0..<count {
            let lid = leaves[i]
            if let tile = tilesById[lid] {
                let path = shuffled[i]
                let isPhoto = MediaFiles.isStaticImagePath(path)
                let shouldMute: Bool
                if isPhoto {
                    shouldMute = true
                } else if allExistingMuted {
                    shouldMute = true
                } else if assignedAudioInShuffle {
                    shouldMute = true
                } else {
                    shouldMute = false
                    assignedAudioInShuffle = true
                }
                let startPaused = shouldStartTilePaused(lid, capturedTilePlaybackEpochs: capturedTilePlaybackEpochs)
                bumpTileLoadEpoch(lid)
                tile.loadMedia(
                    path: path,
                    muted: shouldMute,
                    startPaused: startPaused
                )
            }
        }
        if !shouldStayPaused {
            globalPlaying = true
        }
        updateAllPlayback()
        refreshHoverState()
        showToast("Shuffled \(count) video\(count == 1 ? "" : "s") from pool (\(playablePool.count) total)")
    }

    // MARK: - Smart Multi-Video Loading & File Picker

    nonisolated private static func classifyExpandedVideos(
        _ expanded: [String],
        hasFFmpeg: Bool,
        shouldCancel: (() -> Bool)? = nil
    ) -> ClassifiedImportBatch {
        guard !expanded.isEmpty else {
            return ClassifiedImportBatch(allPaths: [], playableWithoutFFmpeg: [], missingFFmpegExts: [])
        }
        if hasFFmpeg {
            return ClassifiedImportBatch(allPaths: expanded, playableWithoutFFmpeg: expanded, missingFFmpegExts: [])
        }
        var playable: [String] = []
        var missingExts = Set<String>()
        for path in expanded {
            if shouldCancel?() == true {
                return ClassifiedImportBatch(allPaths: [], playableWithoutFFmpeg: [], missingFFmpegExts: [])
            }
            if !MediaFiles.requiresFFmpeg(path) || FFmpegTranscoder.hasCachedPlayableFile(for: path) {
                playable.append(path)
            } else {
                missingExts.insert(".\((path as NSString).pathExtension.lowercased())")
            }
        }
        return ClassifiedImportBatch(
            allPaths: expanded,
            playableWithoutFFmpeg: playable,
            missingFFmpegExts: missingExts.sorted()
        )
    }

    private func expandGridBySplitting(needed: Int) -> [String] {
        guard needed > 0, var root = rootNode else { return [] }
        let W = canvasView?.bounds.width.rounded() ?? 0
        let H = canvasView?.bounds.height.rounded() ?? 0
        var workingRects = layoutLeafRects
        var createdIds: [String] = []
        let minSplitW: CGFloat = 160
        let minSplitH: CGFloat = 120

        var remaining = needed
        while remaining > 0 {
            let leaves = BSPTree.collectLeaves(root)
            guard leaves.count < AppConstants.maxTiles else { break }
            guard let bigId = leaves.max(by: { (workingRects[$0]?.area ?? 0) < (workingRects[$1]?.area ?? 0) }) ?? leaves.first else {
                break
            }
            let r = workingRects[bigId]
            let dir: SplitDirection = (r != nil && r!.w >= r!.h) ? .horizontal : .vertical
            if let r {
                if (dir == .horizontal && r.w < minSplitW) || (dir == .vertical && r.h < minSplitH) {
                    break
                }
            }
            let res = BSPTree.splitLeaf(in: root, targetId: bigId, direction: dir)
            guard let newLeafId = res.newLeafId else { break }
            root = res.root
            _ = createTile(newLeafId)
            createdIds.append(newLeafId)
            remaining -= 1
            if remaining > 0 && W > 0 && H > 0 {
                var nextRects: [String: TopDownRect] = [:]
                var ignoredDivs: [String: DividerLayoutInfo] = [:]
                BSPTree.computeLayout(
                    node: root,
                    rect: TopDownRect(x: 0, y: 0, w: W, h: H),
                    gapPx: gapPx,
                    leafRects: &nextRects,
                    dividerRects: &ignoredDivs
                )
                workingRects = nextRects
            }
        }

        if !createdIds.isEmpty {
            if focusedTileId != nil {
                exitFocusMode(announce: false)
            }
            rootNode = root
            activePreset = nil
            syncDividersWithTree()
            layoutAll()
            for t in tilesById.values { t.updateControlsUI() }
            updateToolbarHUD()
        }
        return createdIds
    }

    func distributeVideosFromUI(
        _ rawPaths: [String],
        targetTileId: String?,
        includeVideos: Bool = true,
        includeImages: Bool = true
    ) {
        cancelPendingShuffle()
        let reqSeq = nextImportSequence()
        if let tid = targetTileId {
            bumpTileLoadEpoch(tid)
        }
        // Short-circuit bulk direct selections (> maxTiles) before any main-thread stat() calls
        let isBulkSelection = rawPaths.count > AppConstants.maxTiles
        let hasDirectory = !isBulkSelection && rawPaths.contains { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        if (!isBulkSelection && !hasDirectory) || isSmokeTest {
            if let tid = targetTileId {
                reservedTileRequests.removeValue(forKey: tid)
            }
            let allPaths = MediaFiles.expandMediaPaths(rawPaths, includeVideos: includeVideos, includeImages: includeImages)
            let batch = Self.classifyExpandedVideos(allPaths, hasFFmpeg: FFmpegTranscoder.locateFFmpeg() != nil)
            let capturedTilePlayback = Dictionary(uniqueKeysWithValues: tilesById.keys.map { ($0, tilePlaybackEpochs[$0] ?? 0) })
            applyClassifiedVideos(
                batch,
                targetTileId: targetTileId,
                requestSequence: reqSeq,
                capturedPlaybackEpoch: playbackEpoch,
                capturedTilePlaybackEpochs: capturedTilePlayback
            )
            return
        }
        if let tid = targetTileId {
            reservedTileRequests[tid] = reqSeq
        }
        let capturedEpoch = importEpoch
        let capturedPlaybackEpoch = playbackEpoch
        let capturedTilePlaybackEpochs = Dictionary(uniqueKeysWithValues: tilesById.keys.map { ($0, tilePlaybackEpochs[$0] ?? 0) })
        let capturedTargetEpoch = targetTileId.map { tileLoadEpochs[$0] ?? 0 }
        let hasFFmpegAtDispatch = FFmpegTranscoder.locateFFmpeg() != nil
        let taskId = UUID()
        showToast(hasDirectory ? "Scanning folder…" : "Preparing media…", duration: 1.5)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let expanded = MediaFiles.expandMediaPaths(
                rawPaths,
                includeVideos: includeVideos,
                includeImages: includeImages,
                shouldCancel: { Task.isCancelled }
            )
            let batch = MosaicWorkspaceController.classifyExpandedVideos(
                expanded,
                hasFFmpeg: hasFFmpegAtDispatch,
                shouldCancel: { Task.isCancelled }
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.activeImportTasks.removeValue(forKey: taskId)
                guard !self.cleanedUp,
                      !Task.isCancelled,
                      self.importEpoch == capturedEpoch else {
                    if let tid = targetTileId {
                        self.releaseTileReservation(tileId: tid, sequence: reqSeq)
                    }
                    return
                }
                if let tid = targetTileId {
                    guard self.tilesById[tid] != nil,
                          self.tileLoadEpochs[tid] == capturedTargetEpoch else {
                        self.releaseTileReservation(tileId: tid, sequence: reqSeq)
                        return
                    }
                }
                self.applyClassifiedVideos(
                    batch,
                    targetTileId: targetTileId,
                    requestSequence: reqSeq,
                    capturedPlaybackEpoch: capturedPlaybackEpoch,
                    capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
                )
            }
        }
        activeImportTasks[taskId] = task
    }

    func distributeVideos(_ rawPaths: [String], targetTileId: String?) {
        cancelPendingShuffle()
        let reqSeq = nextImportSequence()
        if let tid = targetTileId {
            bumpTileLoadEpoch(tid)
            reservedTileRequests.removeValue(forKey: tid)
        }
        let allPaths = MediaFiles.expandMediaPaths(rawPaths, includeVideos: true, includeImages: true)
        let batch = Self.classifyExpandedVideos(allPaths, hasFFmpeg: FFmpegTranscoder.locateFFmpeg() != nil)
        let capturedTilePlayback = Dictionary(uniqueKeysWithValues: tilesById.keys.map { ($0, tilePlaybackEpochs[$0] ?? 0) })
        applyClassifiedVideos(
            batch,
            targetTileId: targetTileId,
            requestSequence: reqSeq,
            capturedPlaybackEpoch: playbackEpoch,
            capturedTilePlaybackEpochs: capturedTilePlayback
        )
    }

    private func applyClassifiedVideos(
        _ batch: ClassifiedImportBatch,
        targetTileId: String?,
        requestSequence: UInt64,
        capturedPlaybackEpoch: UInt64,
        capturedTilePlaybackEpochs: [String: UInt64]
    ) {
        guard !batch.allPaths.isEmpty else {
            if let tid = targetTileId {
                releaseTileReservation(tileId: tid, sequence: requestSequence)
            }
            showToast("No supported videos found")
            return
        }

        if !batch.missingFFmpegExts.isEmpty && FFmpegTranscoder.locateFFmpeg() == nil {
            let exts = batch.missingFFmpegExts.joined(separator: ", ")
            if !isSmokeTest {
                let capturedEpoch = importEpoch
                let capturedTargetEpoch = targetTileId.map { tileLoadEpochs[$0] ?? 0 }
                let taskId = UUID()
                let icon = appDelegate?.loadBundleAppIcon()
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        self.activeImportTasks.removeValue(forKey: taskId)
                        if let tid = targetTileId {
                            self.releaseTileReservation(tileId: tid, sequence: requestSequence)
                        }
                    }
                    self.modalOpen = true
                    self.setCursorHidden(false)
                    let newlyConfigured = await FFmpegDialog.showAsync(missingFormatHint: exts, appIcon: icon)
                    self.modalOpen = false
                    self.lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
                    guard !self.cleanedUp,
                          !Task.isCancelled,
                          self.importEpoch == capturedEpoch else {
                        return
                    }
                    if let tid = targetTileId {
                        guard self.tilesById[tid] != nil,
                              self.tileLoadEpochs[tid] == capturedTargetEpoch else {
                            return
                        }
                    }
                    let resolvedPaths: [String]
                    if newlyConfigured {
                        self.showToast("FFmpeg configured — loading videos…")
                        resolvedPaths = batch.allPaths
                    } else {
                        resolvedPaths = batch.playableWithoutFFmpeg
                        if resolvedPaths.isEmpty {
                            self.showToast("Install FFmpeg to play \(exts)", duration: 3.0)
                            return
                        }
                    }
                    self.commitExpandedVideos(
                        resolvedPaths,
                        targetTileId: targetTileId,
                        requestSequence: requestSequence,
                        capturedPlaybackEpoch: capturedPlaybackEpoch,
                        capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
                    )
                }
                activeImportTasks[taskId] = task
                return
            } else {
                if let tid = targetTileId {
                    releaseTileReservation(tileId: tid, sequence: requestSequence)
                }
                if batch.playableWithoutFFmpeg.isEmpty { return }
                commitExpandedVideos(
                    batch.playableWithoutFFmpeg,
                    targetTileId: targetTileId,
                    requestSequence: requestSequence,
                    capturedPlaybackEpoch: capturedPlaybackEpoch,
                    capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
                )
                return
            }
        }

        if let tid = targetTileId {
            releaseTileReservation(tileId: tid, sequence: requestSequence)
        }
        commitExpandedVideos(
            batch.allPaths,
            targetTileId: targetTileId,
            requestSequence: requestSequence,
            capturedPlaybackEpoch: capturedPlaybackEpoch,
            capturedTilePlaybackEpochs: capturedTilePlaybackEpochs
        )
    }

    private func commitExpandedVideos(
        _ paths: [String],
        targetTileId: String?,
        requestSequence: UInt64,
        capturedPlaybackEpoch: UInt64,
        capturedTilePlaybackEpochs: [String: UInt64]
    ) {
        // Leave Focus mode when distributing multiple clips or targeting a different tile
        if let fid = focusedTileId, (paths.count > 1 || (targetTileId != nil && targetTileId != fid)) {
            exitFocusMode(announce: false)
        }

        let poolRes = addToVideoPool(paths)

        let existingVideos = loadedTiles.filter { !$0.isImage }
        let allExistingMuted: Bool
        let hadAnyUnmuted: Bool
        if focusedTileId != nil {
            allExistingMuted = !existingVideos.isEmpty && existingVideos.allSatisfy { savedFocusStates[$0.id]?.muted ?? $0.muted }
            hadAnyUnmuted = existingVideos.contains { !(savedFocusStates[$0.id]?.muted ?? $0.muted) }
        } else {
            allExistingMuted = !existingVideos.isEmpty && existingVideos.allSatisfy { $0.muted }
            hadAnyUnmuted = existingVideos.contains { !$0.muted }
        }
        let shouldStayPaused = (playbackEpoch != capturedPlaybackEpoch && !globalPlaying)

        if paths.count == 1, let tid = targetTileId, let tile = tilesById[tid] {
            let wasVideo = (tile.filePath != nil && !tile.isImage)
            let isNewPhoto = MediaFiles.isStaticImagePath(paths[0])
            let keepMuted: Bool
            if isNewPhoto {
                keepMuted = true
            } else if wasVideo {
                keepMuted = tile.muted
            } else {
                keepMuted = allExistingMuted
            }
            let startPaused = shouldStartTilePaused(tid, capturedTilePlaybackEpochs: capturedTilePlaybackEpochs)
            bumpTileLoadEpoch(tid)
            tile.loadMedia(path: paths[0], muted: keepMuted, startPaused: startPaused)
            if focusedTileId == tid {
                tile.fitMode = .fit
                tile.updateVideoFrame()
                if !isNewPhoto, let prevSaved = savedFocusStates[tid] {
                    savedFocusStates[tid] = SavedFocusTileState(
                        muted: keepMuted,
                        individuallyPaused: startPaused,
                        fitMode: prevSaved.fitMode,
                        panX: prevSaved.panX,
                        panY: prevSaved.panY
                    )
                }
            }
            if !shouldStayPaused {
                globalPlaying = true
            }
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
        var emptyLeaves: [String] = []
        for id in leaves where !used.contains(id) {
            if tilesById[id]?.filePath == nil {
                // Skip tiles reserved by a newer pending targeted import so older bulk imports never displace them
                if targetTileId == nil,
                   let reservedSeq = reservedTileRequests[id],
                   reservedSeq > requestSequence {
                    continue
                }
                emptyLeaves.append(id)
            }
        }
        // Prioritize the hero (largest) empty tile first on spotlight/center layouts when no explicit target was chosen
        if targetTileId == nil, emptyLeaves.count > 1 {
            let areas = emptyLeaves.compactMap { layoutLeafRects[$0]?.area }
            if let maxArea = areas.max(), let minArea = areas.min(), maxArea > minArea * 1.15 {
                let indexed = Array(emptyLeaves.enumerated())
                emptyLeaves = indexed.sorted { a, b in
                    let areaA = layoutLeafRects[a.element]?.area ?? 0
                    let areaB = layoutLeafRects[b.element]?.area ?? 0
                    let heroA = areaA > minArea * 1.15
                    let heroB = areaB > minArea * 1.15
                    if heroA != heroB { return heroA }
                    if heroA && heroB && abs(areaA - areaB) > 1 { return areaA > areaB }
                    return a.offset < b.offset
                }.map(\.element)
            }
        }
        for id in emptyLeaves {
            slots.append(id)
            used.insert(id)
        }

        let needed = min(paths.count, AppConstants.maxTiles) - slots.count
        if needed > 0 {
            let createdIds = expandGridBySplitting(needed: needed)
            for cid in createdIds {
                slots.append(cid)
                used.insert(cid)
            }
        }

        // Never silently overwrite already-occupied tiles when the grid cannot split further (e.g. small Floating Grid or max 16 tiles)
        if slots.isEmpty {
            updateToolbarHUD()
            let gridLabel = totalTileCount >= AppConstants.maxTiles
                ? "Grid is full (\(AppConstants.maxTiles) tiles)"
                : "Grid is full at this size"
            if poolRes.added > 0 && poolRes.rejectedAtCap == 0 {
                let suffix = poolRes.added == 1 ? "video" : "videos"
                showToast("\(gridLabel) — added \(poolRes.added) \(suffix) to shuffle pool (\(videoPool.count) total)", duration: 3.0)
            } else if poolRes.added > 0 {
                showToast("\(gridLabel) — added \(poolRes.added) to shuffle pool (2,000 limit reached; \(poolRes.rejectedAtCap) skipped)", duration: 3.2)
            } else if poolRes.rejectedAtCap > 0 {
                showToast("\(gridLabel) and shuffle pool is at its 2,000 limit — drop onto a tile to replace it", duration: 3.2)
            } else {
                let subject = poolRes.duplicates == 1 ? "video is" : "videos are"
                showToast("\(gridLabel) — \(subject) already in shuffle pool (\(videoPool.count) total)", duration: 3.0)
            }
            return
        }

        let loadCount = min(paths.count, slots.count)
        var assignedAudioInBatch = false
        for i in 0..<loadCount {
            let sid = slots[i]
            guard let tile = tilesById[sid] else { continue }
            let path = paths[i]
            let isPhoto = MediaFiles.isStaticImagePath(path)
            let shouldMute: Bool
            if isPhoto {
                shouldMute = true
            } else if allExistingMuted {
                shouldMute = true
            } else if paths.count > 1 {
                shouldMute = hadAnyUnmuted || assignedAudioInBatch
            } else {
                shouldMute = false
            }
            if !isPhoto && !shouldMute {
                assignedAudioInBatch = true
            }
            let startPaused = shouldStartTilePaused(sid, capturedTilePlaybackEpochs: capturedTilePlaybackEpochs)
            if let fid = focusedTileId, sid != fid {
                savedFocusStates[sid] = SavedFocusTileState(
                    muted: shouldMute,
                    individuallyPaused: startPaused,
                    fitMode: nil,
                    panX: 0,
                    panY: 0
                )
            }
            bumpTileLoadEpoch(sid)
            tile.loadMedia(path: path, muted: shouldMute, startPaused: startPaused)
        }

        if !shouldStayPaused {
            globalPlaying = true
        }
        updateAllPlayback()
        refreshHoverState()

        if paths.count > loadCount {
            let unshown = paths.dropFirst(loadCount)
            let poolSet = Set(videoPool)
            let availableInPool = unshown.filter { poolSet.contains($0) }.count
            let unavailable = unshown.count - availableInPool
            if unavailable == 0 {
                showToast("Loaded \(loadCount) of \(paths.count) videos (press N to shuffle rest • M for all audio)", duration: 3.2)
            } else if availableInPool == 0 {
                showToast("Loaded \(loadCount) of \(paths.count) videos — shuffle pool is at its 2,000 limit; drop onto a tile to replace it", duration: 3.2)
            } else {
                showToast("Loaded \(loadCount) of \(paths.count) videos (\(availableInPool) in shuffle pool; \(unavailable) skipped at 2,000 limit)", duration: 3.2)
            }
        } else if loadCount > 1 && !hadAnyUnmuted && !allExistingMuted {
            showToast("Playing \(loadCount) videos • Tile 1 audio active (M to unmute all)", duration: 2.8)
        } else {
            showToast("Loaded \(loadCount) video\(loadCount == 1 ? "" : "s")")
        }
    }

    static let openPanelSizeDefaultsKey = "NSNavPanelExpandedSizeForOpenMode"
    static let savePanelSizeDefaultsKey = "NSNavPanelExpandedSizeForSaveMode"
    private static let savePanelExpandedStateKey = "NSNavPanelExpandedStateForSaveMode"
    static let openPanelSeededDefaultsKey = "MosaicPlayDidSeedDefaultOpenPanelSize"
    static let savePanelSeededDefaultsKey = "MosaicPlayDidSeedDefaultSavePanelSize"

    func seedDefaultFilePanelSizeIfNeeded(isSave: Bool, defaults: UserDefaults = .standard) -> NSRect? {
        guard !isSmokeTest || defaults !== UserDefaults.standard else { return nil }
        let seedKey = isSave ? Self.savePanelSeededDefaultsKey : Self.openPanelSeededDefaultsKey
        guard !defaults.bool(forKey: seedKey) else { return nil }
        let vf = mainWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetRect = NSRect(
            x: vf.minX.rounded(),
            y: vf.minY.rounded(),
            width: max(860, vf.width.rounded()),
            height: max(540, vf.height.rounded())
        )
        let sizeKey = isSave ? Self.savePanelSizeDefaultsKey : Self.openPanelSizeDefaultsKey
        defaults.set(NSStringFromSize(targetRect.size), forKey: sizeKey)
        if isSave {
            defaults.set(true, forKey: Self.savePanelExpandedStateKey)
        }
        defaults.set(true, forKey: seedKey)
        return targetRect
    }

    func readCurrentFileDialogSettings(defaults: UserDefaults = .standard) -> ExportedFileDialogSettings? {
        func parseSize(forKey key: String) -> SavedDialogSize? {
            guard let raw = defaults.string(forKey: key) else { return nil }
            let sz = NSSizeFromString(raw)
            guard sz.width.isFinite, sz.height.isFinite, sz.width >= 400, sz.height >= 300 else { return nil }
            return SavedDialogSize(w: Double(sz.width.rounded()), h: Double(sz.height.rounded()))
        }
        let openSz = parseSize(forKey: Self.openPanelSizeDefaultsKey)
        let saveSz = parseSize(forKey: Self.savePanelSizeDefaultsKey)
        guard openSz != nil || saveSz != nil else { return nil }
        return ExportedFileDialogSettings(openSize: openSz, saveSize: saveSz)
    }

    func applyImportedFileDialogSettings(_ cfg: ExportedFileDialogSettings, defaults: UserDefaults = .standard) {
        guard !isSmokeTest || defaults !== UserDefaults.standard else { return }
        let vf = mainWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(860, vf.width.rounded())
        let maxH = max(540, vf.height.rounded())

        if let openSz = cfg.openSize, openSz.w.isFinite, openSz.h.isFinite, openSz.w > 0, openSz.h > 0 {
            let clamped = NSSize(
                width: min(max(520, CGFloat(openSz.w).rounded()), maxW),
                height: min(max(360, CGFloat(openSz.h).rounded()), maxH)
            )
            defaults.set(NSStringFromSize(clamped), forKey: Self.openPanelSizeDefaultsKey)
            defaults.set(true, forKey: Self.openPanelSeededDefaultsKey)
        }
        if let saveSz = cfg.saveSize, saveSz.w.isFinite, saveSz.h.isFinite, saveSz.w > 0, saveSz.h > 0 {
            let clamped = NSSize(
                width: min(max(520, CGFloat(saveSz.w).rounded()), maxW),
                height: min(max(360, CGFloat(saveSz.h).rounded()), maxH)
            )
            defaults.set(NSStringFromSize(clamped), forKey: Self.savePanelSizeDefaultsKey)
            defaults.set(true, forKey: Self.savePanelExpandedStateKey)
            defaults.set(true, forKey: Self.savePanelSeededDefaultsKey)
        }
    }

    func openFilePicker(forTileId targetTileId: String?, foldersOnly: Bool) {
        openFilePicker(forTileId: targetTileId, kind: foldersOnly ? .foldersOnly : .allMedia)
    }

    func openFilePicker(forTileId targetTileId: String?, kind: MediaPickerKind) {
        let initialFrame = seedDefaultFilePanelSizeIfNeeded(isSave: false)
        let panel = NSOpenPanel()
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }
        panel.allowsMultipleSelection = true
        panel.prompt = "Load"

        switch kind {
        case .videosOnly:
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.title = "Add Videos"
            panel.allowedContentTypes = MediaFiles.allowedOpenPanelContentTypes()
        case .photosOnly:
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.title = "Add Photos"
            panel.allowedContentTypes = MediaFiles.allowedImageOpenPanelContentTypes()
        case .foldersOnly:
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.title = "Add Folder"
        case .allMedia:
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.title = "Choose Videos or Photos"
            panel.allowedContentTypes = MediaFiles.allowedAllMediaOpenPanelContentTypes()
        }

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK else { return }
        let rawPicked = panel.urls.map { $0.path }
        let picked = (kind == .foldersOnly) ? rawPicked : MediaFiles.sortPathsNaturally(rawPicked)
        if !picked.isEmpty {
            let includeVideos = (kind != .photosOnly)
            let includeImages = (kind != .videosOnly)
            distributeVideosFromUI(picked, targetTileId: targetTileId, includeVideos: includeVideos, includeImages: includeImages)
        }
    }

    // MARK: - Export / Import Settings & Save / Open Grid (JSON)

    func exportSettingsDocument(defaults: UserDefaults = .standard) -> MosaicPlaySettingsDocument {
        captureCurrentWindowFrame()
        let windowSettings: ExportedWindowSettings?
        if let frame = lastWindowedFrame {
            windowSettings = ExportedWindowSettings(isMaximized: lastWindowedMaximized, frame: frame)
        } else if let saved = loadWindowFramePrefs() {
            windowSettings = ExportedWindowSettings(isMaximized: saved.isMaximized, frame: saved.frame)
        } else if let win = mainWindow {
            let f = win.frame
            let vf = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? f
            let rect = SavedRect(x: Double(f.origin.x.rounded()), y: Double(f.origin.y.rounded()), w: Double(f.width.rounded()), h: Double(f.height.rounded()))
            let screenRect = SavedRect(x: Double(vf.origin.x.rounded()), y: Double(vf.origin.y.rounded()), w: Double(vf.width.rounded()), h: Double(vf.height.rounded()))
            windowSettings = ExportedWindowSettings(isMaximized: isFrameMaximized(rect, on: screenRect), frame: rect)
        } else {
            windowSettings = nil
        }

        return MosaicPlaySettingsDocument(
            type: MosaicPlayDocumentType.settings,
            version: MosaicPlayDocumentType.currentVersion,
            layoutOrder: layoutOrderModel.orderedPresets.map(\.rawValue),
            window: windowSettings,
            fileDialogs: readCurrentFileDialogSettings(defaults: defaults),
            checkForUpdatesOnLaunch: defaults.object(forKey: LaunchUpdateChecker.checkOnLaunchDefaultsKey) == nil
                ? true
                : defaults.bool(forKey: LaunchUpdateChecker.checkOnLaunchDefaultsKey),
            appIcon: appDelegate?.appIconModel.selectedIcon.rawValue,
            keepDisplayAwake: appDelegate?.keepDisplayAwakeEnabled ?? DisplaySleepManager.isKeepAwakeEnabled(defaults: defaults),
            skipIntervalSeconds: appDelegate?.skipIntervalSeconds ?? SkipIntervalStore.load(defaults: defaults)
        )
    }

    func applyImportedWindowFrame(_ winCfg: ExportedWindowSettings) {
        let f = winCfg.frame
        guard f.x.isFinite && f.y.isFinite && f.w.isFinite && f.h.isFinite && f.w > 0 && f.h > 0 else { return }
        let prefs = SavedWindowPrefs(version: 1, isMaximized: winCfg.isMaximized, frame: f)
        let resolvedRect = resolveInitialWindowFrame(savedOverride: prefs)
        let resolvedSavedRect = SavedRect(
            x: Double(resolvedRect.origin.x.rounded()),
            y: Double(resolvedRect.origin.y.rounded()),
            w: Double(resolvedRect.width.rounded()),
            h: Double(resolvedRect.height.rounded())
        )
        lastWindowedMaximized = winCfg.isMaximized
        lastWindowedFrame = resolvedSavedRect

        if isFloatingGrid {
            savedNormalFrameBeforeFloatingGrid = resolvedRect
        } else if !isFullScreen && !transitioningFullScreen, let win = mainWindow {
            win.setFrame(resolvedRect, display: true, animate: !isSmokeTest)
            layoutAll()
        }
    }

    func applyImportedSettings(_ doc: MosaicPlaySettingsDocument, defaults: UserDefaults = .standard) {
        let sanitizedOrder = LayoutOrderStore.sanitize(doc.layoutOrder)
        layoutOrderModel.applyOrder(sanitizedOrder)

        if let winCfg = doc.window {
            applyImportedWindowFrame(winCfg)
            if !isSmokeTest {
                saveWindowFramePrefs()
            }
        }

        if let dialogCfg = doc.fileDialogs {
            applyImportedFileDialogSettings(dialogCfg, defaults: defaults)
        }

        if let checkLaunch = doc.checkForUpdatesOnLaunch, (!isSmokeTest || defaults !== UserDefaults.standard) {
            defaults.set(checkLaunch, forKey: LaunchUpdateChecker.checkOnLaunchDefaultsKey)
        }

        if let rawIcon = doc.appIcon, let option = AppIconOption(rawValue: rawIcon) {
            if !isSmokeTest || defaults !== UserDefaults.standard {
                AppIconStore.save(option, defaults: defaults)
            }
            appDelegate?.appIconModel.select(option)
        }

        if let keepAwake = doc.keepDisplayAwake {
            if !isSmokeTest || defaults !== UserDefaults.standard {
                DisplaySleepManager.setKeepAwakeEnabled(keepAwake, defaults: defaults)
            }
            appDelegate?.setKeepDisplayAwakeEnabled(keepAwake, persist: false)
        }

        if let skipSec = doc.skipIntervalSeconds, skipSec.isFinite, skipSec > 0 {
            let clean = SkipIntervalStore.sanitize(skipSec)
            if !isSmokeTest || defaults !== UserDefaults.standard {
                SkipIntervalStore.save(clean, defaults: defaults)
            }
            appDelegate?.setSkipIntervalSeconds(clean, persist: false)
        }

        updateToolbarHUD()
        showToast("Imported Settings")
    }

    func exportWindowGridEntry() -> ExportedWindowGridEntry {
        let doc = exportGridDocument()
        captureCurrentWindowFrame()
        let winCfg: ExportedWindowSettings?
        if let frame = lastWindowedFrame {
            winCfg = ExportedWindowSettings(isMaximized: lastWindowedMaximized, frame: frame)
        } else if let win = mainWindow {
            let f = isFloatingGrid ? (savedNormalFrameBeforeFloatingGrid ?? win.frame) : win.frame
            let vf = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? f
            let rect = SavedRect(x: Double(f.origin.x.rounded()), y: Double(f.origin.y.rounded()), w: Double(f.width.rounded()), h: Double(f.height.rounded()))
            let screenRect = SavedRect(x: Double(vf.origin.x.rounded()), y: Double(vf.origin.y.rounded()), w: Double(vf.width.rounded()), h: Double(vf.height.rounded()))
            winCfg = ExportedWindowSettings(isMaximized: isFrameMaximized(rect, on: screenRect), frame: rect)
        } else {
            winCfg = nil
        }
        return ExportedWindowGridEntry(
            activePreset: doc.activePreset,
            globalFitMode: doc.globalFitMode,
            gapPx: doc.gapPx,
            globalRate: doc.globalRate,
            layout: doc.layout,
            tiles: doc.tiles,
            videoPool: doc.videoPool,
            window: winCfg
        )
    }

    func exportGridDocument() -> MosaicPlayGridDocument {
        let root = rootNode ?? BSPTree.buildPresetTree(LayoutPreset.defaultPreset, reuseIds: [])
        let exportedTree = ExportedLayoutNode.fromLayoutNode(root)
        let leafIds = BSPTree.collectLeaves(root)
        let exportedTiles: [ExportedTileState] = leafIds.map { id in
            if let tile = tilesById[id] {
                let savedMuted = (focusedTileId != nil) ? (savedFocusStates[id]?.muted ?? tile.muted) : tile.muted
                let savedFit = (focusedTileId == id && !focusGlobalFitChanged) ? savedFocusStates[id]?.fitMode : tile.fitMode
                let savedPanX = (focusedTileId == id && !focusGlobalFitChanged) ? (savedFocusStates[id]?.panX ?? tile.panX) : tile.panX
                let savedPanY = (focusedTileId == id && !focusGlobalFitChanged) ? (savedFocusStates[id]?.panY ?? tile.panY) : tile.panY
                return ExportedTileState(
                    id: id,
                    filePath: tile.filePath,
                    muted: savedMuted,
                    zoom: Double(tile.zoom),
                    panX: Double(savedPanX),
                    panY: Double(savedPanY),
                    fitMode: savedFit?.rawValue,
                    rate: tile.rate,
                    videoAspect: tile.filePath != nil ? Double(tile.videoAspect) : nil
                )
            }
            return ExportedTileState(
                id: id,
                filePath: nil,
                muted: false,
                zoom: 1.0,
                panX: 0,
                panY: 0,
                fitMode: nil,
                rate: globalRate,
                videoAspect: nil
            )
        }

        return MosaicPlayGridDocument(
            type: MosaicPlayDocumentType.grid,
            version: MosaicPlayDocumentType.currentVersion,
            activePreset: activePreset?.rawValue,
            globalFitMode: globalFitMode.rawValue,
            gapPx: Double(gapPx),
            globalRate: globalRate,
            layout: exportedTree,
            tiles: exportedTiles,
            videoPool: videoPool.isEmpty ? nil : videoPool,
            window: nil,
            windows: nil
        )
    }

    func loadRestoredGridTile(path: String, into tile: VideoTileController, state saved: ExportedTileState) {
        bumpTileLoadEpoch(tile.id)
        tile.loadMedia(path: path, muted: saved.muted, startPaused: false)
        if let aspect = saved.videoAspect, aspect.isFinite, aspect > 0.05, aspect < 20.0 {
            tile.videoAspect = CGFloat(aspect)
        }
        if saved.zoom.isFinite {
            tile.zoom = min(max(CGFloat(saved.zoom), AppConstants.minZoom), AppConstants.maxZoom)
        }
        if saved.panX.isFinite { tile.panX = CGFloat(saved.panX) }
        if saved.panY.isFinite { tile.panY = CGFloat(saved.panY) }
        if let fmRaw = saved.fitMode, let fmVal = FitMode(rawValue: fmRaw) {
            tile.fitMode = fmVal
        } else {
            tile.fitMode = nil
        }
        if saved.rate.isFinite && saved.rate >= 0.25 && saved.rate <= 4.0 {
            tile.rate = saved.rate
        } else {
            tile.rate = globalRate
        }
        tile.updateVideoFrame()
        tile.updateControlsUI()
    }

    struct PreparedGridImport {
        let doc: MosaicPlayGridDocument
        let root: LayoutNode
        let savedIdByNewLeafId: [String: String]
        let tileStateById: [String: ExportedTileState]
    }

    static func prepareGridImport(_ doc: MosaicPlayGridDocument) throws -> PreparedGridImport {
        let built = try doc.layout.toLayoutNode()
        var tileStateById: [String: ExportedTileState] = [:]
        tileStateById.reserveCapacity(doc.tiles.count)
        for tile in doc.tiles {
            let cleanId = tile.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanId.isEmpty, tileStateById[cleanId] == nil else {
                throw MosaicPlayDocumentError.invalidLayoutTree
            }
            tileStateById[cleanId] = tile
        }
        return PreparedGridImport(
            doc: doc,
            root: built.root,
            savedIdByNewLeafId: built.savedIdByNewLeafId,
            tileStateById: tileStateById
        )
    }

    @discardableResult
    func applyImportedGrid(
        _ doc: MosaicPlayGridDocument,
        existingPaths: Set<String>? = nil,
        hasFFmpegOverride: Bool? = nil
    ) throws -> GridImportOutcome {
        let prepared = try Self.prepareGridImport(doc)
        return applyPreparedGrid(prepared, existingPaths: existingPaths, hasFFmpegOverride: hasFFmpegOverride)
    }

    @discardableResult
    func applyPreparedGrid(
        _ prepared: PreparedGridImport,
        existingPaths: Set<String>? = nil,
        hasFFmpegOverride: Bool? = nil
    ) -> GridImportOutcome {
        let doc = prepared.doc
        let newRoot = prepared.root
        let savedIdByNewLeafId = prepared.savedIdByNewLeafId
        let tileStateById = prepared.tileStateById

        cancelPendingImports(bumpEpoch: true)
        cancelPendingShuffle()
        cancelActiveInteractions()
        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }
        closeLayoutsMenu()

        for tile in tilesById.values {
            tile.destroy()
        }
        tilesById.removeAll()
        tileLoadEpochs.removeAll()
        tilePlaybackEpochs.removeAll()
        reservedTileRequests.removeAll()
        selectedTileId = nil
        hoveredTileId = nil
        scrubbingTileId = nil
        panningTileId = nil

        rootNode = newRoot
        activePreset = doc.activePreset.flatMap { LayoutPreset(rawValue: $0) }
        globalFitMode = FitMode(rawValue: doc.globalFitMode) ?? .fill
        gapPx = (doc.gapPx.isFinite && doc.gapPx > 0) ? 2 : 0
        if doc.globalRate.isFinite && doc.globalRate >= 0.25 && doc.globalRate <= 4.0 {
            globalRate = doc.globalRate
        } else {
            globalRate = 1.0
        }

        let newLeaves = cachedLeafIds
        for id in newLeaves {
            _ = createTile(id)
        }
        syncDividersWithTree()
        layoutAll()

        let fm = FileManager.default
        let hasFFmpeg = hasFFmpegOverride ?? (FFmpegTranscoder.locateFFmpeg() != nil)
        func pathExists(_ path: String) -> Bool {
            if let existingPaths { return existingPaths.contains(path) }
            return fm.fileExists(atPath: path)
        }
        var loadedCount = 0
        var missingPaths: [String] = []
        var ffmpegPendingTiles: [PendingFFmpegGridTile] = []
        var restoredPool: [String] = []

        for leafId in newLeaves {
            guard let tile = tilesById[leafId],
                  let savedId = savedIdByNewLeafId[leafId],
                  let saved = tileStateById[savedId] else { continue }
            guard let rawPath = saved.filePath, !rawPath.isEmpty else { continue }
            let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            guard pathExists(path), MediaFiles.isSupportedMediaPath(path) else {
                missingPaths.append(path)
                continue
            }
            if MediaFiles.requiresFFmpeg(path) && !hasFFmpeg {
                ffmpegPendingTiles.append(PendingFFmpegGridTile(leafId: leafId, path: path, state: saved))
                continue
            }

            loadRestoredGridTile(path: path, into: tile, state: saved)
            restoredPool.append(path)
            loadedCount += 1
        }

        videoPool.removeAll()
        if let savedPool = doc.videoPool {
            let existingPool = savedPool
                .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
                .filter { pathExists($0) && MediaFiles.isSupportedMediaPath($0) }
            _ = addToVideoPool(existingPool)
        }
        _ = addToVideoPool(restoredPool)

        globalPlaying = true
        updateAllPlayback()
        restoreOtherWindowsPausedByFocus()
        layoutAll()
        for tile in tilesById.values { tile.updateControlsUI() }
        updateToolbarHUD()
        refreshHoverState()

        return GridImportOutcome(
            loadedCount: loadedCount,
            missingPaths: missingPaths,
            ffmpegPendingTiles: ffmpegPendingTiles
        )
    }

    nonisolated static func collectCandidateMediaPaths(from doc: MosaicPlayGridDocument) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func record(_ rawPath: String?) {
            guard let rawPath, !rawPath.isEmpty else { return }
            let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            guard MediaFiles.isSupportedMediaPath(path), seen.insert(path).inserted else { return }
            result.append(path)
        }
        if let wins = doc.windows, !wins.isEmpty {
            for entry in wins.prefix(AppConstants.maxImportedWindows) {
                for tile in entry.tiles { record(tile.filePath) }
                if let pool = entry.videoPool {
                    for p in pool { record(p) }
                }
            }
        } else {
            for tile in doc.tiles { record(tile.filePath) }
            if let pool = doc.videoPool {
                for p in pool { record(p) }
            }
        }
        return result
    }

    private func showFileAlert(title: String, message: String) {
        guard !isSmokeTest else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        modalOpen = true
        setCursorHidden(false)
        alert.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
    }

    private func presentOpenGridFFmpegAlert(
        pendingByWorkspace: [(MosaicWorkspaceController, [PendingFFmpegGridTile])],
        missingCount: Int
    ) {
        let allPending = pendingByWorkspace.flatMap(\.1)
        guard !isSmokeTest, !allPending.isEmpty else { return }
        var extSet = Set<String>()
        for entry in allPending {
            let ext = ".\((entry.path as NSString).pathExtension.lowercased())"
            if ext.count > 1 { extSet.insert(ext) }
        }
        let exts = extSet.sorted().joined(separator: ", ")
        let count = allPending.count
        let verb = count == 1 ? "requires" : "require"
        let noun = count == 1 ? "video" : "videos"
        let extSuffix = exts.isEmpty ? "" : " (\(exts))"

        var body = "\(count) \(noun) in this grid\(extSuffix) \(verb) FFmpeg to play. All other media has been loaded."
        if missingCount > 0 {
            let mNoun = missingCount == 1 ? "file was" : "files were"
            body += "\n\n\(missingCount) \(mNoun) also not found at the saved path."
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        if let icon = appDelegate?.loadBundleAppIcon() {
            alert.icon = icon
        }
        alert.messageText = "FFmpeg Needed"
        alert.informativeText = body
        alert.addButton(withTitle: "FFmpeg Support…")
        alert.addButton(withTitle: "OK")

        modalOpen = true
        setCursorHidden(false)
        let response = alert.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .alertFirstButtonReturn else { return }

        let capturedSnapshots: [(MosaicWorkspaceController, UInt64, [PendingFFmpegGridTile])] = pendingByWorkspace.map {
            ($0.0, $0.0.importEpoch, $0.1)
        }
        let icon = appDelegate?.loadBundleAppIcon()
        let taskId = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeImportTasks.removeValue(forKey: taskId) }
            self.modalOpen = true
            self.setCursorHidden(false)
            let newlyConfigured = await FFmpegDialog.showAsync(missingFormatHint: exts.isEmpty ? nil : exts, appIcon: icon)
            self.modalOpen = false
            self.lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
            guard newlyConfigured, !self.cleanedUp, !Task.isCancelled else { return }

            var loadedAny = false
            for (ws, capturedEp, tiles) in capturedSnapshots {
                guard !ws.cleanedUp, ws.importEpoch == capturedEp else { continue }
                var loadedPaths: [String] = []
                for entry in tiles {
                    guard let tile = ws.tilesById[entry.leafId],
                          tile.filePath == nil,
                          FileManager.default.fileExists(atPath: entry.path) else {
                        continue
                    }
                    ws.loadRestoredGridTile(path: entry.path, into: tile, state: entry.state)
                    loadedPaths.append(entry.path)
                }
                if !loadedPaths.isEmpty {
                    _ = ws.addToVideoPool(loadedPaths)
                    ws.updateAllPlayback()
                    ws.layoutAll()
                    ws.updateToolbarHUD()
                    ws.refreshHoverState()
                    loadedAny = true
                }
            }
            if loadedAny {
                self.showToast("FFmpeg configured — loading videos…")
            }
        }
        activeImportTasks[taskId] = task
    }

    func presentExportSettingsPanel() {
        let initialFrame = seedDefaultFilePanelSizeIfNeeded(isSave: true)
        let panel = NSSavePanel()
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }
        panel.title = "Export MosaicPlay Settings"
        panel.prompt = "Export"
        panel.nameFieldStringValue = "MosaicPlay Settings.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK, let url = panel.url else { return }
        do {
            let data = try MosaicPlayDocumentCodec.encode(exportSettingsDocument())
            try data.write(to: url, options: .atomic)
            showToast("Exported Settings")
        } catch {
            showFileAlert(title: "Could Not Export Settings", message: error.localizedDescription)
        }
    }

    func presentImportSettingsPanel() {
        let initialFrame = seedDefaultFilePanelSizeIfNeeded(isSave: false)
        let panel = NSOpenPanel()
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }
        panel.title = "Import MosaicPlay Settings"
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK, let url = panel.url else { return }
        do {
            let data = try MosaicPlayDocumentCodec.readBoundedData(from: url)
            let doc = try MosaicPlayDocumentCodec.decodeSettings(from: data)
            applyImportedSettings(doc)
        } catch {
            showFileAlert(title: "Could Not Import Settings", message: error.localizedDescription)
        }
    }

    func presentSaveGridPanel() {
        var saveAllWindows = false
        let openWindowCount = appDelegate?.workspaces.count ?? 1
        if openWindowCount > 1 && !isSmokeTest {
            let alert = NSAlert()
            alert.alertStyle = .informational
            if let icon = appDelegate?.loadBundleAppIcon() {
                alert.icon = icon
            }
            alert.messageText = "Save Grid"
            alert.informativeText = "You have \(openWindowCount) MosaicPlay windows open. Save all \(openWindowCount) windows together, or only the current window?"
            alert.addButton(withTitle: "Save All Windows…")
            alert.addButton(withTitle: "Current Window Only…")
            alert.addButton(withTitle: "Cancel")

            modalOpen = true
            setCursorHidden(false)
            let choice = alert.runModal()
            modalOpen = false
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

            if choice == .alertThirdButtonReturn { return }
            saveAllWindows = (choice == .alertFirstButtonReturn)
        }

        let initialFrame = seedDefaultFilePanelSizeIfNeeded(isSave: true)
        let panel = NSSavePanel()
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }
        panel.title = saveAllWindows ? "Save All MosaicPlay Windows" : "Save MosaicPlay Grid"
        panel.prompt = "Save"
        panel.nameFieldStringValue = "MosaicPlay Grid.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK, let url = panel.url else { return }
        do {
            let doc: MosaicPlayGridDocument
            if saveAllWindows, let multi = appDelegate?.exportAllWindowsGridDocument() {
                doc = multi
            } else {
                doc = exportGridDocument()
            }
            let data = try MosaicPlayDocumentCodec.encode(doc)
            try data.write(to: url, options: .atomic)
            showToast(saveAllWindows ? "Saved \(openWindowCount) Windows" : "Saved Grid")
        } catch {
            showFileAlert(title: "Could Not Save Grid", message: error.localizedDescription)
        }
    }

    func presentOpenGridPanel() {
        let initialFrame = seedDefaultFilePanelSizeIfNeeded(isSave: false)
        let panel = NSOpenPanel()
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }
        panel.title = "Open MosaicPlay Grid"
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]

        modalOpen = true
        setCursorHidden(false)
        let response = panel.runModal()
        modalOpen = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate

        guard response == .OK, let url = panel.url else { return }
        do {
            let data = try MosaicPlayDocumentCodec.readBoundedData(from: url)
            let doc = try MosaicPlayDocumentCodec.decodeGrid(from: data)
            let candidatePaths = Self.collectCandidateMediaPaths(from: doc)
            cancelPendingImports(bumpEpoch: true)
            let capturedEpoch = importEpoch
            let taskId = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.activeImportTasks.removeValue(forKey: taskId) }

                let (existingPaths, hasFFmpeg): (Set<String>, Bool) = await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    var existing = Set<String>()
                    existing.reserveCapacity(candidatePaths.count)
                    for path in candidatePaths {
                        if Task.isCancelled { return (existing, false) }
                        if fm.fileExists(atPath: path) {
                            existing.insert(path)
                        }
                    }
                    let ffmpegFound = FFmpegTranscoder.locateFFmpeg() != nil
                    return (existing, ffmpegFound)
                }.value

                guard !self.cleanedUp, !Task.isCancelled, self.importEpoch == capturedEpoch else { return }
                do {
                    if let wins = doc.windows, wins.count > 1, let appDelegate = self.appDelegate {
                        let res = try appDelegate.applyImportedMultiWindowGrid(
                            doc,
                            primaryWorkspace: self,
                            existingPaths: existingPaths,
                            hasFFmpegOverride: hasFFmpeg
                        )
                        if !res.pendingByWorkspace.isEmpty {
                            self.presentOpenGridFFmpegAlert(pendingByWorkspace: res.pendingByWorkspace, missingCount: res.missingPaths.count)
                        } else if !res.missingPaths.isEmpty {
                            let n = res.missingPaths.count
                            self.showToast("Opened \(res.windowCount) Windows • \(n) file\(n == 1 ? "" : "s") not found", duration: 3.4)
                        } else {
                            self.showToast("Opened \(res.windowCount) Windows")
                        }
                    } else {
                        let outcome = try self.applyImportedGrid(
                            doc,
                            existingPaths: existingPaths,
                            hasFFmpegOverride: hasFFmpeg
                        )
                        if !outcome.ffmpegPendingTiles.isEmpty {
                            self.presentOpenGridFFmpegAlert(
                                pendingByWorkspace: [(self, outcome.ffmpegPendingTiles)],
                                missingCount: outcome.missingPaths.count
                            )
                        } else if !outcome.missingPaths.isEmpty {
                            let n = outcome.missingPaths.count
                            self.showToast("Opened Grid • \(n) file\(n == 1 ? "" : "s") not found", duration: 3.4)
                        } else {
                            self.showToast("Opened Grid")
                        }
                    }
                } catch {
                    self.showFileAlert(title: "Could Not Open Grid", message: error.localizedDescription)
                }
            }
            activeImportTasks[taskId] = task
        } catch {
            showFileAlert(title: "Could Not Open Grid", message: error.localizedDescription)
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
        updateUITimerState()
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
        updateUITimerState()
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

        let isHoriz = drag.node.direction == .horizontal
        let availSpan = max(1, (isHoriz ? pr.w : pr.h) - gapPx)
        let minFirst = BSPTree.minRequiredSpan(
            node: drag.node.first,
            direction: drag.node.direction,
            gapPx: gapPx,
            minLeafW: 48,
            minLeafH: 40
        )
        let minSecond = BSPTree.minRequiredSpan(
            node: drag.node.second,
            direction: drag.node.direction,
            gapPx: gapPx,
            minLeafW: 48,
            minLeafH: 40
        )
        var lowerRatio = max(AppConstants.minRatio, minFirst / availSpan)
        var upperRatio = min(AppConstants.maxRatio, 1.0 - (minSecond / availSpan))
        if lowerRatio > upperRatio {
            let prop = minFirst / max(1, minFirst + minSecond)
            let clamped = min(max(prop, AppConstants.minRatio), AppConstants.maxRatio)
            lowerRatio = clamped
            upperRatio = clamped
        }

        let clampedRatio = min(max(rawRatio, lowerRatio), upperRatio)
        if abs(clampedRatio - rawRatio) > 0.001 {
            snapLabel = nil
        }
        drag.node.ratio = clampedRatio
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
        updateUITimerState()
    }

    func cancelActiveDividerDrag() {
        guard let drag = activeDividerDrag else { return }
        activeDividerDrag = nil
        dividersById[drag.splitId]?.updateAppearance(hovered: false, dragging: false)
        if hoveredDividerId == drag.splitId { hoveredDividerId = nil }
        NSCursor.arrow.set()
    }

    func cancelActiveInteractions() {
        cancelActiveDividerDrag()
        for tile in tilesById.values {
            tile.view.cancelActiveInteractions()
        }
        if let sid = scrubbingTileId {
            scrubbingTileId = nil
            tilesById[sid]?.updateScrubVisual()
        }
        if panningTileId != nil {
            panningTileId = nil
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
        awaitingCursorMoveAfterFullScreenSwitch = false
        lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
        setCursorHidden(false)
        refreshHoverState()
    }

    func armFullScreenSwipeQuietMode(overrideWindowMousePt: NSPoint? = nil) {
        guard isFullScreen, hasLoadedMedia, !layoutsMenuOpen, !modalOpen else { return }
        if let mainWindow, let canvasView {
            let winPt = overrideWindowMousePt ?? mainWindow.mouseLocationOutsideOfEventStream
            let localPt = canvasView.convert(winPt, from: nil)
            let tdPt = CGPoint(x: localPt.x, y: canvasView.bounds.height - localPt.y)
            fullScreenSwitchMousePt = tdPt
            lastMousePt = tdPt
        }
        awaitingCursorMoveAfterFullScreenSwitch = true

        for tile in tilesById.values {
            tile.applyHoverVisual(false)
        }
        hoveredTileId = nil

        for div in dividersById.values {
            div.updateAppearance(hovered: false, dragging: false)
        }
        hoveredDividerId = nil

        setToolbarVisible(false)
        updateUITimerState()
    }

    func hideAllOverlaysImmediately(atTopDown tdPt: CGPoint) {
        closeLayoutsMenu()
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
        updateUITimerState()
    }

    private func isPoint(_ pt: CGPoint, in rect: NSRect, margin: CGFloat) -> Bool {
        pt.x >= rect.minX - margin && pt.x <= rect.maxX + margin &&
        pt.y >= rect.minY - margin && pt.y <= rect.maxY + margin
    }

    func isPointOverActiveTileControls(_ tdPt: CGPoint) -> Bool {
        guard let tid = hoveredTileId,
              let tile = tilesById[tid],
              tile.filePath != nil else { return false }

        let tileRect: TopDownRect
        if focusedTileId == tid, let canvas = canvasView {
            tileRect = TopDownRect(x: 0, y: 0, w: canvas.bounds.width, h: canvas.bounds.height)
        } else if let lr = layoutLeafRects[tid] {
            tileRect = lr
        } else {
            return false
        }

        let localPt = CGPoint(x: tdPt.x - tileRect.x, y: tileRect.h - (tdPt.y - tileRect.y))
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
        } else if awaitingCursorMoveAfterFullScreenSwitch {
            if !isFullScreen || !hasLoadedMedia || layoutsMenuOpen || modalOpen {
                awaitingCursorMoveAfterFullScreenSwitch = false
            } else {
                let moved = hypot(tdPt.x - fullScreenSwitchMousePt.x, tdPt.y - fullScreenSwitchMousePt.y)
                if insideWindow && moved > 4 {
                    awaitingCursorMoveAfterFullScreenSwitch = false
                    lastMousePt = tdPt
                    lastMouseMoveTime = now
                }
            }
        } else if insideWindow && (abs(tdPt.x - lastMousePt.x) > 0.5 || abs(tdPt.y - lastMousePt.y) > 0.5) {
            lastMousePt = tdPt
            lastMouseMoveTime = now
        }

        let loadedCount = loadedTileCount
        let overlaysSuppressed = manualHideActive || awaitingCursorMoveAfterFullScreenSwitch

        let overToolbar = toolbarVisible && insideWindow && (toolbarHost != nil) &&
            isPoint(localPt, in: toolbarHost!.frame, margin: 8)
        let overUpdateBanner = (updateBannerHost?.isHidden == false) && insideWindow && (updateBannerHost != nil) &&
            isPoint(localPt, in: updateBannerHost!.frame, margin: 6)
        let overLayoutsMenu = layoutsMenuOpen && insideWindow && (layoutsMenuHost != nil) &&
            isPoint(localPt, in: layoutsMenuHost!.frame, margin: 6)
        let overTileControls = !overlaysSuppressed && insideWindow && !overToolbar && !overLayoutsMenu && !overUpdateBanner &&
            isPointOverActiveTileControls(tdPt)
        let overAnyControl = overToolbar || overUpdateBanner || overLayoutsMenu || overTileControls

        // Never hide controls, cursor, or tooltips while the cursor is resting on them or while Layouts menu is open
        if (overAnyControl || layoutsMenuOpen) && !overlaysSuppressed {
            lastMouseMoveTime = now
        }

        let idleElapsed = now - lastMouseMoveTime
        let isIdleHidden = overlaysSuppressed || (
            !overAnyControl && !layoutsMenuOpen && loadedCount > 0 && globalPlaying && !hudPinned &&
            !modalOpen && activeDividerDrag == nil && scrubbingTileId == nil &&
            panningTileId == nil && idleElapsed > AppConstants.autoHideDelay
        )

        let appActive = forceAppActive ?? (NSApp.isActive && mainWindow.isKeyWindow)
        let newHoveredTile: String? = (!isFloatingGrid && appActive && !layoutsMenuOpen && insideWindow && !isIdleHidden && !overToolbar && activeDividerDrag == nil && panningTileId == nil)
            ? hitTestTile(atTopDown: tdPt)
            : nil

        if newHoveredTile != hoveredTileId {
            let prevId = hoveredTileId
            hoveredTileId = newHoveredTile
            if let prevId { tilesById[prevId]?.applyHoverVisual(false) }
            if let newHoveredTile { tilesById[newHoveredTile]?.applyHoverVisual(true) }
        } else if let tid = newHoveredTile, let tile = tilesById[tid], tile.filePath != nil {
            // If a video just finished loading/converting while the cursor was already inside this tile, reveal hover controls immediately
            if tile.loadingOverlay.isHidden && tile.hoverBottomBar.isHidden {
                tile.applyHoverVisual(true)
            } else {
                tile.updateScrubVisual()
            }
        }

        // Guarantee no divider line ever gets stuck visible when idle, hidden, focused, inactive, or pointer moved away
        if activeDividerDrag == nil {
            for (sid, div) in dividersById {
                let overDiv: Bool
                if focusedTileId == nil && appActive && !layoutsMenuOpen && insideWindow && !isIdleHidden && !overToolbar && !overTileControls,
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

        let topRevealZone = min(240, max(120, (H * 0.26).rounded()))
        let nearTop = insideWindow && tdPt.y <= topRevealZone
        let shouldShowToolbar: Bool
        if isFloatingGrid {
            shouldShowToolbar = !overlaysSuppressed && (
                overToolbar || loadedCount == 0 || hudPinned || !globalPlaying ||
                (insideWindow && !isIdleHidden)
            )
        } else {
            shouldShowToolbar = !overlaysSuppressed && (
                layoutsMenuOpen || loadedCount == 0 || hudPinned || !globalPlaying ||
                (appActive && (
                    overToolbar ||
                    (nearTop && !isIdleHidden)
                ))
            )
        }
        if shouldShowToolbar != toolbarVisible {
            setToolbarVisible(shouldShowToolbar)
        }

        // Hide cursor at the exact same moment as the progress bar & hover controls
        let shouldHideCursor = isIdleHidden && !awaitingCursorMoveAfterFullScreenSwitch && !overAnyControl && !layoutsMenuOpen && insideWindow && appActive && !toolbarVisible
        setCursorHidden(shouldHideCursor)

        if let toastHost, !toastHost.isHidden, now > toastExpireTime, activeDividerDrag == nil {
            toastHost.isHidden = true
        }
        syncUpdateBannerVisibility()
        updateUITimerState()
    }

    // MARK: - MosaicCanvasDelegate

    func canvasMouseMoved() {
        if manualHideActive || awaitingCursorMoveAfterFullScreenSwitch {
            refreshHoverState()
        } else {
            wakeHUD()
        }
    }

    func canvasMouseEntered() {
        if manualHideActive || awaitingCursorMoveAfterFullScreenSwitch {
            refreshHoverState()
        } else {
            wakeHUD()
        }
    }

    func canvasMouseExited() {
        refreshHoverState()
    }

    func canvasReceivedDroppedPaths(_ paths: [String]) {
        distributeVideosFromUI(paths, targetTileId: nil)
    }

    // MARK: - VideoTileDelegate

    var totalTileCount: Int { cachedLeafIds.count }

    var loadedTileCount: Int {
        var count = 0
        for id in cachedLeafIds {
            if tilesById[id]?.filePath != nil { count += 1 }
        }
        return count
    }

    var hasLoadedMedia: Bool {
        for id in cachedLeafIds {
            if tilesById[id]?.filePath != nil { return true }
        }
        return false
    }

    var loadedTiles: [VideoTileController] {
        cachedLeafIds.compactMap { id in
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
        if let fid = focusedTileId, tilesById[fid] != nil {
            return fid
        }
        let orderedLeaves = cachedLeafIds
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

    func tileDidSelect(_ tileId: String) {
        selectedTileId = tileId
        if layoutsMenuOpen { closeLayoutsMenu() }
    }
    func tileDidRequestFilePicker(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); openFilePicker(forTileId: tileId, foldersOnly: false) }
    func tileDidClickPlayPause(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); toggleTilePlayPause(tileId) }
    func tileDidClickMute(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); toggleTileMute(tileId) }
    func tileDidClickSolo(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); soloTileAudio(tileId) }
    func tileDidZoom(_ tileId: String, delta: CGFloat) { closeLayoutsMenu(); wakeHUD(); zoomTile(tileId, delta: delta) }
    func tileDidPinchZoom(_ tileId: String, factor: CGFloat) { pinchZoomTile(tileId, factor: factor) }
    func tileDidResetZoomOnly(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); resetTileZoomOnly(tileId) }
    func tileDidResetPan(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); resetTilePan(tileId) }
    func tileDidToggleFit(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); toggleTileFitMode(tileId) }
    func tileDidSplit(_ tileId: String, direction: SplitDirection) { closeLayoutsMenu(); wakeHUD(); _ = splitTile(tileId, direction: direction) }
    func tileDidToggleFocus(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); toggleFocusTile(tileId) }
    func tileDidRequestClose(_ tileId: String) { closeLayoutsMenu(); wakeHUD(); removeOrClearTile(tileId) }
    func tileDidRequestCancelConversion(_ tileId: String) {
        closeLayoutsMenu()
        cancelPendingShuffle()
        bumpTileLoadEpoch(tileId)
        if focusedTileId == tileId {
            exitFocusMode(announce: false)
        }
        if let tile = tilesById[tileId] {
            tile.unloadVideo()
            tile.updateControlsUI()
            updateToolbarHUD()
            showToast("Conversion Cancelled")
        }
    }
    func tileDidDoubleClick(_ tileId: String) { closeLayoutsMenu(); toggleTilePlayPause(tileId) }
    func tileDidSwap(_ sourceId: String, with targetId: String) { closeLayoutsMenu(); swapTiles(sourceId, targetId) }
    func tileDidReceiveDroppedPaths(_ paths: [String], on tileId: String) { closeLayoutsMenu(); distributeVideosFromUI(paths, targetTileId: tileId) }
    func tileDidSingleClickToHide(atTopDown point: CGPoint) {
        if layoutsMenuOpen {
            closeLayoutsMenu()
            return
        }
        hideAllOverlaysImmediately(atTopDown: point)
    }
    func tileDidBeginPan(_ tileId: String) { panningTileId = tileId; manualHideActive = false; setCursorHidden(false); updateUITimerState() }
    func tileDidEndPan(_ tileId: String) { if panningTileId == tileId { panningTileId = nil }; updateUITimerState() }
    func tileDidWakeHUD() { wakeHUD() }
    func tileDidUpdateScrubState() { refreshHoverState() }
    func tileDidUpdateToolbar() { updateToolbarHUD() }
    func tileDidShowToast(_ message: String) { showToast(message) }
    func tileDidFailToLoad(_ tileId: String) {
        if focusedTileId == tileId {
            exitFocusMode(announce: false)
        }
    }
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

        if !tile.loadingOverlay.isHidden {
            add("Cancel Conversion", tag: "\(tileId)|clear")
            add("Remove Tile", tag: "\(tileId)|close", enabled: totalTileCount > 1)
            NSMenu.popUpContextMenu(menu, with: event, for: tile.view)
            return
        }

        if isFloatingGrid {
            add("Exit Floating Grid", tag: "\(tileId)|exitFloatingGrid")
            let layoutSubItem = NSMenuItem(title: "Switch Grid Layout", action: nil, keyEquivalent: "")
            let layoutSub = NSMenu(title: "Switch Grid Layout")
            for preset in layoutOrderModel.orderedPresets {
                let pi = NSMenuItem(title: preset.menuTitle, action: #selector(contextSelectPreset(_:)), keyEquivalent: "")
                pi.target = self
                pi.representedObject = preset.rawValue
                pi.image = preset.makeMenuIconImage()
                if activePreset == preset { pi.state = .on }
                layoutSub.addItem(pi)
            }
            layoutSubItem.submenu = layoutSub
            menu.addItem(layoutSubItem)
            menu.addItem(.separator())
        }

        add(tile.filePath != nil ? (tile.isImage ? "Replace Photo…" : "Replace Video…") : "Choose Video or Photo…", tag: "\(tileId)|pick")

        if tile.filePath != nil {
            let isFocusedThis = (focusedTileId == tileId)
            add(isFocusedThis ? "Exit Focus (S)" : (tile.isImage ? "Focus Photo (S)" : "Focus Video (S)"), tag: "\(tileId)|focus")
            if !tile.isImage {
                let isPlayingThis = globalPlaying && !tile.individuallyPaused
                add(isPlayingThis ? "Pause This Video" : "Play This Video", tag: "\(tileId)|playpause")
                add("Restart This Video", tag: "\(tileId)|restart")
                menu.addItem(.separator())

                add(tile.muted ? "Unmute Audio" : "Mute Audio", tag: "\(tileId)|mute")
                add("Solo Audio (Mute Others)", tag: "\(tileId)|solo")
            }
            menu.addItem(.separator())

            let fit = tile.effectiveFitMode
            add("Fill Tile (Crop to Edge)", tag: "\(tileId)|setfit|fill", checked: fit == .fill)
            add(tile.isImage ? "Fit Whole Photo (No Crop)" : "Fit Whole Video (No Crop)", tag: "\(tileId)|setfit|fit", checked: fit == .fit)
            menu.addItem(.separator())

            let isZoomed = abs(tile.zoom - 1.0) > 0.01
            let isPanned = abs(tile.panX) > 0.5 || abs(tile.panY) > 0.5
            add("Zoom In (⌘+)", tag: "\(tileId)|zoomIn")
            add("Zoom Out (⌘-)", tag: "\(tileId)|zoomOut")
            add("Reset Zoom to 100% (⌘0)", tag: "\(tileId)|resetZoomOnly", enabled: isZoomed)
            add(tile.isImage ? "Center Photo (Reset Position)" : "Center Video (Reset Position)", tag: "\(tileId)|resetPan", enabled: isPanned)
            add("Reset Zoom & Position", tag: "\(tileId)|resetZoom", enabled: isZoomed || isPanned)

            if !tile.isImage {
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
            add(tile.isImage ? "Clear Photo" : "Clear Video", tag: "\(tileId)|clear")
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
        case "focus":            toggleFocusTile(tileId)
        case "pick":             openFilePicker(forTileId: tileId, foldersOnly: false)
        case "playpause":     toggleTilePlayPause(tileId)
        case "restart":
            if let t = tilesById[tileId] {
                playbackEpoch &+= 1
                tilePlaybackEpochs[tileId, default: 0] &+= 1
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
            cancelPendingShuffle()
            bumpTileLoadEpoch(tileId)
            if focusedTileId == tileId {
                exitFocusMode(announce: false)
            }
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
        var w = max(860.0, sf.w.rounded())
        var h = max(420.0, sf.h.rounded())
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

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
        isFullScreen = false
        pendingEnterFloatingGridAfterExitFullScreen = false
        layoutAll()
        updateToolbarHUD()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        isFullScreen = false
        awaitingCursorMoveAfterFullScreenSwitch = false
        layoutAll()
        updateToolbarHUD()
        captureCurrentWindowFrame()
        if pendingEnterFloatingGridAfterExitFullScreen {
            pendingEnterFloatingGridAfterExitFullScreen = false
            enterFloatingGrid(animate: !isSmokeTest)
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
        pendingEnterFloatingGridAfterExitFullScreen = false
        layoutAll()
        updateToolbarHUD()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        appDelegate?.workspaceDidBecomeActive(self)
        if isFullScreen {
            armFullScreenSwipeQuietMode()
        } else {
            updateUITimerState()
        }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        appDelegate?.workspaceDidBecomeActive(self)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        appDelegate?.refreshDisplaySleepAssertion()
        updateUITimerState()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        appDelegate?.refreshDisplaySleepAssertion()
        updateUITimerState()
    }

    func windowDidResignKey(_ notification: Notification) {
        setCursorHidden(false)
        manualHideActive = false
        cancelActiveInteractions()
        if isFullScreen {
            armFullScreenSwipeQuietMode()
        } else if !isFloatingGrid {
            if let prev = hoveredTileId {
                hoveredTileId = nil
                tilesById[prev]?.applyHoverVisual(false)
            }
            if let prevDiv = hoveredDividerId {
                hoveredDividerId = nil
                dividersById[prevDiv]?.updateAppearance(hovered: false, dragging: false)
            }
            refreshHoverState(forceAppActive: false)
        } else {
            updateUITimerState()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, let main = mainWindow, closing !== main {
            return
        }
        if let appDelegate {
            appDelegate.workspaceDidClose(self)
        } else {
            cleanupResources(saveWindowPrefs: true)
            if !isSmokeTest { NSApp.terminate(nil) }
        }
    }

    // MARK: - Cleanup

    func cleanupResources(saveWindowPrefs: Bool = true) {
        guard !cleanedUp else { return }
        cleanedUp = true
        cancelPendingImports(bumpEpoch: true)
        cancelActiveInteractions()
        setCursorHidden(false)
        closeLayoutsMenu()
        if saveWindowPrefs {
            saveWindowFramePrefs()
        } else {
            windowFrameSaveWorkItem?.cancel()
            windowFrameSaveWorkItem = nil
        }
        uiTimer?.invalidate()
        uiTimer = nil
        uiTimerInterval = 0
        if let activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver)
            self.activeSpaceObserver = nil
        }
        for tile in tilesById.values {
            tile.unloadVideo()
        }
        tilesById.removeAll()
        dividersById.removeAll()
        mainWindow?.delegate = nil
        mainWindow?.keyHandler = nil
        canvasView?.delegate = nil
        toolbarHost = nil
        layoutsMenuHost = nil
        toastHost = nil
        updateBannerHost = nil
        canvasView = nil
        mainWindow = nil
    }
}
