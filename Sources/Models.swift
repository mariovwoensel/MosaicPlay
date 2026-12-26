import AppKit
import Foundation
import IOKit.pwr_mgt
import UniformTypeIdentifiers

enum AppConstants {
    static let appName = "MosaicPlay"
    static let bundleIdentifier = "com.mosaicplay.app"
    static let fallbackVersion = "13.13"
    static let nativeVideoExtensions: Set<String> = ["mp4", "mov", "m4v", "3gp"]
    static let ffmpegVideoExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "ts", "mts", "m2ts",
        "ogv", "mpeg", "mpg", "vob", "asf", "divx", "f4v"
    ]
    static let supportedExtensions: Set<String> = nativeVideoExtensions.union(ffmpegVideoExtensions)
    static let staticImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp"
    ]
    static let supportedMediaExtensions: Set<String> = supportedExtensions.union(staticImageExtensions)
    static let maxTiles = 16
    static let maxImportedWindows = 16
    static let minRatio: CGFloat = 0.08
    static let maxRatio: CGFloat = 0.92
    static let minZoom: CGFloat = 0.4
    static let maxZoom: CGFloat = 4.0
    static let zoomStep: CGFloat = 0.2
    static let dividerHitSize: CGFloat = 12
    static let videoSnapPx: CGFloat = 10
    static let autoHideDelay: TimeInterval = 2.2
    static let speedSteps: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let appcastFeedURL = "https://github.com/mariovwoensel/MosaicPlay/releases/latest/download/appcast.xml"

    static var appVersion: String {
        if let info = Bundle.main.infoDictionary,
           let bid = info["CFBundleIdentifier"] as? String,
           bid == bundleIdentifier,
           let ver = info["CFBundleShortVersionString"] as? String,
           !ver.isEmpty {
            return ver
        }
        return fallbackVersion
    }
}

enum SplitDirection: String, Codable, Sendable {
    case horizontal // left | right
    case vertical   // top / bottom
}

enum FitMode: String, Codable, Sendable {
    case fill
    case fit
}

enum MediaPickerKind: Sendable {
    case videosOnly
    case photosOnly
    case foldersOnly
    case allMedia
}

