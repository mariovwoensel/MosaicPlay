import AppKit
import AVFoundation
import CoreMedia
import ImageIO
import QuartzCore

@MainActor
protocol VideoTileDelegate: AnyObject {
    var globalFitMode: FitMode { get }
    var globalPlaying: Bool { get }
    var globalRate: Float { get }
    var isFullScreen: Bool { get }
    var isFloatingGrid: Bool { get }
    var focusedTileId: String? { get }
    var totalTileCount: Int { get }
    var loadedTiles: [VideoTileController] { get }
    var scrubbingTileId: String? { get set }

    func canvasSize() -> CGSize
    func convertWindowPointToCanvasTopDown(_ winPt: NSPoint) -> CGPoint
    func convertWindowPointToCanvasAppKit(_ winPt: NSPoint) -> NSPoint
    func performWindowDrag(with event: NSEvent)
    func hitTestTile(atTopDown point: CGPoint) -> String?
    func tileController(for id: String) -> VideoTileController?

    func tileDidSelect(_ tileId: String)
    func tileDidRequestFilePicker(_ tileId: String)
    func tileDidClickPlayPause(_ tileId: String)
    func tileDidClickMute(_ tileId: String)
    func tileDidClickSolo(_ tileId: String)
    func tileDidZoom(_ tileId: String, delta: CGFloat)
    func tileDidPinchZoom(_ tileId: String, factor: CGFloat)
    func tileDidResetZoomOnly(_ tileId: String)
    func tileDidResetPan(_ tileId: String)
    func tileDidToggleFit(_ tileId: String)
    func tileDidSplit(_ tileId: String, direction: SplitDirection)
    func tileDidToggleFocus(_ tileId: String)
    func tileDidRequestClose(_ tileId: String)
    func tileDidDoubleClick(_ tileId: String)
    func tileDidSwap(_ sourceId: String, with targetId: String)
    func tileDidReceiveDroppedPaths(_ paths: [String], on tileId: String)
    func tileDidRightClick(_ tileId: String, event: NSEvent)
    func tileDidSingleClickToHide(atTopDown point: CGPoint)
    func tileDidBeginPan(_ tileId: String)
    func tileDidEndPan(_ tileId: String)
    func tileDidWakeHUD()
    func tileDidUpdateScrubState()
    func tileDidUpdateToolbar()
    func tileDidShowToast(_ message: String)
    func tileDidFailToLoad(_ tileId: String)
    func tileDidRequestExitFloatingGrid()
}

// MARK: - Helper UI Factories

@MainActor
private enum TileUIFactory {
    static func makeSymbolImage(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        return base.withSymbolConfiguration(config) ?? base
    }

    static func makeIconButton(
        symbol: String,
        tooltip: String,
        pointSize: CGFloat,
        tint: NSColor = NSColor(white: 1.0, alpha: 0.90),
        target: AnyObject,
        action: Selector
    ) -> NSButton {
        let btn = NSButton(frame: NSRect(x: 0, y: 0, width: 26, height: 26))
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.setButtonType(.momentaryChange)
        btn.title = ""
        btn.imagePosition = .imageOnly
        btn.imageScaling = .scaleProportionallyDown
        btn.image = makeSymbolImage(symbol, pointSize: pointSize, weight: .medium)
        btn.contentTintColor = tint
        btn.toolTip = tooltip
        btn.target = target
        btn.action = action
        btn.refusesFirstResponder = true
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        return btn
    }

    static func makeLabel(
        text: String,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        color: NSColor,
        alignment: NSTextAlignment
    ) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        tf.textColor = color
        tf.alignment = alignment
        tf.isEditable = false
        tf.isSelectable = false
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.cell?.usesSingleLineMode = true
        return tf
    }

    static func makeGlassSurface(
        frame: NSRect,
        glassCornerRadius: CGFloat,
        fallbackCornerRadius: CGFloat,
        fallbackBackground: NSColor,
        fallbackBorder: NSColor? = NSColor(white: 1.0, alpha: 0.15),
        glassTint: NSColor? = nil
    ) -> (container: NSView, content: NSView) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = glassCornerRadius
            if let glassTint {
                glass.tintColor = glassTint
            }
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            content.wantsLayer = true
            content.autoresizingMask = [.width, .height]
            glass.contentView = content
            return (glass, content)
        } else {
            let view = NSView(frame: frame)
            view.wantsLayer = true
            view.layer?.backgroundColor = fallbackBackground.cgColor
            view.layer?.cornerRadius = fallbackCornerRadius
            if let fallbackBorder {
                view.layer?.borderColor = fallbackBorder.cgColor
                view.layer?.borderWidth = 1
            }
            return (view, view)
        }
    }
}

// MARK: - Drag / Swap / Pan Tracking States

private enum PanAxis {
    case horizontal
    case vertical
}

private struct TileSwapDragState {
    let sourceTileId: String
    var targetTileId: String?
}

private struct TilePanDragState {
    let startWinPt: NSPoint
    let startPanX: CGFloat
    let startPanY: CGFloat
    var dragged: Bool = false
    var dominantAxis: PanAxis? = nil
    var diagonalUnlocked: Bool = false
}

// MARK: - Interactive Tile NSView

@MainActor
final class MosaicTileView: NSView {
    weak var controller: VideoTileController?

    private var swapDrag: TileSwapDragState?
    private var panDrag: TilePanDragState?
    private var lastPinchScale: CGFloat = 1.0
    private var scrollAccumX: CGFloat = 0
    private var scrollAccumY: CGFloat = 0
    private var scrollAxis: PanAxis? = nil
    private var scrollDiagonalUnlocked: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        registerForDraggedTypes([.fileURL])

        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
        addGestureRecognizer(pinch)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func handleMagnify(_ gesture: NSMagnificationGestureRecognizer) {
        guard let ctrl = controller, ctrl.filePath != nil, ctrl.loadingOverlay.isHidden else { return }
        switch gesture.state {
        case .began:
            lastPinchScale = 1.0
            ctrl.delegate?.tileDidWakeHUD()
        case .changed:
            let factor = 1.0 + gesture.magnification
            let deltaFactor = factor / max(0.01, lastPinchScale)
            lastPinchScale = factor
            ctrl.delegate?.tileDidPinchZoom(ctrl.id, factor: deltaFactor)
        case .ended, .cancelled:
            lastPinchScale = 1.0
        default:
            break
        }
    }

    // MARK: Mouse Events

    override func mouseDown(with event: NSEvent) {
        guard let ctrl = controller, let delegate = ctrl.delegate else { return }
        delegate.tileDidSelect(ctrl.id)

        // Floating Grid interaction: drag anywhere on a loaded video to move window; double-click expands back
        if delegate.isFloatingGrid {
            if event.clickCount == 2 {
                delegate.tileDidRequestExitFloatingGrid()
                return
            }
            if ctrl.filePath == nil {
                delegate.tileDidWakeHUD()
                delegate.tileDidRequestFilePicker(ctrl.id)
                return
            }
            delegate.performWindowDrag(with: event)
            return
        }

        // Allow native window dragging from top 28px titlebar strip in windowed mode
        if !delegate.isFullScreen, event.clickCount == 1 {
            let canvasH = delegate.canvasSize().height
            let canvasPt = delegate.convertWindowPointToCanvasAppKit(event.locationInWindow)
            if canvasH - canvasPt.y <= 28 {
                delegate.performWindowDrag(with: event)
                return
            }
        }

        // Ignore tile clicks while FFmpeg is converting this tile
        guard ctrl.loadingOverlay.isHidden else { return }

        if ctrl.filePath == nil {
            delegate.tileDidWakeHUD()
            delegate.tileDidRequestFilePicker(ctrl.id)
            return
        }

        let bW = ctrl.hoverBottomBar.frame.width
        let barPt = ctrl.hoverBottomBar.convert(event.locationInWindow, from: nil)

        // Scrub bar region inside visible 56pt bottom bar (converted directly into bottom-bar coords)
        if !ctrl.isImage, !ctrl.hoverBottomBar.isHidden,
           barPt.x >= 0, barPt.x <= bW, barPt.y >= 0, barPt.y <= 24 {
            delegate.tileDidWakeHUD()
            delegate.scrubbingTileId = ctrl.id
            ctrl.beginScrub(atBarX: barPt.x)
            return
        }

        // Double-click toggles play/pause for video tiles (ignored for static photos)
        if event.clickCount == 2 {
            panDrag = nil
            if !ctrl.isImage {
                delegate.tileDidDoubleClick(ctrl.id)
            }
            return
        }

        // Command-drag (⌘-drag) or dragging from bottom filename bar moves or swaps tiles (disabled while focused)
        let cmdHeld = event.modifierFlags.contains(.command)
        let onBottomTitle: Bool
        if ctrl.hoverBottomBar.isHidden {
            onBottomTitle = false
        } else if ctrl.isImage {
            onBottomTitle = barPt.x >= 0 && barPt.x <= bW && barPt.y >= 0 && barPt.y <= ctrl.hoverBottomBar.bounds.height
        } else {
            onBottomTitle = barPt.x >= 40 && barPt.x <= bW && barPt.y > 24 && barPt.y <= ctrl.hoverBottomBar.bounds.height
        }
        if delegate.focusedTileId == nil, (cmdHeld || onBottomTitle) {
            delegate.tileDidWakeHUD()
            swapDrag = TileSwapDragState(sourceTileId: ctrl.id, targetTileId: nil)
            return
        }

        // Regular mouse down on bare video: drag to pan OR quick single-click to hide overlays + cursor
        panDrag = TilePanDragState(
            startWinPt: event.locationInWindow,
            startPanX: ctrl.panX,
            startPanY: ctrl.panY,
            dragged: false,
            dominantAxis: nil,
            diagonalUnlocked: false
        )
    }

