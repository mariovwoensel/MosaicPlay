#if SMOKE_TEST
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import Sparkle
import SwiftUI

extension MosaicWorkspaceController {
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

        // 1. Default layout is 2 Columns (leftmost), 16 total presets (6 top bar + 10 dropdown)
        checks["default_layout_is_2col"] = (activePreset == .twoCol && BSPTree.collectLeaves(rootNode).count == 2)
        checks["layout_2col_is_leftmost_preset"] = (LayoutPreset.defaultOrder.first == .twoCol)
        checks["preset_count_is_16"] = (LayoutPreset.allCases.count == 16)
        checks["topbar_has_6_presets_and_menu_has_10"] = (
            toolbarHUD.topBarPresets == [.twoCol, .threeCol, .fourCol, .onePlusTwo, .onePlusFour, .twoByTwo] &&
            toolbarHUD.menuPresets == [.single, .onePlusTwoStacked, .twoRows, .centerStage, .cinemaThree, .centerCockpit, .threeByTwo, .fourByTwo, .threeByThree, .sixByTwo]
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

        // 9. Unified QuickTime Liquid Glass bar: 80pt tall with all 13 controls + native NSSlider + floating scrub bubble
        if let tile = firstTile, tile.filePath != nil {
            tile.applyHoverVisual(true)
            checks["unified_quicktime_bar_80pt_with_native_slider"] = (
                abs(tile.hoverBottomBar.frame.height - 80) <= 1 &&
                !tile.scrubSlider.isHidden &&
                !tile.btnTilePlay.isHidden &&
                tile.scrubBubble.isHidden
            )
            checks["replace_video_uses_swap_square_symbol"] = (VideoTileController.replaceVideoSymbol == "arrow.left.arrow.right.square")
            checks["tile_has_focus_button_visible"] = (!tile.btnFocus.isHidden)
            let visibleSeps = tile.hoverPillSeps.filter { !$0.isHidden }.count
            checks["hover_pill_grouped_with_separators"] = (visibleSeps >= 4)

            // Verify floating Liquid Glass scrub time preview bubble appears above bar while scrubbing and hides on release
            scrubbingTileId = tile.id
            tile.beginScrub(fraction: 0.5)
            let bubbleShownWhileScrubbing = (
                !tile.scrubBubble.isHidden &&
                tile.scrubBubble.frame.minY >= tile.hoverBottomBar.frame.maxY + 6
            )
            scrubbingTileId = nil
            tile.endScrub(fraction: 0.5)
            checks["scrub_time_preview_bubble_tracks_and_hides"] = (bubbleShownWhileScrubbing && tile.scrubBubble.isHidden)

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
                tile.hoverBottomBar.isHidden = true
                lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
                refreshHoverState(overrideWindowMousePt: insideTileWinPt, forceAppActive: true)
                checks["hover_controls_appear_when_video_loads_under_cursor"] = (!tile.hoverBottomBar.isHidden)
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
                !toolbarVisible && tile.hoverBottomBar.isHidden && tile.scrubBubble.isHidden && cursorHidden
            )

            // 13. Hovering on tile controls NEVER hides even after idle elapsed > 2.2s
            manualHideActive = false
            hoveredTileId = tile.id
            tile.applyHoverVisual(true)
            let tileRect = layoutLeafRects[tile.id]!
            let pillCenterLocal = CGPoint(x: tile.hoverBottomBar.frame.midX, y: tile.hoverBottomBar.frame.midY)
            let winPtOverPill = NSPoint(x: tileRect.x + pillCenterLocal.x, y: (canvasView.bounds.height - (tileRect.y + tileRect.h)) + pillCenterLocal.y)
            lastMousePt = CGPoint(x: winPtOverPill.x, y: canvasView.bounds.height - winPtOverPill.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0
            refreshHoverState(overrideWindowMousePt: winPtOverPill, forceAppActive: true)
            checks["controls_never_hide_when_cursor_on_them"] = (!tile.hoverBottomBar.isHidden && !cursorHidden)

            // 14. Idle on bare video area hides progress bar + controls + cursor together
            let bareWinPt = NSPoint(x: tileRect.x + tileRect.w * 0.5, y: canvasView.bounds.height - (tileRect.y + tileRect.h * 0.35))
            lastMousePt = CGPoint(x: bareWinPt.x, y: canvasView.bounds.height - bareWinPt.y)
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate - 10.0
            refreshHoverState(overrideWindowMousePt: bareWinPt, forceAppActive: true)
            checks["idle_hides_controls_and_cursor_together"] = (tile.hoverBottomBar.isHidden && tile.scrubBubble.isHidden && cursorHidden)

            // 14b. Expanded top-bar reveal zone shows top bar sooner (e.g. ~180pt from top on standard window)
            let canvasH = canvasView.bounds.height
            let midTopRevealPt = NSPoint(x: tileRect.x + tileRect.w * 0.5, y: canvasH - min(180, (canvasH * 0.24).rounded()))
            lastMouseMoveTime = Date().timeIntervalSinceReferenceDate
            refreshHoverState(overrideWindowMousePt: midTopRevealPt, forceAppActive: true)
            checks["top_bar_reveals_early_in_expanded_top_zone"] = toolbarVisible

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
                    pt1.scrubSlider.isHidden &&
                    abs(pt1.hoverBottomBar.frame.height - 48) <= 1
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

                // Photo -> Video replacement immediately restores unified 80pt QuickTime bar and native NSSlider
                if let sampleClip = videoPaths.first {
                    distributeVideos([sampleClip], targetTileId: pt1.id)
                    pt1.applyHoverVisual(true)
                    let restoredAfterPhoto = (
                        !pt1.isImage &&
                        !pt1.btnTilePlay.isHidden &&
                        !pt1.scrubSlider.isHidden &&
                        abs(pt1.hoverBottomBar.frame.height - 80) <= 1
                    )
                    checks["photo_replaced_by_video_restores_80pt_quicktime_bar"] = restoredAfterPhoto

                    // Restore pt1 to photo for selective clear test
                    distributeVideos([testPhoto1.path], targetTileId: pt1.id)
                    distributeVideos([sampleClip], targetTileId: pt2.id)
                    let sliderStart = pt2.scrubSlider.frame.minX
                    let leftEdgeSnapZero = (pt2.computeScrubSeconds(atBarX: sliderStart + 2, duration: 120) == 0.0 &&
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

                // Play / Pause All only affects the current window (leaving other open windows untouched)
                if let sampleClip = videoPaths.first {
                    clearAllMedia()
                    globalPlaying = true
                    distributeVideos([sampleClip], targetTileId: nil)
                    let playWin2 = delegate.openNewWindow(withPaths: [sampleClip], activate: false)
                    playWin2.globalPlaying = true
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    toggleGlobalPlayPause()
                    let pausedCurrentOnly = (!globalPlaying && playWin2.globalPlaying)
                    toggleGlobalPlayPause()
                    let resumedCurrentOnly = (globalPlaying && playWin2.globalPlaying)

                    // Entering Focus mode in Window 1 still pauses Window 2; exiting Focus mode restores Window 2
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
                    checks["play_pause_all_only_controls_current_window"] = (pausedCurrentOnly && resumedCurrentOnly)
                    checks["multi_window_focus_pauses_and_restores_other_windows"] = (focusPausedWin2 && focusRestoredWin2)

                    // Full-screen swipe quiet mode: progress bar, hover controls & top bar stay hidden until cursor moves
                    if let firstTileId = BSPTree.collectLeaves(rootNode).first,
                       let firstTile = tilesById[firstTileId] {
                        let canvasH = canvasView.bounds.height
                        let restPt = NSPoint(x: 180, y: canvasH - 40) // near top AND inside tile 1
                        isFullScreen = true
                        armFullScreenSwipeQuietMode(overrideWindowMousePt: restPt)
                        let hiddenOnSwipe = (!toolbarVisible && hoveredTileId == nil && firstTile.hoverBottomBar.isHidden && firstTile.scrubBubble.isHidden)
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
                        "play_pause_all_only_controls_current_window",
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

        // 24. P1/P2/P3/P4/S3/X1 verification checks
        checks["p1_adaptive_timer_idle_interval_zero"] = (desiredUITimerInterval() == 0 && uiTimer == nil)
        checks["p2_cached_leaf_ids_match_bsp_tree"] = (
            cachedLeafIds == BSPTree.collectLeaves(rootNode) &&
            totalTileCount == cachedLeafIds.count &&
            loadedTileCount == loadedTiles.count &&
            hasLoadedMedia == !loadedTiles.isEmpty
        )
        if let firstImg = AppIconOption.graphiteBlue.loadImage(),
           let secondImg = AppIconOption.graphiteBlue.loadImage() {
            checks["p3_app_icon_image_cached_instance"] = (firstImg === secondImg)
        } else {
            skipped.append("p3_app_icon_image_cached_instance")
        }
        let x1Injected = "<rss><channel><item><sparkle:shortVersionString>14.0;alert(1)</sparkle:shortVersionString></item></channel></rss>"
        let x1TooLong = "<rss><channel><item><sparkle:shortVersionString>12345678901234567</sparkle:shortVersionString></item></channel></rss>"
        let x1DoubleDot = "<rss><channel><item><sparkle:shortVersionString>14..0</sparkle:shortVersionString></item></channel></rss>"
        let s3LegacyAttr = "<rss><channel><item><enclosure sparkle:shortVersionString=\"99.0\" /></item></channel></rss>"
        let x1Valid = "<rss><channel><item><sparkle:shortVersionString>14.0.1</sparkle:shortVersionString></item></channel></rss>"
        checks["x1_s3_strict_remote_version_validation"] = (
            LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: x1Injected) == nil &&
            LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: x1TooLong) == nil &&
            LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: x1DoubleDot) == nil &&
            LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: s3LegacyAttr) == nil &&
            LaunchUpdateChecker.extractLatestVersion(fromAppcastXML: x1Valid) == "14.0.1" &&
            !LaunchUpdateChecker.isNewerVersion("14.0-evil", than: "13.11")
        )
        let p4SampleDoc = exportGridDocument()
        let p4FakePath = "/tmp/mosaicplay-p4-fake-not-in-set.mp4"
        let p4DocWithFake = MosaicPlayGridDocument(
            type: p4SampleDoc.type,
            version: p4SampleDoc.version,
            activePreset: p4SampleDoc.activePreset,
            globalFitMode: p4SampleDoc.globalFitMode,
            gapPx: p4SampleDoc.gapPx,
            globalRate: p4SampleDoc.globalRate,
            layout: p4SampleDoc.layout,
            tiles: p4SampleDoc.tiles.enumerated().map { idx, t in
                idx == 0
                    ? ExportedTileState(id: t.id, filePath: p4FakePath, muted: t.muted, zoom: t.zoom, panX: t.panX, panY: t.panY, fitMode: t.fitMode, rate: t.rate, videoAspect: t.videoAspect)
                    : t
            },
            videoPool: [p4FakePath, p4FakePath, "/tmp/unsupported.txt"],
            window: nil,
            windows: nil
        )
        let p4Candidates = Self.collectCandidateMediaPaths(from: p4DocWithFake)
        let p4Outcome = try? applyImportedGrid(p4DocWithFake, existingPaths: Set<String>(), hasFFmpegOverride: false)
        checks["p4_async_grid_candidate_dedupe_and_existing_set"] = (
            p4Candidates == [p4FakePath] &&
            p4Outcome?.loadedCount == 0 &&
            p4Outcome?.missingPaths == [p4FakePath]
        )
        if #available(macOS 26.0, *), let firstTile = tilesById.values.first {
            let bottomGlass = firstTile.hoverBottomBar as? NSGlassEffectView
            let bubbleGlass = firstTile.scrubBubble as? NSGlassEffectView
            let dropGlass = firstTile.dropPill as? NSGlassEffectView
            checks["native_liquid_glass_regular_tile_surfaces"] = (
                bottomGlass?.style == .regular &&
                bubbleGlass?.style == .regular &&
                dropGlass?.style == .regular &&
                bottomGlass?.contentView === firstTile.hoverBottomBarContent &&
                bubbleGlass?.contentView === firstTile.scrubBubbleContent
            )
        }

        // 25. Arrow-key skip & customizable Skip Interval submenu + settings persistence
        let playbackSubmenu = NSApp.mainMenu?.item(withTitle: "Playback")?.submenu
        let skipSubmenu = playbackSubmenu?.item(withTitle: "Skip Interval")?.submenu
        let skipMenuOk = (
            playbackSubmenu?.item(withTitle: "Skip Backward (←)") != nil &&
            playbackSubmenu?.item(withTitle: "Skip Forward (→)") != nil &&
            skipSubmenu != nil &&
            skipSubmenu?.item(withTitle: "5 seconds") != nil &&
            skipSubmenu?.item(withTitle: "Custom…") != nil
        )
        let prevSkip = delegate.skipIntervalSeconds
        delegate.setSkipIntervalSeconds(7.5, persist: false)
        let exportedSkipDoc = exportSettingsDocument()
        delegate.setSkipIntervalSeconds(SkipIntervalStore.defaultSeconds, persist: false)
        applyImportedSettings(exportedSkipDoc, defaults: UserDefaults(suiteName: "com.mosaicplay.smoketest.skip.\(UUID().uuidString)") ?? .standard)
        let skipSettingsRoundTrip = (
            abs(delegate.skipIntervalSeconds - 7.5) < 0.001 &&
            SkipIntervalStore.format(7.5) == "7.5s" &&
            SkipIntervalStore.format(5.0) == "5s" &&
            SkipIntervalStore.sanitize(0.1) == SkipIntervalStore.minSeconds &&
            SkipIntervalStore.sanitize(9999) == SkipIntervalStore.maxSeconds
        )
        delegate.setSkipIntervalSeconds(prevSkip, persist: false)
        checks["skip_interval_menu_and_settings_roundtrip"] = (skipMenuOk && skipSettingsRoundTrip)

        if let sampleClip = videoPaths.first {
            applyPreset(.single, announce: false)
            clearAllMedia()
            distributeVideos([sampleClip], targetTileId: nil)
            if let vId = activeVideoTileId(), let vTile = tilesById[vId] {
                vTile.lastKnownDuration = 60.0
                _ = vTile.skip(bySeconds: 20.0)
                delegate.setSkipIntervalSeconds(5.0, persist: false)
                let fwdTime = skipActiveVideo(forward: true)
                let fwdToastOk = toastHUD.message.hasPrefix("+5s •")
                delegate.setSkipIntervalSeconds(12.0, persist: false)
                let backTime = skipActiveVideo(forward: false)
                let backToastOk = toastHUD.message.hasPrefix("-12s •")
                let clampedZero = vTile.skip(bySeconds: -999.0)
                delegate.setSkipIntervalSeconds(prevSkip, persist: false)
                checks["arrow_key_skip_active_video_and_custom_interval"] = (
                    fwdTime != nil && abs(fwdTime! - 25.0) < 0.25 && fwdToastOk &&
                    backTime != nil && abs(backTime! - 13.0) < 0.25 && backToastOk &&
                    clampedZero == 0.0
                )

                // Activating Focus mode while in Floating Grid (PiP) expands out of PiP into full view,
                // and exiting Focus mode returns back to PiP automatically
                enterFloatingGrid(animate: false)
                let wasInPiP = isFloatingGrid
                enterFocusMode(tileId: vId)
                let expandedToFullFocus = (
                    wasInPiP &&
                    !isFloatingGrid &&
                    focusedTileId == vId &&
                    mainWindow.level == .normal &&
                    mainWindow.standardWindowButton(.closeButton)?.isHidden == false &&
                    toastHUD.message == "Focus Activated"
                )
                exitFocusMode(announce: true)
                let returnedToPiP = (
                    isFloatingGrid &&
                    focusedTileId == nil &&
                    mainWindow.level == .floating &&
                    toastHUD.message == "Returned to Floating Grid"
                )
                exitFloatingGrid(animate: false)
                checks["focus_from_floating_grid_exits_pip_to_full_view"] = (expandedToFullFocus && returnedToPiP)
            } else {
                checks["arrow_key_skip_active_video_and_custom_interval"] = false
                checks["focus_from_floating_grid_exits_pip_to_full_view"] = false
            }
            applyPreset(.twoCol, announce: false)
        } else {
            skipped.append("arrow_key_skip_active_video_and_custom_interval")
            skipped.append("focus_from_floating_grid_exits_pip_to_full_view")
        }

        // 26. Claude 13.12 review regression checks (#1, #2, #3, #8, #10, #11)
        // #1: Duplicate tile IDs rejected without trap + atomic multi-window import
        let dupTileJSON = """
        {"type":"mosaicplay-grid","version":1,"globalFitMode":"fill","gapPx":0,"globalRate":1,"layout":{"kind":"leaf","id":"a"},"tiles":[{"id":"a","muted":false,"zoom":1,"panX":0,"panY":0,"rate":1},{"id":" a ","muted":false,"zoom":1,"panX":0,"panY":0,"rate":1}]}
        """
        var dupRejectedCleanly = false
        if let dupDoc = try? MosaicPlayDocumentCodec.decodeGrid(from: Data(dupTileJSON.utf8)) {
            do { _ = try applyImportedGrid(dupDoc) } catch { dupRejectedCleanly = true }
        }
        checks["review1_duplicate_tile_ids_rejected_cleanly"] = dupRejectedCleanly

        // #11: Hour formatting, swapTiles leaf cache sync, fullscreen fail reset, and key-repeat guard
        let hourFmtOk = (MediaFiles.formatTime(11103) == "3:05:03" && MediaFiles.formatTime(125) == "2:05")
        applyPreset(.twoCol, announce: false)
        let swapLeaves = cachedLeafIds
        var swapCacheOk = false
        if swapLeaves.count == 2 {
            swapTiles(swapLeaves[0], swapLeaves[1])
            swapCacheOk = (cachedLeafIds == BSPTree.collectLeaves(rootNode) && cachedLeafIds == [swapLeaves[1], swapLeaves[0]])
        }
        transitioningFullScreen = true
        windowDidFailToEnterFullScreen(mainWindow)
        let fsFailEnterReset = !transitioningFullScreen
        transitioningFullScreen = true
        windowDidFailToExitFullScreen(mainWindow)
        let fsFailExitReset = !transitioningFullScreen
        checks["review11_format_hour_swap_cache_and_fs_fail"] = (hourFmtOk && swapCacheOk && fsFailEnterReset && fsFailExitReset)

        // #8: Converting tile exposes Cancel button & cancels cleanly
        if let firstId = cachedLeafIds.first, let t = tilesById[firstId] {
            t.setLoadingVisible(true, filename: "sample.mkv")
            let cancelVisible = (!t.loadingOverlay.isHidden && !t.loadingCancelButton.isHidden)
            tileDidRequestCancelConversion(firstId)
            checks["review8_converting_tile_cancel_clears_cleanly"] = (cancelVisible && t.loadingOverlay.isHidden && t.filePath == nil)
        } else {
            checks["review8_converting_tile_cancel_clears_cleanly"] = false
        }

        // #3: Stall timeout allows progressing process past limit and kills silent stalled process
        let tmpBinDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-stall-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpBinDir, withIntermediateDirectories: true)
        let progScript = tmpBinDir.appendingPathComponent("progress.sh")
        let stallScript = tmpBinDir.appendingPathComponent("stall.sh")
        try? "#!/bin/sh\nfor i in 1 2 3 4 5 6; do echo \"out_time_ms=$i\"; sleep 0.1; done\nexit 0\n".write(to: progScript, atomically: true, encoding: .utf8)
        try? "#!/bin/sh\nsleep 5\nexit 0\n".write(to: stallScript, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: progScript.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stallScript.path)
        var progressPassed = false
        var stalledKilled = false
        var stallDone = false
        Task { @MainActor in
            if let (ok, _) = try? await FFmpegTranscoder.runProcess(ffmpegPath: progScript.path, arguments: [], stallTimeoutSeconds: 0.35) {
                progressPassed = ok
            }
            do {
                _ = try await FFmpegTranscoder.runProcess(ffmpegPath: stallScript.path, arguments: [], stallTimeoutSeconds: 0.35)
            } catch {
                stalledKilled = true
            }
            stallDone = true
        }
        let stallDeadline = Date().addingTimeInterval(4.0)
        while !stallDone && Date() < stallDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        try? FileManager.default.removeItem(at: tmpBinDir)
        checks["review3_ffmpeg_stall_timeout_progress_and_hang"] = (progressPassed && stalledKilled)