enum LayoutPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    // Default Top Bar (6)
    case twoCol            = "2col"
    case threeCol          = "3col"
    case fourCol           = "4col"
    case onePlusTwo        = "1+2"
    case onePlusFour       = "1+4"
    case twoByTwo          = "2x2"
    // Default Layouts Menu (10)
    case single            = "1x1"
    case onePlusTwoStacked = "1+2s"
    case twoRows           = "2row"
    case centerStage       = "center3"
    case cinemaThree       = "cinema4"
    case centerCockpit     = "center5"
    case threeByTwo        = "3x2"
    case fourByTwo         = "4x2"
    case threeByThree      = "3x3"
    case sixByTwo          = "6x2"

    static let defaultPreset: LayoutPreset = .twoCol
    static let defaultOrder: [LayoutPreset] = LayoutPreset.allCases
    static let topBarCount: Int = 6

    var id: String { rawValue }

    var tileCount: Int {
        switch self {
        case .single:
            return 1
        case .twoCol, .twoRows:
            return 2
        case .threeCol, .onePlusTwo, .onePlusTwoStacked, .centerStage:
            return 3
        case .fourCol, .twoByTwo, .cinemaThree:
            return 4
        case .onePlusFour, .centerCockpit:
            return 5
        case .threeByTwo:
            return 6
        case .fourByTwo:
            return 8
        case .threeByThree:
            return 9
        case .sixByTwo:
            return 12
        }
    }

    var menuTitle: String {
        switch self {
        case .single:            return "1×1 Grid"
        case .twoCol:            return "2 Columns"
        case .threeCol:          return "3 Columns"
        case .fourCol:           return "4 Columns"
        case .onePlusTwo:        return "1 Big + 2 Columns"
        case .onePlusTwoStacked: return "1 Big + 2 Stacked"
        case .onePlusFour:       return "1 Big + 2×2 Grid"
        case .twoByTwo:          return "2×2 Grid"
        case .twoRows:           return "2 Rows"
        case .centerStage:       return "Center Stage"
        case .cinemaThree:       return "Cinema + 3 Strip"
        case .centerCockpit:     return "Center + 4 Sides"
        case .threeByTwo:        return "3×2 Grid"
        case .fourByTwo:         return "4×2 Grid"
        case .threeByThree:      return "3×3 Grid"
        case .sixByTwo:          return "6×2 Grid"
        }
    }

    var tooltip: String {
        menuTitle
    }

    /// Normalized tile rectangles (x, y, w, h) in 0...1 top-down coordinates matching `BSPTree.buildPresetTree`.
    var normalizedRects: [(CGFloat, CGFloat, CGFloat, CGFloat)] {
        switch self {
        case .single:
            return [
                (0, 0, 1, 1)
            ]
        case .twoCol:
            return [
                (0, 0, 0.5, 1),
                (0.5, 0, 0.5, 1)
            ]
        case .twoRows:
            return [
                (0, 0, 1, 0.5),
                (0, 0.5, 1, 0.5)
            ]
        case .threeCol:
            return [
                (0, 0, 1.0 / 3.0, 1),
                (1.0 / 3.0, 0, 1.0 / 3.0, 1),
                (2.0 / 3.0, 0, 1.0 / 3.0, 1)
            ]
        case .fourCol:
            return [
                (0, 0, 0.25, 1),
                (0.25, 0, 0.25, 1),
                (0.5, 0, 0.25, 1),
                (0.75, 0, 0.25, 1)
            ]
        case .onePlusTwo:
            return [
                (0, 0, 0.5, 1),
                (0.5, 0, 0.25, 1),
                (0.75, 0, 0.25, 1)
            ]
        case .onePlusTwoStacked:
            return [
                (0, 0, 0.6, 1),
                (0.6, 0, 0.4, 0.5),
                (0.6, 0.5, 0.4, 0.5)
            ]
        case .onePlusFour:
            return [
                (0, 0, 0.5, 1),
                (0.5, 0, 0.25, 0.5),
                (0.75, 0, 0.25, 0.5),
                (0.5, 0.5, 0.25, 0.5),
                (0.75, 0.5, 0.25, 0.5)
            ]
        case .centerStage:
            return [
                (0, 0, 0.25, 1),
                (0.25, 0, 0.5, 1),
                (0.75, 0, 0.25, 1)
            ]
        case .cinemaThree:
            return [
                (0, 0, 1, 0.66),
                (0, 0.66, 1.0 / 3.0, 0.34),
                (1.0 / 3.0, 0.66, 1.0 / 3.0, 0.34),
                (2.0 / 3.0, 0.66, 1.0 / 3.0, 0.34)
            ]
        case .centerCockpit:
            return [
                (0, 0, 0.25, 0.5),
                (0, 0.5, 0.25, 0.5),
                (0.25, 0, 0.5, 1),
                (0.75, 0, 0.25, 0.5),
                (0.75, 0.5, 0.25, 0.5)
            ]
        case .twoByTwo:
            return [
                (0, 0, 0.5, 0.5),
                (0.5, 0, 0.5, 0.5),
                (0, 0.5, 0.5, 0.5),
                (0.5, 0.5, 0.5, 0.5)
            ]
        case .threeByTwo:
            return [
                (0, 0, 1.0 / 3.0, 0.5), (1.0 / 3.0, 0, 1.0 / 3.0, 0.5), (2.0 / 3.0, 0, 1.0 / 3.0, 0.5),
                (0, 0.5, 1.0 / 3.0, 0.5), (1.0 / 3.0, 0.5, 1.0 / 3.0, 0.5), (2.0 / 3.0, 0.5, 1.0 / 3.0, 0.5)
            ]
        case .fourByTwo:
            return [
                (0, 0, 0.25, 0.5), (0.25, 0, 0.25, 0.5), (0.5, 0, 0.25, 0.5), (0.75, 0, 0.25, 0.5),
                (0, 0.5, 0.25, 0.5), (0.25, 0.5, 0.25, 0.5), (0.5, 0.5, 0.25, 0.5), (0.75, 0.5, 0.25, 0.5)
            ]
        case .threeByThree:
            return [
                (0, 0, 1.0 / 3.0, 1.0 / 3.0), (1.0 / 3.0, 0, 1.0 / 3.0, 1.0 / 3.0), (2.0 / 3.0, 0, 1.0 / 3.0, 1.0 / 3.0),
                (0, 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0), (1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0), (2.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0),
                (0, 2.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0), (1.0 / 3.0, 2.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0), (2.0 / 3.0, 2.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0)
            ]
        case .sixByTwo:
            return [
                (0, 0, 1.0 / 6.0, 0.5), (1.0 / 6.0, 0, 1.0 / 6.0, 0.5), (2.0 / 6.0, 0, 1.0 / 6.0, 0.5),
                (3.0 / 6.0, 0, 1.0 / 6.0, 0.5), (4.0 / 6.0, 0, 1.0 / 6.0, 0.5), (5.0 / 6.0, 0, 1.0 / 6.0, 0.5),
                (0, 0.5, 1.0 / 6.0, 0.5), (1.0 / 6.0, 0.5, 1.0 / 6.0, 0.5), (2.0 / 6.0, 0.5, 1.0 / 6.0, 0.5),
                (3.0 / 6.0, 0.5, 1.0 / 6.0, 0.5), (4.0 / 6.0, 0.5, 1.0 / 6.0, 0.5), (5.0 / 6.0, 0.5, 1.0 / 6.0, 0.5)
            ]
        }
    }

    /// Gap-aware BSP rectangles inside `(0, 0, width, height)` so every equal column/row has exact identical size.
    func iconRects(inWidth width: CGFloat, height: CGFloat, gap: CGFloat) -> [CGRect] {
        var out: [CGRect] = []
        func splitH(_ r: CGRect, _ ratio: CGFloat) -> (CGRect, CGRect) {
            let avail = max(0, r.width - gap)
            let w1 = avail * ratio
            let w2 = max(0, avail - w1)
            return (
                CGRect(x: r.minX, y: r.minY, width: w1, height: r.height),
                CGRect(x: r.minX + w1 + gap, y: r.minY, width: w2, height: r.height)
            )
        }
        func splitV(_ r: CGRect, _ ratio: CGFloat) -> (CGRect, CGRect) {
            let avail = max(0, r.height - gap)
            let h1 = avail * ratio
            let h2 = max(0, avail - h1)
            return (
                CGRect(x: r.minX, y: r.minY, width: r.width, height: h1),
                CGRect(x: r.minX, y: r.minY + h1 + gap, width: r.width, height: h2)
            )
        }
        func splitCols(_ r: CGRect, _ count: Int) -> [CGRect] {
            let avail = max(0, r.width - gap * CGFloat(count - 1))
            let cw = avail / CGFloat(count)
            return (0..<count).map { i in
                CGRect(x: r.minX + CGFloat(i) * (cw + gap), y: r.minY, width: cw, height: r.height)
            }
        }
        func splitRows(_ r: CGRect, _ count: Int) -> [CGRect] {
            let avail = max(0, r.height - gap * CGFloat(count - 1))
            let ch = avail / CGFloat(count)
            return (0..<count).map { i in
                CGRect(x: r.minX, y: r.minY + CGFloat(i) * (ch + gap), width: r.width, height: ch)
            }
        }

        let full = CGRect(x: 0, y: 0, width: width, height: height)
        switch self {
        case .single:
            out = [full]
        case .twoCol:
            out = splitCols(full, 2)
        case .twoRows:
            out = splitRows(full, 2)
        case .threeCol:
            out = splitCols(full, 3)
        case .fourCol:
            out = splitCols(full, 4)
        case .onePlusTwo:
            let (big, right) = splitH(full, 0.5)
            out = [big] + splitCols(right, 2)
        case .onePlusTwoStacked:
            let (big, right) = splitH(full, 0.6)
            out = [big] + splitRows(right, 2)
        case .onePlusFour:
            let (big, right) = splitH(full, 0.5)
            let rows = splitRows(right, 2)
            out = [big] + splitCols(rows[0], 2) + splitCols(rows[1], 2)
        case .centerStage:
            let avail = max(0, full.width - gap * 2)
            let sideW = avail * 0.25
            let heroW = avail * 0.5
            out = [
                CGRect(x: 0, y: 0, width: sideW, height: height),
                CGRect(x: sideW + gap, y: 0, width: heroW, height: height),
                CGRect(x: sideW + gap + heroW + gap, y: 0, width: sideW, height: height)
            ]
        case .cinemaThree:
            let (hero, strip) = splitV(full, 0.66)
            out = [hero] + splitCols(strip, 3)
        case .centerCockpit:
            let avail = max(0, full.width - gap * 2)
            let sideW = avail * 0.25
            let heroW = avail * 0.5
            let leftCol = CGRect(x: 0, y: 0, width: sideW, height: height)
            let hero = CGRect(x: sideW + gap, y: 0, width: heroW, height: height)
            let rightCol = CGRect(x: sideW + gap + heroW + gap, y: 0, width: sideW, height: height)
            out = splitRows(leftCol, 2) + [hero] + splitRows(rightCol, 2)
        case .twoByTwo:
            let rows = splitRows(full, 2)
            out = splitCols(rows[0], 2) + splitCols(rows[1], 2)
        case .threeByTwo:
            let rows = splitRows(full, 2)
            out = splitCols(rows[0], 3) + splitCols(rows[1], 3)
        case .fourByTwo:
            let rows = splitRows(full, 2)
            out = splitCols(rows[0], 4) + splitCols(rows[1], 4)
        case .threeByThree:
            let rows = splitRows(full, 3)
            out = splitCols(rows[0], 3) + splitCols(rows[1], 3) + splitCols(rows[2], 3)
        case .sixByTwo:
            let rows = splitRows(full, 2)
            let colGap = min(gap, 1)
            func splitCols6(_ r: CGRect) -> [CGRect] {
                let avail = max(0, r.width - colGap * 5)
                let cw = avail / 6
                return (0..<6).map { i in
                    CGRect(x: r.minX + CGFloat(i) * (cw + colGap), y: r.minY, width: cw, height: r.height)
                }
            }
            out = splitCols6(rows[0]) + splitCols6(rows[1])
        }
        return out
    }

    @MainActor
    func makeMenuIconImage(width: CGFloat = 20, height: CGFloat = 14) -> NSImage {
        let pad: CGFloat = 1
        let gap: CGFloat = 1.5
        let innerW = width - pad * 2
        let innerH = height - pad * 2
        let rects = iconRects(inWidth: innerW, height: innerH, gap: gap)
        let img = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            for r in rects {
                let x = pad + r.minX
                let y = pad + r.minY
                let w = max(2, r.width)
                let h = max(2, r.height)
                let box = NSRect(x: x + 0.5, y: y + 0.5, width: max(1, w - 1), height: max(1, h - 1))
                let path = NSBezierPath(roundedRect: box, xRadius: 1, yRadius: 1)
                NSColor.labelColor.withAlphaComponent(0.18).setFill()
                path.fill()
                NSColor.labelColor.withAlphaComponent(0.92).setStroke()
                path.lineWidth = 1
                path.stroke()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Top-Down Geometry Helpers

struct TopDownRect: Sendable {
    var x: CGFloat
    var y: CGFloat
    var w: CGFloat
    var h: CGFloat

    var area: CGFloat { w * h }

    func contains(_ pt: CGPoint) -> Bool {
        pt.x >= x && pt.x <= x + w && pt.y >= y && pt.y <= y + h
    }

    func containsHalfOpen(_ pt: CGPoint) -> Bool {
        pt.x >= x && pt.x < x + w && pt.y >= y && pt.y < y + h
    }

    /// Converts top-down pixel rect to AppKit bottom-up NSRect using exact integer edges (zero sub-pixel seam).
    func toAppKitRect(parentHeight: CGFloat) -> NSRect {
        let x0 = x.rounded()
        let x1 = (x + w).rounded()
        let yTop = y.rounded()
        let yBot = (y + h).rounded()
        return NSRect(
            x: x0,
            y: parentHeight.rounded() - yBot,
            width: max(0, x1 - x0),
            height: max(0, yBot - yTop)
        )
    }
}

struct DividerLayoutInfo {
    let node: LayoutNode
    let direction: SplitDirection
    let parentRect: TopDownRect
    let hitRect: TopDownRect
}

struct VideoSnapResult: Sendable {
    let ratio: CGFloat
    let label: String
}

// MARK: - BSP Tiling Tree

final class LayoutNode {
    enum Kind {
        case leaf
        case split
    }

    let kind: Kind
    var id: String
    var direction: SplitDirection
    var ratio: CGFloat
    var defaultRatio: CGFloat
    var first: LayoutNode?
    var second: LayoutNode?

    init(leafId: String) {
        self.kind = .leaf
        self.id = leafId
        self.direction = .horizontal
        self.ratio = 0.5
        self.defaultRatio = 0.5
    }

    init(
        splitId: String,
        direction: SplitDirection,
        ratio: CGFloat,
        first: LayoutNode,
        second: LayoutNode,
        defaultRatio: CGFloat? = nil
    ) {
        self.kind = .split
        self.id = splitId
        self.direction = direction
        self.ratio = ratio
        self.defaultRatio = defaultRatio ?? ratio
        self.first = first
        self.second = second
    }
}

enum BSPTree {
    @MainActor private static var counter = 1

    @MainActor static func nextId(_ prefix: String) -> String {
        let val = counter
        counter += 1
        return "\(prefix)-\(val)"
    }

    @MainActor static func makeLeaf(_ id: String? = nil) -> LayoutNode {
        LayoutNode(leafId: id ?? nextId("tile"))
    }

    @MainActor static func makeSplit(
        _ direction: SplitDirection,
        ratio: CGFloat,
        first: LayoutNode,
        second: LayoutNode,
        defaultRatio: CGFloat? = nil
    ) -> LayoutNode {
        LayoutNode(
            splitId: nextId("div"),
            direction: direction,
            ratio: ratio,
            first: first,
            second: second,
            defaultRatio: defaultRatio ?? ratio
        )
    }

    static func collectLeaves(_ node: LayoutNode?) -> [String] {
        guard let node else { return [] }
        if node.kind == .leaf { return [node.id] }
        return collectLeaves(node.first) + collectLeaves(node.second)
    }

    static func collectSplits(_ node: LayoutNode?) -> [LayoutNode] {
        guard let node, node.kind == .split else { return [] }
        return [node] + collectSplits(node.first) + collectSplits(node.second)
    }

    @MainActor
    static func splitLeaf(in root: LayoutNode, targetId: String, direction: SplitDirection, ratio: CGFloat = 0.5) -> (root: LayoutNode, newLeafId: String?) {
        if root.kind == .leaf {
            if root.id == targetId {
                let fresh = makeLeaf()
                let split = makeSplit(direction, ratio: ratio, first: root, second: fresh, defaultRatio: 0.5)
                return (split, fresh.id)
            }
            return (root, nil)
        }
        if let f = root.first {
            let res = splitLeaf(in: f, targetId: targetId, direction: direction, ratio: ratio)
            if let newId = res.newLeafId {
                root.first = res.root
                return (root, newId)
            }
        }
        if let s = root.second {
            let res = splitLeaf(in: s, targetId: targetId, direction: direction, ratio: ratio)
            if let newId = res.newLeafId {
                root.second = res.root
                return (root, newId)
            }
        }
        return (root, nil)
    }

    static func removeLeaf(in root: LayoutNode, targetId: String) -> (root: LayoutNode, removed: Bool) {
        guard root.kind == .split, let f = root.first, let s = root.second else {
            return (root, false)
        }
        if f.kind == .leaf && f.id == targetId { return (s, true) }
        if s.kind == .leaf && s.id == targetId { return (f, true) }

        let r1 = removeLeaf(in: f, targetId: targetId)
        if r1.removed {
            root.first = r1.root
            return (root, true)
        }
        let r2 = removeLeaf(in: s, targetId: targetId)
        if r2.removed {
            root.second = r2.root
            return (root, true)
        }
        return (root, false)
    }

    static func swapLeafIds(in node: LayoutNode?, idA: String, idB: String) {
        guard let node else { return }
        if node.kind == .leaf {
            if node.id == idA { node.id = idB }
            else if node.id == idB { node.id = idA }
            return
        }
        swapLeafIds(in: node.first, idA: idA, idB: idB)
        swapLeafIds(in: node.second, idA: idA, idB: idB)
    }

    static func resetRatios(in node: LayoutNode?) {
        guard let node, node.kind == .split else { return }
        node.ratio = node.defaultRatio
        resetRatios(in: node.first)
        resetRatios(in: node.second)
    }

    /// Returns the minimum span (width for `.horizontal`, height for `.vertical`) required by `node`
    /// so every leaf inside it keeps at least `minLeafW × minLeafH` (plus inter-tile gaps).
    static func minRequiredSpan(
        node: LayoutNode?,
        direction: SplitDirection,
        gapPx: CGFloat,
        minLeafW: CGFloat,
        minLeafH: CGFloat
    ) -> CGFloat {
        let leafMin = (direction == .horizontal) ? minLeafW : minLeafH
        guard let node else { return leafMin }
        if node.kind == .leaf { return leafMin }
        let firstMin = minRequiredSpan(
            node: node.first,
            direction: direction,
            gapPx: gapPx,
            minLeafW: minLeafW,
            minLeafH: minLeafH
        )
        let secondMin = minRequiredSpan(
            node: node.second,
            direction: direction,
            gapPx: gapPx,
            minLeafW: minLeafW,
            minLeafH: minLeafH
        )
        if node.direction == direction {
            return firstMin + secondMin + gapPx
        }
        return max(firstMin, secondMin)
    }

    /// Computes exact integer-snapped tile & divider geometry so adjacent tiles have zero seam
    /// and deeply nested splits never collapse a leaf to zero width or height.
    static func computeLayout(
        node: LayoutNode?,
        rect: TopDownRect,
        gapPx: CGFloat,
        leafRects: inout [String: TopDownRect],
        dividerRects: inout [String: DividerLayoutInfo]
    ) {
        guard let node else { return }
        if node.kind == .leaf {
            leafRects[node.id] = rect
            return
        }
        let r = min(max(node.ratio, AppConstants.minRatio), AppConstants.maxRatio)
        let minLeafW: CGFloat = 32
        let minLeafH: CGFloat = 24
        if node.direction == .horizontal {
            let availW = max(0, rect.w - gapPx)
            let minFirst = minRequiredSpan(
                node: node.first,
                direction: .horizontal,
                gapPx: gapPx,
                minLeafW: minLeafW,
                minLeafH: minLeafH
            )
            let minSecond = minRequiredSpan(
                node: node.second,
                direction: .horizontal,
                gapPx: gapPx,
                minLeafW: minLeafW,
                minLeafH: minLeafH
            )
            let w1: CGFloat
            if availW <= 0 {
                w1 = 0
            } else if minFirst + minSecond <= availW {
                let rawW1 = (availW * r).rounded()
                let lo = minFirst.rounded(.up)
                let hi = max(lo, (availW - minSecond).rounded(.down))
                w1 = min(max(rawW1, lo), hi)
            } else if availW >= 2 {
                let scale = availW / max(1, minFirst + minSecond)
                let scaledFirst = max(1, (minFirst * scale).rounded(.down))
                let scaledSecond = max(1, (minSecond * scale).rounded(.down))
                let lo = min(scaledFirst, availW - 1)
                let hi = max(lo, availW - scaledSecond)
                let rawW1 = (availW * r).rounded()
                w1 = min(max(rawW1, lo), hi)
            } else {
                w1 = (availW * r).rounded()
            }
            let w2 = max(0, availW - w1)
            let splitX = rect.x + w1 + gapPx * 0.5
            dividerRects[node.id] = DividerLayoutInfo(
                node: node,
                direction: .horizontal,
                parentRect: rect,
                hitRect: TopDownRect(
                    x: splitX - AppConstants.dividerHitSize * 0.5,
                    y: rect.y,
                    w: AppConstants.dividerHitSize,
                    h: rect.h
                )
            )
            computeLayout(
                node: node.first,
                rect: TopDownRect(x: rect.x, y: rect.y, w: w1, h: rect.h),
                gapPx: gapPx,
                leafRects: &leafRects,
                dividerRects: &dividerRects
            )
            computeLayout(
                node: node.second,
                rect: TopDownRect(x: rect.x + w1 + gapPx, y: rect.y, w: w2, h: rect.h),
                gapPx: gapPx,
                leafRects: &leafRects,
                dividerRects: &dividerRects
            )
        } else {
            let availH = max(0, rect.h - gapPx)
            let minFirst = minRequiredSpan(
                node: node.first,
                direction: .vertical,
                gapPx: gapPx,
                minLeafW: minLeafW,
                minLeafH: minLeafH
            )
            let minSecond = minRequiredSpan(
                node: node.second,
                direction: .vertical,
                gapPx: gapPx,
                minLeafW: minLeafW,
                minLeafH: minLeafH
            )
            let h1: CGFloat
            if availH <= 0 {
                h1 = 0
            } else if minFirst + minSecond <= availH {
                let rawH1 = (availH * r).rounded()
                let lo = minFirst.rounded(.up)
                let hi = max(lo, (availH - minSecond).rounded(.down))
                h1 = min(max(rawH1, lo), hi)
            } else if availH >= 2 {
                let scale = availH / max(1, minFirst + minSecond)
                let scaledFirst = max(1, (minFirst * scale).rounded(.down))
                let scaledSecond = max(1, (minSecond * scale).rounded(.down))
                let lo = min(scaledFirst, availH - 1)
                let hi = max(lo, availH - scaledSecond)
                let rawH1 = (availH * r).rounded()
                h1 = min(max(rawH1, lo), hi)
            } else {
                h1 = (availH * r).rounded()
            }
            let h2 = max(0, availH - h1)
            let splitY = rect.y + h1 + gapPx * 0.5
            dividerRects[node.id] = DividerLayoutInfo(
                node: node,
                direction: .vertical,
                parentRect: rect,
                hitRect: TopDownRect(
                    x: rect.x,
                    y: splitY - AppConstants.dividerHitSize * 0.5,
                    w: rect.w,
                    h: AppConstants.dividerHitSize
                )
            )
            computeLayout(
                node: node.first,
                rect: TopDownRect(x: rect.x, y: rect.y, w: rect.w, h: h1),
                gapPx: gapPx,
                leafRects: &leafRects,
                dividerRects: &dividerRects
            )
            computeLayout(
                node: node.second,
                rect: TopDownRect(x: rect.x, y: rect.y + h1 + gapPx, w: rect.w, h: h2),
                gapPx: gapPx,
                leafRects: &leafRects,
                dividerRects: &dividerRects
            )
        }
    }

    static func collectBorderLeaves(
        node: LayoutNode?,
        direction: SplitDirection,
        atEndEdge: Bool,
        fraction: CGFloat,
        out: inout [(id: String, frac: CGFloat)]
    ) {
        guard let node else { return }
        if node.kind == .leaf {
            out.append((node.id, fraction))
            return
        }
        if node.direction == direction {
            let r = min(max(node.ratio, AppConstants.minRatio), AppConstants.maxRatio)
            if atEndEdge {
                collectBorderLeaves(node: node.second, direction: direction, atEndEdge: true, fraction: fraction * (1 - r), out: &out)
            } else {
                collectBorderLeaves(node: node.first, direction: direction, atEndEdge: false, fraction: fraction * r, out: &out)
            }
        } else {
            collectBorderLeaves(node: node.first, direction: direction, atEndEdge: atEndEdge, fraction: fraction, out: &out)
            collectBorderLeaves(node: node.second, direction: direction, atEndEdge: atEndEdge, fraction: fraction, out: &out)
        }
    }

    @MainActor
    static func buildPresetTree(_ preset: LayoutPreset, reuseIds: [String]) -> LayoutNode {
        var idx = 0
        func nextLeaf() -> LayoutNode {
            if idx < reuseIds.count {
                let id = reuseIds[idx]
                idx += 1
                return makeLeaf(id)
            }
            return makeLeaf()
        }

        switch preset {
        case .single:
            return nextLeaf()
        case .twoCol:
            return makeSplit(
                .horizontal, ratio: 0.5,
                first: nextLeaf(),
                second: nextLeaf(),
                defaultRatio: 0.5
            )
        case .twoRows:
            return makeSplit(
                .vertical, ratio: 0.5,
                first: nextLeaf(),
                second: nextLeaf(),
                defaultRatio: 0.5
            )
        case .onePlusTwo:
            return makeSplit(
                .horizontal, ratio: 0.5,
                first: nextLeaf(),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
            )
        case .onePlusTwoStacked:
            return makeSplit(
                .horizontal, ratio: 0.6,
                first: nextLeaf(),
                second: makeSplit(.vertical, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.6
            )
        case .onePlusFour:
            let big = nextLeaf()
            let topRow = makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5)
            let botRow = makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5)
            return makeSplit(
                .horizontal, ratio: 0.5,
                first: big,
                second: makeSplit(.vertical, ratio: 0.5, first: topRow, second: botRow, defaultRatio: 0.5),
                defaultRatio: 0.5
            )
        case .centerStage:
            // Allocate hero first so the first loaded video always lands in the big center tile
            let hero = nextLeaf()
            let left = nextLeaf()
            let right = nextLeaf()
            return makeSplit(
                .horizontal, ratio: 0.25,
                first: left,
                second: makeSplit(.horizontal, ratio: 2.0 / 3.0, first: hero, second: right, defaultRatio: 2.0 / 3.0),
                defaultRatio: 0.25
            )
        case .cinemaThree:
            let hero = nextLeaf()
            let b1 = nextLeaf()
            let b2 = nextLeaf()
            let b3 = nextLeaf()
            let bottomRow = makeSplit(
                .horizontal, ratio: 1.0 / 3.0,
                first: b1,
                second: makeSplit(.horizontal, ratio: 0.5, first: b2, second: b3, defaultRatio: 0.5),
                defaultRatio: 1.0 / 3.0
            )
            return makeSplit(.vertical, ratio: 0.66, first: hero, second: bottomRow, defaultRatio: 0.66)
        case .centerCockpit:
            // Allocate hero first so the first loaded video lands in the big center tile
            let hero = nextLeaf()
            let leftCol = makeSplit(.vertical, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5)
            let rightCol = makeSplit(.vertical, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5)
            return makeSplit(
                .horizontal, ratio: 0.25,
                first: leftCol,
                second: makeSplit(.horizontal, ratio: 2.0 / 3.0, first: hero, second: rightCol, defaultRatio: 2.0 / 3.0),
                defaultRatio: 0.25
            )
        case .threeCol:
            return makeSplit(
                .horizontal, ratio: 1.0 / 3.0,
                first: nextLeaf(),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 1.0 / 3.0
            )
        case .fourCol:
            return makeSplit(
                .horizontal, ratio: 0.5,
                first: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
            )
        case .twoByTwo:
            return makeSplit(
                .vertical, ratio: 0.5,
                first: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
            )
        case .threeByTwo:
            let r1 = makeSplit(.horizontal, ratio: 1.0 / 3.0, first: nextLeaf(), second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5), defaultRatio: 1.0 / 3.0)
            let r2 = makeSplit(.horizontal, ratio: 1.0 / 3.0, first: nextLeaf(), second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5), defaultRatio: 1.0 / 3.0)
            return makeSplit(.vertical, ratio: 0.5, first: r1, second: r2, defaultRatio: 0.5)
        case .fourByTwo:
            let r1 = makeSplit(
                .horizontal, ratio: 0.5,
                first: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
            )
            let r2 = makeSplit(
                .horizontal, ratio: 0.5,
                first: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
            )
            return makeSplit(.vertical, ratio: 0.5, first: r1, second: r2, defaultRatio: 0.5)
        case .threeByThree:
            func makeRow3() -> LayoutNode {
                makeSplit(
                    .horizontal, ratio: 1.0 / 3.0,
                    first: nextLeaf(),
                    second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                    defaultRatio: 1.0 / 3.0
                )
            }
            return makeSplit(
                .vertical, ratio: 1.0 / 3.0,
                first: makeRow3(),
                second: makeSplit(.vertical, ratio: 0.5, first: makeRow3(), second: makeRow3(), defaultRatio: 0.5),
                defaultRatio: 1.0 / 3.0
            )
        case .sixByTwo:
            func makeRow6() -> LayoutNode {
                let left3 = makeSplit(
                    .horizontal, ratio: 1.0 / 3.0,
                    first: nextLeaf(),
                    second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                    defaultRatio: 1.0 / 3.0
                )
                let right3 = makeSplit(
                    .horizontal, ratio: 1.0 / 3.0,
                    first: nextLeaf(),
                    second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                    defaultRatio: 1.0 / 3.0
                )
                return makeSplit(.horizontal, ratio: 0.5, first: left3, second: right3, defaultRatio: 0.5)
            }
            return makeSplit(.vertical, ratio: 0.5, first: makeRow6(), second: makeRow6(), defaultRatio: 0.5)
        }
    }
}

