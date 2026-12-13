import AppKit
import Foundation
import UniformTypeIdentifiers

enum AppConstants {
    static let appName = "MosaicPlay"
    static let bundleIdentifier = "com.mosaicplay.app"
    static let fallbackVersion = "13.0"
    static let nativeVideoExtensions: Set<String> = ["mp4", "mov", "m4v", "3gp"]
    static let ffmpegVideoExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "ts", "mts", "m2ts",
        "ogv", "mpeg", "mpg", "vob", "asf", "divx", "f4v"
    ]
    static let supportedExtensions: Set<String> = nativeVideoExtensions.union(ffmpegVideoExtensions)
    static let maxTiles = 16
    static let minRatio: CGFloat = 0.08
    static let maxRatio: CGFloat = 0.92
    static let minZoom: CGFloat = 0.4
    static let maxZoom: CGFloat = 4.0
    static let zoomStep: CGFloat = 0.2
    static let dividerHitSize: CGFloat = 12
    static let videoSnapPx: CGFloat = 10
    static let autoHideDelay: TimeInterval = 2.2
    static let speedSteps: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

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

enum LayoutPreset: String, CaseIterable, Identifiable, Sendable {
    case onePlusTwo  = "1+2"
    case onePlusFour = "1+4"
    case threeCol    = "3col"
    case fourCol     = "4col"
    case twoByTwo    = "2x2"
    case threeByTwo  = "3x2"
    case fourByTwo   = "4x2"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .onePlusTwo:  return "1+2"
        case .onePlusFour: return "1+4"
        case .threeCol:    return "3Col"
        case .fourCol:     return "4Col"
        case .twoByTwo:    return "2×2"
        case .threeByTwo:  return "3×2"
        case .fourByTwo:   return "4×2"
        }
    }

    var menuTitle: String {
        switch self {
        case .onePlusTwo:  return "1 Big + 2 Columns"
        case .onePlusFour: return "1 Big + 2×2 Grid"
        case .threeCol:    return "3 Columns"
        case .fourCol:     return "4 Columns"
        case .twoByTwo:    return "2×2 Grid"
        case .threeByTwo:  return "3×2 Grid"
        case .fourByTwo:   return "4×2 Grid"
        }
    }

    var tooltip: String {
        menuTitle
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

    /// Computes exact integer-snapped tile & divider geometry so adjacent tiles have zero seam.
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
        if node.direction == .horizontal {
            let availW = max(0, rect.w - gapPx)
            let w1 = (availW * r).rounded()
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
            let h1 = (availH * r).rounded()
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
        case .onePlusTwo:
            return makeSplit(
                .horizontal, ratio: 0.5,
                first: nextLeaf(),
                second: makeSplit(.horizontal, ratio: 0.5, first: nextLeaf(), second: nextLeaf(), defaultRatio: 0.5),
                defaultRatio: 0.5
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
        }
    }
}

// MARK: - Persistence Models (Compatible with v1–v6 JSON files)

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

final class SavedTreeNode: Codable {
    var type: String // "leaf" | "split"
    // Leaf fields
    var filePath: String?
    var muted: Bool?
    var fitMode: String?
    var rate: Float?
    var zoom: Double?
    var panX: Double?
    var panY: Double?
    // Split fields
    var direction: String?
    var ratio: Double?
    var defaultRatio: Double?
    var first: SavedTreeNode?
    var second: SavedTreeNode?

    init(
        filePath: String?,
        muted: Bool,
        fitMode: FitMode?,
        rate: Float,
        zoom: CGFloat,
        panX: CGFloat,
        panY: CGFloat
    ) {
        self.type = "leaf"
        self.filePath = filePath
        self.muted = muted
        self.fitMode = fitMode?.rawValue
        self.rate = rate
        self.zoom = Double(zoom)
        self.panX = Double(panX)
        self.panY = Double(panY)
    }

    init(
        direction: SplitDirection,
        ratio: CGFloat,
        defaultRatio: CGFloat,
        first: SavedTreeNode,
        second: SavedTreeNode
    ) {
        self.type = "split"
        self.direction = direction.rawValue
        self.ratio = Double(ratio)
        self.defaultRatio = Double(defaultRatio)
        self.first = first
        self.second = second
    }
}

struct SavedSession: Codable {
    var version: Int = 1
    var activePreset: String?
    var globalFitMode: String
    var gapPx: Double
    var tree: SavedTreeNode
    var videoPool: [String]
}

// MARK: - File & Formatting Helpers

enum MediaFiles {
    static func isSupportedVideoPath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.supportedExtensions.contains(ext)
    }

    static func isNativeVideoPath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.nativeVideoExtensions.contains(ext)
    }

    static func requiresFFmpeg(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return AppConstants.ffmpegVideoExtensions.contains(ext)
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

    static func expandVideoPaths(_ inputPaths: [String], maxDepth: Int = 16, maxFiles: Int = 2000) -> [String] {
        let fm = FileManager.default
        var results: [String] = []
        var seenFiles = Set<String>()
        var seenDirs = Set<String>()

        func visit(_ rawPath: String, depth: Int) {
            guard results.count < maxFiles, depth <= maxDepth else { return }
            let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return }
            if isDir.boolValue {
                let canonicalDir = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard seenDirs.insert(canonicalDir).inserted else { return }
                guard let names = try? fm.contentsOfDirectory(atPath: path) else { return }
                let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                for name in sorted where !name.hasPrefix(".") {
                    if results.count >= maxFiles { break }
                    visit((path as NSString).appendingPathComponent(name), depth: depth + 1)
                }
            } else if isSupportedVideoPath(path), seenFiles.insert(path).inserted {
                results.append(path)
            }
        }

        for p in inputPaths {
            if results.count >= maxFiles { break }
            visit(p, depth: 0)
        }
        return results
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}