    override func mouseDragged(with event: NSEvent) {
        guard let ctrl = controller, let delegate = ctrl.delegate, ctrl.loadingOverlay.isHidden else { return }

        if delegate.scrubbingTileId == ctrl.id {
            let barPt = ctrl.hoverBottomBar.convert(event.locationInWindow, from: nil)
            ctrl.scrub(atBarX: barPt.x)
            return
        }

        if var swap = swapDrag, swap.sourceTileId == ctrl.id {
            let td = delegate.convertWindowPointToCanvasTopDown(event.locationInWindow)
            let targetId = delegate.hitTestTile(atTopDown: td)
            let prevTarget = swap.targetTileId
            swap.targetTileId = (targetId != nil && targetId != ctrl.id) ? targetId : nil
            swapDrag = swap

            if let prev = prevTarget, prev != swap.targetTileId {
                delegate.tileController(for: prev)?.setDropHighlight(visible: false)
            }
            if let next = swap.targetTileId, let targetCtrl = delegate.tileController(for: next) {
                let label = targetCtrl.filePath != nil ? "Drop to Swap" : "Drop to Move"
                targetCtrl.setDropHighlight(visible: true, label: label)
            }
            return
        }

        if var pan = panDrag {
            let rawDX = event.locationInWindow.x - pan.startWinPt.x
            let rawDY = event.locationInWindow.y - pan.startWinPt.y
            if !pan.dragged && hypot(rawDX, rawDY) > 3 {
                pan.dragged = true
                delegate.tileDidBeginPan(ctrl.id)
                NSCursor.closedHand.set()
            }
            if pan.dragged {
                let maxP = ctrl.currentMaxPanOffset()
                let canX = maxP.x > 0.5
                let canY = maxP.y > 0.5
                var effDX: CGFloat = canX ? rawDX : 0
                var effDY: CGFloat = canY ? rawDY : 0

                if canX && canY {
                    if event.modifierFlags.contains(.shift) {
                        if abs(rawDX) >= abs(rawDY) {
                            effDY = 0
                        } else {
                            effDX = 0
                        }
                    } else if !pan.diagonalUnlocked {
                        if pan.dominantAxis == nil && hypot(rawDX, rawDY) >= 4 {
                            pan.dominantAxis = abs(rawDX) >= abs(rawDY) ? .horizontal : .vertical
                        }
                        if pan.dominantAxis == .vertical {
                            if abs(rawDX) < 12 { effDX = 0 }
                            else { pan.diagonalUnlocked = true }
                        } else if pan.dominantAxis == .horizontal {
                            if abs(rawDY) < 12 { effDY = 0 }
                            else { pan.diagonalUnlocked = true }
                        }
                    }
                }

                var nextX = pan.startPanX + effDX
                var nextY = pan.startPanY + effDY
                if canX && abs(nextX) <= 8 { nextX = 0 }
                if canY && abs(nextY) <= 8 { nextY = 0 }

                ctrl.panX = nextX
                ctrl.panY = nextY
                ctrl.updateVideoFrame()
                ctrl.updateControlsUI()
            }
            panDrag = pan
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let ctrl = controller, let delegate = ctrl.delegate else { return }
        guard ctrl.filePath != nil, ctrl.loadingOverlay.isHidden, !delegate.isFloatingGrid else { return }
        guard event.hasPreciseScrollingDeltas else { return }

        // Natural macOS trackpad swipe: right gives +deltaX, down gives +deltaY (AppKit panY is upward-positive)
        applyTrackpadScroll(
            deltaX: event.scrollingDeltaX,
            deltaY: -event.scrollingDeltaY,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            shiftHeld: event.modifierFlags.contains(.shift)
        )
    }

    func applyTrackpadScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        shiftHeld: Bool
    ) {
        guard let ctrl = controller, ctrl.filePath != nil, ctrl.loadingOverlay.isHidden else { return }

        if phase == .began || phase == .mayBegin {
            scrollAccumX = 0
            scrollAccumY = 0
            scrollAxis = nil
            scrollDiagonalUnlocked = false
        }

        let maxP = ctrl.currentMaxPanOffset()
        let canX = maxP.x > 0.5
        let canY = maxP.y > 0.5

        if canX || canY {
            var effDX: CGFloat = canX ? deltaX : 0
            var effDY: CGFloat = canY ? deltaY : 0

            if canX && canY {
                if momentumPhase.isEmpty {
                    scrollAccumX += deltaX
                    scrollAccumY += deltaY
                    if shiftHeld {
                        if scrollAxis == nil && hypot(scrollAccumX, scrollAccumY) >= 2 {
                            scrollAxis = abs(scrollAccumX) >= abs(scrollAccumY) ? .horizontal : .vertical
                        }
                        if scrollAxis == .vertical { effDX = 0 }
                        else if scrollAxis == .horizontal { effDY = 0 }
                    } else if !scrollDiagonalUnlocked {
                        if scrollAxis == nil && hypot(scrollAccumX, scrollAccumY) >= 3 {
                            scrollAxis = abs(scrollAccumX) >= abs(scrollAccumY) ? .horizontal : .vertical
                        }
                        if scrollAxis == .vertical {
                            if abs(scrollAccumX) < 12 { effDX = 0 }
                            else { scrollDiagonalUnlocked = true }
                        } else if scrollAxis == .horizontal {
                            if abs(scrollAccumY) < 12 { effDY = 0 }
                            else { scrollDiagonalUnlocked = true }
                        }
                    }
                } else if !scrollDiagonalUnlocked {
                    if scrollAxis == .vertical { effDX = 0 }
                    else if scrollAxis == .horizontal { effDY = 0 }
                }
            }

            if abs(effDX) > 0.001 || abs(effDY) > 0.001 {
                ctrl.panX += effDX
                ctrl.panY += effDY
                ctrl.updateVideoFrame()
                ctrl.updateControlsUI()
            }
        }

        if momentumPhase == .ended || momentumPhase == .cancelled || (phase == .cancelled && momentumPhase.isEmpty) {
            scrollAxis = nil
            scrollDiagonalUnlocked = false
        }
    }

