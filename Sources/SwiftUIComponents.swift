import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Observable Layout Order Model

@MainActor
@Observable
final class LayoutOrderModel {
    var orderedPresets: [LayoutPreset]
    var draggedPreset: LayoutPreset? = nil
    var persistToDisk: Bool
    var onOrderChanged: (() -> Void)?

    init(initialOrder: [LayoutPreset]? = nil, persistToDisk: Bool = true) {
        self.persistToDisk = persistToDisk
        self.orderedPresets = initialOrder ?? (persistToDisk ? LayoutOrderStore.load() : LayoutPreset.defaultOrder)
    }

    var topBarPresets: [LayoutPreset] {
        Array(orderedPresets.prefix(LayoutPreset.topBarCount))
    }

    var menuPresets: [LayoutPreset] {
        Array(orderedPresets.dropFirst(LayoutPreset.topBarCount))
    }

    func move(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex != destinationIndex,
              orderedPresets.indices.contains(sourceIndex),
              orderedPresets.indices.contains(destinationIndex) else { return }
        let moved = orderedPresets.remove(at: sourceIndex)
        orderedPresets.insert(moved, at: destinationIndex)
        commitChange()
    }

    func move(preset: LayoutPreset, to targetPreset: LayoutPreset) {
        guard let fromIdx = orderedPresets.firstIndex(of: preset),
              let toIdx = orderedPresets.firstIndex(of: targetPreset),
              fromIdx != toIdx else { return }
        move(from: fromIdx, to: toIdx)
    }

    func step(index: Int, delta: Int) {
        let target = index + delta
        guard orderedPresets.indices.contains(index),
              orderedPresets.indices.contains(target) else { return }
        orderedPresets.swapAt(index, target)
        commitChange()
    }

    func resetToDefault() {
        orderedPresets = LayoutPreset.defaultOrder
        commitChange()
    }

    func applyOrder(_ order: [LayoutPreset]) {
        orderedPresets = LayoutOrderStore.sanitize(order.map(\.rawValue))
        commitChange()
    }

    private func commitChange() {
        if persistToDisk {
            LayoutOrderStore.save(orderedPresets)
        }
        onOrderChanged?()
    }
}

// MARK: - Observable HUD State

@MainActor
@Observable
final class ToolbarHUDState {
    var isPlaying: Bool = true
    var anyUnmuted: Bool = false
    var hasLoadedVideos: Bool = false
    var activePreset: LayoutPreset? = LayoutPreset.defaultPreset
    var orderedPresets: [LayoutPreset] = LayoutPreset.defaultOrder
    var isLayoutsMenuOpen: Bool = false
    var globalFitMode: FitMode = .fill
    var hasGap: Bool = false
    var hasPool: Bool = false
    var isFullScreen: Bool = false
    var isFloatingGrid: Bool = false
    var hoveredItemId: String? = nil

    var topBarPresets: [LayoutPreset] {
        Array(orderedPresets.prefix(LayoutPreset.topBarCount))
    }

    var menuPresets: [LayoutPreset] {
        Array(orderedPresets.dropFirst(LayoutPreset.topBarCount))
    }

    var activeExtraPreset: LayoutPreset? {
        guard let activePreset, menuPresets.contains(activePreset) else { return nil }
        return activePreset
    }
}

@MainActor
@Observable
final class ToastHUDState {
    var message: String = ""
}

// MARK: - Floating Top Toolbar (SwiftUI)

struct FloatingToolbarActions {
    var onAdd: () -> Void
    var onPlayPause: () -> Void
    var onRestart: () -> Void
    var onMuteAll: () -> Void
    var onSelectPreset: (LayoutPreset) -> Void
    var onToggleLayoutsMenu: () -> Void
    var onToggleFit: () -> Void
    var onToggleGap: () -> Void
    var onShuffle: () -> Void
    var onToggleFloatingGrid: () -> Void
    var onToggleFullScreen: () -> Void
}

struct FloatingToolbarView: View {
    let hud: ToolbarHUDState
    let actions: FloatingToolbarActions

    private var isHoveringAdd: Bool { hud.hoveredItemId == "add" }
    private var isHoveringExitGrid: Bool { hud.hoveredItemId == "floating-exit" }

    var body: some View {
        if hud.isFloatingGrid {
            floatingGridBody
        } else {
            fullToolbarBody
        }
    }