// MARK: - Window Frame Persistence

struct SavedRect: Codable, Sendable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double
}

struct SavedWindowPrefs: Codable, Sendable {
    var version: Int = 1
    var isMaximized: Bool
    var frame: SavedRect
}

// MARK: - Custom Layout Order Persistence

struct SavedLayoutOrder: Codable, Sendable {
    var version: Int = 1
    var order: [String]
}

enum LayoutOrderStore {
    static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppConstants.appName, isDirectory: true)
    }

    static var fileURL: URL {
        appSupportDir.appendingPathComponent("layouts.json")
    }

    static func sanitize(_ rawOrder: [String]) -> [LayoutPreset] {
        var seen = Set<LayoutPreset>()
        var result: [LayoutPreset] = []
        for raw in rawOrder {
            if let preset = LayoutPreset(rawValue: raw), seen.insert(preset).inserted {
                result.append(preset)
            }
        }
        for preset in LayoutPreset.defaultOrder where seen.insert(preset).inserted {
            result.append(preset)
        }
        return result
    }

    static func load() -> [LayoutPreset] {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(SavedLayoutOrder.self, from: data) else {
            return LayoutPreset.defaultOrder
        }
        return sanitize(saved.order)
    }

    static func save(_ order: [LayoutPreset]) {
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            let payload = SavedLayoutOrder(version: 1, order: order.map(\.rawValue))
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(payload)
            try data.write(to: fileURL, options: .atomic)
        } catch {}
    }
}