    func cancelActiveInteractions() {
        guard let ctrl = controller, let delegate = ctrl.delegate else {
            swapDrag = nil
            panDrag = nil
            return
        }
        if let swap = swapDrag {
            swapDrag = nil
            if let targetId = swap.targetTileId {
                delegate.tileController(for: targetId)?.setDropHighlight(visible: false)
            }
        }
        if let pan = panDrag {
            panDrag = nil
            if pan.dragged {
                NSCursor.arrow.set()
                delegate.tileDidEndPan(ctrl.id)
            }
        }
        if delegate.scrubbingTileId == ctrl.id {
            delegate.scrubbingTileId = nil
            ctrl.endScrub(atBarX: nil)
            delegate.tileDidUpdateScrubState()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let ctrl = controller, let delegate = ctrl.delegate else { return }
        if !ctrl.loadingOverlay.isHidden {
            cancelActiveInteractions()
            return
        }

        if delegate.scrubbingTileId == ctrl.id {
            delegate.scrubbingTileId = nil
            let barPt = ctrl.hoverBottomBar.convert(event.locationInWindow, from: nil)
            ctrl.endScrub(atBarX: barPt.x)
            delegate.tileDidUpdateScrubState()
        }

        if let swap = swapDrag {
            swapDrag = nil
            if let targetId = swap.targetTileId {
                delegate.tileController(for: targetId)?.setDropHighlight(visible: false)
                delegate.tileDidSwap(swap.sourceTileId, with: targetId)
            }
        }

        if let pan = panDrag {
            panDrag = nil
            if pan.dragged {
                NSCursor.arrow.set()
                delegate.tileDidEndPan(ctrl.id)
            } else if event.clickCount == 1 {
                let td = delegate.convertWindowPointToCanvasTopDown(event.locationInWindow)
                delegate.tileDidSingleClickToHide(atTopDown: td)
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let ctrl = controller, ctrl.loadingOverlay.isHidden else { return }
        ctrl.delegate?.tileDidRightClick(ctrl.id, event: event)
    }

    // MARK: Drag & Drop Destination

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
        let paths = extractDroppedPaths(from: sender)
        guard !paths.isEmpty else { return [] }
        let label = paths.count > 1 ? "Drop \(paths.count) Videos" : "Drop to Play Here"
        controller?.setDropHighlight(visible: true, label: label)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractDroppedPaths(from: sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.setDropHighlight(visible: false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller?.setDropHighlight(visible: false)
        let paths = extractDroppedPaths(from: sender)
        guard !paths.isEmpty, let ctrl = controller else { return false }
        ctrl.delegate?.tileDidReceiveDroppedPaths(paths, on: ctrl.id)
        return true
    }
}

// MARK: - Video Tile Controller (AVFoundation + Overlays)

@MainActor
final class VideoTileController: NSObject {
    let id: String
    weak var delegate: VideoTileDelegate?

    let view: MosaicTileView
    let videoHost: NSView
    let emptyOverlay: NSView
    let emptyIcon: NSImageView
    let emptyTitle: NSTextField
    let emptySub: NSTextField
    let emptyActions: NSView
    let emptySplitH: NSButton
    let emptySplitV: NSButton
    let emptyClose: NSButton

    // Per-video options pill (centered 10px above bottom progress bar)
    let hoverTopBar: NSView
    let hoverTopBarContent: NSView
    let btnPick: NSButton
    let btnMute: NSButton
    let btnSolo: NSButton
    let btnZoomOut: NSButton
    let btnResetZoom: NSButton
    let btnZoomIn: NSButton
    let btnResetPan: NSButton
    let btnFit: NSButton
    let btnSplitH: NSButton
    let btnSplitV: NSButton
    let btnFocus: NSButton
    let btnClose: NSButton
    let topBtns: [NSButton]
    let hoverPillSeps: [NSView]

    // Bottom scrub & filename bar
    let hoverBottomBar: NSView
    let hoverBottomBarContent: NSView
    let btnTilePlay: NSButton
    let titleLabel: NSTextField
    let timeLabel: NSTextField
    let scrubTrackLayer = CALayer()
    let scrubFillLayer = CALayer()
    let scrubKnobLayer = CALayer()

    // Drop / swap highlight
    let dropHighlight: NSView
    let dropPill: NSView
    let dropPillContent: NSView
    let dropLabel: NSTextField

    // FFmpeg conversion overlay
    let loadingOverlay: NSView
    let loadingSpinner: NSProgressIndicator
    let loadingTitle: NSTextField
    let loadingSub: NSTextField

    // Playback, photo & transform state
    var filePath: String?
    var playbackPath: String?
    var isImage: Bool = false
    private var protectedCacheURL: URL?
    var asset: AVURLAsset?
    var player: AVQueuePlayer?
    var looper: AVPlayerLooper?
    var playerLayer: AVPlayerLayer?
    var imageLayer: CALayer?
    private var metadataTask: Task<Void, Never>?
    private var transcodeTask: Task<Void, Never>?
    private var imageLoadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0

    // Smooth chase-time scrubbing state
    private var isSeekInProgress: Bool = false
    private var chaseTime: CMTime = .invalid
    var scrubPreviewTime: Double? = nil
    private var wasPlayingBeforeScrub: Bool = false
    private var pendingFinishAfterScrub: Bool = false
    private var pendingResumeAfterScrub: Bool = false

    var videoAspect: CGFloat = 9.0 / 16.0
    var zoom: CGFloat = 1.0
    var panX: CGFloat = 0
    var panY: CGFloat = 0
    var muted: Bool = false
    var volume: Float = 1.0
    var rate: Float = 1.0
    var fitMode: FitMode?
    var individuallyPaused: Bool = false
    var lastKnownDuration: Double = 0

    // Neutral white tint for Reset Zoom button — NEVER blue when zoomed in or out (v7.0 requirement)
    static let resetZoomNeutralTint = NSColor(white: 1.0, alpha: 0.85)
    static let replaceVideoSymbol = "arrow.left.arrow.right.square"

    private var currentHoverIconPt: CGFloat = 16

    init(id: String, delegate: VideoTileDelegate) {
        self.id = id
        self.delegate = delegate
        self.rate = delegate.globalRate

        self.view = MosaicTileView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))

        self.videoHost = NSView(frame: view.bounds)
        self.emptyOverlay = NSView(frame: view.bounds)
        self.emptyIcon = NSImageView(frame: NSRect(x: 0, y: 0, width: 36, height: 36))
        self.emptyTitle = TileUIFactory.makeLabel(text: "Drop Media Here", fontSize: 14, weight: .medium, color: NSColor(white: 1.0, alpha: 0.72), alignment: .center)
        self.emptySub = TileUIFactory.makeLabel(text: "or click to choose", fontSize: 12, weight: .regular, color: NSColor(white: 1.0, alpha: 0.38), alignment: .center)
        self.emptyActions = NSView(frame: NSRect(x: 0, y: 0, width: 96, height: 28))

        // Temporary placeholder buttons initialized after super.init()
        let placeholderTarget = NSObject()
        let placeholderSel = #selector(NSObject.description)

        self.emptySplitH = TileUIFactory.makeIconButton(symbol: "rectangle.split.2x1", tooltip: "Split Left / Right", pointSize: 12, tint: NSColor(white: 1.0, alpha: 0.65), target: placeholderTarget, action: placeholderSel)
        self.emptySplitV = TileUIFactory.makeIconButton(symbol: "rectangle.split.1x2", tooltip: "Split Top / Bottom", pointSize: 12, tint: NSColor(white: 1.0, alpha: 0.65), target: placeholderTarget, action: placeholderSel)
        self.emptyClose = TileUIFactory.makeIconButton(symbol: "xmark", tooltip: "Remove Tile", pointSize: 12, tint: NSColor(white: 1.0, alpha: 0.55), target: placeholderTarget, action: placeholderSel)

        let darkFallback = NSColor(red: 16 / 255, green: 17 / 255, blue: 22 / 255, alpha: 0.88)
        let topSurface = TileUIFactory.makeGlassSurface(
            frame: NSRect(x: 0, y: 0, width: 420, height: 48),
            glassCornerRadius: 24,
            fallbackCornerRadius: 16,
            fallbackBackground: darkFallback
        )
        self.hoverTopBar = topSurface.container
        self.hoverTopBarContent = topSurface.content
        self.btnPick = TileUIFactory.makeIconButton(symbol: VideoTileController.replaceVideoSymbol, tooltip: "Replace Video", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnMute = TileUIFactory.makeIconButton(symbol: "speaker.wave.2.fill", tooltip: "Mute / Unmute This Video", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnSolo = TileUIFactory.makeIconButton(symbol: "headphones", tooltip: "Solo Audio (Mute Others)", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnZoomOut = TileUIFactory.makeIconButton(symbol: "minus.magnifyingglass", tooltip: "Zoom Out (⌘-)", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnResetZoom = TileUIFactory.makeIconButton(symbol: "1.magnifyingglass", tooltip: "Reset Zoom to 100% (⌘0)", pointSize: 16, tint: VideoTileController.resetZoomNeutralTint, target: placeholderTarget, action: placeholderSel)
        self.btnZoomIn = TileUIFactory.makeIconButton(symbol: "plus.magnifyingglass", tooltip: "Zoom In (⌘+)", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnResetPan = TileUIFactory.makeIconButton(symbol: "dot.scope", tooltip: "Center Video (Reset Position)", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnFit = TileUIFactory.makeIconButton(symbol: "aspectratio", tooltip: "Toggle Fill (Crop) / Fit", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnSplitH = TileUIFactory.makeIconButton(symbol: "rectangle.split.2x1", tooltip: "Split Left / Right", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnSplitV = TileUIFactory.makeIconButton(symbol: "rectangle.split.1x2", tooltip: "Split Top / Bottom", pointSize: 16, target: placeholderTarget, action: placeholderSel)
        self.btnFocus = TileUIFactory.makeIconButton(symbol: "arrow.up.left.and.arrow.down.right", tooltip: "Focus Video (S)", pointSize: 15, target: placeholderTarget, action: placeholderSel)
        self.btnClose = TileUIFactory.makeIconButton(symbol: "xmark", tooltip: "Remove Tile", pointSize: 15, target: placeholderTarget, action: placeholderSel)

        self.topBtns = [
            btnPick, btnMute, btnSolo,
            btnZoomOut, btnResetZoom, btnZoomIn,
            btnResetPan, btnFit,
            btnSplitH, btnSplitV,
            btnFocus, btnClose
        ]

        var seps: [NSView] = []
        for _ in 0..<4 {
            let sep = NSView(frame: NSRect(x: 0, y: 13, width: 1, height: 22))
            sep.wantsLayer = true
            sep.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.18).cgColor
            seps.append(sep)
        }
        self.hoverPillSeps = seps

        let bottomSurface = TileUIFactory.makeGlassSurface(
            frame: NSRect(x: 0, y: 0, width: 220, height: 56),
            glassCornerRadius: 18,
            fallbackCornerRadius: 16,
            fallbackBackground: darkFallback
        )
        self.hoverBottomBar = bottomSurface.container
        self.hoverBottomBarContent = bottomSurface.content
        self.btnTilePlay = TileUIFactory.makeIconButton(symbol: "pause.fill", tooltip: "Play / Pause This Video", pointSize: 15, target: placeholderTarget, action: placeholderSel)
        self.titleLabel = TileUIFactory.makeLabel(text: "", fontSize: 13, weight: .medium, color: NSColor(white: 1.0, alpha: 0.92), alignment: .left)
        self.timeLabel = TileUIFactory.makeLabel(text: "0:00", fontSize: 12, weight: .regular, color: NSColor(white: 1.0, alpha: 0.65), alignment: .right)

        self.dropHighlight = NSView(frame: view.bounds)
        let dropSurface = TileUIFactory.makeGlassSurface(
            frame: NSRect(x: 0, y: 0, width: 150, height: 32),
            glassCornerRadius: 16,
            fallbackCornerRadius: 16,
            fallbackBackground: NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 0.92),
            fallbackBorder: nil,
            glassTint: NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 0.78)
        )
        self.dropPill = dropSurface.container
        self.dropPillContent = dropSurface.content
        self.dropLabel = TileUIFactory.makeLabel(text: "Drop to Play Here", fontSize: 12, weight: .semibold, color: .white, alignment: .center)

        self.loadingOverlay = NSView(frame: view.bounds)
        self.loadingSpinner = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        self.loadingTitle = TileUIFactory.makeLabel(text: "Converting with FFmpeg…", fontSize: 13, weight: .medium, color: NSColor(white: 1.0, alpha: 0.85), alignment: .center)
        self.loadingSub = TileUIFactory.makeLabel(text: "", fontSize: 11, weight: .regular, color: NSColor(white: 1.0, alpha: 0.48), alignment: .center)

        super.init()

        view.controller = self
        setupHierarchyAndActions()
    }

    private func setupHierarchyAndActions() {
        // Video host
        videoHost.wantsLayer = true
        videoHost.layer?.backgroundColor = NSColor.black.cgColor
        videoHost.layer?.masksToBounds = true
        view.addSubview(videoHost)

        // Empty state overlay
        emptyOverlay.wantsLayer = true
        emptyOverlay.layer?.backgroundColor = NSColor(red: 16 / 255, green: 16 / 255, blue: 20 / 255, alpha: 1.0).cgColor
        emptyOverlay.layer?.borderColor = NSColor(white: 1.0, alpha: 0.08).cgColor
        emptyOverlay.layer?.borderWidth = 1

        emptyIcon.image = TileUIFactory.makeSymbolImage("film.stack", pointSize: 28, weight: .light)
        emptyIcon.contentTintColor = NSColor(white: 1.0, alpha: 0.40)
        emptyOverlay.addSubview(emptyIcon)
        emptyOverlay.addSubview(emptyTitle)
        emptyOverlay.addSubview(emptySub)

        emptyActions.wantsLayer = true
        emptyActions.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.06).cgColor
        emptyActions.layer?.cornerRadius = 8
        emptySplitH.target = self; emptySplitH.action = #selector(onSplitH)
        emptySplitV.target = self; emptySplitV.action = #selector(onSplitV)
        emptyClose.target = self; emptyClose.action = #selector(onClose)
        emptyActions.addSubview(emptySplitH)
        emptyActions.addSubview(emptySplitV)
        emptyActions.addSubview(emptyClose)
        emptyOverlay.addSubview(emptyActions)
        view.addSubview(emptyOverlay)

        // Per-video hover options bar (48pt tall, native Liquid Glass .regular on macOS 26+)
        hoverTopBar.isHidden = true

        btnPick.target = self;      btnPick.action = #selector(onPick)
        btnMute.target = self;      btnMute.action = #selector(onMute)
        btnSolo.target = self;      btnSolo.action = #selector(onSolo)
        btnZoomOut.target = self;   btnZoomOut.action = #selector(onZoomOut)
        btnResetZoom.target = self; btnResetZoom.action = #selector(onResetZoom)
        btnZoomIn.target = self;    btnZoomIn.action = #selector(onZoomIn)
        btnResetPan.target = self;  btnResetPan.action = #selector(onResetPan)
        btnFit.target = self;       btnFit.action = #selector(onFit)
        btnSplitH.target = self;    btnSplitH.action = #selector(onSplitH)
        btnSplitV.target = self;    btnSplitV.action = #selector(onSplitV)
        btnFocus.target = self;     btnFocus.action = #selector(onFocus)
        btnClose.target = self;     btnClose.action = #selector(onClose)

        for btn in topBtns { hoverTopBarContent.addSubview(btn) }
        for sep in hoverPillSeps { hoverTopBarContent.addSubview(sep) }
        view.addSubview(hoverTopBar)

        // Bottom scrub & filename bar (56pt tall for videos, 36pt compact bar for photos; native Liquid Glass .regular on macOS 26+)
        hoverBottomBar.isHidden = true

        btnTilePlay.target = self; btnTilePlay.action = #selector(onPlayPause)
        titleLabel.toolTip = "⌘-drag (or drag here) to move or swap tiles • Double-click video to play/pause"
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        hoverBottomBarContent.addSubview(btnTilePlay)
        hoverBottomBarContent.addSubview(titleLabel)
        hoverBottomBarContent.addSubview(timeLabel)

        scrubTrackLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.22).cgColor
        scrubTrackLayer.cornerRadius = 3
        hoverBottomBarContent.layer?.addSublayer(scrubTrackLayer)

        scrubFillLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.92).cgColor
        scrubFillLayer.cornerRadius = 3
        hoverBottomBarContent.layer?.addSublayer(scrubFillLayer)

        scrubKnobLayer.backgroundColor = NSColor.white.cgColor
        scrubKnobLayer.cornerRadius = 6
        scrubKnobLayer.shadowColor = NSColor.black.cgColor
        scrubKnobLayer.shadowOpacity = 0.45
        scrubKnobLayer.shadowRadius = 2
        scrubKnobLayer.shadowOffset = CGSize(width: 0, height: -1)
        hoverBottomBarContent.layer?.addSublayer(scrubKnobLayer)
        view.addSubview(hoverBottomBar)

        // Drop / swap highlight overlay
        dropHighlight.wantsLayer = true
        dropHighlight.layer?.backgroundColor = NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 0.16).cgColor
        dropHighlight.layer?.borderColor = NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 0.95).cgColor
        dropHighlight.layer?.borderWidth = 3
        dropHighlight.isHidden = true

        dropPillContent.addSubview(dropLabel)
        dropHighlight.addSubview(dropPill)
        view.addSubview(dropHighlight)

        // FFmpeg conversion loading overlay
        loadingOverlay.wantsLayer = true
        loadingOverlay.layer?.backgroundColor = NSColor(red: 14 / 255, green: 14 / 255, blue: 18 / 255, alpha: 0.94).cgColor
        loadingOverlay.isHidden = true
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .regular
        loadingSpinner.isIndeterminate = true
        loadingOverlay.addSubview(loadingSpinner)
        loadingOverlay.addSubview(loadingTitle)
        loadingOverlay.addSubview(loadingSub)
        view.addSubview(loadingOverlay)
    }

    // MARK: Button Actions

    @objc private func onPick()      { delegate?.tileDidRequestFilePicker(id) }
    @objc private func onMute()      { delegate?.tileDidClickMute(id) }
    @objc private func onSolo()      { delegate?.tileDidClickSolo(id) }
    @objc private func onZoomOut()   { delegate?.tileDidZoom(id, delta: -AppConstants.zoomStep) }
    @objc private func onResetZoom() { delegate?.tileDidResetZoomOnly(id) }
    @objc private func onZoomIn()    { delegate?.tileDidZoom(id, delta: AppConstants.zoomStep) }
    @objc private func onResetPan()  { delegate?.tileDidResetPan(id) }
    @objc private func onFit()       { delegate?.tileDidToggleFit(id) }
    @objc private func onSplitH()    { delegate?.tileDidSplit(id, direction: .horizontal) }
    @objc private func onSplitV()    { delegate?.tileDidSplit(id, direction: .vertical) }
    @objc private func onFocus()     { delegate?.tileDidToggleFocus(id) }
    @objc private func onClose()     { delegate?.tileDidRequestClose(id) }
    @objc private func onPlayPause() { delegate?.tileDidClickPlayPause(id) }

    // MARK: Fit, Zoom & Pan Geometry

    var effectiveFitMode: FitMode {
        fitMode ?? (delegate?.globalFitMode ?? .fill)
    }

    func computeVideoBaseSize(width w: CGFloat, height h: CGFloat) -> CGSize {
        let aspect = videoAspect > 0 ? videoAspect : (9.0 / 16.0)
        let tileAspect = w / max(1, h)
        if effectiveFitMode == .fit {
            if tileAspect > aspect {
                return CGSize(width: h * aspect, height: h)
            }
            return CGSize(width: w, height: w / aspect)
        }
        // Fill mode: cover full tile so cropped vertical/horizontal regions stay pannable
        if tileAspect > aspect {
            return CGSize(width: w, height: w / aspect)
        }
        return CGSize(width: h * aspect, height: h)
    }

    func maxPanOffset(tileW w: CGFloat, tileH h: CGFloat, layerW: CGFloat, layerH: CGFloat) -> (x: CGFloat, y: CGFloat) {
        let maxX = layerW > w + 0.5 ? (layerW - w) * 0.5 : 0
        let maxY = layerH > h + 0.5 ? (layerH - h) * 0.5 : 0
        return (maxX, maxY)
    }

    func currentMaxPanOffset() -> (x: CGFloat, y: CGFloat) {
        let w = videoHost.bounds.width
        let h = videoHost.bounds.height
        guard w > 0, h > 0 else { return (0, 0) }
        let base = computeVideoBaseSize(width: w, height: h)
        let z = min(max(zoom, AppConstants.minZoom), AppConstants.maxZoom)
        return maxPanOffset(tileW: w, tileH: h, layerW: base.width * z, layerH: base.height * z)
    }

    func clampPan(tileW w: CGFloat, tileH h: CGFloat, layerW: CGFloat, layerH: CGFloat) {
        let maxP = maxPanOffset(tileW: w, tileH: h, layerW: layerW, layerH: layerH)
        panX = min(max(panX, -maxP.x), maxP.x)
        panY = min(max(panY, -maxP.y), maxP.y)
    }

    func updateVideoFrame(width optW: CGFloat? = nil, height optH: CGFloat? = nil) {
        guard playerLayer != nil || imageLayer != nil else { return }
        let w = optW ?? videoHost.bounds.width
        let h = optH ?? videoHost.bounds.height
        guard w > 0, h > 0 else { return }

        let base = computeVideoBaseSize(width: w, height: h)
        let z = min(max(zoom, AppConstants.minZoom), AppConstants.maxZoom)
        let layerW = base.width * z
        let layerH = base.height * z
        clampPan(tileW: w, tileH: h, layerW: layerW, layerH: layerH)

        var lx = (w - layerW) * 0.5 + panX
        var ly = (h - layerH) * 0.5 + panY
        var drawW = layerW
        var drawH = layerH

        // 1pt overscan bleed on covered edges in Fill mode so AVPlayerLayer / Retina scaling never leaks a 1px black hairline
        if effectiveFitMode == .fill && z >= 1.0 {
            if drawW >= w - 0.5 {
                lx -= 1
                drawW += 2
            }
            if drawH >= h - 0.5 {
                ly -= 1
                drawH += 2
            }
        }

        let targetFrame = NSRect(x: lx, y: ly, width: drawW, height: drawH)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let playerLayer {
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.frame = targetFrame
        }
        if let imageLayer {
            imageLayer.contentsGravity = .resizeAspectFill
            imageLayer.frame = targetFrame
        }
        CATransaction.commit()
    }

    // MARK: Media Loading & Playback (AVFoundation + Static Photos + FFmpeg Fallback)

    func loadMedia(path: String, muted: Bool, startPaused: Bool = false) {
        if MediaFiles.isStaticImagePath(path) {
            loadPhoto(path: path)
        } else {
            loadVideo(path: path, muted: muted, startPaused: startPaused)
        }
    }

    func loadPhoto(path: String) {
        unloadVideo()

        self.filePath = path
        self.playbackPath = path
        self.isImage = true
        self.muted = true
        self.individuallyPaused = false
        self.lastKnownDuration = 0
        self.zoom = 1.0
        self.panX = 0
        self.panY = 0
        titleLabel.stringValue = (path as NSString).lastPathComponent
        emptyOverlay.isHidden = true

        let expectedGen = self.loadGeneration
        let expectedPath = path
        let fileName = (path as NSString).lastPathComponent
        imageLoadTask = Task { @MainActor [weak self] in
            let decoded: (CGImage, CGFloat)? = await Task.detached(priority: .userInitiated) {
                let url = URL(fileURLWithPath: expectedPath)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let thumbOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 4096
                ]
                let img = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
                guard let cg = img, cg.width > 0, cg.height > 0 else { return nil }
                return (cg, CGFloat(cg.width) / CGFloat(cg.height))
            }.value

            guard let self,
                  !Task.isCancelled,
                  self.loadGeneration == expectedGen,
                  self.filePath == expectedPath else {
                return
            }

            guard let (cgImage, aspect) = decoded else {
                self.unloadVideo()
                self.updateControlsUI()
                self.delegate?.tileDidFailToLoad(self.id)
                self.delegate?.tileDidUpdateToolbar()
                self.delegate?.tileDidShowToast("Can't open \(fileName)")
                return
            }

            let layer = CALayer()
            layer.backgroundColor = NSColor.black.cgColor
            layer.contents = cgImage
            layer.contentsGravity = .resizeAspectFill
            self.imageLayer?.removeFromSuperlayer()
            self.imageLayer = layer
            self.videoAspect = aspect

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.videoHost.layer?.addSublayer(layer)
            CATransaction.commit()

            self.layoutSubviews(width: self.lastLayoutWidth > 0 ? self.lastLayoutWidth : self.view.bounds.width,
                                height: self.lastLayoutHeight > 0 ? self.lastLayoutHeight : self.view.bounds.height)
            self.updateVideoFrame()
            self.updateControlsUI()
            self.delegate?.tileDidUpdateToolbar()
            self.delegate?.tileDidUpdateScrubState()
        }

        layoutSubviews(width: lastLayoutWidth > 0 ? lastLayoutWidth : view.bounds.width,
                       height: lastLayoutHeight > 0 ? lastLayoutHeight : view.bounds.height)
        updateControlsUI()
        delegate?.tileDidUpdateToolbar()
    }

    func loadVideo(path: String, muted: Bool, startPaused: Bool = false) {
        unloadVideo()

        self.filePath = path
        self.muted = muted
        self.individuallyPaused = startPaused
        self.lastKnownDuration = 0
        self.zoom = 1.0
        self.panX = 0
        self.panY = 0
        titleLabel.stringValue = (path as NSString).lastPathComponent

        if MediaFiles.requiresFFmpeg(path) {
            if let cachedURL = FFmpegTranscoder.cachedPlayableLease(for: path) {
                attachPlayableAsset(
                    url: cachedURL,
                    sourcePath: path,
                    muted: muted,
                    allowFFmpegFallback: false,
                    allowCacheRetry: true,
                    adoptingInUseLease: true
                )
                return
            }
            guard let ffmpegPath = FFmpegTranscoder.locateFFmpeg() else {
                unloadVideo()
                delegate?.tileDidFailToLoad(id)
                return
            }
            startFFmpegConversion(sourcePath: path, ffmpegPath: ffmpegPath, forceRebuild: false)
            return
        }

        attachPlayableAsset(
            url: URL(fileURLWithPath: path),
            sourcePath: path,
            muted: muted,
            allowFFmpegFallback: true,
            allowCacheRetry: false,
            adoptingInUseLease: false
        )
    }

    private func setLoadingVisible(_ visible: Bool, filename: String = "") {
        loadingOverlay.isHidden = !visible
        loadingSub.stringValue = filename
        if visible {
            loadingSpinner.startAnimation(nil)
        } else {
            loadingSpinner.stopAnimation(nil)
        }
    }

    private func startFFmpegConversion(sourcePath: String, ffmpegPath: String, forceRebuild: Bool = false) {
        transcodeTask?.cancel()
        metadataTask?.cancel()
        metadataTask = nil
        emptyOverlay.isHidden = true
        hoverTopBar.isHidden = true
        hoverBottomBar.isHidden = true
        setLoadingVisible(true, filename: (sourcePath as NSString).lastPathComponent)
        delegate?.tileDidUpdateToolbar()

        let expectedPath = sourcePath
        let expectedGen = self.loadGeneration
        transcodeTask = Task { @MainActor [weak self] in
            do {
                let result = try await FFmpegTranscoder.convertToPlayableMP4(
                    sourcePath: expectedPath,
                    ffmpegPath: ffmpegPath,
                    ignoreExistingCache: forceRebuild
                )
                guard let self,
                      !Task.isCancelled,
                      self.loadGeneration == expectedGen,
                      self.filePath == expectedPath else {
                    FFmpegCacheRegistry.shared.unregisterInUse(result.url)
                    return
                }
                self.setLoadingVisible(false)
                self.attachPlayableAsset(
                    url: result.url,
                    sourcePath: expectedPath,
                    muted: self.muted,
                    allowFFmpegFallback: false,
                    allowCacheRetry: result.fromCache && !forceRebuild,
                    adoptingInUseLease: true
                )
            } catch is CancellationError {
                return
            } catch FFmpegError.cancelled {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.loadGeneration == expectedGen,
                      self.filePath == expectedPath else { return }
                self.unloadVideo()
                self.delegate?.tileDidFailToLoad(self.id)
                self.delegate?.tileDidUpdateToolbar()
                self.delegate?.tileDidShowToast("FFmpeg could not convert \((expectedPath as NSString).lastPathComponent)")
            }
        }
    }

    private func releasePlayerObjectsOnly() {
        player?.pause()
        looper?.disableLooping()
        player?.removeAllItems()
        playerLayer?.removeFromSuperlayer()
        asset = nil
        player = nil
        looper = nil
        playerLayer = nil
        if let prevCache = protectedCacheURL {
            FFmpegCacheRegistry.shared.unregisterInUse(prevCache)
            protectedCacheURL = nil
        }
    }

    private func attachPlayableAsset(
        url: URL,
        sourcePath: String,
        muted: Bool,
        allowFFmpegFallback: Bool,
        allowCacheRetry: Bool,
        adoptingInUseLease: Bool
    ) {
        releasePlayerObjectsOnly()

        let hiddenByFocus = (delegate?.focusedTileId != nil && delegate?.focusedTileId != id)
        let effectiveMuted = hiddenByFocus ? true : muted
        if hiddenByFocus {
            self.individuallyPaused = true
        }

        self.filePath = sourcePath
        self.playbackPath = url.path
        self.muted = effectiveMuted

        if adoptingInUseLease {
            self.protectedCacheURL = url
        } else if FFmpegTranscoder.isInsideCacheDirectory(url) {
            FFmpegCacheRegistry.shared.registerInUse(url)
            self.protectedCacheURL = url
        }

        let avAsset = AVURLAsset(url: url)
        let templateItem = AVPlayerItem(asset: avAsset)
        let queuePlayer = AVQueuePlayer()
        queuePlayer.automaticallyWaitsToMinimizeStalling = false
        let avLooper = AVPlayerLooper(player: queuePlayer, templateItem: templateItem)

        queuePlayer.isMuted = effectiveMuted
        queuePlayer.volume = volume

        let layer = AVPlayerLayer(player: queuePlayer)
        layer.backgroundColor = NSColor.black.cgColor

        self.asset = avAsset
        self.player = queuePlayer
        self.looper = avLooper
        self.playerLayer = layer

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoHost.layer?.addSublayer(layer)
        CATransaction.commit()
        relayoutCurrentBounds()
        updateVideoFrame()

        emptyOverlay.isHidden = true
        titleLabel.stringValue = (sourcePath as NSString).lastPathComponent

        // Load exact video display aspect ratio (with preferredTransform for vertical TikToks) and duration asynchronously
        let loadedPath = sourcePath
        let expectedGen = self.loadGeneration
        let fileName = (sourcePath as NSString).lastPathComponent
        metadataTask = Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == expectedGen, self.filePath == loadedPath else { return }
            @MainActor func handleUnplayable(showFFmpegHint: Bool) {
                if allowCacheRetry, FFmpegTranscoder.isInsideCacheDirectory(url) {
                    self.releasePlayerObjectsOnly()
                    FFmpegTranscoder.evictCachedFile(at: url)
                    if let ffmpegPath = FFmpegTranscoder.locateFFmpeg() {
                        self.startFFmpegConversion(sourcePath: loadedPath, ffmpegPath: ffmpegPath, forceRebuild: true)
                        return
                    }
                }
                if allowFFmpegFallback, let ffmpegPath = FFmpegTranscoder.locateFFmpeg() {
                    self.releasePlayerObjectsOnly()
                    self.startFFmpegConversion(sourcePath: loadedPath, ffmpegPath: ffmpegPath, forceRebuild: false)
                    return
                }
                self.unloadVideo()
                self.updateControlsUI()
                self.delegate?.tileDidFailToLoad(self.id)
                self.delegate?.tileDidUpdateToolbar()
                let hint = showFFmpegHint ? " — install FFmpeg or try another file" : ""
                self.delegate?.tileDidShowToast("Can't play \(fileName)\(hint)")
            }

            do {
                let (playable, tracks, dur) = try await avAsset.load(.isPlayable, .tracks, .duration)
                guard !Task.isCancelled, self.loadGeneration == expectedGen, self.filePath == loadedPath else { return }

                let videoTrack = tracks.first(where: { $0.mediaType == .video })

                // If a .mp4/.mov uses an unsupported codec (or has no playable video), auto-convert with FFmpeg if installed, or show a clear error
                if !playable || videoTrack == nil {
                    handleUnplayable(showFFmpegHint: allowFFmpegFallback)
                    return
                }

                let durSec = CMTimeGetSeconds(dur)
                if durSec.isFinite && durSec > 0 {
                    self.lastKnownDuration = durSec
                }
                if let videoTrack {
                    let (natSize, transform) = try await videoTrack.load(.naturalSize, .preferredTransform)
                    guard !Task.isCancelled, self.loadGeneration == expectedGen, self.filePath == loadedPath else { return }
                    let w = abs(natSize.width * transform.a + natSize.height * transform.c)
                    let h = abs(natSize.width * transform.b + natSize.height * transform.d)
                    if w > 0, h > 0 {
                        self.videoAspect = w / h
                        self.updateVideoFrame()
                    }
                }
                self.updateScrubVisual()
            } catch {
                guard !Task.isCancelled, self.loadGeneration == expectedGen, self.filePath == loadedPath else { return }
                handleUnplayable(showFFmpegHint: false)
            }
        }

        if let delegate, !hiddenByFocus, delegate.globalPlaying && !individuallyPaused {
            play()
        }
        updateControlsUI()
        delegate?.tileDidUpdateToolbar()
        delegate?.tileDidUpdateScrubState()
    }