    private var floatingGridBody: some View {
        HStack(spacing: 4) {
            FloatingGridIconButton(
                id: "fg-play",
                systemName: hud.isPlaying ? "pause.fill" : "play.fill",
                tint: .white.opacity(0.94),
                tooltip: "Play / Pause All (Space)",
                hud: hud,
                action: actions.onPlayPause
            )
            FloatingGridIconButton(
                id: "fg-restart",
                systemName: "backward.end.fill",
                tint: .white.opacity(0.90),
                tooltip: "Restart All From 0:00 (R)",
                hud: hud,
                action: actions.onRestart
            )
            FloatingGridIconButton(
                id: "fg-mute",
                systemName: hud.anyUnmuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                tint: (!hud.anyUnmuted && hud.hasLoadedVideos)
                    ? Color(red: 1.0, green: 105 / 255, blue: 97 / 255, opacity: 0.95)
                    : .white.opacity(0.92),
                tooltip: "Mute / Unmute All (M)",
                hud: hud,
                action: actions.onMuteAll
            )

            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 2)

            Button(action: actions.onToggleFloatingGrid) {
                Image(systemName: "pip.exit")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: isHoveringExitGrid ? 1.0 : 0.90))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { hud.hoveredItemId = "floating-exit" }
                else if hud.hoveredItemId == "floating-exit" { hud.hoveredItemId = nil }
            }
            .help("Exit Floating Grid (P)")
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.black.opacity(0.42))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .fixedSize()
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var fullToolbarBody: some View {
        HStack(spacing: 5) {
            // Primary blue + icon button (matches 36x32 action buttons)
            Button(action: actions.onAdd) {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: isHoveringAdd ? 1.0 : 0.94))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { hud.hoveredItemId = "add" }
                else if hud.hoveredItemId == "add" { hud.hoveredItemId = nil }
            }
            .help("Add Videos, Photos, or Folder")

            toolbarDivider

            ToolbarIconButton(
                id: "play",
                systemName: hud.isPlaying ? "pause.fill" : "play.fill",
                tint: .white.opacity(0.94),
                tooltip: "Play / Pause All (Space)",
                hud: hud,
                action: actions.onPlayPause
            )
            ToolbarIconButton(
                id: "restart",
                systemName: "backward.end.fill",
                tint: .white.opacity(0.90),
                tooltip: "Restart All From 0:00 (R)",
                hud: hud,
                action: actions.onRestart
            )
            ToolbarIconButton(
                id: "mute",
                systemName: hud.anyUnmuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                tint: (!hud.anyUnmuted && hud.hasLoadedVideos)
                    ? Color(red: 1.0, green: 105 / 255, blue: 97 / 255, opacity: 0.95)
                    : .white.opacity(0.92),
                tooltip: "Mute / Unmute All (M)",
                hud: hud,
                action: actions.onMuteAll
            )

            toolbarDivider

            HStack(spacing: 5) {
                ForEach(hud.topBarPresets) { preset in
                    PresetPillButton(
                        id: "preset:\(preset.rawValue)",
                        preset: preset,
                        isActive: hud.activePreset == preset,
                        tooltip: preset.tooltip,
                        hud: hud
                    ) {
                        actions.onSelectPreset(preset)
                    }
                }
                DynamicLayoutsMenuButton(
                    hud: hud,
                    action: actions.onToggleLayoutsMenu
                )
            }

            toolbarDivider

            ToolbarIconButton(
                id: "fit",
                systemName: hud.globalFitMode == .fit ? "aspectratio" : "rectangle.arrowtriangle.2.outward",
                tint: hud.globalFitMode == .fit
                    ? Color(red: 250 / 255, green: 204 / 255, blue: 21 / 255, opacity: 0.96)
                    : .white.opacity(0.90),
                tooltip: "Toggle Fill (Crop) / Fit Whole Video (C)",
                hud: hud,
                action: actions.onToggleFit
            )
            ToolbarIconButton(
                id: "gap",
                systemName: "square.grid.2x2",
                tint: hud.hasGap
                    ? Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.96)
                    : .white.opacity(0.88),
                tooltip: "Toggle Seamless Edge-to-Edge / Thin Divider (G)",
                hud: hud,
                action: actions.onToggleGap
            )
            ToolbarIconButton(
                id: "shuffle",
                systemName: "shuffle",
                tint: hud.hasPool ? .white.opacity(0.90) : .white.opacity(0.35),
                tooltip: "Load Next / Random Media From Pool (N)",
                hud: hud,
                action: actions.onShuffle
            )
            ToolbarIconButton(
                id: "floating-grid",
                systemName: "pip.enter",
                tint: .white.opacity(0.92),
                tooltip: "Floating Grid (P)",
                hud: hud,
                action: actions.onToggleFloatingGrid
            )
            ToolbarIconButton(
                id: "fullscreen",
                systemName: hud.isFullScreen
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                tint: .white.opacity(0.92),
                tooltip: "Toggle Fullscreen (F)",
                hud: hud,
                action: actions.onToggleFullScreen
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.black.opacity(0.34))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fixedSize()
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 22)
            .padding(.horizontal, 4)
    }
}

