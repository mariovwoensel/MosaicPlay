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
    var rootNode: LayoutNode?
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
    struct SavedOtherWindowFocusState {
        weak var workspace: MosaicWorkspaceController?
        let wasGlobalPlaying: Bool
        let focusedTileWasPaused: Bool?
    }
    var focusedTileId: String? = nil
    var savedFocusStates: [String: SavedFocusTileState] = [:]
    var savedFocusGlobalPlaying: Bool = true
    var focusGlobalFitChanged: Bool = false
    var savedOtherWindowsForFocus: [SavedOtherWindowFocusState] = []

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
    var activeSpaceObserver: NSObjectProtocol?
    var cleanedUp: Bool = false
    var isSmokeTest: Bool = false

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
        self.isSmokeTest = isSmokeTest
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
            if keyCode == 53 {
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
            let orderedLeaves = BSPTree.collectLeaves(rootNode)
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
    }

    func closeLayoutsMenu() {
        guard layoutsMenuOpen || (layoutsMenuHost?.isHidden == false) else { return }
        layoutsMenuOpen = false
        toolbarHUD.isLayoutsMenuOpen = false
        layoutsMenuHost?.isHidden = true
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
        showToast("Floating Grid • Drag to move • P to expand", duration: 2.6)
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
        guard let tid = tileId ?? activeTileId(),
              let tile = tilesById[tid],
              tile.filePath != nil else {
            return
        }
        enterFocusMode(tileId: tid)
    }

    func enterFocusMode(tileId: String) {
        guard let target = tilesById[tileId], target.filePath != nil else { return }
        cancelPendingShuffle()
        cancelActiveInteractions()
        closeLayoutsMenu()

        if focusedTileId != nil {
            exitFocusMode(announce: false)
        }

        savedFocusGlobalPlaying = globalPlaying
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
        savedOtherWindowsForFocus.removeAll()
        if let others = appDelegate?.workspaces.filter({ $0 !== self }) {
            for other in others {
                let otherFocusPaused = other.focusedTileId.flatMap { other.tilesById[$0]?.individuallyPaused }
                savedOtherWindowsForFocus.append(SavedOtherWindowFocusState(
                    workspace: other,
                    wasGlobalPlaying: other.globalPlaying,
                    focusedTileWasPaused: otherFocusPaused
                ))
                other.applyGlobalPlaybackState(playing: false)
            }
        }

        layoutAll()
        target.updateVideoFrame()
        target.updateControlsUI()
        updateToolbarHUD()
        refreshHoverState()

        showToast("Focus Activated")
    }

    func exitFocusMode(announce: Bool = false) {
        guard let prevFocusedId = focusedTileId else { return }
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

        if announce {
            showToast("Returned to Grid")
        }
    }

    func restoreOtherWindowsPausedByFocus() {
        guard !savedOtherWindowsForFocus.isEmpty else { return }
        let saved = savedOtherWindowsForFocus
        savedOtherWindowsForFocus.removeAll()

        let anotherWindowStillFocused = (appDelegate?.workspaces ?? []).contains {
            $0 !== self && $0.focusedTileId != nil
        }
        guard !anotherWindowStillFocused else { return }

        for entry in saved {
            guard let other = entry.workspace, !other.cleanedUp else { continue }
            if let wasFocusPaused = entry.focusedTileWasPaused {
                if !wasFocusPaused && entry.wasGlobalPlaying {
                    other.applyGlobalPlaybackState(playing: true, preserveIndividualPauses: true)
                }
            } else if entry.wasGlobalPlaying {
                other.applyGlobalPlaybackState(playing: true, preserveIndividualPauses: true)
            }
        }
    }

    // MARK: - Core Actions

    func activeTileId() -> String? {
        if let f = focusedTileId, tilesById[f] != nil { return f }
        if let h = hoveredTileId, tilesById[h] != nil { return h }
        if let s = selectedTileId, tilesById[s] != nil { return s }
        return BSPTree.collectLeaves(rootNode).first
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
        if let appDelegate {
            appDelegate.toggleGlobalPlayPauseAcrossWindows(originatingWorkspace: self)
            return
        }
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
        let existingLoaded = loadedTiles
        let allExistingMuted = !existingLoaded.isEmpty && existingLoaded.allSatisfy { $0.muted }
        let shouldStayPaused = (playbackEpoch != capturedPlaybackEpoch && !globalPlaying)

        let leaves = BSPTree.collectLeaves(rootNode)
        let shuffled = playablePool.shuffled()
        let count = min(leaves.count, shuffled.count)
        for i in 0..<count {
            let lid = leaves[i]
            if let tile = tilesById[lid] {
                let startPaused = shouldStartTilePaused(lid, capturedTilePlaybackEpochs: capturedTilePlaybackEpochs)
                bumpTileLoadEpoch(lid)
                tile.loadMedia(
                    path: shuffled[i],
                    muted: allExistingMuted ? true : (i > 0),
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

        let existingLoaded = loadedTiles
        let allExistingMuted: Bool
        let hadAnyUnmuted: Bool
        if focusedTileId != nil {
            allExistingMuted = !existingLoaded.isEmpty && existingLoaded.allSatisfy { savedFocusStates[$0.id]?.muted ?? $0.muted }
            hadAnyUnmuted = existingLoaded.contains { !(savedFocusStates[$0.id]?.muted ?? $0.muted) }
        } else {
            allExistingMuted = !existingLoaded.isEmpty && existingLoaded.allSatisfy { $0.muted }
            hadAnyUnmuted = existingLoaded.contains { !$0.muted }
        }
        let shouldStayPaused = (playbackEpoch != capturedPlaybackEpoch && !globalPlaying)

        if paths.count == 1, let tid = targetTileId, let tile = tilesById[tid] {
            let keepMuted = tile.filePath != nil ? tile.muted : allExistingMuted
            let startPaused = shouldStartTilePaused(tid, capturedTilePlaybackEpochs: capturedTilePlaybackEpochs)
            bumpTileLoadEpoch(tid)
            tile.loadMedia(path: paths[0], muted: keepMuted, startPaused: startPaused)
            if focusedTileId == tid {
                tile.fitMode = .fit
                tile.updateVideoFrame()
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
        for i in 0..<loadCount {
            let sid = slots[i]
            guard let tile = tilesById[sid] else { continue }
            let shouldMute = allExistingMuted ? true : ((paths.count > 1) ? (hadAnyUnmuted || i > 0) : false)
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
            tile.loadMedia(path: paths[i], muted: shouldMute, startPaused: startPaused)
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

    private static let openPanelSizeDefaultsKey = "NSNavPanelExpandedSizeForOpenMode"
    private static let savePanelSizeDefaultsKey = "NSNavPanelExpandedSizeForSaveMode"
    private static let savePanelExpandedStateKey = "NSNavPanelExpandedStateForSaveMode"
    private static let openPanelSeededDefaultsKey = "MosaicPlayDidSeedDefaultOpenPanelSize"
    private static let savePanelSeededDefaultsKey = "MosaicPlayDidSeedDefaultSavePanelSize"

    private func seedDefaultFilePanelSizeIfNeeded(isSave: Bool, defaults: UserDefaults = .standard) -> NSRect? {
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
            keepDisplayAwake: appDelegate?.keepDisplayAwakeEnabled ?? DisplaySleepManager.isKeepAwakeEnabled(defaults: defaults)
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

    @discardableResult
    func applyImportedGrid(_ doc: MosaicPlayGridDocument, hasFFmpegOverride: Bool? = nil) throws -> GridImportOutcome {
        let built = try doc.layout.toLayoutNode()
        let newRoot = built.root
        let savedIdByNewLeafId = built.savedIdByNewLeafId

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

        let newLeaves = BSPTree.collectLeaves(newRoot)
        for id in newLeaves {
            _ = createTile(id)
        }
        syncDividersWithTree()
        layoutAll()

        let tileStateById = Dictionary(uniqueKeysWithValues: doc.tiles.map { ($0.id, $0) })
        let fm = FileManager.default
        let hasFFmpeg = hasFFmpegOverride ?? (FFmpegTranscoder.locateFFmpeg() != nil)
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
            guard fm.fileExists(atPath: path), MediaFiles.isSupportedMediaPath(path) else {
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
                .filter { fm.fileExists(atPath: $0) && MediaFiles.isSupportedMediaPath($0) }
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
            if let wins = doc.windows, wins.count > 1, let appDelegate {
                let res = try appDelegate.applyImportedMultiWindowGrid(doc, primaryWorkspace: self)
                if !res.pendingByWorkspace.isEmpty {
                    presentOpenGridFFmpegAlert(pendingByWorkspace: res.pendingByWorkspace, missingCount: res.missingPaths.count)
                } else if !res.missingPaths.isEmpty {
                    let n = res.missingPaths.count
                    showToast("Opened \(res.windowCount) Windows • \(n) file\(n == 1 ? "" : "s") not found", duration: 3.4)
                } else {
                    showToast("Opened \(res.windowCount) Windows")
                }
            } else {
                let outcome = try applyImportedGrid(doc)
                if !outcome.ffmpegPendingTiles.isEmpty {
                    presentOpenGridFFmpegAlert(
                        pendingByWorkspace: [(self, outcome.ffmpegPendingTiles)],
                        missingCount: outcome.missingPaths.count
                    )
                } else if !outcome.missingPaths.isEmpty {
                    let n = outcome.missingPaths.count
                    showToast("Opened Grid • \(n) file\(n == 1 ? "" : "s") not found", duration: 3.4)
                } else {
                    showToast("Opened Grid")
                }
            }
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
        guard isFullScreen, !loadedTiles.isEmpty, !layoutsMenuOpen, !modalOpen else { return }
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
        } else if awaitingCursorMoveAfterFullScreenSwitch {
            if !isFullScreen || loadedTiles.isEmpty || layoutsMenuOpen || modalOpen {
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

        let loadedCount = loadedTiles.count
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
            if tile.loadingOverlay.isHidden && (tile.hoverTopBar.isHidden || tile.hoverBottomBar.isHidden) {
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

        let nearTop = insideWindow && tdPt.y <= 92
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
                    (nearTop && !isIdleHidden) ||
                    (insideWindow && idleElapsed < AppConstants.autoHideDelay && tdPt.y <= 116)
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
        if let fid = focusedTileId, tilesById[fid] != nil {
            return fid
        }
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
    func tileDidBeginPan(_ tileId: String) { panningTileId = tileId; manualHideActive = false; setCursorHidden(false) }
    func tileDidEndPan(_ tileId: String) { if panningTileId == tileId { panningTileId = nil } }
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

    func windowDidBecomeKey(_ notification: Notification) {
        appDelegate?.workspaceDidBecomeActive(self)
        if isFullScreen {
            armFullScreenSwipeQuietMode()
        }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        appDelegate?.workspaceDidBecomeActive(self)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        appDelegate?.refreshDisplaySleepAssertion()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        appDelegate?.refreshDisplaySleepAssertion()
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

    // MARK: - Automated Smoke Test & Snapshot Exporter

    func runSmokeTest(appDelegate delegate: MosaicAppDelegate, videoPaths: [String], snapshotDir: String? = nil) -> Int32 {
        isSmokeTest = true
        delegate.isSmokeTest = true
        NSApp.setActivationPolicy(.prohibited)
        delegate.buildMainMenu()
        buildMainWindow()
        delegate.workspaces = [self]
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
        var skipped: [String] = []

        // 1. Default layout is 2 Columns (leftmost), 15 total presets (6 top bar + 9 dropdown)
        checks["default_layout_is_2col"] = (activePreset == .twoCol && BSPTree.collectLeaves(rootNode).count == 2)
        checks["layout_2col_is_leftmost_preset"] = (LayoutPreset.defaultOrder.first == .twoCol)
        checks["preset_count_is_15"] = (LayoutPreset.allCases.count == 15)
        checks["topbar_has_6_presets_and_menu_has_9"] = (
            toolbarHUD.topBarPresets == [.twoCol, .threeCol, .fourCol, .onePlusTwo, .onePlusFour, .twoByTwo] &&
            toolbarHUD.menuPresets == [.onePlusTwoStacked, .twoRows, .centerStage, .cinemaThree, .centerCockpit, .threeByTwo, .fourByTwo, .threeByThree, .sixByTwo]
        )

        // 2. Menu Bar checks: Hide Others (⌥⌘H), New Window (⌘N), Window menu, About MosaicPlay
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

        let fileSubmenu = NSApp.mainMenu?.item(withTitle: "File")?.submenu
        let newWinItem = fileSubmenu?.item(withTitle: "New Window")
        checks["menu_file_has_new_window_cmd_n"] = (
            newWinItem != nil &&
            newWinItem?.keyEquivalent == "n" &&
            newWinItem?.keyEquivalentModifierMask == [.command]
        )
        checks["menu_has_window_menu"] = (NSApp.mainMenu?.item(withTitle: "Window")?.submenu != nil && NSApp.windowsMenu != nil)

        // 2b. Sparkle 2 Updater configuration (manual-only + Ed25519 key + GitHub Releases feed)
        delegate.setupUpdater(start: false)
        var updaterStarted = false
        if let updater = delegate.updaterController?.updater {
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

        // 3. About MosaicPlay & Customize Layouts SwiftUI windows + Sparkle LICENSE bundled
        delegate.showAboutWindow()
        checks["about_window_created"] = (delegate.aboutWindow != nil && delegate.aboutWindow?.title == "About MosaicPlay")
        let expectedBundleVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? AppConstants.fallbackVersion
        checks["about_window_matches_bundle_version"] = (AppConstants.appVersion == expectedBundleVersion && !AppConstants.appVersion.isEmpty)
        if let resPath = Bundle.main.resourcePath,
           Bundle.main.bundleIdentifier == AppConstants.bundleIdentifier {
            let licensePath = (resPath as NSString).appendingPathComponent("Sparkle-LICENSE.txt")
            checks["sparkle_license_bundled"] = FileManager.default.fileExists(atPath: licensePath)
        } else {
            skipped.append("sparkle_license_bundled")
        }

        delegate.showCustomizeLayoutsWindow()
        checks["customize_layouts_window_created"] = (delegate.customizeLayoutsWindow != nil && delegate.customizeLayoutsWindow?.title == "Customize Layouts")
        if let snapDir = snapshotDir, let custContent = delegate.customizeLayoutsWindow?.contentView {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            saveViewSnapshot(custContent, to: "\(snapDir)/customize_layouts_swiftui.png")
        }

        // Test App Icon picker (Option 1 + Option 3, 5 icons, safe in smoke test without touching bundle)
        let all5IconsLoaded = AppIconOption.allCases.count == 5 &&
            AppIconOption.allCases.allSatisfy { $0.loadImage() != nil }
        checks["app_icon_all_5_resources_loaded"] = all5IconsLoaded
        checks["app_icon_menu_item_present"] = (appSubmenu?.item(withTitle: "App Icon…") != nil)
        delegate.showAppIconWindow()
        checks["app_icon_picker_window_created"] = (delegate.appIconWindow != nil && delegate.appIconWindow?.title == "App Icon")
        if let snapDir = snapshotDir, let iconContent = delegate.appIconWindow?.contentView {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            saveViewSnapshot(iconContent, to: "\(snapDir)/app_icon_picker_swiftui.png")
        }
        delegate.appIconModel.select(.oceanSky)
        let switchedToOcean = (delegate.appIconModel.selectedIcon == .oceanSky)
        delegate.appIconModel.resetToDefault()
        checks["app_icon_switch_and_reset_works"] = (switchedToOcean && delegate.appIconModel.selectedIcon == .graphiteBlue)
        delegate.appIconWindow?.close()
        // Test live layout reordering syncs top bar + Layout menu and Reset restores default order
        delegate.layoutOrderModel.move(preset: .centerStage, to: .twoCol)
        let reorderedOk = (
            toolbarHUD.topBarPresets.first == .centerStage &&
            NSApp.mainMenu?.item(withTitle: "Layout")?.submenu?.item(at: 0)?.title == LayoutPreset.centerStage.menuTitle
        )
        delegate.layoutOrderModel.resetToDefault()
        let resetOrderOk = (
            toolbarHUD.topBarPresets.first == .twoCol &&
            NSApp.mainMenu?.item(withTitle: "Layout")?.submenu?.item(at: 0)?.title == LayoutPreset.twoCol.menuTitle
        )
        checks["customize_layouts_reorder_and_reset_sync"] = (reorderedOk && resetOrderOk)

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

        // 3b. FFmpeg Support checks
        checks["menu_file_has_ffmpeg_support"] = (fileSubmenu?.item(withTitle: "FFmpeg Support…") != nil)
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
        // Verify sub-second file modifications at the same path produce distinct cache keys
        let subSecFile = FileManager.default.temporaryDirectory.appendingPathComponent("mp-subsec-\(UUID().uuidString).mkv")
        try? Data([1, 1, 1, 1]).write(to: subSecFile)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1740000000.1)], ofItemAtPath: subSecFile.path)
        let subKey1 = FFmpegTranscoder.cacheKey(for: subSecFile.path)
        try? Data([2, 2, 2, 2]).write(to: subSecFile)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1740000000.9)], ofItemAtPath: subSecFile.path)
        let subKey2 = FFmpegTranscoder.cacheKey(for: subSecFile.path)
        try? FileManager.default.removeItem(at: subSecFile)
        checks["ffmpeg_cache_key_distinguishes_subsecond_writes"] = (subKey1 != subKey2)
        checks["open_panel_allows_extended_formats"] = (MediaFiles.allowedOpenPanelContentTypes().count >= 10)

        // 3c. Move to Applications decision logic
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

        // 3d. expandVideoPaths survives symlink loops AND skips nested symlinks pointing outside the chosen folder
        let symRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mp-symtest-\(UUID().uuidString)")
        let outsideDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-outside-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: symRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try? Data([0, 0, 0, 0]).write(to: outsideDir.appendingPathComponent("secret.mp4"))
        try? FileManager.default.createSymbolicLink(atPath: symRoot.appendingPathComponent("loop").path, withDestinationPath: symRoot.path)
        try? FileManager.default.createSymbolicLink(atPath: symRoot.appendingPathComponent("escape").path, withDestinationPath: outsideDir.path)
        let symRes = MediaFiles.expandVideoPaths([symRoot.path])
        try? FileManager.default.removeItem(at: symRoot)
        try? FileManager.default.removeItem(at: outsideDir)
        checks["expand_video_paths_survives_symlink_loop_and_skips_nested_symlinks"] = symRes.isEmpty

        // 3e. Menu shortcuts & v13.2 updates (Focus S, Pin Toolbar T, Customize Layouts, no Reopen Last Session)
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
            fileSubmenu?.item(withTitle: "Add Photos…")?.keyEquivalent == "" &&
            fileSubmenu?.item(withTitle: "Add Folder…")?.keyEquivalent == ""
        )
        checks["floating_grid_menu_item_present"] = (viewSubmenu?.item(withTitle: "Toggle Floating Grid (P)") != nil)
        checks["focus_video_menu_item_present"] = (viewSubmenu?.item(withTitle: "Focus Active Video (S)") != nil)
        checks["pin_toolbar_menu_uses_t"] = (
            viewSubmenu?.item(withTitle: "Pin / Auto-Hide Toolbar (T)") != nil &&
            viewSubmenu?.item(withTitle: "Pin / Auto-Hide Toolbar (H)") == nil
        )
        checks["menu_layout_has_all_14_and_customize"] = (
            LayoutPreset.allCases.allSatisfy { layoutSubmenu?.item(withTitle: $0.menuTitle) != nil } &&
            layoutSubmenu?.item(withTitle: "Customize Layouts…") != nil
        )
        checks["removed_shortcuts_layout_menu"] = (
            LayoutPreset.allCases.allSatisfy { layoutSubmenu?.item(withTitle: $0.menuTitle)?.keyEquivalent == "" } &&
            layoutSubmenu?.item(withTitle: "Split Active Tile Left / Right")?.keyEquivalent == "" &&
            layoutSubmenu?.item(withTitle: "Split Active Tile Top / Bottom")?.keyEquivalent == "" &&
            layoutSubmenu?.item(withTitle: "Reset All Split Ratios")?.keyEquivalent == ""
        )
        checks["menu_layout_has_reset_to_default_layout"] = (layoutSubmenu?.item(withTitle: "Reset to Default Layout") != nil)
        checks["removed_shortcuts_view_menu"] = (
            viewSubmenu?.item(withTitle: "Reset Zoom & Position")?.keyEquivalent == "" &&
            viewSubmenu?.item(withTitle: "Toggle Fullscreen (F)")?.keyEquivalent == ""
        )

        // Verify '1', 'h', and Delete do NOT trigger removed shortcuts; 't' toggles Pin Toolbar
        if let keyOne = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18
        ) {
            handleKeyDown(keyOne)
            checks["removed_shortcut_digit_1_does_not_switch_preset"] = (activePreset == .twoCol)
        }
        if let keyH = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4
        ) {
            let pinBefore = hudPinned
            handleKeyDown(keyH)
            checks["removed_shortcut_h_does_not_pin_toolbar"] = (hudPinned == pinBefore)
        }
        if let keyT = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17
        ) {
            let pinBefore = hudPinned
            handleKeyDown(keyT)
            let toggled = (hudPinned != pinBefore)
            handleKeyDown(keyT) // restore
            checks["shortcut_t_toggles_pin_toolbar"] = (toggled && hudPinned == pinBefore)
        }
        if let keyDel = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51
        ) {
            let countBeforeDel = totalTileCount
            handleKeyDown(keyDel)
            checks["removed_shortcut_delete_does_not_remove_tile"] = (totalTileCount == countBeforeDel)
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
        if let optCmdZero = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: mainWindow.windowNumber, context: nil,
            characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 29
        ) {
            checks["removed_shortcut_opt_cmd_0_ignored"] = (handleCommandKeyEquivalent(optCmdZero) == false)
        }

        // 4. Multi-window support: 2nd window matches maximized or custom size, stays independent, closes cleanly
        let mainVF = mainVisibleScreenRect()
        let secondMaxWS = delegate.openNewWindow(withPaths: [], activate: false)
        secondMaxWS.applyPreset(.twoByTwo, announce: false)
        let maxNewWinMatches = (
            delegate.workspaces.count == 2 &&
            activePreset == .twoCol &&
            secondMaxWS.activePreset == .twoByTwo &&
            abs((secondMaxWS.mainWindow?.frame.width ?? 0) - mainVF.w) <= 2 &&
            abs((secondMaxWS.mainWindow?.frame.height ?? 0) - mainVF.h) <= 2
        )
        delegate.workspaceDidClose(secondMaxWS)

        // Resize main window to custom size and confirm New Window matches that chosen custom size
        let savedBeforeCustomTest = mainWindow.frame
        mainWindow.setFrame(NSRect(x: mainVF.x + 60, y: mainVF.y + 60, width: 960, height: 640), display: false)
        let secondCustomWS = delegate.openNewWindow(withPaths: [], activate: false)
        let customNewWinMatches = (
            abs((secondCustomWS.mainWindow?.frame.width ?? 0) - 960) <= 2 &&
            abs((secondCustomWS.mainWindow?.frame.height ?? 0) - 640) <= 2
        )
        delegate.workspaceDidClose(secondCustomWS)
        mainWindow.setFrame(savedBeforeCustomTest, display: false)
        checks["multi_window_independent_and_clean_close"] = (maxNewWinMatches && delegate.workspaces.count == 1 && activePreset == .twoCol)
        checks["new_window_matches_maximized_and_custom_size"] = (maxNewWinMatches && customNewWinMatches)

        // 4b. Minimum window (860×420) keeps full toolbar unclipped (both default and Dynamic Wireframe extra) and dropdown clear
        let beforeMinFrame = mainWindow.frame
        mainWindow.setFrame(NSRect(origin: .zero, size: mainWindow.minSize), display: false)
        setToolbarVisible(true)
        layoutAll()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        layoutAll()
        let defaultUnclipped = (
            toolbarHost != nil &&
            toolbarHost!.frame.width >= ceil(toolbarHost!.fittingSize.width)
        )
        applyPreset(.centerStage, announce: false)
        layoutAll()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        layoutAll()
        let extraUnclipped = (
            toolbarHost != nil &&
            toolbarHost!.frame.width >= ceil(toolbarHost!.fittingSize.width)
        )
        openLayoutsMenu()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        let minWinOk = (
            toolbarHost != nil &&
            layoutsMenuHost != nil &&
            canvasView.bounds.contains(toolbarHost!.frame) &&
            !layoutsMenuHost!.frame.intersects(toolbarHost!.frame)
        )
        closeLayoutsMenu()
        applyPreset(.twoCol, announce: false)
        mainWindow.setFrame(beforeMinFrame, display: false)
        layoutAll()
        checks["min_window_toolbar_inside_canvas_and_no_dropdown_overlap"] = minWinOk
        checks["min_window_toolbar_unclipped_default_and_extra"] = (defaultUnclipped && extraUnclipped)

        // 5. Window initial frame logic (maximized vs custom remembered)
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

        // 6. Seamless zero 1px seam across screen widths (3 Columns & 3×3 Grid)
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

        // 7. Toolbar SwiftUI 48pt bar (6 layouts + Dynamic Wireframe button) + toast 10pt below top bar
        mainWindow.setFrame(NSRect(x: 0, y: 0, width: 1440, height: 900), display: false)
        layoutAll()
        let tbW = toolbarHost?.frame.width ?? 0
        let tbH = toolbarHost?.frame.height ?? 0
        checks["swiftui_toolbar_48pt_and_clean_width"] = (tbH == 48 && tbW >= 540 && tbW <= 760)

        showToast("Toast Spacing Check")
        if let tbFrame = toolbarHost?.frame, let toastFrame = toastHost?.frame {
            let toastGap = tbFrame.minY - toastFrame.maxY
            checks["toast_positioned_10pt_below_top_bar"] = (abs(toastGap - 10) <= 1)
        } else {
            checks["toast_positioned_10pt_below_top_bar"] = false
        }

        // Test Dynamic Wireframe dropdown open + picking an extra layout (Center Stage) activates dynamic wireframe!
        openLayoutsMenu()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let ddOpened = (layoutsMenuOpen && layoutsMenuHost?.isHidden == false)
        applyPreset(.centerStage, announce: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layoutAll()
        let dynamicExtraActive = (toolbarHUD.activeExtraPreset == .centerStage && !layoutsMenuOpen)
        if let snapDir = snapshotDir {
            setToolbarVisible(true)
            openLayoutsMenu()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if let tb = toolbarHost { saveViewSnapshot(tb, to: "\(snapDir)/toolbar_dynamic_extra.png") }
            if let dd = layoutsMenuHost { saveViewSnapshot(dd, to: "\(snapDir)/layouts_dropdown_swiftui.png") }
            closeLayoutsMenu()
        }
        checks["layouts_dropdown_and_dynamic_wireframe_active"] = (ddOpened && dynamicExtraActive)

        // Return to 3 Columns to load all 3 test clips cleanly
        applyPreset(.threeCol, announce: false)

        // 8. Load videos & verify AVFoundation + metadata + player layer
        if !videoPaths.isEmpty {
            distributeVideos(videoPaths, targetTileId: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        }

        let leaves = BSPTree.collectLeaves(rootNode)
        let firstTile = leaves.first.flatMap { tilesById[$0] }
        if videoPaths.isEmpty {
            skipped.append(contentsOf: [
                "videos_loaded_into_tiles",
                "player_layer_attached",
                "avfoundation_async_duration_valid"
            ])
        } else {
            checks["videos_loaded_into_tiles"] = (loadedTiles.count == min(videoPaths.count, AppConstants.maxTiles))
            checks["player_layer_attached"] = (firstTile?.playerLayer != nil)
        }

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

        // 9. Tile layout: 48pt full-width bars, 10px gap, Replace Video swap icon, Focus button, always-visible Replace Video on small tiles
        if let tile = firstTile, tile.filePath != nil {
            tile.applyHoverVisual(true)
            let pillGap = tile.hoverTopBar.frame.minY - tile.hoverBottomBar.frame.maxY
            checks["hover_pill_10px_above_progress_bar"] = (abs(pillGap - 10) <= 1)
            checks["tile_bottom_bars_both_48pt_full_width"] = (
                abs(tile.hoverTopBar.frame.height - 48) <= 1 &&
                abs(tile.hoverBottomBar.frame.height - 56) <= 1 &&
                abs(tile.hoverTopBar.frame.width - tile.hoverBottomBar.frame.width) <= 1 &&
                abs(tile.hoverTopBar.frame.minX - tile.hoverBottomBar.frame.minX) <= 1
            )
            checks["replace_video_uses_swap_square_symbol"] = (VideoTileController.replaceVideoSymbol == "arrow.left.arrow.right.square")
            checks["tile_has_focus_button_visible"] = (!tile.btnFocus.isHidden)
            let visibleSeps = tile.hoverPillSeps.filter { !$0.isHidden }.count
            checks["hover_pill_grouped_with_separators"] = (visibleSeps >= 3)

            // Verify Replace Video stays visible on 360pt small tiles (1 Big + 2x2 Grid) AND ultra-narrow 140pt tiles!
            let origFrame = tile.view.frame
            tile.layoutSubviews(width: 360, height: 450)
            let smallTileAllVisible = (!tile.btnPick.isHidden && !tile.btnFocus.isHidden && !tile.btnSolo.isHidden && !tile.btnClose.isHidden)
            if let snapDir = snapshotDir {
                tile.view.frame = NSRect(x: 0, y: 0, width: 360, height: 450)
                tile.applyHoverVisual(true)
                saveViewSnapshot(tile.view, to: "\(snapDir)/tile_small_replace_visible.png")
            }
            tile.layoutSubviews(width: 140, height: 300)
            let tinyTileReplaceVisible = (!tile.btnPick.isHidden && !tile.btnMute.isHidden && !tile.btnClose.isHidden)
            tile.view.frame = origFrame
            tile.layoutSubviews(width: origFrame.width, height: origFrame.height)
            checks["replace_video_visible_on_small_and_tiny_tiles"] = (smallTileAllVisible && tinyTileReplaceVisible)

            // 9b. Hover controls appear immediately when video loads under cursor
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

            // 10. Zoom in, Zoom out, AND Reset Zoom button NEVER turns blue!
            let tintDefault = tile.btnResetZoom.contentTintColor
            checks["reset_zoom_btn_neutral_at_100pct"] = isNeutralNotBlue(tintDefault)

            zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
            let tintZoomedIn = tile.btnResetZoom.contentTintColor
            checks["zoom_in_to_140pct"] = (abs(tile.zoom - 1.4) < 0.02)
            checks["reset_zoom_btn_NOT_blue_when_zoomed_in"] = isNeutralNotBlue(tintZoomedIn)
            checks["zoom_in_btn_highlights_cyan"] = ((tile.btnZoomIn.contentTintColor?.usingColorSpace(.sRGB)?.blueComponent ?? 0) > 0.9)

            // Snapshot zoomed tile + default toolbar + About window
            if let snapDir = snapshotDir {
                applyPreset(.twoCol, announce: false)
                setToolbarVisible(true)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if let tb = toolbarHost { saveViewSnapshot(tb, to: "\(snapDir)/toolbar_swiftui.png") }
                applyPreset(.threeCol, announce: false)
                tile.applyHoverVisual(true)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                saveViewSnapshot(tile.view, to: "\(snapDir)/tile_hovered_zoomed.png")
                if let aboutContent = delegate.aboutWindow?.contentView { saveViewSnapshot(aboutContent, to: "\(snapDir)/about_swiftui.png") }
            }

            zoomTile(tile.id, delta: -AppConstants.zoomStep * 3) // 80%
            let tintZoomedOut = tile.btnResetZoom.contentTintColor
            checks["zoom_out_to_80pct"] = (abs(tile.zoom - 0.8) < 0.02)
            checks["reset_zoom_btn_NOT_blue_when_zoomed_out"] = isNeutralNotBlue(tintZoomedOut)

            // ⌘0 resets zoom to 100% without resetting custom splits
            if let root = rootNode, root.kind == .split {
                root.ratio = 0.45
            }
            if let cmdZero = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                windowNumber: mainWindow.windowNumber, context: nil,
                characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 29
            ) {
                _ = mainWindow.performKeyEquivalent(with: cmdZero)
                checks["cmd_0_resets_zoomed_out_to_100pct"] = (abs(tile.zoom - 1.0) < 0.01)
                checks["cmd_0_preserves_custom_splits"] = (abs((rootNode?.ratio ?? 0) - 0.45) < 0.01)

                zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
                hideAllOverlaysImmediately(atTopDown: CGPoint(x: 200, y: 200))
                _ = mainWindow.performKeyEquivalent(with: cmdZero)
                checks["cmd_0_resets_zoomed_in_to_100pct_even_when_hidden"] = (abs(tile.zoom - 1.0) < 0.01)
            }
            if let root = rootNode, root.kind == .split {
                root.ratio = root.defaultRatio
                layoutAll()
            }

            // 11. Polished panning: strict overflow clamping (no black-bar drift) + trackpad two-finger swipe + resetPan
            tile.videoAspect = 9.0 / 16.0
            tile.zoom = 1.0
            tile.panX = 50
            tile.panY = 50
            tile.updateVideoFrame()
            // In 3 Columns (480x900), 9:16 video at 100% fills height (900) and overflows width (506.25 -> maxPanX ~ 13.1), so panY MUST clamp strictly to 0!
            checks["pan_strict_overflow_clamping_blocks_uncropped_axis"] = (abs(tile.panY) < 0.01 && tile.panX > 0 && tile.panX <= 20)

            // Zoom to 140% so BOTH X and Y overflow, then test trackpad swipe with directional stabilization!
            zoomTile(tile.id, delta: AppConstants.zoomStep * 2) // 140%
            resetTilePan(tile.id)
            tile.view.applyTrackpadScroll(deltaX: 2, deltaY: 30, phase: .began, momentumPhase: [], shiftHeld: false)
            tile.view.applyTrackpadScroll(deltaX: 3, deltaY: 25, phase: .changed, momentumPhase: [], shiftHeld: false)
            tile.view.applyTrackpadScroll(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: .ended, shiftHeld: false)
            let verticalSwipeClean = (abs(tile.panX) < 0.1 && tile.panY > 40)

            resetTilePan(tile.id)
            tile.view.applyTrackpadScroll(deltaX: 25, deltaY: 2, phase: .began, momentumPhase: [], shiftHeld: false)
            tile.view.applyTrackpadScroll(deltaX: 25, deltaY: 3, phase: .changed, momentumPhase: [], shiftHeld: false)
            tile.view.applyTrackpadScroll(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: .ended, shiftHeld: false)
            let horizontalSwipeClean = (tile.panX > 40 && abs(tile.panY) < 0.1)
            checks["trackpad_swipe_pans_with_axis_stabilization"] = (verticalSwipeClean && horizontalSwipeClean)

            let savedPanX = tile.panX
            resetTilePan(tile.id)
            checks["reset_pan_centers_video"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1 && abs(savedPanX) > 10)
            checks["reset_pan_preserves_zoom"] = (abs(tile.zoom - 1.4) < 0.02)

            tile.panX = 24; tile.panY = 18; tile.updateVideoFrame()
            toggleTileFitMode(tile.id)
            checks["tile_fit_toggle_resets_pan_to_center"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1)

            tile.panX = 24; tile.panY = 18; tile.updateVideoFrame()
            toggleGlobalFitMode()
            checks["global_fit_toggle_resets_pan_to_center"] = (abs(tile.panX) < 0.1 && abs(tile.panY) < 0.1)
            toggleGlobalFitMode() // restore fill
            resetTileZoomOnly(tile.id)

            // 12. Single-click instant hide + cursor lockstep
            hideAllOverlaysImmediately(atTopDown: CGPoint(x: 200, y: 200))
            checks["single_click_hides_toolbar_controls_and_cursor"] = (
                !toolbarVisible && tile.hoverTopBar.isHidden && tile.hoverBottomBar.isHidden && cursorHidden
            )

            // 13. Hovering on tile controls NEVER hides even after idle elapsed > 2.2s
            manualHideActive = false
            hoveredTileId = tile.id
            tile.applyHoverVisual(true)
            let tileRect = layoutLeafRects[tile.id]!
            let pillCenterLocal = CGPoint(x: tile.hoverTopBar.frame.midX, y: tile.hoverTopBar.frame.midY)
            let winPtOverPill = NSPoint(x: tileRect.x + pillCenterLocal.x, y: (canvasView.bounds.height - (tileRect.y + tileRect.h)) + pillCenterLocal.y)
            lastMousePt = CGPoint(x: winPtOverPill.x, y: canvasView.bounds.height - winPtOverPill.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0
            refreshHoverState(overrideWindowMousePt: winPtOverPill, forceAppActive: true)
            checks["controls_never_hide_when_cursor_on_them"] = (!tile.hoverTopBar.isHidden && !cursorHidden)

            // 14. Idle on bare video area hides progress bar + controls + cursor together
            let bareWinPt = NSPoint(x: tileRect.x + tileRect.w * 0.5, y: canvasView.bounds.height - (tileRect.y + tileRect.h * 0.35))
            lastMousePt = CGPoint(x: bareWinPt.x, y: canvasView.bounds.height - bareWinPt.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0
            refreshHoverState(overrideWindowMousePt: bareWinPt, forceAppActive: true)
            checks["idle_hides_controls_and_cursor_together"] = (tile.hoverBottomBar.isHidden && tile.hoverTopBar.isHidden && cursorHidden)

            // 15. Magnetic divider snap to video aspect width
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

        // 16. Double-click ALWAYS pauses/plays even on a smaller tile in an asymmetric layout (never moves to largest!)
        applyPreset(.onePlusFour, announce: false)
        let onePlusFourLeaves = BSPTree.collectLeaves(rootNode)
        if videoPaths.count < 2 {
            skipped.append("double_click_always_pauses_never_moves_to_largest")
        } else if onePlusFourLeaves.count >= 2,
           let smallId = onePlusFourLeaves.first(where: { $0 != findLargestTileId() && tilesById[$0]?.filePath != nil }),
           let smallTile = tilesById[smallId] {
            globalPlaying = true
            smallTile.individuallyPaused = false
            let bigBefore = findLargestTileId()
            tileDidDoubleClick(smallId)
            let pausedNotMoved = (smallTile.individuallyPaused == true && findLargestTileId() == bigBefore)
            tileDidDoubleClick(smallId) // resume
            checks["double_click_always_pauses_never_moves_to_largest"] = (pausedNotMoved && smallTile.individuallyPaused == false)
        } else {
            checks["double_click_always_pauses_never_moves_to_largest"] = false
        }

        // 16b. Single-press Play after pausing every loaded tile individually
        if videoPaths.count >= 2 {
            applyPreset(.twoCol, announce: false)
            for t in loadedTiles {
                t.individuallyPaused = false
            }
            globalPlaying = true
            updateAllPlayback()
            for t in loadedTiles { toggleTilePlayPause(t.id) }
            let pausedBefore = !toolbarHUD.isPlaying
            toggleGlobalPlayPause()
            let resumedInOnePress = (toolbarHUD.isPlaying && globalPlaying && loadedTiles.allSatisfy { !$0.individuallyPaused })

            // Pausing only ONE tile, then Pause All -> Play All must resume ALL tiles (including the individually paused one)
            if let firstTile = loadedTiles.first {
                toggleTilePlayPause(firstTile.id)
                toggleGlobalPlayPause() // Paused All
                toggleGlobalPlayPause() // Playing All
            }
            let playAllClearsSingleTilePause = (toolbarHUD.isPlaying && globalPlaying && loadedTiles.allSatisfy { !$0.individuallyPaused })
            checks["single_press_play_after_individual_pauses"] = (pausedBefore && resumedInOnePress && playAllClearsSingleTilePause)
            applyPreset(.onePlusFour, announce: false)
        } else {
            skipped.append("single_press_play_after_individual_pauses")
        }

        // 17. Focus Video (S): expands focused tile, pauses & mutes others, unmutes focused, Esc does NOT exit,
        //     speed/shuffle never wake hidden videos, and S restores exact state
        let focusLeaves = BSPTree.collectLeaves(rootNode)
        if videoPaths.count < 2 {
            skipped.append(contentsOf: [
                "focus_video_s_toggle_audio_pause_restore_and_no_esc",
                "focus_shuffle_and_speed_never_play_hidden_tile"
            ])
        } else if focusLeaves.count >= 2,
           let targetId = focusLeaves.first(where: { tilesById[$0]?.filePath != nil }),
           let otherId = focusLeaves.first(where: { $0 != targetId && tilesById[$0]?.filePath != nil }),
           let targetTile = tilesById[targetId],
           let otherTile = tilesById[otherId] {
            globalPlaying = true
            targetTile.muted = true; targetTile.player?.isMuted = true; targetTile.individuallyPaused = false
            otherTile.muted = false; otherTile.player?.isMuted = false; otherTile.individuallyPaused = false
            hoveredTileId = targetId

            if let keyS = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: mainWindow.windowNumber, context: nil,
                characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1
            ) {
                handleKeyDown(keyS)
                let enteredFocusOk = (
                    focusedTileId == targetId &&
                    targetTile.view.frame.width == canvasView.bounds.width &&
                    targetTile.view.frame.height == canvasView.bounds.height &&
                    targetTile.muted == false &&
                    targetTile.individuallyPaused == false &&
                    otherTile.view.isHidden == true &&
                    otherTile.muted == true &&
                    otherTile.individuallyPaused == true
                )

                // Speed step while focused must NEVER unpause hidden tile
                stepGlobalRate(1)
                let speedKeptHiddenPaused = (otherTile.view.isHidden && otherTile.muted && (otherTile.player?.rate ?? 0) == 0)
                stepGlobalRate(-1)

                // Esc must NOT exit Focus
                if let escEvent = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: mainWindow.windowNumber, context: nil,
                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
                ) {
                    handleKeyDown(escEvent)
                }
                let escIgnoredOk = (focusedTileId == targetId)

                // Pressing S exits Focus and restores exact pre-focus mute & playback states
                handleKeyDown(keyS)
                let exitedFocusOk = (
                    focusedTileId == nil &&
                    otherTile.view.isHidden == false &&
                    targetTile.muted == true &&
                    otherTile.muted == false &&
                    otherTile.individuallyPaused == false
                )

                // Shuffle while focused exits Focus cleanly so no hidden unmuted player exists
                enterFocusMode(tileId: targetId)
                shuffleFromPool()
                stepGlobalRate(1)
                let hiddenAfterShuffle = loadedTiles.filter { $0.view.isHidden }
                let noUnsafeHidden = !hiddenAfterShuffle.contains { ($0.player?.rate ?? 0) != 0 || $0.player?.isMuted == false }
                stepGlobalRate(-1)
                checks["focus_video_s_toggle_audio_pause_restore_and_no_esc"] = (enteredFocusOk && escIgnoredOk && exitedFocusOk)
                checks["focus_shuffle_and_speed_never_play_hidden_tile"] = (speedKeptHiddenPaused && noUnsafeHidden)
            }
        } else {
            checks["focus_video_s_toggle_audio_pause_restore_and_no_esc"] = false
            checks["focus_shuffle_and_speed_never_play_hidden_tile"] = false
        }

        // 18. Hero presets preserve videos & place hero video in hero tile, empty Center layouts place clip 1 in center,
        //     Clear All Videos also forgets shuffle pool, and repeated splits never create zero-width tiles
        if videoPaths.count >= 2 {
            // Empty Center Stage & Center + 4 Sides place clip 1 right in the big center tile
            var emptyCenterOk = true
            for preset in [LayoutPreset.centerStage, .centerCockpit] {
                clearAllVideos()
                applyPreset(preset, announce: false)
                distributeVideos(videoPaths, targetTileId: nil)
                if let heroId = findLargestTileId(),
                   let heroPath = tilesById[heroId]?.filePath {
                    if URL(fileURLWithPath: heroPath).lastPathComponent != URL(fileURLWithPath: videoPaths[0]).lastPathComponent {
                        emptyCenterOk = false
                    }
                } else {
                    emptyCenterOk = false
                }
            }
            checks["empty_center_hero_layouts_place_first_clip_in_center"] = emptyCenterOk

            // Clear All Videos clears both tiles AND videoPool
            clearAllVideos()
            checks["clear_all_videos_clears_shuffle_pool"] = (loadedTiles.isEmpty && videoPool.isEmpty && !toolbarHUD.hasPool)

            // Reload for preset preservation checks
            applyPreset(.threeCol, announce: false)
            distributeVideos(videoPaths, targetTileId: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))

            let countBefore = loadedTiles.count
            let firstLoadedId = BSPTree.collectLeaves(rootNode).first { tilesById[$0]?.filePath != nil }
            applyPreset(.onePlusFour, announce: false)
            checks["preset_1plus4_has_5_tiles_and_preserves_videos"] = (totalTileCount == 5 && loadedTiles.count == countBefore)
            if let firstLoadedId {
                checks["preset_1plus4_places_first_video_in_big_left_tile"] = (findLargestTileId() == firstLoadedId)
                applyPreset(.centerStage, announce: false)
                checks["preset_center_stage_places_first_video_in_center_hero"] = (findLargestTileId() == firstLoadedId)
                applyPreset(.cinemaThree, announce: false)
                checks["preset_cinema_three_places_first_video_in_top_hero"] = (findLargestTileId() == firstLoadedId)
                applyPreset(.centerCockpit, announce: false)
                checks["preset_center_cockpit_places_first_video_in_center_hero"] = (findLargestTileId() == firstLoadedId)
            }
        } else {
            skipped.append(contentsOf: [
                "empty_center_hero_layouts_place_first_clip_in_center",
                "clear_all_videos_clears_shuffle_pool",
                "preset_1plus4_places_first_video_in_big_left_tile",
                "preset_center_stage_places_first_video_in_center_hero",
                "preset_cinema_three_places_first_video_in_top_hero",
                "preset_center_cockpit_places_first_video_in_center_hero"
            ])
        }

        // Repeated horizontal splits enforce minimum pixel size (never produce zero-width tiles)
        applyPreset(.twoCol, announce: false)
        layoutAll()
        if let splitStartId = BSPTree.collectLeaves(rootNode).first {
            for _ in 0..<12 { _ = splitTile(splitStartId, direction: .horizontal) }
            let zeroSized = layoutLeafRects.values.filter { $0.w <= 0 || $0.h <= 0 }.count
            checks["repeated_splits_enforce_min_tile_size_no_zero_width"] = (zeroSized == 0)
        }

        var all14Ok = true
        for preset in LayoutPreset.allCases {
            applyPreset(preset, announce: false)
            if totalTileCount != preset.tileCount {
                all14Ok = false
                break
            }
        }
        checks["all_14_presets_build_exact_tile_counts"] = all14Ok

        // Close down to 1 single tile and verify Reset to Default Layout restores 2 Columns
        while BSPTree.collectLeaves(rootNode).count > 1 {
            if let lastId = BSPTree.collectLeaves(rootNode).last {
                removeOrClearTile(lastId)
            }
        }
        let downToOne = (totalTileCount == 1)
        resetToDefaultLayout()
        checks["reset_to_default_layout_restores_2col_from_1_tile"] = (downToOne && activePreset == .twoCol && totalTileCount == 2)

        if let id0 = BSPTree.collectLeaves(rootNode).first {
            let newT = splitTile(id0, direction: .vertical)
            checks["split_tile_increases_count"] = (newT != nil && totalTileCount == 3)
            if let nid = newT?.id {
                removeOrClearTile(nid)
                checks["remove_tile_restores_count"] = (totalTileCount == 2)
            }
        }

        // 19. Move video to empty tile vs Swap two videos via swapTiles (used by ⌘-drag)
        applyPreset(.threeCol, announce: false)
        let moveLeaves = BSPTree.collectLeaves(rootNode)
        if moveLeaves.count == 3,
           let srcTile = tilesById[moveLeaves[0]],
           let emptyTile = tilesById[moveLeaves[2]] {
            if !videoPaths.isEmpty { srcTile.loadVideo(path: videoPaths[0], muted: true) }
            emptyTile.unloadVideo()
            swapTiles(moveLeaves[0], moveLeaves[2])
            let movedToastOk = toastHUD.message == "Moved video"
            if videoPaths.count >= 2, let otherT = tilesById[moveLeaves[1]] {
                otherT.loadVideo(path: videoPaths[1], muted: true)
                swapTiles(moveLeaves[0], moveLeaves[1])
                checks["cmd_drag_move_to_empty_and_swap_occupied"] = (movedToastOk && toastHUD.message == "Swapped tiles")
            } else {
                checks["cmd_drag_move_to_empty_and_swap_occupied"] = movedToastOk
            }
        }

        // 20. Deterministic half-open hitTest on seamless tile boundary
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

        // 21. Muted-wall bug fix (vampjon): adding or shuffling videos while all videos are muted keeps new videos muted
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

        // 22. Floating Grid (Whole-Grid Always-on-Top PiP)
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

        // Switching all 14 layouts works inside Floating Grid
        var fgLayoutsOk = true
        for preset in LayoutPreset.allCases {
            applyPreset(preset, announce: false)
            if !isFloatingGrid || totalTileCount != preset.tileCount {
                fgLayoutsOk = false
                break
            }
        }
        applyPreset(.twoCol, announce: false)
        checks["floating_grid_switches_all_14_layouts"] = fgLayoutsOk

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
                mainWindow.minSize == NSSize(width: 860, height: 420) &&
                abs(mainWindow.frame.width - normalFrameBefore.width) <= 2 &&
                abs(mainWindow.frame.height - normalFrameBefore.height) <= 2 &&
                toastHost?.isHidden == true
            )
        }

        // 22b. Nested divider drags never collapse any leaf to 0 width even at 800×420
        mainWindow.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        applyPreset(.twoCol, announce: false)
        layoutAll()
        if let firstSplitLeaf = BSPTree.collectLeaves(rootNode).first {
            for _ in 0..<2 { _ = splitTile(firstSplitLeaf, direction: .horizontal) }
            for node in BSPTree.collectSplits(rootNode).reversed() {
                if let info = layoutDividerRects[node.id] {
                    let pt = canvasView.convert(NSPoint(x: info.parentRect.x, y: canvasView.bounds.midY), to: nil)
                    if let dragEvt = NSEvent.mouseEvent(
                        with: .leftMouseDragged, location: pt, modifierFlags: [], timestamp: 0,
                        windowNumber: mainWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                    ) {
                        dividerDidBeginDrag(node.id)
                        dividerDidDrag(node.id, event: dragEvt)
                        dividerDidEndDrag(node.id)
                    }
                }
            }
            var lr800: [String: TopDownRect] = [:]
            var dr800: [String: DividerLayoutInfo] = [:]
            BSPTree.computeLayout(node: rootNode, rect: TopDownRect(x: 0, y: 0, w: 800, h: 420), gapPx: gapPx, leafRects: &lr800, dividerRects: &dr800)
            checks["nested_divider_drags_never_collapse_leaf_width"] = (!lr800.isEmpty && lr800.values.allSatisfy { $0.w > 0 && $0.h > 0 })
        } else {
            checks["nested_divider_drags_never_collapse_leaf_width"] = false
        }

        // 22c. Small Floating Grid full of occupied tiles never displaces an occupied tile when adding another clip
        if let sampleClip = videoPaths.first {
            let extraDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-fgfull-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
            let fiveClips = (1...5).map { extraDir.appendingPathComponent("clip\($0).mp4").path }
            for path in fiveClips {
                try? FileManager.default.copyItem(atPath: sampleClip, toPath: path)
            }
            clearAllVideos()
            applyPreset(.twoByTwo, announce: false)
            enterFloatingGrid(animate: false)
            mainWindow.setFrame(NSRect(x: 0, y: 0, width: 240, height: 150), display: false)
            layoutAll()
            distributeVideos(Array(fiveClips.prefix(4)), targetTileId: nil)
            let occupiedBefore = Set(loadedTiles.compactMap(\.filePath))
            distributeVideos([fiveClips[4]], targetTileId: nil)
            let occupiedAfter = Set(loadedTiles.compactMap(\.filePath))
            checks["tiny_floating_grid_add_preserves_occupied_tiles"] = (
                occupiedBefore.count == 4 &&
                occupiedBefore == occupiedAfter &&
                totalTileCount == 4 &&
                videoPool.contains(fiveClips[4])
            )
            exitFloatingGrid(animate: false)
            clearAllVideos()
            try? FileManager.default.removeItem(at: extraDir)
        } else {
            skipped.append("tiny_floating_grid_add_preserves_occupied_tiles")
        }

        // 22d. Background folder scan respects Clear All, newer tile drop, and completes normally when uncancelled
        if let sampleClip = videoPaths.first {
            let scanDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-scan-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
            let lateClip = scanDir.appendingPathComponent("late.mp4").path
            try? FileManager.default.copyItem(atPath: sampleClip, toPath: lateClip)
            for i in 0..<400 {
                FileManager.default.createFile(atPath: scanDir.appendingPathComponent("pad-\(i).txt").path, contents: nil)
            }
            applyPreset(.twoCol, announce: false)
            clearAllVideos()

            // Clear All cancels pending scan
            isSmokeTest = false
            distributeVideosFromUI([scanDir.path], targetTileId: nil)
            isSmokeTest = true
            clearAllVideos()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let clearCancelledScan = (loadedTiles.isEmpty && videoPool.isEmpty)

            // Newer direct drop on same tile supersedes pending folder scan
            var latestDropWon = false
            if let tid = BSPTree.collectLeaves(rootNode).first, let tile = tilesById[tid] {
                let winnerPath = videoPaths.last ?? sampleClip
                isSmokeTest = false
                distributeVideosFromUI([scanDir.path], targetTileId: tid)
                isSmokeTest = true
                distributeVideosFromUI([winnerPath], targetTileId: tid)
                RunLoop.main.run(until: Date().addingTimeInterval(0.35))
                latestDropWon = (tile.filePath == URL(fileURLWithPath: winnerPath).standardizedFileURL.path)
            }

            // Uncancelled normal folder scan loads cleanly
            clearAllVideos()
            isSmokeTest = false
            distributeVideosFromUI([scanDir.path], targetTileId: nil)
            isSmokeTest = true
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let normalScanLoaded = (loadedTiles.count == 1 && videoPool.count == 1)

            clearAllVideos()
            try? FileManager.default.removeItem(at: scanDir)
            checks["background_folder_scan_cancelled_by_clear_and_superseded_by_newer_drop"] = (clearCancelledScan && latestDropWon && normalScanLoaded)

            // 22d-2. Pause pressed during background folder scan keeps existing and incoming clips paused
            let pauseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-pause-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: pauseDir, withIntermediateDirectories: true)
            let incomingClip = pauseDir.appendingPathComponent("incoming.mp4").path
            try? FileManager.default.copyItem(atPath: sampleClip, toPath: incomingClip)
            for i in 0..<400 {
                FileManager.default.createFile(atPath: pauseDir.appendingPathComponent("skip-\(i).txt").path, contents: nil)
            }
            applyPreset(.twoCol, announce: false)
            clearAllVideos()
            if let tid = BSPTree.collectLeaves(rootNode).first, let tile = tilesById[tid] {
                distributeVideos([sampleClip], targetTileId: tid)
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                isSmokeTest = false
                distributeVideosFromUI([pauseDir.path], targetTileId: nil)
                isSmokeTest = true
                toggleGlobalPlayPause()
                let pausedImmediately = (!globalPlaying && (tile.player?.rate ?? -1) == 0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.45))
                let stayedPaused = (!globalPlaying && loadedTiles.count == 2 && loadedTiles.allSatisfy { ($0.player?.rate ?? -1) == 0 })
                checks["pause_during_folder_scan_stays_paused"] = (pausedImmediately && stayedPaused)
            } else {
                checks["pause_during_folder_scan_stays_paused"] = false
            }
            clearAllVideos()
            try? FileManager.default.removeItem(at: pauseDir)

            // 22d-3. Async shuffle (>40 clips) never overrides newer drop or Pause All
            let shuffleDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-shuf-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: shuffleDir, withIntermediateDirectories: true)
            let pool41 = (1...41).map { shuffleDir.appendingPathComponent("s-\($0).mp4").path }
            for path in pool41 {
                try? FileManager.default.copyItem(atPath: sampleClip, toPath: path)
            }
            let outsideWinner = videoPaths.last ?? sampleClip
            applyPreset(.twoCol, announce: false)
            if let tid = BSPTree.collectLeaves(rootNode).first, let tile = tilesById[tid] {
                // Replacement after 41-clip shuffle wins
                clearAllVideos()
                distributeVideos([pool41[0]], targetTileId: tid)
                addToVideoPool(pool41)
                isSmokeTest = false
                shuffleFromPool()
                isSmokeTest = true
                distributeVideosFromUI([outsideWinner], targetTileId: tid)
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                let replaceWon41 = (tile.filePath == URL(fileURLWithPath: outsideWinner).standardizedFileURL.path)

                // Pause after 41-clip shuffle stays paused
                clearAllVideos()
                distributeVideos([pool41[0]], targetTileId: tid)
                addToVideoPool(pool41)
                isSmokeTest = false
                shuffleFromPool()
                isSmokeTest = true
                toggleGlobalPlayPause()
                let pausedRightAway = !globalPlaying
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                let pauseStayed41 = (pausedRightAway && !globalPlaying && (tile.player?.rate ?? -1) == 0)

                checks["async_shuffle_41_respects_newer_replacement_and_pause"] = (replaceWon41 && pauseStayed41)
            } else {
                checks["async_shuffle_41_respects_newer_replacement_and_pause"] = false
            }

            // 22d-4. Full grid with 2,000-entry pool or duplicate reports accurate toast without claiming addition
            clearAllVideos()
            applyPreset(.twoByTwo, announce: false)
            enterFloatingGrid(animate: false)
            mainWindow.setFrame(NSRect(x: 0, y: 0, width: 240, height: 150), display: false)
            layoutAll()
            distributeVideos(Array(pool41.prefix(4)), targetTileId: nil)
            // Duplicate in full grid
            distributeVideosFromUI([pool41[0]], targetTileId: nil)
            let dupToastHonest = !toastHUD.message.lowercased().contains("added")
            // 2,000-entry capped pool in full grid
            let synthetic2000 = (1...2000).map { "/tmp/mosaicplay-cap-\($0).mp4" }
            addToVideoPool(synthetic2000)
            distributeVideosFromUI([outsideWinner], targetTileId: nil)
            let capToastHonest = (!videoPool.contains(outsideWinner) && !toastHUD.message.lowercased().contains("added"))
            checks["full_grid_capped_or_duplicate_pool_toast_accurate"] = (dupToastHonest && capToastHonest)
            exitFloatingGrid(animate: false)
            clearAllVideos()

            // 22d-4b. Targeted folder drop after 17-file bulk selection wins (tile reservation), per-tile Pause survives 41-clip shuffle & Focus import, and partial load at 2,000 cap does not promise shuffle rest
            let targetDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-target-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let chosenClip = targetDir.appendingPathComponent("chosen.mp4").path
            try? FileManager.default.copyItem(atPath: sampleClip, toPath: chosenClip)
            for i in 0..<400 {
                FileManager.default.createFile(atPath: targetDir.appendingPathComponent("pad-\(i).txt").path, contents: nil)
            }
            applyPreset(.twoByTwo, announce: false)
            enterFloatingGrid(animate: false)
            mainWindow.setFrame(NSRect(x: 0, y: 0, width: 240, height: 150), display: false)
            layoutAll()
            if let tid = BSPTree.collectLeaves(rootNode).first, let tile = tilesById[tid] {
                // 17-file bulk selection followed by targeted folder drop onto tid
                clearAllVideos()
                isSmokeTest = false
                distributeVideosFromUI(Array(pool41.prefix(17)), targetTileId: nil)
                distributeVideosFromUI([targetDir.path], targetTileId: tid)
                isSmokeTest = true
                RunLoop.main.run(until: Date().addingTimeInterval(0.55))
                let targetedAfterBulkOk = (tile.filePath == URL(fileURLWithPath: chosenClip).standardizedFileURL.path && videoPool.contains(chosenClip) && videoPool.count == 18)

                // Pause single tile after 41-clip shuffle stays paused
                clearAllVideos()
                distributeVideos(Array(pool41.prefix(4)), targetTileId: nil)
                addToVideoPool(pool41)
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                isSmokeTest = false
                shuffleFromPool()
                isSmokeTest = true
                toggleTilePlayPause(tid)
                let tilePausedPre = (tile.individuallyPaused && (tile.player?.rate ?? -1) == 0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.45))
                let singleTilePauseStayed = (tilePausedPre && tile.individuallyPaused && (tile.player?.rate ?? -1) == 0)

                // Pause focused tile during targeted folder import stays paused
                clearAllVideos()
                distributeVideos([pool41[0]], targetTileId: tid)
                toggleFocusTile(tid)
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                isSmokeTest = false
                distributeVideosFromUI([targetDir.path], targetTileId: tid)
                isSmokeTest = true
                toggleGlobalPlayPause()
                let focusPausedPre = (tile.individuallyPaused && (tile.player?.rate ?? -1) == 0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.55))
                let focusPauseStayed = (focusPausedPre && focusedTileId == tid && tile.filePath == URL(fileURLWithPath: chosenClip).standardizedFileURL.path && (tile.player?.rate ?? -1) == 0)

                // Partial load with 1 empty slot and 2,000-entry pool never claims "shuffle rest"
                clearAllVideos()
                distributeVideos(Array(pool41.prefix(3)), targetTileId: nil)
                addToVideoPool((1...2000).map { "/tmp/mosaicplay-partialcap-\($0).mp4" })
                let extraA = targetDir.appendingPathComponent("extraA.mp4").path
                let extraB = targetDir.appendingPathComponent("extraB.mp4").path
                try? FileManager.default.copyItem(atPath: sampleClip, toPath: extraA)
                try? FileManager.default.copyItem(atPath: sampleClip, toPath: extraB)
                distributeVideosFromUI([extraA, extraB], targetTileId: nil)
                let partialCapHonest = (!videoPool.contains(extraB) && !toastHUD.message.lowercased().contains("shuffle rest"))

                checks["targeted_folder_wins_over_bulk_17_selection"] = targetedAfterBulkOk
                checks["per_tile_pause_survives_41_shuffle_and_focus_import"] = (singleTilePauseStayed && focusPauseStayed)
                checks["partial_load_at_2000_cap_toast_honest"] = partialCapHonest
            } else {
                checks["targeted_folder_wins_over_bulk_17_selection"] = false
                checks["per_tile_pause_survives_41_shuffle_and_focus_import"] = false
                checks["partial_load_at_2000_cap_toast_honest"] = false
            }
            exitFloatingGrid(animate: false)
            clearAllVideos()
            try? FileManager.default.removeItem(at: targetDir)
            try? FileManager.default.removeItem(at: shuffleDir)
        } else {
            skipped.append(contentsOf: [
                "background_folder_scan_cancelled_by_clear_and_superseded_by_newer_drop",
                "pause_during_folder_scan_stays_paused",
                "async_shuffle_41_respects_newer_replacement_and_pause",
                "full_grid_capped_or_duplicate_pool_toast_accurate",
                "targeted_folder_wins_over_bulk_17_selection",
                "per_tile_pause_survives_41_shuffle_and_focus_import",
                "partial_load_at_2000_cap_toast_honest"
            ])
        }

        // 22d-5. FFmpeg disk-space evaluator rejects measured 0 and <200 MiB, accepts >=200 MiB and unavailable nil/nil
        let threshold = FFmpegTranscoder.minFreeDiskBytes
        checks["ffmpeg_disk_space_handles_zero_boundary_and_nil"] = (
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: 0, basicBytes: 0) == false &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: 0, basicBytes: nil) == false &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: nil, basicBytes: 0) == false &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: threshold - 1, basicBytes: nil) == false &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: threshold, basicBytes: nil) == true &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: nil, basicBytes: Int(threshold - 1)) == false &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: nil, basicBytes: Int(threshold)) == true &&
            FFmpegTranscoder.evaluateDiskSpace(importantBytes: nil, basicBytes: nil) == true
        )

        // 22d-6. Version 13.7 regressions: FFmpeg cancellation flag, stuck divider drag, Floating Grid new window size,
        //        Focus mute with nil player, Focus background import mute restore, tile unload resets rate/fit, MoveToApps bundle match
        do {
            let box = FFmpegProcessBox()
            let initialCancel = box.isCancelled
            box.cancel()
            checks["ffmpeg_process_box_tracks_cancellation"] = (!initialCancel && box.isCancelled)

            // Stuck divider drag clears cleanly on preset switch
            applyPreset(.twoCol, announce: false)
            layoutAll()
            if let splitId = dividersById.keys.first {
                dividerDidBeginDrag(splitId)
                let startedDrag = (activeDividerDrag != nil)
                applyPreset(.threeCol, announce: false)
                checks["divider_drag_cancelled_on_preset_switch"] = (startedDrag && activeDividerDrag == nil)
            } else {
                checks["divider_drag_cancelled_on_preset_switch"] = false
            }

            // New window opened while active window is in Floating Grid inherits saved normal frame (not tiny 390×265)
            mainWindow.setFrame(NSRect(x: mainVF.x + 40, y: mainVF.y + 40, width: 1020, height: 680), display: false)
            enterFloatingGrid(animate: false)
            let fromFloatingWS = delegate.openNewWindow(withPaths: [], activate: false)
            let floatingNewWinOk = (
                abs((fromFloatingWS.mainWindow?.frame.width ?? 0) - 1020) <= 2 &&
                abs((fromFloatingWS.mainWindow?.frame.height ?? 0) - 680) <= 2
            )
            delegate.workspaceDidClose(fromFloatingWS)
            exitFloatingGrid(animate: false)
            checks["new_window_from_floating_grid_restores_normal_size"] = floatingNewWinOk

            // Focus mute with nil player (simulating FFmpeg transcode) never falls through to unmute hidden tiles
            applyPreset(.twoCol, announce: false)
            clearAllVideos()
            let twoLeaves = BSPTree.collectLeaves(rootNode)
            if twoLeaves.count == 2,
               let t1 = tilesById[twoLeaves[0]],
               let t2 = tilesById[twoLeaves[1]],
               let sampleClip = videoPaths.first {
                distributeVideos([sampleClip], targetTileId: t1.id)
                distributeVideos([sampleClip], targetTileId: t2.id)
                t1.muted = true; t1.player?.isMuted = true
                t2.muted = true; t2.player?.isMuted = true
                enterFocusMode(tileId: t1.id)
                // Simulate focused tile mid-transcode (filePath != nil, player == nil)
                t1.player = nil
                toggleMuteAll()
                let focusNilPlayerMutedOnlyFocused = (t1.muted == true && t2.muted == true && (t2.player?.isMuted ?? false) == true)
                exitFocusMode(announce: false)
                checks["focus_mute_with_nil_player_never_unmutes_hidden_tile"] = focusNilPlayerMutedOnlyFocused

                // Focus background import respects pre-focus mute state on exit
                clearAllVideos()
                distributeVideos([sampleClip], targetTileId: t1.id)
                t1.muted = true; t1.player?.isMuted = true
                enterFocusMode(tileId: t1.id)
                distributeVideos([sampleClip], targetTileId: nil) // loads into empty hidden t2 while t1 is focused
                let hiddenMutedDuringFocus = (t2.filePath != nil && t2.muted == true)
                exitFocusMode(announce: false)
                let restoredMutedAfterFocus = (t1.muted == true && t2.muted == true)
                checks["focus_background_import_respects_pre_focus_mute_on_exit"] = (hiddenMutedDuringFocus && restoredMutedAfterFocus)

                // Unloading a tile resets per-tile rate and fit override
                globalRate = 1.0
                globalFitMode = .fill
                setTileRate(t1.id, rate: 2.0)
                setTileFitMode(t1.id, mode: .fit)
                t1.unloadVideo()
                checks["tile_unload_resets_rate_and_fit_override"] = (abs(t1.rate - 1.0) < 0.001 && t1.fitMode == nil)
                clearAllVideos()
            } else {
                skipped.append(contentsOf: [
                    "focus_mute_with_nil_player_never_unmutes_hidden_tile",
                    "focus_background_import_respects_pre_focus_mute_on_exit",
                    "tile_unload_resets_rate_and_fit_override"
                ])
            }

            // Move to Applications revealTargetURL prefers matching bundle identifier in Downloads
            let fakeBundle = FileManager.default.temporaryDirectory.appendingPathComponent("mp-rev-\(UUID().uuidString).app")
            let fakeContents = fakeBundle.appendingPathComponent("Contents")
            try? FileManager.default.createDirectory(at: fakeContents, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": AppConstants.bundleIdentifier]
            if let plistData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? plistData.write(to: fakeContents.appendingPathComponent("Info.plist"))
            }
            let matchedBundle = Bundle(url: fakeBundle)?.bundleIdentifier == AppConstants.bundleIdentifier
            try? FileManager.default.removeItem(at: fakeBundle)
            checks["move_to_apps_reveal_target_matches_bundle_id"] = matchedBundle

            // 22d-7. Version 13.8: Export/Import Settings (layout order + window + Finder dialog sizes) & Save/Open Grid (JSON headers + missing files + FFmpeg pending tiles)
            checks["file_menu_has_export_import_settings_and_grid"] = (
                fileSubmenu?.item(withTitle: "Export Settings…") != nil &&
                fileSubmenu?.item(withTitle: "Import Settings…") != nil &&
                fileSubmenu?.item(withTitle: "Save Grid…") != nil &&
                fileSubmenu?.item(withTitle: "Open Grid…") != nil
            )

            // Test Settings JSON round-trip including fileDialogs using an isolated UserDefaults suite
            let suiteName = "com.mosaicplay.smoke.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }
            let seededOpenRect = seedDefaultFilePanelSizeIfNeeded(isSave: false, defaults: testDefaults)
            let seededSaveRect = seedDefaultFilePanelSizeIfNeeded(isSave: true, defaults: testDefaults)
            let seededOnceOnly = (
                seededOpenRect != nil &&
                seededSaveRect != nil &&
                seedDefaultFilePanelSizeIfNeeded(isSave: false, defaults: testDefaults) == nil &&
                seedDefaultFilePanelSizeIfNeeded(isSave: true, defaults: testDefaults) == nil
            )
            checks["file_panel_default_max_size_seeds_once"] = seededOnceOnly

            testDefaults.set(NSStringFromSize(NSSize(width: 910, height: 610)), forKey: Self.openPanelSizeDefaultsKey)
            testDefaults.set(NSStringFromSize(NSSize(width: 920, height: 620)), forKey: Self.savePanelSizeDefaultsKey)
            delegate.layoutOrderModel.move(preset: .centerStage, to: .twoCol)
            mainWindow.setFrame(NSRect(x: mainVF.x + 50, y: mainVF.y + 50, width: 980, height: 620), display: false)
            lastWindowedMaximized = false
            lastWindowedFrame = SavedRect(x: Double(mainVF.x + 50), y: Double(mainVF.y + 50), w: 980, h: 620)
            let settingsDoc = exportSettingsDocument(defaults: testDefaults)
            let settingsData = try? MosaicPlayDocumentCodec.encode(settingsDoc)
            delegate.layoutOrderModel.resetToDefault()
            mainWindow.setFrame(NSRect(x: mainVF.x, y: mainVF.y, width: mainVF.w, height: mainVF.h), display: false)
            testDefaults.removeObject(forKey: Self.openPanelSizeDefaultsKey)
            testDefaults.removeObject(forKey: Self.savePanelSizeDefaultsKey)
            testDefaults.removeObject(forKey: Self.openPanelSeededDefaultsKey)
            testDefaults.removeObject(forKey: Self.savePanelSeededDefaultsKey)

            var settingsRoundTripOk = false
            var settingsWrongTypeRejected = false
            if let sData = settingsData,
               let decoded = try? MosaicPlayDocumentCodec.decodeSettings(from: sData) {
                applyImportedSettings(decoded, defaults: testDefaults)
                let restoredDialogs = readCurrentFileDialogSettings(defaults: testDefaults)
                settingsRoundTripOk = (
                    decoded.type == MosaicPlayDocumentType.settings &&
                    decoded.version == 1 &&
                    delegate.layoutOrderModel.orderedPresets.first == .centerStage &&
                    abs(mainWindow.frame.width - 980) <= 2 &&
                    abs(mainWindow.frame.height - 620) <= 2 &&
                    abs((restoredDialogs?.openSize?.w ?? 0) - 910) <= 2 &&
                    abs((restoredDialogs?.openSize?.h ?? 0) - 610) <= 2 &&
                    abs((restoredDialogs?.saveSize?.w ?? 0) - 920) <= 2 &&
                    abs((restoredDialogs?.saveSize?.h ?? 0) - 620) <= 2 &&
                    testDefaults.bool(forKey: Self.openPanelSeededDefaultsKey) == true &&
                    testDefaults.bool(forKey: Self.savePanelSeededDefaultsKey) == true
                )
                do {
                    _ = try MosaicPlayDocumentCodec.decodeGrid(from: sData)
                } catch MosaicPlayDocumentError.wrongDocumentType(let exp, let act) {
                    settingsWrongTypeRejected = (exp == MosaicPlayDocumentType.grid && act == MosaicPlayDocumentType.settings)
                } catch {}
            }
            delegate.layoutOrderModel.resetToDefault()
            checks["settings_json_export_import_roundtrip"] = settingsRoundTripOk
            checks["settings_json_rejected_by_grid_decoder"] = settingsWrongTypeRejected

            // Test Grid JSON save/open round-trip + missing file + FFmpeg pending tile tracking
            if let sampleClip = videoPaths.first {
                let dummyMKV = FileManager.default.temporaryDirectory.appendingPathComponent("mp-grid-\(UUID().uuidString).mkv")
                try? Data([0, 0, 0, 0]).write(to: dummyMKV)
                defer { try? FileManager.default.removeItem(at: dummyMKV) }

                applyPreset(.threeCol, announce: false)
                clearAllVideos()
                if let root = rootNode, root.kind == .split {
                    root.ratio = 0.38
                }
                gapPx = 2
                globalFitMode = .fit
                globalRate = 1.5
                layoutAll()
                let gLeaves = BSPTree.collectLeaves(rootNode)
                if gLeaves.count == 3, let g1 = tilesById[gLeaves[0]] {
                    distributeVideos([sampleClip], targetTileId: g1.id)
                    g1.muted = true; g1.player?.isMuted = true
                    g1.zoom = 1.6
                    g1.panX = 20
                    g1.panY = -15
                    g1.fitMode = .fill
                    g1.rate = 1.25
                    g1.updateVideoFrame()
                }
                var gridDoc = exportGridDocument()
                if gridDoc.tiles.count >= 3 {
                    gridDoc.tiles[1].filePath = "/tmp/mosaicplay-does-not-exist-\(UUID().uuidString).mp4"
                    gridDoc.tiles[2].filePath = dummyMKV.path
                }
                var gridRoundTripOk = false
                var gridWrongTypeRejected = false
                if let gData = try? MosaicPlayDocumentCodec.encode(gridDoc) {
                    do {
                        _ = try MosaicPlayDocumentCodec.decodeSettings(from: gData)
                    } catch MosaicPlayDocumentError.wrongDocumentType(let exp, let act) {
                        gridWrongTypeRejected = (exp == MosaicPlayDocumentType.settings && act == MosaicPlayDocumentType.grid)
                    } catch {}

                    clearAllVideos()
                    applyPreset(.twoCol, announce: false)
                    gapPx = 0
                    globalFitMode = .fill
                    globalRate = 1.0
                    if let decodedGrid = try? MosaicPlayDocumentCodec.decodeGrid(from: gData),
                       let outcome = try? applyImportedGrid(decodedGrid, hasFFmpegOverride: false) {
                        let restoredLeaves = BSPTree.collectLeaves(rootNode)
                        let r1 = restoredLeaves.first.flatMap { tilesById[$0] }
                        let r2 = restoredLeaves.dropFirst().first.flatMap { tilesById[$0] }
                        let r3 = restoredLeaves.dropFirst(2).first.flatMap { tilesById[$0] }
                        gridRoundTripOk = (
                            decodedGrid.type == MosaicPlayDocumentType.grid &&
                            decodedGrid.version == 1 &&
                            restoredLeaves.count == 3 &&
                            abs((rootNode?.ratio ?? 0) - 0.38) < 0.01 &&
                            gapPx == 2 &&
                            globalFitMode == .fit &&
                            abs(globalRate - 1.5) < 0.01 &&
                            outcome.loadedCount == 1 &&
                            outcome.missingPaths.count == 1 &&
                            outcome.ffmpegPendingTiles.count == 1 &&
                            outcome.ffmpegPendingTiles.first?.path == URL(fileURLWithPath: dummyMKV.path).standardizedFileURL.path &&
                            r1?.filePath == URL(fileURLWithPath: sampleClip).standardizedFileURL.path &&
                            r1?.muted == true &&
                            abs((r1?.zoom ?? 0) - 1.6) < 0.01 &&
                            r1?.fitMode == .fill &&
                            abs((r1?.rate ?? 0) - 1.25) < 0.01 &&
                            r2?.filePath == nil &&
                            r3?.filePath == nil
                        )
                    }
                }
                gapPx = 0
                globalFitMode = .fill
                globalRate = 1.0
                clearAllVideos()
                checks["grid_json_save_open_missing_and_ffmpeg_pending"] = gridRoundTripOk
                checks["grid_json_rejected_by_settings_decoder"] = gridWrongTypeRejected
            } else {
                skipped.append(contentsOf: [
                    "grid_json_save_open_missing_and_ffmpeg_pending",
                    "grid_json_rejected_by_settings_decoder"
                ])
            }

            // 22d-8. Version 13.9 checks: proportional layout icons, natural sort, launch update XML parser,
            //        static photos + selective Clear menus, Focus Fit default + "Focus Activated", smooth 0:00 scrub snap,
            //        larger 56 pt progress bar, and multi-window Grid JSON save/open
            let r1p4 = LayoutPreset.onePlusFour.iconRects(inWidth: 26, height: 16, gap: 2)
            let r4c = LayoutPreset.fourCol.iconRects(inWidth: 26, height: 16, gap: 2)
            let r6x2 = LayoutPreset.sixByTwo.iconRects(inWidth: 26, height: 16, gap: 2)
            checks["layout_icons_proportional_equal_subtiles"] = (
                r1p4.count == 5 &&
                abs(r1p4[1].width - r1p4[2].width) < 0.01 &&
                abs(r1p4[3].width - r1p4[4].width) < 0.01 &&
                abs(r1p4[1].height - r1p4[3].height) < 0.01 &&
                r4c.count == 4 &&
                r4c.allSatisfy { abs($0.width - r4c[0].width) < 0.01 } &&
                r6x2.count == 12 &&
                r6x2.allSatisfy { abs($0.width - r6x2[0].width) < 0.01 && abs($0.height - 7.0) < 0.01 }
            )

            let naturalSorted = MediaFiles.sortPathsNaturally(["/tmp/Video 10.mp4", "/tmp/Video 2.mp4", "/tmp/Video 1.mp4"])
            checks["open_panel_natural_finder_sort"] = (naturalSorted == ["/tmp/Video 1.mp4", "/tmp/Video 2.mp4", "/tmp/Video 10.mp4"])

            let sampleXML = "<rss><channel><item><sparkle:shortVersionString>13.10</sparkle:shortVersionString></item></channel></rss>"
            checks["launch_update_checker_parses_and_compares_versions"] = (
                LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: sampleXML) == "13.10" &&
                LaunchUpdateChecker.isNewerVersion("13.10", than: "13.9") &&
                LaunchUpdateChecker.isNewerVersion("13.9", than: "13.8-exp") &&
                !LaunchUpdateChecker.isNewerVersion("13.8", than: "13.8") &&
                !LaunchUpdateChecker.isNewerVersion("13.7", than: "13.8")
            )

            checks["file_and_playback_menus_have_13_9_items"] = (
                fileSubmenu?.item(withTitle: "Add Photos…") != nil &&
                fileSubmenu?.item(withTitle: "Add Folder…") != nil &&
                fileSubmenu?.item(withTitle: "Clear All Photos") != nil &&
                fileSubmenu?.item(withTitle: "Clear All Media") != nil &&
                appSubmenu?.item(withTitle: "Check for Updates on Launch") != nil &&
                NSApp.mainMenu?.item(withTitle: "Playback")?.submenu?.item(withTitle: "Slideshow") == nil
            )

            // Static photo tile + selective Clear All Videos / Photos / Media + Focus Fit default + Multi-Window Grid
            let testPhoto1 = FileManager.default.temporaryDirectory.appendingPathComponent("mp-photo-1-\(UUID().uuidString).png")
            let testPhoto2 = FileManager.default.temporaryDirectory.appendingPathComponent("mp-photo-2-\(UUID().uuidString).png")
            let testPhoto3 = FileManager.default.temporaryDirectory.appendingPathComponent("mp-photo-3-\(UUID().uuidString).png")
            func writeTestPNG(to url: URL, r: UInt8, g: UInt8, b: UInt8) {
                guard let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 96,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ) else { return }
                let color = NSColor(calibratedRed: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                color.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 96)).fill()
                NSGraphicsContext.restoreGraphicsState()
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: url)
                }
            }
            writeTestPNG(to: testPhoto1, r: 40, g: 130, b: 220)
            writeTestPNG(to: testPhoto2, r: 220, g: 90, b: 130)
            writeTestPNG(to: testPhoto3, r: 60, g: 190, b: 120)
            defer {
                try? FileManager.default.removeItem(at: testPhoto1)
                try? FileManager.default.removeItem(at: testPhoto2)
                try? FileManager.default.removeItem(at: testPhoto3)
            }

            applyPreset(.twoCol, announce: false)
            clearAllMedia()
            let pLeaves = BSPTree.collectLeaves(rootNode)
            if pLeaves.count == 2, let pt1 = tilesById[pLeaves[0]], let pt2 = tilesById[pLeaves[1]] {
                distributeVideos([testPhoto1.path], targetTileId: pt1.id)
                let deadline = Date().addingTimeInterval(1.5)
                while pt1.imageLayer == nil && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                pt1.applyHoverVisual(true)
                let photoTileOk = (
                    pt1.isImage &&
                    pt1.imageLayer != nil &&
                    pt1.btnMute.isHidden &&
                    pt1.btnTilePlay.isHidden &&
                    abs(pt1.hoverBottomBar.frame.height - 36) <= 1
                )
                if let snapDir = snapshotDir {
                    saveViewSnapshot(pt1.view, to: "\(snapDir)/tile_photo_hovered.png")
                }
                checks["static_photo_tile_loads_with_clean_hover_bar"] = photoTileOk

                // Focus defaults to Fit Whole Video + toast "Focus Activated" + restores previous Fill & pan
                globalFitMode = .fill
                pt1.fitMode = nil
                pt1.zoom = 1.4
                pt1.panX = 15
                pt1.panY = -10
                enterFocusMode(tileId: pt1.id)
                let focusFitOk = (pt1.effectiveFitMode == .fit && toastHUD.message == "Focus Activated")
                exitFocusMode(announce: false)
                let focusRestoredOk = (pt1.fitMode == nil && pt1.effectiveFitMode == .fill)
                checks["focus_mode_defaults_to_fit_and_restores_and_short_toast"] = (focusFitOk && focusRestoredOk)

                // Photo -> Video replacement immediately restores full 56pt progress bar and controls
                if let sampleClip = videoPaths.first {
                    distributeVideos([sampleClip], targetTileId: pt1.id)
                    pt1.applyHoverVisual(true)
                    let restoredAfterPhoto = (
                        !pt1.isImage &&
                        !pt1.btnTilePlay.isHidden &&
                        !pt1.scrubTrackLayer.isHidden &&
                        abs(pt1.hoverBottomBar.frame.height - 56) <= 1
                    )
                    checks["photo_replaced_by_video_restores_56pt_progress_bar"] = restoredAfterPhoto

                    // Restore pt1 to photo for selective clear test
                    distributeVideos([testPhoto1.path], targetTileId: pt1.id)
                    distributeVideos([sampleClip], targetTileId: pt2.id)
                    let leftEdgeSnapZero = (pt2.computeScrubSeconds(atBarX: 16, duration: 120) == 0.0 &&
                                            pt2.computeScrubSeconds(atBarX: 2, duration: 120) == 0.0)
                    checks["scrub_left_edge_snaps_to_exact_zero"] = leftEdgeSnapZero

                    clearAllVideos()
                    let clearedOnlyVideos = (pt1.filePath != nil && pt1.isImage && pt2.filePath == nil)
                    distributeVideos([sampleClip], targetTileId: pt2.id)
                    clearAllPhotos()
                    let clearedOnlyPhotos = (pt1.filePath == nil && pt2.filePath != nil && !pt2.isImage)
                    clearAllMedia()
                    let clearedEverything = (pt1.filePath == nil && pt2.filePath == nil && videoPool.isEmpty)
                    checks["clear_all_videos_photos_media_selective"] = (clearedOnlyVideos && clearedOnlyPhotos && clearedEverything)
                } else {
                    skipped.append(contentsOf: [
                        "photo_replaced_by_video_restores_56pt_progress_bar",
                        "scrub_left_edge_snaps_to_exact_zero",
                        "clear_all_videos_photos_media_selective"
                    ])
                }

                // Multi-window Grid JSON export & restore
                clearAllMedia()
                applyPreset(.twoCol, announce: false)
                distributeVideos([testPhoto1.path], targetTileId: nil)
                let win2 = delegate.openNewWindow(withPaths: [testPhoto2.path], activate: false)
                win2.applyPreset(.threeCol, announce: false)
                var multiWinOk = false
                if let multiDoc = delegate.exportAllWindowsGridDocument(),
                   let multiData = try? MosaicPlayDocumentCodec.encode(multiDoc),
                   let decodedMulti = try? MosaicPlayDocumentCodec.decodeGrid(from: multiData) {
                    delegate.workspaceDidClose(win2)
                    clearAllMedia()
                    if let restored = try? delegate.applyImportedMultiWindowGrid(decodedMulti, primaryWorkspace: self) {
                        multiWinOk = (
                            restored.windowCount == 2 &&
                            delegate.workspaces.count == 2 &&
                            activePreset == .twoCol &&
                            delegate.workspaces[1].activePreset == .threeCol
                        )
                        if delegate.workspaces.count > 1 {
                            delegate.workspaceDidClose(delegate.workspaces[1])
                        }
                    }
                } else {
                    delegate.workspaceDidClose(win2)
                }
                checks["multi_window_grid_json_export_and_restore"] = multiWinOk

                // Keep Display Awake: default On, Menu Bar toggle present, active only when media is loaded
                let viewSubmenu = NSApp.mainMenu?.item(withTitle: "View")?.submenu
                let keepAwakeItem = viewSubmenu?.item(withTitle: "Keep Display Awake")
                clearAllMedia()
                let sleepAllowedWhenEmpty = !delegate.displaySleepController.isPreventingSleep
                distributeVideos([testPhoto1.path], targetTileId: nil)
                let sleepPreventedForPhoto = (delegate.keepDisplayAwakeEnabled && delegate.displaySleepController.isPreventingSleep)
                delegate.setKeepDisplayAwakeEnabled(false, persist: false)
                let sleepAllowedWhenDisabled = !delegate.displaySleepController.isPreventingSleep
                delegate.setKeepDisplayAwakeEnabled(true, persist: false)
                let sleepPreventedAgain = delegate.displaySleepController.isPreventingSleep
                clearAllMedia()
                let sleepReleasedAfterClear = !delegate.displaySleepController.isPreventingSleep
                checks["keep_display_awake_default_on_tracks_media_and_toggle"] = (
                    keepAwakeItem != nil &&
                    sleepAllowedWhenEmpty &&
                    sleepPreventedForPhoto &&
                    sleepAllowedWhenDisabled &&
                    sleepPreventedAgain &&
                    sleepReleasedAfterClear
                )

                // Multi-window Play / Pause All pauses and resumes videos across all open windows
                if let sampleClip = videoPaths.first {
                    clearAllMedia()
                    globalPlaying = true
                    distributeVideos([sampleClip], targetTileId: nil)
                    let playWin2 = delegate.openNewWindow(withPaths: [sampleClip], activate: false)
                    playWin2.globalPlaying = true
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    toggleGlobalPlayPause()
                    let pausedBoth = (!globalPlaying && !playWin2.globalPlaying)
                    toggleGlobalPlayPause()
                    let resumedBoth = (globalPlaying && playWin2.globalPlaying)

                    // Entering Focus mode in Window 1 pauses Window 2; exiting Focus mode restores Window 2
                    let focusTile1 = BSPTree.collectLeaves(rootNode).first { tilesById[$0]?.filePath != nil }
                    var focusPausedWin2 = false
                    var focusRestoredWin2 = false
                    if let fId = focusTile1 {
                        enterFocusMode(tileId: fId)
                        focusPausedWin2 = (globalPlaying && !playWin2.globalPlaying)
                        exitFocusMode(announce: false)
                        focusRestoredWin2 = playWin2.globalPlaying
                    }
                    delegate.workspaceDidClose(playWin2)
                    checks["multi_window_play_pause_controls_all_windows"] = (pausedBoth && resumedBoth)
                    checks["multi_window_focus_pauses_and_restores_other_windows"] = (focusPausedWin2 && focusRestoredWin2)

                    // Full-screen swipe quiet mode: progress bar, hover controls & top bar stay hidden until cursor moves
                    if let firstTileId = BSPTree.collectLeaves(rootNode).first,
                       let firstTile = tilesById[firstTileId] {
                        let canvasH = canvasView.bounds.height
                        let restPt = NSPoint(x: 180, y: canvasH - 40) // near top AND inside tile 1
                        isFullScreen = true
                        armFullScreenSwipeQuietMode(overrideWindowMousePt: restPt)
                        let hiddenOnSwipe = (!toolbarVisible && hoveredTileId == nil && firstTile.hoverTopBar.isHidden && firstTile.hoverBottomBar.isHidden)
                        // Stationary refresh & tiny 1px jitter must NOT reveal overlays
                        refreshHoverState(overrideWindowMousePt: NSPoint(x: restPt.x + 1, y: restPt.y), forceAppActive: true)
                        let stayedHiddenBeforeMove = (!toolbarVisible && hoveredTileId == nil && firstTile.hoverBottomBar.isHidden && awaitingCursorMoveAfterFullScreenSwitch)
                        // Actual cursor movement (> 4px) reveals top bar + hover controls + progress bar
                        refreshHoverState(overrideWindowMousePt: NSPoint(x: restPt.x + 24, y: restPt.y), forceAppActive: true)
                        let revealedAfterMove = (!awaitingCursorMoveAfterFullScreenSwitch && toolbarVisible && hoveredTileId == firstTileId && !firstTile.hoverBottomBar.isHidden)
                        isFullScreen = false
                        awaitingCursorMoveAfterFullScreenSwitch = false
                        checks["fullscreen_swipe_keeps_hud_hidden_until_cursor_moves"] = (hiddenOnSwipe && stayedHiddenBeforeMove && revealedAfterMove)
                    } else {
                        checks["fullscreen_swipe_keeps_hud_hidden_until_cursor_moves"] = false
                    }
                } else {
                    skipped.append(contentsOf: [
                        "multi_window_play_pause_controls_all_windows",
                        "multi_window_focus_pauses_and_restores_other_windows",
                        "fullscreen_swipe_keeps_hud_hidden_until_cursor_moves"
                    ])
                }
                clearAllMedia()
            } else {
                checks["static_photo_tile_loads_with_clean_hover_bar"] = false
                checks["focus_mode_defaults_to_fit_and_restores_and_short_toast"] = false
                checks["multi_window_grid_json_export_and_restore"] = false
            }
        }

        // 22e. Restore 2 Columns before unplayable video check
        mainWindow.setFrame(normalFrameBefore, display: false)
        applyPreset(.twoCol, announce: false)
        layoutAll()

        // 23. Unplayable video file unloads cleanly, shows toast, AND exits Focus if focused
        let corruptURL = FileManager.default.temporaryDirectory.appendingPathComponent("mp-corrupt-\(UUID().uuidString).mp4")
        try? Data("not-a-valid-mp4-video-stream".utf8).write(to: corruptURL)
        if let testLeafId = BSPTree.collectLeaves(rootNode).last, let testTile = tilesById[testLeafId] {
            if let validPath = videoPaths.first {
                testTile.loadVideo(path: validPath, muted: false)
                enterFocusMode(tileId: testLeafId)
            }
            toastHost?.isHidden = true
            testTile.loadVideo(path: corruptURL.path, muted: true)
            let deadline = Date().addingTimeInterval(2.5)
            while testTile.filePath != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
            checks["unplayable_video_unloads_instead_of_black_tile"] = (testTile.filePath == nil && toastHost?.isHidden == false)
            checks["failed_replacement_in_focus_exits_focus_cleanly"] = (focusedTileId == nil)
        } else {
            checks["unplayable_video_unloads_instead_of_black_tile"] = false
        }
        try? FileManager.default.removeItem(at: corruptURL)

        cleanupResources(saveWindowPrefs: false)

        let allPassed = checks.values.allSatisfy { $0 }
        let failed = checks.filter { !$0.value }.keys.sorted()
        let report: [String: Any] = [
            "ok": allPassed,
            "version": AppConstants.appVersion,
            "passed": checks.values.filter { $0 }.count,
            "total": checks.count,
            "skipped": skipped.sorted(),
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