// MARK: - File & Formatting Helpers

enum MediaFiles {
    static func isSupportedVideoPath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.supportedExtensions.contains(ext)
    }

    static func isStaticImagePath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.staticImageExtensions.contains(ext)
    }

    static func isSupportedMediaPath(_ path: String) -> Bool {
        isSupportedVideoPath(path) || isStaticImagePath(path)
    }

    static func requiresFFmpeg(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.ffmpegVideoExtensions.contains(ext)
    }

    static func sortPathsNaturally(_ paths: [String]) -> [String] {
        paths.sorted { a, b in
            let nameA = (a as NSString).lastPathComponent
            let nameB = (b as NSString).lastPathComponent
            let cmp = nameA.localizedStandardCompare(nameB)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    static func allowedOpenPanelContentTypes() -> [UTType] {
        var types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .avi, .mpeg, .mpeg2TransportStream]
        let extraExts = ["mkv", "webm", "flv", "wmv", "ogv", "m2ts", "mts", "vob", "asf", "divx", "f4v", "3gp", "m4v"]
        for ext in extraExts {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }

    static func allowedImageOpenPanelContentTypes() -> [UTType] {
        var types: [UTType] = [.jpeg, .png, .heic, .heif, .webP, .tiff, .bmp]
        for ext in ["jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp"] {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }

    static func allowedAllMediaOpenPanelContentTypes() -> [UTType] {
        var types = allowedOpenPanelContentTypes()
        for t in allowedImageOpenPanelContentTypes() where !types.contains(t) {
            types.append(t)
        }
        return types
    }

    static func expandVideoPaths(
        _ inputPaths: [String],
        maxDepth: Int = 16,
        maxFiles: Int = 2000,
        shouldCancel: (() -> Bool)? = nil
    ) -> [String] {
        expandMediaPaths(
            inputPaths,
            includeVideos: true,
            includeImages: false,
            maxDepth: maxDepth,
            maxFiles: maxFiles,
            shouldCancel: shouldCancel
        )
    }

    static func expandMediaPaths(
        _ inputPaths: [String],
        includeVideos: Bool = true,
        includeImages: Bool = true,
        maxDepth: Int = 16,
        maxFiles: Int = 2000,
        shouldCancel: (() -> Bool)? = nil
    ) -> [String] {
        let fm = FileManager.default
        var results: [String] = []
        var seenFiles = Set<String>()
        var seenDirs = Set<String>()

        func matches(_ path: String) -> Bool {
            (includeVideos && isSupportedVideoPath(path)) ||
            (includeImages && isStaticImagePath(path))
        }

        func visit(_ rawPath: String, depth: Int) {
            if shouldCancel?() == true { return }
            guard results.count < maxFiles, depth <= maxDepth else { return }
            let rawURL = URL(fileURLWithPath: rawPath).standardizedFileURL
            let path = rawURL.path
            // Skip nested symlinks inside selected folders so folder import never escapes the chosen root
            if depth > 0,
               let vals = try? rawURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               vals.isSymbolicLink == true {
                return
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return }
            if isDir.boolValue {
                let canonicalDir = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard seenDirs.insert(canonicalDir).inserted else { return }
                guard let names = try? fm.contentsOfDirectory(atPath: path) else { return }
                let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                for name in sorted where !name.hasPrefix(".") {
                    if shouldCancel?() == true || results.count >= maxFiles { break }
                    visit((path as NSString).appendingPathComponent(name), depth: depth + 1)
                }
            } else if matches(path), seenFiles.insert(path).inserted {
                results.append(path)
            }
        }

        for p in inputPaths {
            if shouldCancel?() == true || results.count >= maxFiles { break }
            visit(p, depth: 0)
        }
        if shouldCancel?() == true { return [] }
        return results
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Settings & Grid Export / Import JSON Documents

enum MosaicPlayDocumentType {
    static let settings = "mosaicplay-settings"
    static let grid = "mosaicplay-grid"
    static let currentVersion = 1
    static let maxImportFileBytes = 10 * 1024 * 1024 // 10 MB safety cap
}

enum MosaicPlayDocumentError: LocalizedError {
    case fileTooLarge
    case unreadableFile
    case invalidJSON
    case wrongDocumentType(expected: String, actual: String?)
    case unsupportedVersion(Int)
    case invalidLayoutTree

    var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            return "This file is too large to be a MosaicPlay JSON file."
        case .unreadableFile:
            return "MosaicPlay could not read the selected file."
        case .invalidJSON:
            return "The selected file is not a valid JSON file."
        case .wrongDocumentType(let expected, let actual):
            if expected == MosaicPlayDocumentType.settings && actual == MosaicPlayDocumentType.grid {
                return "This is a MosaicPlay Grid file. Use File → Open Grid… instead."
            }
            if expected == MosaicPlayDocumentType.grid && actual == MosaicPlayDocumentType.settings {
                return "This is a MosaicPlay Settings file. Use File → Import Settings… instead."
            }
            return expected == MosaicPlayDocumentType.settings
                ? "This file is not a valid MosaicPlay Settings file."
                : "This file is not a valid MosaicPlay Grid file."
        case .unsupportedVersion(let v):
            return "This file uses format version \(v), which is not supported by this version of MosaicPlay."
        case .invalidLayoutTree:
            return "This MosaicPlay Grid file contains an invalid layout structure."
        }
    }
}

private struct MosaicPlayJSONHeader: Decodable {
    let type: String?
    let version: Int?
}

struct ExportedWindowSettings: Codable, Sendable {
    var isMaximized: Bool
    var frame: SavedRect
}

struct SavedDialogSize: Codable, Sendable {
    var w: Double
    var h: Double
}

struct ExportedFileDialogSettings: Codable, Sendable {
    var openSize: SavedDialogSize?
    var saveSize: SavedDialogSize?
}

struct MosaicPlaySettingsDocument: Codable, Sendable {
    var type: String = MosaicPlayDocumentType.settings
    var version: Int = MosaicPlayDocumentType.currentVersion
    var layoutOrder: [String]
    var window: ExportedWindowSettings?
    var fileDialogs: ExportedFileDialogSettings?
    var checkForUpdatesOnLaunch: Bool?
    var appIcon: String? = nil
    var keepDisplayAwake: Bool? = nil
    var skipIntervalSeconds: Double? = nil
}

// MARK: - Arrow-Key Skip Interval Persistence

enum SkipIntervalStore {
    static let defaultsKey = "MosaicPlaySkipIntervalSeconds"
    static let defaultSeconds: Double = 5.0
    static let minSeconds: Double = 0.5
    static let maxSeconds: Double = 600.0
    static let presets: [Double] = [1, 3, 5, 10, 15, 30]

    static func sanitize(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return defaultSeconds }
        let clamped = min(max(value, minSeconds), maxSeconds)
        return (clamped * 10.0).rounded() / 10.0
    }

    static func load(defaults: UserDefaults = .standard) -> Double {
        guard defaults.object(forKey: defaultsKey) != nil else {
            return defaultSeconds
        }
        return sanitize(defaults.double(forKey: defaultsKey))
    }

    static func save(_ seconds: Double, defaults: UserDefaults = .standard) {
        let clean = sanitize(seconds)
        if abs(clean - defaultSeconds) < 0.001 {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(clean, forKey: defaultsKey)
        }
    }

    static func isPreset(_ seconds: Double) -> Bool {
        presets.contains { abs($0 - seconds) < 0.001 }
    }

    static func format(_ seconds: Double) -> String {
        let clean = sanitize(seconds)
        if abs(clean - clean.rounded()) < 0.001 {
            return "\(Int(clean.rounded()))s"
        }
        return String(format: "%.1fs", clean)
    }
}

// MARK: - Keep Display Awake (IOKit Power Management)

enum DisplaySleepManager {
    static let defaultsKey = "MosaicPlayKeepDisplayAwake"

    static func isKeepAwakeEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: defaultsKey) == nil {
            return true
        }
        return defaults.bool(forKey: defaultsKey)
    }

    static func setKeepAwakeEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}