        // #2 (shuffle) + #10 (two-window Focus) + #11 (key repeat ignore on Space)
        if let sampleClip = videoPaths.first {
            // Key repeat on Space must be ignored
            applyPreset(.twoCol, announce: false)
            clearAllMedia()
            globalPlaying = true
            distributeVideos([sampleClip], targetTileId: nil)
            if let repSpace = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: mainWindow.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: true, keyCode: 49
            ) {
                handleKeyDown(repSpace)
                checks["review11_space_key_repeat_ignored"] = globalPlaying
            } else {
                checks["review11_space_key_repeat_ignored"] = false
            }

            // #10: Focus in Window A then Window B, exit A then B -> both playing
            let winB = delegate.openNewWindow(withPaths: [sampleClip], activate: false)
            winB.globalPlaying = true
            globalPlaying = true
            if let aTile = loadedTiles.first?.id, let bTile = winB.loadedTiles.first?.id {
                enterFocusMode(tileId: aTile)
                winB.enterFocusMode(tileId: bTile)
                exitFocusMode(announce: false)
                winB.exitFocusMode(announce: false)
                checks["review10_two_window_focus_exit_restores_both"] = (globalPlaying && winB.globalPlaying)
            } else {
                checks["review10_two_window_focus_exit_restores_both"] = false
            }
            delegate.workspaceDidClose(winB)

            // #2: Shuffle with a photo + video gives audio to the video
            let tmpImg = FileManager.default.temporaryDirectory.appendingPathComponent("mp-shuf-\(UUID().uuidString).png")
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: tmpImg)
                clearAllMedia()
                videoPool = [tmpImg.path, sampleClip]
                shuffleFromPool()
                let audibleVideos = loadedTiles.filter { !$0.isImage && !$0.muted }.count
                checks["review2_shuffle_with_photo_keeps_video_audible"] = (audibleVideos == 1)
                try? FileManager.default.removeItem(at: tmpImg)
            } else {
                checks["review2_shuffle_with_photo_keeps_video_audible"] = false
            }
        } else {
            skipped.append("review11_space_key_repeat_ignored")
            skipped.append("review10_two_window_focus_exit_restores_both")
            skipped.append("review2_shuffle_with_photo_keeps_video_audible")
        }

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
#endif