    func unloadVideo() {
        loadGeneration &+= 1
        transcodeTask?.cancel()
        transcodeTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        imageLoadTask?.cancel()
        imageLoadTask = nil
        isSeekInProgress = false
        chaseTime = .invalid
        scrubPreviewTime = nil
        wasPlayingBeforeScrub = false
        pendingFinishAfterScrub = false
        pendingResumeAfterScrub = false
        view.cancelActiveInteractions()
        setLoadingVisible(false)
        releasePlayerObjectsOnly()
        imageLayer?.removeFromSuperlayer()
        imageLayer = nil

        filePath = nil
        playbackPath = nil
        isImage = false
        videoAspect = 9.0 / 16.0
        zoom = 1.0
        panX = 0
        panY = 0
        fitMode = nil
        rate = delegate?.globalRate ?? 1.0
        individuallyPaused = false
        lastKnownDuration = 0
        emptyOverlay.isHidden = false
        hoverTopBar.isHidden = true
        hoverBottomBar.isHidden = true
        relayoutCurrentBounds()
    }

    func destroy() {
        unloadVideo()
        view.removeFromSuperview()
    }

    func play() {
        guard let player else { return }
        player.rate = rate > 0 ? rate : 1.0
    }

    func pause() {
        player?.pause()
    }