@MainActor
final class DisplaySleepController {
    private var assertionID: IOPMAssertionID = 0
    private(set) var isPreventingSleep: Bool = false

    func setPreventSleep(_ shouldPrevent: Bool, isSmokeTest: Bool) {
        if isSmokeTest {
            isPreventingSleep = shouldPrevent
            return
        }
        if shouldPrevent {
            guard !isPreventingSleep else { return }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MosaicPlay viewing media" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                assertionID = id
                isPreventingSleep = true
            }
        } else {
            releaseImmediately()
        }
    }

    func releaseImmediately() {
        guard isPreventingSleep else { return }
        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
        }
        isPreventingSleep = false
    }
}

// MARK: - App Icon Selection (Option 1 Runtime + Option 3 Persistent Finder/Dock Icon)

enum AppIconOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case graphiteBlue    = "graphite-blue"
    case blueIndigoCoral = "blue-indigo-coral"
    case oceanSky        = "ocean-sky"
    case sunsetCinema    = "sunset-cinema"
    case nordicAurora    = "nordic-aurora"

    static let defaultOption: AppIconOption = .graphiteBlue

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .graphiteBlue:    return "Graphite & Blue"
        case .blueIndigoCoral: return "Blue & Coral"
        case .oceanSky:        return "Ocean & Sky"
        case .sunsetCinema:    return "Sunset"
        case .nordicAurora:    return "Aurora"
        }
    }

    var resourceName: String {
        "AppIcon-\(rawValue)"
    }

    @MainActor
    private static var imageCache: [AppIconOption: NSImage] = [:]

    @MainActor
    func loadImage() -> NSImage? {
        if let cached = Self.imageCache[self] {
            return cached
        }
        if let url = Bundle.main.url(forResource: resourceName, withExtension: "png"),
           let data = try? Data(contentsOf: url),
           let rep = NSBitmapImageRep(data: data) {
            let pixelSize = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            rep.size = pixelSize
            let img = NSImage(size: pixelSize)
            img.addRepresentation(rep)
            Self.imageCache[self] = img
            return img
        }
        if self == .defaultOption,
           let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: icnsURL) {
            Self.imageCache[self] = img
            return img
        }
        return nil
    }
}