private struct FloatingGridIconButton: View {
    let id: String
    let systemName: String
    let tint: Color
    let tooltip: String
    let hud: ToolbarHUDState
    let action: () -> Void

    private var isHovering: Bool { hud.hoveredItemId == id }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 32, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(isHovering ? 0.14 : 0.0))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hud.hoveredItemId = id }
            else if hud.hoveredItemId == id { hud.hoveredItemId = nil }
        }
        .help(tooltip)
    }
}

private struct ToolbarIconButton: View {
    let id: String
    let systemName: String
    let tint: Color
    let tooltip: String
    let hud: ToolbarHUDState
    let action: () -> Void

    private var isHovering: Bool { hud.hoveredItemId == id }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 36, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(isHovering ? 0.14 : 0.0))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hud.hoveredItemId = id }
            else if hud.hoveredItemId == id { hud.hoveredItemId = nil }
        }
        .help(tooltip)
    }
}

private struct DynamicLayoutsMenuButton: View {
    let hud: ToolbarHUDState
    let action: () -> Void

    private var isHovering: Bool { hud.hoveredItemId == "layouts-more" }

    var body: some View {
        let activeExtra = hud.activeExtraPreset
        let isBlue = (activeExtra != nil)
        let bgColor: Color = isBlue
            ? Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: isHovering ? 0.50 : 0.40)
            : Color.white.opacity(hud.isLayoutsMenuOpen ? 0.18 : (isHovering ? 0.14 : 0.07))
        let borderColor: Color = isBlue
            ? Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.78)
            : (hud.isLayoutsMenuOpen ? Color.white.opacity(0.24) : Color.clear)

        Button(action: action) {
            Group {
                if let extra = activeExtra {
                    HStack(spacing: 4) {
                        MiniLayoutIconView(
                            preset: extra,
                            isActive: true,
                            isHovering: isHovering,
                            iconW: 24,
                            iconH: 16
                        )
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 32)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .frame(width: 32, height: 32)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(bgColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hud.hoveredItemId = "layouts-more" }
            else if hud.hoveredItemId == "layouts-more" { hud.hoveredItemId = nil }
        }
        .help(activeExtra != nil ? "More Layouts (\(activeExtra!.menuTitle))" : "More Layouts")
    }
}

private struct MiniLayoutIconView: View {
    let preset: LayoutPreset
    let isActive: Bool
    let isHovering: Bool
    var iconW: CGFloat = 28
    var iconH: CGFloat = 18

    var body: some View {
        let pad: CGFloat = 1
        let gap: CGFloat = 2
        let innerW = iconW - pad * 2
        let innerH = iconH - pad * 2
        let rects = preset.iconRects(inWidth: innerW, height: innerH, gap: gap)

        let fillOpacity: Double = isActive ? 0.28 : (isHovering ? 0.22 : 0.13)
        let strokeOpacity: Double = isActive ? 0.98 : (isHovering ? 0.96 : 0.84)

        ZStack(alignment: .topLeading) {
            ForEach(Array(rects.enumerated()), id: \.offset) { _, r in
                let x = pad + r.minX
                let y = pad + r.minY
                let w = max(2, r.width)
                let h = max(2, r.height)

                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Color.white.opacity(fillOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .strokeBorder(Color.white.opacity(strokeOpacity), lineWidth: 1)
                    )
                    .frame(width: w, height: h)
                    .offset(x: x, y: y)
            }
        }
        .frame(width: iconW, height: iconH, alignment: .topLeading)
    }
}

