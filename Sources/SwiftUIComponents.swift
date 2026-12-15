import AppKit
import Observation
import SwiftUI

// MARK: - Observable HUD State

@MainActor
@Observable
final class ToolbarHUDState {
    var isPlaying: Bool = true
    var anyUnmuted: Bool = false
    var hasLoadedVideos: Bool = false
    var activePreset: LayoutPreset? = .threeCol
    var globalFitMode: FitMode = .fill
    var hasGap: Bool = false
    var hasPool: Bool = false
    var isFullScreen: Bool = false
    var isFloatingGrid: Bool = false
    var hoveredItemId: String? = nil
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
            .help("Add Videos or Folder")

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
                ForEach(LayoutPreset.allCases) { preset in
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
                tooltip: "Load Next / Random Videos From Folder Pool (N)",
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

private struct MiniLayoutIconView: View {
    let preset: LayoutPreset
    let isActive: Bool
    let isHovering: Bool

    /// Normalized tile rectangles (x, y, w, h) in 0...1 coordinates matching `BSPTree.buildPresetTree`.
    private var normalizedRects: [(CGFloat, CGFloat, CGFloat, CGFloat)] {
        switch preset {
        case .onePlusTwo:
            return [
                (0, 0, 0.5, 1),
                (0.5, 0, 0.25, 1),
                (0.75, 0, 0.25, 1)
            ]
        case .onePlusFour:
            return [
                (0, 0, 0.5, 1),
                (0.5, 0, 0.25, 0.5),
                (0.75, 0, 0.25, 0.5),
                (0.5, 0.5, 0.25, 0.5),
                (0.75, 0.5, 0.25, 0.5)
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
        }
    }

    var body: some View {
        let iconW: CGFloat = 26
        let iconH: CGFloat = 18
        let pad: CGFloat = 1
        let gap: CGFloat = 2
        let innerW = iconW - pad * 2
        let innerH = iconH - pad * 2

        let fillOpacity: Double = isActive ? 0.28 : (isHovering ? 0.22 : 0.13)
        let strokeOpacity: Double = isActive ? 0.98 : (isHovering ? 0.96 : 0.84)

        ZStack(alignment: .topLeading) {
            ForEach(Array(normalizedRects.enumerated()), id: \.offset) { _, r in
                let lg: CGFloat = r.0 > 0.001 ? gap * 0.5 : 0
                let rg: CGFloat = (r.0 + r.2) < 0.995 ? gap * 0.5 : 0
                let tg: CGFloat = r.1 > 0.001 ? gap * 0.5 : 0
                let bg: CGFloat = (r.1 + r.3) < 0.995 ? gap * 0.5 : 0

                let x = pad + r.0 * innerW + lg
                let y = pad + r.1 * innerH + tg
                let w = max(2, r.2 * innerW - lg - rg)
                let h = max(2, r.3 * innerH - tg - bg)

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

// MARK: - Native About Window View (SwiftUI)

struct AboutMosaicPlayView: View {
    let appIcon: NSImage?
    let appName: String
    let versionText: String
    let subtitleText: String

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let icon = appIcon {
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