enum AppIconStore {
    static let defaultsKey = "MosaicPlayAppIconOption"

    static func load(defaults: UserDefaults = .standard) -> AppIconOption {
        guard let raw = defaults.string(forKey: defaultsKey),
              let option = AppIconOption(rawValue: raw) else {
            return .defaultOption
        }
        return option
    }

    static func save(_ option: AppIconOption, defaults: UserDefaults = .standard) {
        if option == .defaultOption {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(option.rawValue, forKey: defaultsKey)
        }
    }

    static func canPersistToBundle() -> Bool {
        let bundleURL = Bundle.main.bundleURL
        let path = bundleURL.path
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }
        guard !path.contains("/AppTranslocation/") else { return false }
        return FileManager.default.isWritableFile(atPath: path)
    }

    static func hasBundleCustomIcon() -> Bool {
        let iconFile = (Bundle.main.bundlePath as NSString).appendingPathComponent("Icon\r")
        return FileManager.default.fileExists(atPath: iconFile)
    }

    /// Applies Option 1 (live runtime Dock / Switcher / About icon) and Option 3 (persistent Finder & quit-state Dock icon via NSWorkspace.setIcon).
    /// Returns true if the persistent Finder/Dock bundle icon was updated (or cleanly reset to default).
    @MainActor
    @discardableResult
    static func apply(
        _ option: AppIconOption,
        persistToBundle: Bool = true,
        isSmokeTest: Bool = false
    ) -> Bool {
        let image = option.loadImage()
        if !isSmokeTest, let image {
            NSApp.applicationIconImage = image
        }

        guard persistToBundle, !isSmokeTest, canPersistToBundle() else {
            return false
        }

        let bundlePath = Bundle.main.bundlePath
        let ok: Bool
        if option == .defaultOption {
            // Remove any hidden Icon\r file so the bundle returns to its clean default state
            ok = NSWorkspace.shared.setIcon(nil, forFile: bundlePath, options: [])
        } else if let image {
            ok = NSWorkspace.shared.setIcon(image, forFile: bundlePath, options: [])
        } else {
            ok = false
        }
        if ok {
            NSWorkspace.shared.noteFileSystemChanged(bundlePath)
        }
        return ok
    }
}