private struct PresetPillButton: View {
    let id: String
    let preset: LayoutPreset
    let isActive: Bool
    let tooltip: String
    let hud: ToolbarHUDState
    let action: () -> Void

    private var isHovering: Bool { hud.hoveredItemId == id }

    var body: some View {
        Button(action: action) {
            MiniLayoutIconView(preset: preset, isActive: isActive, isHovering: isHovering)
                .frame(width: 40, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            isActive
                                ? Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: 0.40)
                                : Color.white.opacity(isHovering ? 0.14 : 0.07)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isActive
                                ? Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.78)
                                : Color.clear,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hud.hoveredItemId = id }
            else if hud.hoveredItemId == id { hud.hoveredItemId = nil }
        }
        .help(tooltip)
    }
}

// MARK: - Floating Layouts Dropdown (SwiftUI)

struct LayoutsDropdownView: View {
    let hud: ToolbarHUDState
    let onSelectPreset: (LayoutPreset) -> Void
    let onOpenCustomize: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(hud.menuPresets) { preset in
                dropdownRow(preset: preset)
            }

            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: 1)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)

            customizeRow
        }
        .padding(6)
        .frame(width: 248)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.48))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .fixedSize()
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func dropdownRow(preset: LayoutPreset) -> some View {
        let rowId = "dd:\(preset.rawValue)"
        let isActive = (hud.activePreset == preset)
        let isHover = (hud.hoveredItemId == rowId)
        let bgFill: Color = isActive
            ? Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: 0.32)
            : Color.white.opacity(isHover ? 0.11 : 0.0)
        Button {
            onSelectPreset(preset)
        } label: {
            HStack(spacing: 10) {
                MiniLayoutIconView(
                    preset: preset,
                    isActive: isActive,
                    isHovering: isHover,
                    iconW: 24,
                    iconH: 16
                )
                Text(preset.menuTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(preset.tileCount)")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.white.opacity(0.45))
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255))
                    .opacity(isActive ? 1 : 0)
                    .frame(width: 12)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(bgFill)
            )
        }
        .buttonStyle(.plain)
        .onHover { h in
            if h { hud.hoveredItemId = rowId }
            else if hud.hoveredItemId == rowId { hud.hoveredItemId = nil }
        }
    }

    private var customizeRow: some View {
        let rowId = "dd:customize"
        let isHover = (hud.hoveredItemId == rowId)
        return Button(action: onOpenCustomize) {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 24)
                Text("Customize Layouts…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(isHover ? 0.12 : 0.0))
            )
        }
        .buttonStyle(.plain)
        .onHover { h in
            if h { hud.hoveredItemId = rowId }
            else if hud.hoveredItemId == rowId { hud.hoveredItemId = nil }
        }
    }
}

// MARK: - Customize Layouts Window View (SwiftUI)

private struct LayoutReorderDropDelegate: DropDelegate {
    let targetPreset: LayoutPreset
    let model: LayoutOrderModel

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            if NSEvent.pressedMouseButtons == 0 {
                model.draggedPreset = nil
                return
            }
            guard let source = model.draggedPreset, source != targetPreset else { return }
            withAnimation(.easeInOut(duration: 0.14)) {
                model.move(preset: source, to: targetPreset)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            model.draggedPreset = nil
        }
        return true
    }
}

private struct ClearLayoutDragDropDelegate: DropDelegate {
    let model: LayoutOrderModel

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            model.draggedPreset = nil
        }
        return false
    }
}