    func seek(to seconds: Double, exact: Bool = false) {
        guard let player, !isImage else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        if exact {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            player.seek(to: target)
        }
    }

    /// Apple's chase-time smooth scrubbing: keeps only one exact-frame seek in flight at a time,
    /// chasing the latest cursor position automatically as soon as each frame finishes decoding.
    private func seekSmoothly(to seconds: Double) {
        guard player != nil, !isImage else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        if CMTimeCompare(target, chaseTime) == 0 && isSeekInProgress {
            return
        }
        chaseTime = target
        if !isSeekInProgress {
            trySeekToChaseTime()
        }
    }

    private func trySeekToChaseTime() {
        guard let player, chaseTime.isValid else {
            isSeekInProgress = false
            finalizePendingScrubIfNeeded()
            return
        }
        isSeekInProgress = true
        let target = chaseTime
        let expectedGen = loadGeneration
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == expectedGen else { return }
                if self.chaseTime.isValid && CMTimeCompare(target, self.chaseTime) != 0 {
                    self.trySeekToChaseTime()
                } else {
                    self.isSeekInProgress = false
                    self.finalizePendingScrubIfNeeded()
                }
            }
        }
    }

    private func finalizePendingScrubIfNeeded() {
        guard pendingFinishAfterScrub else { return }
        pendingFinishAfterScrub = false
        let resume = pendingResumeAfterScrub
        pendingResumeAfterScrub = false
        scrubPreviewTime = nil
        if resume && (delegate?.globalPlaying ?? true) && !individuallyPaused {
            play()
        }
        updateScrubVisual()
    }

    func timing() -> (current: Double, duration: Double) {
        guard let player, !isImage else { return (0, 0) }
        let c = CMTimeGetSeconds(player.currentTime())
        let cur = (c.isFinite && c >= 0) ? c : 0
        var dur = lastKnownDuration
        if dur <= 0, let item = player.currentItem {
            let d = CMTimeGetSeconds(item.duration)
            if d.isFinite && d > 0 {
                dur = d
                lastKnownDuration = d
            }
        }
        return (cur, dur)
    }

    /// Computes target seconds from an X coordinate inside `hoverBottomBar` (where the scrub track starts at x = 14).
    func computeScrubSeconds(atBarX bx: CGFloat, duration: Double) -> Double {
        let bW = hoverBottomBar.bounds.width
        let trackStart: CGFloat = 14
        let trackW = max(1, bW - 28)
        let rawFrac = (bx - trackStart) / trackW
        // Clean left-edge snap so clicking near the start always lands strictly on 0:00
        if bx <= trackStart + 4 || rawFrac <= 0.012 {
            return 0.0
        }
        let frac = min(max(rawFrac, 0), 1)
        return Double(frac) * duration
    }

    func computeScrubSeconds(atLocalX lx: CGFloat, duration: Double) -> Double {
        computeScrubSeconds(atBarX: lx - hoverBottomBar.frame.minX, duration: duration)
    }

    func beginScrub(atBarX bx: CGFloat) {
        guard filePath != nil, !isImage else { return }
        pendingFinishAfterScrub = false
        pendingResumeAfterScrub = false
        wasPlayingBeforeScrub = (player?.rate ?? 0) > 0.001
        if wasPlayingBeforeScrub {
            player?.pause()
        }
        scrub(atBarX: bx)
    }

    func scrub(atBarX bx: CGFloat) {
        guard filePath != nil, !isImage else { return }
        let t = timing()
        if t.duration > 0 {
            let targetSec = computeScrubSeconds(atBarX: bx, duration: t.duration)
            scrubPreviewTime = targetSec
            seekSmoothly(to: targetSec)
        }
        updateScrubVisual()
    }

    func endScrub(atBarX bx: CGFloat?) {
        guard filePath != nil, !isImage else {
            scrubPreviewTime = nil
            wasPlayingBeforeScrub = false
            pendingFinishAfterScrub = false
            pendingResumeAfterScrub = false
            return
        }
        let t = timing()
        if let bx, t.duration > 0 {
            let finalSec = computeScrubSeconds(atBarX: bx, duration: t.duration)
            scrubPreviewTime = finalSec
            seekSmoothly(to: finalSec)
        }
        let resume = wasPlayingBeforeScrub
        wasPlayingBeforeScrub = false
        if isSeekInProgress {
            // Keep scrubPreviewTime displayed and defer play() until the exact seek finishes
            pendingFinishAfterScrub = true
            pendingResumeAfterScrub = resume
        } else {
            scrubPreviewTime = nil
            if resume && (delegate?.globalPlaying ?? true) && !individuallyPaused {
                play()
            }
        }
        updateScrubVisual()
    }

    // MARK: UI State & Layout

    func setDropHighlight(visible: Bool, label: String? = nil) {
        if let label {
            dropLabel.stringValue = label
        }
        dropHighlight.isHidden = !visible
    }

    func applyHoverVisual(_ hovered: Bool) {
        if !loadingOverlay.isHidden || (delegate?.isFloatingGrid ?? false) {
            hoverTopBar.isHidden = true
            hoverBottomBar.isHidden = true
            return
        }
        if filePath != nil {
            hoverTopBar.isHidden = !hovered
            hoverBottomBar.isHidden = !hovered
            if hovered {
                updateControlsUI()
                updateScrubVisual()
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            emptyOverlay.layer?.backgroundColor = hovered
                ? NSColor(red: 24 / 255, green: 24 / 255, blue: 30 / 255, alpha: 1.0).cgColor
                : NSColor(red: 16 / 255, green: 16 / 255, blue: 20 / 255, alpha: 1.0).cgColor
            emptyOverlay.layer?.borderColor = hovered
                ? NSColor(white: 1.0, alpha: 0.22).cgColor
                : NSColor(white: 1.0, alpha: 0.08).cgColor
            CATransaction.commit()
        }
    }

    func updateControlsUI() {
        let leafCount = delegate?.totalTileCount ?? 1
        emptyClose.isHidden = leafCount <= 1

        guard filePath != nil else {
            emptyOverlay.isHidden = false
            hoverTopBar.isHidden = true
            hoverBottomBar.isHidden = true
            return
        }

        emptyOverlay.isHidden = true

        let iconPt = currentHoverIconPt

        btnMute.image = TileUIFactory.makeSymbolImage(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", pointSize: iconPt)
        btnMute.contentTintColor = muted
            ? NSColor(red: 1.0, green: 105 / 255, blue: 97 / 255, alpha: 0.94)
            : NSColor(white: 1.0, alpha: 0.95)

        let loaded = delegate?.loadedTiles ?? []
        let unmuted = loaded.filter { !$0.muted }
        let isSolo = loaded.count >= 2 && unmuted.count == 1 && unmuted[0].id == id
        btnSolo.contentTintColor = isSolo
            ? NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0)
            : NSColor(white: 1.0, alpha: 0.78)

        let fit = effectiveFitMode
        btnFit.image = TileUIFactory.makeSymbolImage(fit == .fit ? "aspectratio" : "rectangle.arrowtriangle.2.outward", pointSize: iconPt)
        btnFit.contentTintColor = fit == .fit
            ? NSColor(red: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 0.95)
            : NSColor(white: 1.0, alpha: 0.85)
        btnFit.toolTip = fit == .fit
            ? "Fit Whole Video (click for Fill/Crop)"
            : "Fill Tile (click for Fit Whole Video)"

        btnZoomIn.contentTintColor = zoom > 1.01
            ? NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0)
            : NSColor(white: 1.0, alpha: 0.88)
        btnZoomOut.contentTintColor = zoom < 0.99
            ? NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0)
            : NSColor(white: 1.0, alpha: 0.88)
        // Version 7.0: Reset Zoom button NEVER turns blue when zooming in or out
        btnResetZoom.contentTintColor = VideoTileController.resetZoomNeutralTint

        let isPanned = abs(panX) > 0.5 || abs(panY) > 0.5
        btnResetPan.contentTintColor = isPanned
            ? NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0)
            : NSColor(white: 1.0, alpha: 0.72)

        let isFocused = (delegate?.focusedTileId == id)
        let focusPt = max(12, iconPt - 1)
        btnFocus.image = TileUIFactory.makeSymbolImage(
            isFocused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            pointSize: focusPt
        )
        btnFocus.contentTintColor = isFocused
            ? NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0)
            : NSColor(white: 1.0, alpha: 0.88)
        btnFocus.toolTip = isFocused ? "Exit Focus (S)" : (isImage ? "Focus Photo (S)" : "Focus Video (S)")
        btnPick.toolTip = isImage ? "Replace Photo" : "Replace Video"
        btnResetPan.toolTip = isImage ? "Center Photo (Reset Position)" : "Center Video (Reset Position)"

        let isPlayingThis = (delegate?.globalPlaying ?? true) && !individuallyPaused
        btnTilePlay.image = TileUIFactory.makeSymbolImage(isPlayingThis ? "pause.fill" : "play.fill", pointSize: 15, weight: .semibold)
    }

    private func applyHoverButtonIconSize(_ iconPt: CGFloat) {
        guard iconPt != currentHoverIconPt else { return }
        currentHoverIconPt = iconPt
        let closePt = max(12, iconPt - 1)
        let isFocused = (delegate?.focusedTileId == id)
        btnPick.image = TileUIFactory.makeSymbolImage(VideoTileController.replaceVideoSymbol, pointSize: iconPt)
        btnMute.image = TileUIFactory.makeSymbolImage(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", pointSize: iconPt)
        btnSolo.image = TileUIFactory.makeSymbolImage("headphones", pointSize: iconPt)
        btnZoomOut.image = TileUIFactory.makeSymbolImage("minus.magnifyingglass", pointSize: iconPt)
        btnResetZoom.image = TileUIFactory.makeSymbolImage("1.magnifyingglass", pointSize: iconPt)
        btnZoomIn.image = TileUIFactory.makeSymbolImage("plus.magnifyingglass", pointSize: iconPt)
        btnResetPan.image = TileUIFactory.makeSymbolImage("dot.scope", pointSize: iconPt)
        btnFit.image = TileUIFactory.makeSymbolImage(effectiveFitMode == .fit ? "aspectratio" : "rectangle.arrowtriangle.2.outward", pointSize: iconPt)
        btnSplitH.image = TileUIFactory.makeSymbolImage("rectangle.split.2x1", pointSize: iconPt)
        btnSplitV.image = TileUIFactory.makeSymbolImage("rectangle.split.1x2", pointSize: iconPt)
        btnFocus.image = TileUIFactory.makeSymbolImage(
            isFocused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            pointSize: closePt
        )
        btnClose.image = TileUIFactory.makeSymbolImage("xmark", pointSize: closePt)
    }

    func updateScrubVisual(trackX: CGFloat = 14, trackY: CGFloat = 12, trackW optTrackW: CGFloat? = nil) {
        guard filePath != nil, !isImage else { return }
        let bW = hoverBottomBar.bounds.width
        let tw = optTrackW ?? max(0, bW - 28)
        let t = timing()
        let displayCur = scrubPreviewTime ?? t.current
        let frac = t.duration > 0 ? min(max(displayCur / t.duration, 0), 1) : 0
        let fillW = (tw * CGFloat(frac)).rounded()
        let isScrubbing = (delegate?.scrubbingTileId == id)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrubFillLayer.frame = NSRect(x: trackX, y: trackY, width: fillW, height: 6)
        scrubFillLayer.backgroundColor = isScrubbing
            ? NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 1.0).cgColor
            : NSColor(white: 1.0, alpha: 0.92).cgColor
        let knobSize: CGFloat = isScrubbing ? 14 : 12
        let knobX = (trackX + fillW - knobSize * 0.5).rounded()
        let knobY = (trackY + 3 - knobSize * 0.5).rounded()
        scrubKnobLayer.cornerRadius = knobSize * 0.5
        scrubKnobLayer.frame = NSRect(x: knobX, y: knobY, width: knobSize, height: knobSize)
        scrubKnobLayer.isHidden = (tw < 20)
        CATransaction.commit()

        if t.duration > 0 {
            timeLabel.stringValue = "\(MediaFiles.formatTime(displayCur)) / \(MediaFiles.formatTime(t.duration))"
        } else {
            timeLabel.stringValue = MediaFiles.formatTime(displayCur)
        }
    }

    private var lastLayoutWidth: CGFloat = 0
    private var lastLayoutHeight: CGFloat = 0
    private var lastBleedRight: CGFloat = 0
    private var lastBleedBottom: CGFloat = 0

    func relayoutCurrentBounds() {
        let w = lastLayoutWidth > 0 ? lastLayoutWidth : view.bounds.width
        let h = lastLayoutHeight > 0 ? lastLayoutHeight : view.bounds.height
        guard w > 0, h > 0 else { return }
        layoutSubviews(width: w, height: h, bleedRight: lastBleedRight, bleedBottom: lastBleedBottom)
    }

    func layoutSubviews(width w: CGFloat, height h: CGFloat, bleedRight: CGFloat = 0, bleedBottom: CGFloat = 0) {
        lastLayoutWidth = w
        lastLayoutHeight = h
        lastBleedRight = bleedRight
        lastBleedBottom = bleedBottom

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let hostBounds = NSRect(x: 0, y: 0, width: w + bleedRight, height: h + bleedBottom)
        let uiBounds = NSRect(x: 0, y: bleedBottom, width: w, height: h)
        videoHost.frame = hostBounds
        if playerLayer != nil || imageLayer != nil {
            updateVideoFrame(width: hostBounds.width, height: hostBounds.height)
        }
        emptyOverlay.frame = uiBounds
        dropHighlight.frame = uiBounds
        loadingOverlay.frame = uiBounds

        let centerY = h * 0.5
        loadingSpinner.frame = NSRect(x: ((w - 24) * 0.5).rounded(), y: (centerY + 14).rounded(), width: 24, height: 24)
        loadingTitle.frame = NSRect(x: 12, y: (centerY - 14).rounded(), width: max(0, w - 24), height: 20)
        loadingSub.frame = NSRect(x: 12, y: (centerY - 34).rounded(), width: max(0, w - 24), height: 18)

        let dpW = min(max(120, w - 24), 168)
        dropPill.frame = NSRect(x: ((w - dpW) * 0.5).rounded(), y: ((h - 32) * 0.5).rounded(), width: dpW, height: 32)
        if dropPillContent !== dropPill {
            dropPillContent.frame = dropPill.bounds
        }
        dropLabel.frame = NSRect(x: 8, y: 7, width: dpW - 16, height: 18)

        emptyIcon.frame = NSRect(x: ((w - 36) * 0.5).rounded(), y: (centerY + 12).rounded(), width: 36, height: 36)
        emptyTitle.frame = NSRect(x: 10, y: (centerY - 14).rounded(), width: max(0, w - 20), height: 20)
        emptySub.frame = NSRect(x: 10, y: (centerY - 34).rounded(), width: max(0, w - 20), height: 18)

        let showClose = (delegate?.totalTileCount ?? 1) > 1
        let actW: CGFloat = showClose ? 92 : 64
        emptyActions.frame = NSRect(x: ((w - actW) * 0.5).rounded(), y: 14, width: actW, height: 28)
        emptySplitH.frame = NSRect(x: 4, y: 1, width: 26, height: 26)
        emptySplitV.frame = NSRect(x: 34, y: 1, width: 26, height: 26)
        emptyClose.frame = NSRect(x: 62, y: 1, width: 26, height: 26)
        emptyClose.isHidden = !showClose

        // Bottom bar: 56pt tall for videos (larger Play button + 6pt track + 12pt knob), 36pt compact filename bar for photos
        let bInset: CGFloat = 10
        let bW = max(0, w - bInset * 2)
        let bH: CGFloat = isImage ? 36 : 56
        hoverBottomBar.frame = NSRect(x: bInset, y: bleedBottom + bInset, width: bW, height: bH)
        if hoverBottomBarContent !== hoverBottomBar {
            hoverBottomBarContent.frame = hoverBottomBar.bounds
        }

        if isImage {
            btnTilePlay.isHidden = true
            timeLabel.isHidden = true
            scrubTrackLayer.isHidden = true
            scrubFillLayer.isHidden = true
            scrubKnobLayer.isHidden = true
            titleLabel.frame = NSRect(x: 14, y: 9, width: max(0, bW - 28), height: 18)
        } else {
            btnTilePlay.isHidden = false
            scrubTrackLayer.isHidden = false
            scrubFillLayer.isHidden = false
            btnTilePlay.frame = NSRect(x: 10, y: 23, width: 28, height: 28)

            let showTime = bW >= 195
            timeLabel.isHidden = !showTime
            let timeW: CGFloat = showTime ? 84 : 0
            if showTime {
                timeLabel.frame = NSRect(x: max(0, bW - timeW - 14), y: 28, width: timeW, height: 18)
            }
            titleLabel.frame = NSRect(x: 42, y: 28, width: max(0, bW - 50 - timeW - (showTime ? 8 : 6)), height: 18)

            let trackX: CGFloat = 14
            let trackY: CGFloat = 12
            let trackW = max(0, bW - 28)
            scrubTrackLayer.frame = NSRect(x: trackX, y: trackY, width: trackW, height: 6)
            updateScrubVisual(trackX: trackX, trackY: trackY, trackW: trackW)
        }

        // Per-tile hover options bar: 48pt tall, full tile width matching bottom bar, centered icons, 10pt gap above bottom bar
        let rawGroups: [[NSButton]]
        let btnSz: CGFloat
        let iconPt: CGFloat
        let btnGap: CGFloat
        let sepStride: CGFloat
        let sepH: CGFloat

        if bW < 116 {
            rawGroups = [
                [btnPick, btnMute],
                [btnClose]
            ]
            btnSz = 24
            iconPt = 12
            btnGap = 1
            sepStride = 6
            sepH = 16
        } else if bW < 172 {
            rawGroups = [
                [btnPick, btnMute],
                [btnFocus, btnClose]
            ]
            btnSz = 24
            iconPt = 12
            btnGap = 1
            sepStride = 6
            sepH = 16
        } else if bW < 258 {
            rawGroups = [
                [btnPick, btnMute],
                [btnResetZoom],
                [btnFocus, btnClose]
            ]
            btnSz = 24
            iconPt = 12
            btnGap = 1
            sepStride = 6
            sepH = 16
        } else if bW < 328 {
            rawGroups = [
                [btnPick, btnMute],
                [btnZoomOut, btnResetZoom, btnZoomIn],
                [btnFit],
                [btnSplitH],
                [btnFocus, btnClose]
            ]
            btnSz = 24
            iconPt = 12
            btnGap = 1
            sepStride = 6
            sepH = 16
        } else if bW < 384 {
            rawGroups = [
                [btnPick, btnMute, btnSolo],
                [btnZoomOut, btnResetZoom, btnZoomIn],
                [btnResetPan, btnFit],
                [btnSplitH, btnSplitV],
                [btnFocus, btnClose]
            ]
            btnSz = 24
            iconPt = 13
            btnGap = 1
            sepStride = 6
            sepH = 18
        } else if bW < 444 {
            rawGroups = [
                [btnPick, btnMute, btnSolo],
                [btnZoomOut, btnResetZoom, btnZoomIn],
                [btnResetPan, btnFit],
                [btnSplitH, btnSplitV],
                [btnFocus, btnClose]
            ]
            btnSz = 28
            iconPt = 14
            btnGap = 1
            sepStride = 7
            sepH = 20
        } else {
            rawGroups = [
                [btnPick, btnMute, btnSolo],
                [btnZoomOut, btnResetZoom, btnZoomIn],
                [btnResetPan, btnFit],
                [btnSplitH, btnSplitV],
                [btnFocus, btnClose]
            ]
            btnSz = 32
            iconPt = 16
            btnGap = 2
            sepStride = 9
            sepH = 22
        }

        // Photo tiles omit audio controls (Mute & Solo) cleanly
        let groups: [[NSButton]] = isImage
            ? rawGroups.map { $0.filter { $0 !== btnMute && $0 !== btnSolo } }.filter { !$0.isEmpty }
            : rawGroups

        applyHoverButtonIconSize(iconPt)

        let visibleSet = Set(groups.flatMap { $0 }.map { ObjectIdentifier($0) })
        for btn in topBtns where !visibleSet.contains(ObjectIdentifier(btn)) {
            btn.isHidden = true
        }

        let pillH: CGFloat = 48
        let sepCount = max(0, groups.count - 1)
        for (i, sep) in hoverPillSeps.enumerated() {
            sep.isHidden = i >= sepCount
        }

        // Measure inner button row width and center it neatly inside the full-width 48pt bar
        var contentW: CGFloat = 0
        for (gIdx, grp) in groups.enumerated() {
            contentW += CGFloat(grp.count) * btnSz + CGFloat(max(0, grp.count - 1)) * btnGap
            if gIdx < sepCount { contentW += sepStride }
        }

        var curX = max(8, ((bW - contentW) * 0.5).rounded())
        let btnY = ((pillH - btnSz) * 0.5).rounded()
        let sepY = ((pillH - sepH) * 0.5).rounded()

        for (gIdx, grp) in groups.enumerated() {
            for (jIdx, btn) in grp.enumerated() {
                btn.isHidden = false
                btn.layer?.cornerRadius = btnSz >= 30 ? 8 : 6
                btn.frame = NSRect(x: curX, y: btnY, width: btnSz, height: btnSz)
                curX += btnSz + (jIdx < grp.count - 1 ? btnGap : 0)
            }
            if gIdx < sepCount && gIdx < hoverPillSeps.count {
                let sepX = curX + floor(sepStride * 0.5)
                hoverPillSeps[gIdx].frame = NSRect(x: sepX, y: sepY, width: 1, height: sepH)
                curX += sepStride
            }
        }

        let desiredPillY = bleedBottom + bInset + bH + 10
        let pillY = max(bleedBottom + 6, min(desiredPillY, max(bleedBottom + 6, bleedBottom + h - pillH - 6)))
        hoverTopBar.frame = NSRect(x: bInset, y: pillY, width: bW, height: pillH)
        if hoverTopBarContent !== hoverTopBar {
            hoverTopBarContent.frame = hoverTopBar.bounds
        }

        CATransaction.commit()
    }
}