final class ExportedLayoutNode: Codable, @unchecked Sendable {
    var kind: String // "leaf" | "split"
    var id: String
    var direction: String?
    var ratio: Double?
    var defaultRatio: Double?
    var first: ExportedLayoutNode?
    var second: ExportedLayoutNode?

    init(
        kind: String,
        id: String,
        direction: String? = nil,
        ratio: Double? = nil,
        defaultRatio: Double? = nil,
        first: ExportedLayoutNode? = nil,
        second: ExportedLayoutNode? = nil
    ) {
        self.kind = kind
        self.id = id
        self.direction = direction
        self.ratio = ratio
        self.defaultRatio = defaultRatio
        self.first = first
        self.second = second
    }

    static func fromLayoutNode(_ node: LayoutNode) -> ExportedLayoutNode {
        if node.kind == .leaf {
            return ExportedLayoutNode(kind: "leaf", id: node.id)
        }
        return ExportedLayoutNode(
            kind: "split",
            id: node.id,
            direction: node.direction.rawValue,
            ratio: Double(node.ratio),
            defaultRatio: Double(node.defaultRatio),
            first: node.first.map { fromLayoutNode($0) },
            second: node.second.map { fromLayoutNode($0) }
        )
    }

    @MainActor
    func toLayoutNode() throws -> (root: LayoutNode, savedIdByNewLeafId: [String: String]) {
        var seenLeafIds = Set<String>()
        var savedIdByNewLeafId: [String: String] = [:]
        var leafCount = 0

        func build(_ n: ExportedLayoutNode, depth: Int) throws -> LayoutNode {
            guard depth <= 32 else { throw MosaicPlayDocumentError.invalidLayoutTree }
            if n.kind == "leaf" {
                let cleanId = n.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanId.isEmpty, seenLeafIds.insert(cleanId).inserted else {
                    throw MosaicPlayDocumentError.invalidLayoutTree
                }
                leafCount += 1
                guard leafCount <= AppConstants.maxTiles else {
                    throw MosaicPlayDocumentError.invalidLayoutTree
                }
                let freshId = BSPTree.nextId("tile")
                savedIdByNewLeafId[freshId] = cleanId
                return LayoutNode(leafId: freshId)
            }
            guard n.kind == "split",
                  let dirRaw = n.direction,
                  let dir = SplitDirection(rawValue: dirRaw),
                  let f = n.first,
                  let s = n.second else {
                throw MosaicPlayDocumentError.invalidLayoutTree
            }
            let rawRatio = n.ratio ?? 0.5
            let rawDefault = n.defaultRatio ?? rawRatio
            let clampedRatio = rawRatio.isFinite
                ? min(max(CGFloat(rawRatio), AppConstants.minRatio), AppConstants.maxRatio)
                : 0.5
            let clampedDefault = rawDefault.isFinite
                ? min(max(CGFloat(rawDefault), AppConstants.minRatio), AppConstants.maxRatio)
                : 0.5
            let firstNode = try build(f, depth: depth + 1)
            let secondNode = try build(s, depth: depth + 1)
            return LayoutNode(
                splitId: BSPTree.nextId("div"),
                direction: dir,
                ratio: clampedRatio,
                first: firstNode,
                second: secondNode,
                defaultRatio: clampedDefault
            )
        }

        let root = try build(self, depth: 0)
        guard leafCount >= 1 else { throw MosaicPlayDocumentError.invalidLayoutTree }
        return (root, savedIdByNewLeafId)
    }
}