struct CustomizeLayoutsView: View {
    let model: LayoutOrderModel
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .center, spacing: 12) {
                Text("Drag any layout to reorder the Top Bar & Layout menu")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer(minLength: 8)
                Button {
                    model.resetToDefault()
                } label: {
                    Text("Reset to Default")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.white.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)

            // Two-Column Reorder Area: Top Bar (6) | Layouts Menu (9)
            HStack(alignment: .top, spacing: 14) {
                columnView(
                    title: "Top Bar (\(LayoutPreset.topBarCount))",
                    titleColor: Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255),
                    range: 0..<LayoutPreset.topBarCount,
                    isTopColumn: true
                )
                columnView(
                    title: "Layouts Menu (\(LayoutPreset.allCases.count - LayoutPreset.topBarCount))",
                    titleColor: .white.opacity(0.82),
                    range: LayoutPreset.topBarCount..<model.orderedPresets.count,
                    isTopColumn: false
                )
            }
            .padding(14)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)

            // Footer
            HStack {
                Spacer()
                Button(action: onDone) {
                    Text("Done")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: 0.95))
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.18))
        }
        .frame(width: 540)
        .background(.ultraThinMaterial)
        .onDrop(of: [.plainText], delegate: ClearLayoutDragDropDelegate(model: model))
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func columnView(title: String, titleColor: Color, range: Range<Int>, isTopColumn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(titleColor)
                .padding(.horizontal, 4)

            VStack(spacing: 4) {
                ForEach(Array(range), id: \.self) { idx in
                    if idx < model.orderedPresets.count {
                        let preset = model.orderedPresets[idx]
                        reorderRow(preset: preset, index: idx, isTopColumn: isTopColumn)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func reorderRow(preset: LayoutPreset, index: Int, isTopColumn: Bool) -> some View {
        let isDragging = (model.draggedPreset == preset)
        let bgFill = Color.white.opacity(isDragging ? 0.14 : 0.06)
        let borderColor = isDragging
            ? Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.75)
            : Color.white.opacity(0.10)
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.38))
                .frame(width: 14)
            MiniLayoutIconView(
                preset: preset,
                isActive: isTopColumn,
                isHovering: false,
                iconW: 22,
                iconH: 15
            )
            Text(preset.menuTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                Button {
                    model.step(index: index, delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(index > 0 ? 0.72 : 0.22))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(index == 0)

                Button {
                    model.step(index: index, delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(index < model.orderedPresets.count - 1 ? 0.72 : 0.22))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(index >= model.orderedPresets.count - 1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(bgFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .opacity(isDragging ? 0.65 : 1.0)
        .onDrag {
            model.draggedPreset = preset
            return NSItemProvider(object: preset.rawValue as NSString)
        }
        .onDrop(
            of: [.plainText],
            delegate: LayoutReorderDropDelegate(
                targetPreset: preset,
                model: model
            )
        )
    }
}

// MARK: - App Icon Picker State & View (SwiftUI)

@MainActor
@Observable
final class AppIconModel {
    var selectedIcon: AppIconOption
    var hoveredIcon: AppIconOption? = nil
    var persistedToBundle: Bool = true
    var statusText: String = "Applied to Dock, Finder, and About window."
    private let persistToDisk: Bool
    private let isSmokeTest: Bool

    init(persistToDisk: Bool = true, isSmokeTest: Bool = false) {
        self.persistToDisk = persistToDisk
        self.isSmokeTest = isSmokeTest
        self.selectedIcon = persistToDisk ? AppIconStore.load() : .defaultOption
    }

    var currentImage: NSImage? {
        selectedIcon.loadImage()
    }

    func applySavedOnLaunch() {
        let saved = persistToDisk ? AppIconStore.load() : selectedIcon
        selectedIcon = saved
        if saved == .defaultOption {
            if !isSmokeTest, let img = saved.loadImage() {
                NSApp.applicationIconImage = img
            }
            persistedToBundle = true
            statusText = "Using default icon in Dock, Finder, and About window."
        } else {
            // Always apply runtime icon; re-apply persistent bundle icon if missing (e.g. after a Sparkle update)
            let needsBundleWrite = !AppIconStore.hasBundleCustomIcon()
            let didPersist = AppIconStore.apply(saved, persistToBundle: needsBundleWrite, isSmokeTest: isSmokeTest)
            persistedToBundle = needsBundleWrite ? didPersist : true
            updateStatusText(for: saved, persisted: persistedToBundle)
        }
    }

    func select(_ option: AppIconOption) {
        selectedIcon = option
        if persistToDisk {
            AppIconStore.save(option)
        }
        let persisted = AppIconStore.apply(option, persistToBundle: true, isSmokeTest: isSmokeTest)
        persistedToBundle = persisted
        updateStatusText(for: option, persisted: persisted)
    }

    func resetToDefault() {
        select(.defaultOption)
    }

    private func updateStatusText(for option: AppIconOption, persisted: Bool) {
        if option == .defaultOption {
            statusText = persisted || isSmokeTest
                ? "Using default icon in Dock, Finder, and About window."
                : "Using default icon while MosaicPlay is running."
        } else if persisted {
            statusText = "Applied to Dock, Finder, and About window."
        } else {
            statusText = "Applied while running (move to a writable folder to persist in Finder)."
        }
    }
}

struct AppIconPickerView: View {
    let model: AppIconModel
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Icon")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                    Text("Choose how MosaicPlay appears in the Dock, Finder, and About window.")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.white.opacity(0.64))
                }
                Spacer()
                if model.selectedIcon != .defaultOption {
                    Button(action: { model.resetToDefault() }) {
                        Text("Reset")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.white.opacity(0.10))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)

            // 5 Liquid Glass Icons Row
            HStack(spacing: 12) {
                ForEach(AppIconOption.allCases) { option in
                    iconCard(option)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 18)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)

            // Footer
            HStack(spacing: 12) {
                Text(model.statusText)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                Spacer()
                Button(action: onDone) {
                    Text("Done")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: 0.95))
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.18))
        }
        .frame(width: 590)
        .background(.ultraThinMaterial)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func iconCard(_ option: AppIconOption) -> some View {
        let isSelected = (model.selectedIcon == option)
        let isHovered = (model.hoveredIcon == option)

        Button(action: { model.select(option) }) {
            VStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    if let img = option.loadImage() {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 80, height: 80)
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.10))
                            .frame(width: 80, height: 80)
                    }

                    if isSelected {
                        ZStack {
                            Circle()
                                .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0))
                                .frame(width: 20, height: 20)
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .offset(x: 2, y: -2)
                    }
                }
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isSelected
                              ? Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: 0.22)
                              : (isHovered ? Color.white.opacity(0.10) : Color.white.opacity(0.04)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isSelected
                                ? Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.92)
                                : Color.white.opacity(isHovered ? 0.24 : 0.10),
                            lineWidth: isSelected ? 2 : 1
                        )
                )

                Text(option.displayName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.80))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                model.hoveredIcon = option
            } else if model.hoveredIcon == option {
                model.hoveredIcon = nil
            }
        }
    }
}

