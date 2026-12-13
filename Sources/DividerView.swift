import AppKit
import QuartzCore

@MainActor
protocol MosaicDividerDelegate: AnyObject {
    var isManualHideActive: Bool { get }
    func dividerDidHover(_ splitId: String, entered: Bool)
    func dividerDidDoubleClick(_ splitId: String)
    func dividerDidBeginDrag(_ splitId: String)
    func dividerDidDrag(_ splitId: String, event: NSEvent)
    func dividerDidEndDrag(_ splitId: String)
}

@MainActor
final class MosaicDividerView: NSView {
    let splitId: String
    var node: LayoutNode
    weak var delegate: MosaicDividerDelegate?

    let lineLayer = CALayer()
    let gripLayer = CALayer()
    private var trackingAreaRef: NSTrackingArea?

    init(node: LayoutNode, delegate: MosaicDividerDelegate?) {
        self.splitId = node.id
        self.node = node
        self.delegate = delegate
        super.init(frame: NSRect(x: 0, y: 0, width: AppConstants.dividerHitSize, height: 100))

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        lineLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.80).cgColor
        lineLayer.opacity = 0.0
        layer?.addSublayer(lineLayer)

        gripLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.95).cgColor
        gripLayer.cornerRadius = 2.5
        gripLayer.opacity = 0.0
        layer?.addSublayer(gripLayer)

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func updateGeometry(frame newFrame: NSRect, direction: SplitDirection) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = newFrame
        let dw = newFrame.width
        let dh = newFrame.height
        if direction == .horizontal {
            lineLayer.frame = NSRect(x: ((dw - 2) * 0.5).rounded(), y: 0, width: 2, height: dh)
            let gripH = min(44, max(16, (dh * 0.16).rounded()))
            gripLayer.frame = NSRect(x: ((dw - 4) * 0.5).rounded(), y: ((dh - gripH) * 0.5).rounded(), width: 4, height: gripH)
        } else {
            lineLayer.frame = NSRect(x: 0, y: ((dh - 2) * 0.5).rounded(), width: dw, height: 2)
            let gripW = min(44, max(16, (dw * 0.16).rounded()))
            gripLayer.frame = NSRect(x: ((dw - gripW) * 0.5).rounded(), y: ((dh - 4) * 0.5).rounded(), width: gripW, height: 4)
        }
        CATransaction.commit()
    }

    func updateAppearance(hovered: Bool, dragging: Bool, snapped: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dragging && snapped {
            lineLayer.backgroundColor = NSColor(red: 52 / 255, green: 211 / 255, blue: 153 / 255, alpha: 0.98).cgColor
            gripLayer.backgroundColor = NSColor(red: 110 / 255, green: 231 / 255, blue: 183 / 255, alpha: 1.0).cgColor
            lineLayer.opacity = 1.0
            gripLayer.opacity = 1.0
        } else if dragging {
            lineLayer.backgroundColor = NSColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 0.95).cgColor
            gripLayer.backgroundColor = NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1.0).cgColor
            lineLayer.opacity = 1.0
            gripLayer.opacity = 1.0
        } else if hovered {
            lineLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.55).cgColor
            gripLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.92).cgColor
            lineLayer.opacity = 1.0
            gripLayer.opacity = 1.0
        } else {
            lineLayer.opacity = 0.0
            gripLayer.opacity = 0.0
        }
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        guard let delegate, !delegate.isManualHideActive else { return }
        delegate.dividerDidHover(splitId, entered: true)
    }

    override func mouseExited(with event: NSEvent) {
        delegate?.dividerDidHover(splitId, entered: false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            delegate?.dividerDidDoubleClick(splitId)
            return
        }
        delegate?.dividerDidBeginDrag(splitId)
    }

    override func mouseDragged(with event: NSEvent) {
        delegate?.dividerDidDrag(splitId, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        delegate?.dividerDidEndDrag(splitId)
    }
}