struct ExportedTileState: Codable, Sendable {
    var id: String
    var filePath: String?
    var muted: Bool
    var zoom: Double
    var panX: Double
    var panY: Double
    var fitMode: String?
    var rate: Float
    var videoAspect: Double?
}

struct ExportedWindowGridEntry: Codable, Sendable {
    var activePreset: String?
    var globalFitMode: String
    var gapPx: Double
    var globalRate: Float
    var layout: ExportedLayoutNode
    var tiles: [ExportedTileState]
    var videoPool: [String]?
    var window: ExportedWindowSettings?
}

struct MosaicPlayGridDocument: Codable, Sendable {
    var type: String = MosaicPlayDocumentType.grid
    var version: Int = MosaicPlayDocumentType.currentVersion
    var activePreset: String?
    var globalFitMode: String
    var gapPx: Double
    var globalRate: Float
    var layout: ExportedLayoutNode
    var tiles: [ExportedTileState]
    var videoPool: [String]?
    var window: ExportedWindowSettings?
    var windows: [ExportedWindowGridEntry]?
}

struct PendingFFmpegGridTile: Sendable {
    let leafId: String
    let path: String
    let state: ExportedTileState
}

struct GridImportOutcome: Sendable {
    let loadedCount: Int
    let missingPaths: [String]
    let ffmpegPendingTiles: [PendingFFmpegGridTile]
}

enum MosaicPlayDocumentCodec {
    static func encode<T: Encodable>(_ document: T) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(document)
    }

    static func readBoundedData(from url: URL) throws -> Data {
        if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = vals.fileSize,
           size > MosaicPlayDocumentType.maxImportFileBytes {
            throw MosaicPlayDocumentError.fileTooLarge
        }
        guard let data = try? Data(contentsOf: url) else {
            throw MosaicPlayDocumentError.unreadableFile
        }
        guard data.count <= MosaicPlayDocumentType.maxImportFileBytes else {
            throw MosaicPlayDocumentError.fileTooLarge
        }
        return data
    }

    static func decodeSettings(from data: Data) throws -> MosaicPlaySettingsDocument {
        try validateHeader(in: data, expectedType: MosaicPlayDocumentType.settings)
        do {
            return try JSONDecoder().decode(MosaicPlaySettingsDocument.self, from: data)
        } catch {
            throw MosaicPlayDocumentError.invalidJSON
        }
    }

    static func decodeGrid(from data: Data) throws -> MosaicPlayGridDocument {
        try validateHeader(in: data, expectedType: MosaicPlayDocumentType.grid)
        do {
            return try JSONDecoder().decode(MosaicPlayGridDocument.self, from: data)
        } catch {
            throw MosaicPlayDocumentError.invalidJSON
        }
    }

    private static func validateHeader(in data: Data, expectedType: String) throws {
        guard let header = try? JSONDecoder().decode(MosaicPlayJSONHeader.self, from: data) else {
            throw MosaicPlayDocumentError.invalidJSON
        }
        guard let actualType = header.type, actualType == expectedType else {
            throw MosaicPlayDocumentError.wrongDocumentType(expected: expectedType, actual: header.type)
        }
        guard let version = header.version else {
            throw MosaicPlayDocumentError.invalidJSON
        }
        guard version == MosaicPlayDocumentType.currentVersion else {
            throw MosaicPlayDocumentError.unsupportedVersion(version)
        }
    }
}

// MARK: - Lightweight Launch-Only Update Checker (Zero Daemons / Zero Polling)

enum LaunchUpdateChecker {
    nonisolated static let checkOnLaunchDefaultsKey = "MosaicPlayCheckForUpdatesOnLaunch"
    nonisolated static let maxAppcastBytes = 262_144
    nonisolated static let maxVersionLength = 16

    static var isCheckOnLaunchEnabled: Bool {
        if UserDefaults.standard.object(forKey: checkOnLaunchDefaultsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: checkOnLaunchDefaultsKey)
    }

    static func setCheckOnLaunchEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: checkOnLaunchDefaultsKey)
    }

    /// Validates a remote version string strictly against `^[0-9]+(\.[0-9]+)*$` with a length cap.
    static func isValidRemoteVersion(_ version: String) -> Bool {
        guard !version.isEmpty, version.count <= maxVersionLength else { return false }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    /// Extracts the newest validated version string from a Sparkle 2 appcast XML document.
    static func extractLatestVersion(fromAppcastXML xml: String) -> String? {
        let patterns = [
            #"<sparkle:shortVersionString>\s*([^<\s]+)\s*</sparkle:shortVersionString>"#,
            #"<sparkle:version>\s*([^<\s]+)\s*</sparkle:version>"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
               let range = Range(match.range(at: 1), in: xml) {
                let raw = String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidRemoteVersion(raw) { return raw }
            }
        }
        return nil
    }

    static func normalizedNumericPrefix(_ version: String) -> String {
        let base = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        return base.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns `true` when `remote` is strictly newer than `current` using numeric dot-version comparison.
    static func isNewerVersion(_ remote: String, than current: String) -> Bool {
        guard isValidRemoteVersion(remote) else { return false }
        let c = normalizedNumericPrefix(current)
        guard !c.isEmpty else { return false }
        return remote.compare(c, options: .numeric) == .orderedDescending
    }

    /// Performs a single lightweight read-only GET of `appcast.xml` with streaming byte cap and no retries.
    static func checkOnce(currentVersion: String = AppConstants.appVersion) async -> String? {
        guard let url = URL(string: AppConstants.appcastFeedURL) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
        req.httpMethod = "GET"
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  http.expectedContentLength <= Int64(maxAppcastBytes) else {
                return nil
            }
            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(maxAppcastBytes, Int(http.expectedContentLength)))
            }
            for try await byte in bytes {
                if data.count >= maxAppcastBytes {
                    return nil
                }
                data.append(byte)
            }
            guard let xml = String(data: data, encoding: .utf8),
                  let latest = extractLatestVersion(fromAppcastXML: xml),
                  isNewerVersion(latest, than: currentVersion) else {
                return nil
            }
            return latest
        } catch {
            return nil
        }
    }
}