// MARK: - Native About Window View (SwiftUI)

struct AboutMosaicPlayView: View {
    let appIconModel: AppIconModel
    let fallbackIcon: NSImage?
    let appName: String
    let versionText: String
    let subtitleText: String

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let icon = appIconModel.currentImage ?? fallbackIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 88, height: 88)
            }
            VStack(spacing: 6) {
                Text(appName)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))

                Text(versionText)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.white.opacity(0.64))

                Text(subtitleText)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.white.opacity(0.64))
            }
            .padding(.top, 10)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 20)
        .frame(width: 280, height: 234)
        .background(.ultraThinMaterial)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Bottom Toast HUD (SwiftUI)

struct ToastHUDView: View {
    let toast: ToastHUDState

    var body: some View {
        Text(toast.message)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.95))
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.36)))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
            )
            .fixedSize()
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)
    }
}

// MARK: - Launch Update Available Pill (SwiftUI)

@MainActor
@Observable
final class UpdateBannerState {
    var availableVersion: String? = nil
    var dismissed: Bool = false
    var hoveredButton: String? = nil

    var shouldShow: Bool {
        availableVersion != nil && !dismissed
    }
}

struct UpdateBannerView: View {
    let banner: UpdateBannerState
    let onUpdate: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255))
                .frame(width: 8, height: 8)
                .shadow(color: Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255, opacity: 0.75), radius: 4)

            Text("MosaicPlay \(banner.availableVersion ?? "") is available")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)

            Button(action: onUpdate) {
                Text("Update…")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(red: 10 / 255, green: 132 / 255, blue: 1.0, opacity: banner.hoveredButton == "update" ? 1.0 : 0.92))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { banner.hoveredButton = "update" }
                else if banner.hoveredButton == "update" { banner.hoveredButton = nil }
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(banner.hoveredButton == "dismiss" ? 0.96 : 0.65))
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(banner.hoveredButton == "dismiss" ? 0.14 : 0.0))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { banner.hoveredButton = "dismiss" }
                else if banner.hoveredButton == "dismiss" { banner.hoveredButton = nil }
            }
            .help("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.42)))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .fixedSize()
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }
}
