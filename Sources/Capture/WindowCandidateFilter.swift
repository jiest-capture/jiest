import AppKit
import CoreGraphics
import Foundation

/// Filters raw `CGWindowList` / `ScreenCaptureKit` window inventories down to user-selectable
/// application windows, palettes, sheets, and open menus/popovers while preserving front-to-back Z-order.
///
/// Specifically eliminates non-capturable or desktop-blocking system shell surfaces such as:
/// - macOS 26 Tahoe's full-display `com.apple.dock` ("Dock" / "程序坞") window at `kCGWindowLayer == 20`,
///   which otherwise sits above all `layer == 0` app windows on Desktop Spaces and intercepts every hover/click.
/// - Stage Manager / Window Tiling containers (`com.apple.WindowManager`), dynamic wallpaper agents
///   (`com.apple.wallpaper.*`), `Window Server`, cursor indicators, and system HUD overlays.
/// - Top menu-bar background strips and `24–38pt` menu-bar status item icon slots (`layer >= 24`).
/// - Full-display backdrop / dismissal-shield / widget canvas containers owned by system UI agents
///   (`NotificationCenter`, `ControlCenter`, `SystemUIServer`, `Spotlight`, `loginwindow`) or non-`.regular`
///   background/menu-bar utilities (`LSUIElement` `.accessory` / `.prohibited` processes).
internal enum WindowCandidateFilter {
    /// Minimum point dimensions for a selectable window candidate (filters out 1×1 / 2×2 responder helpers).
    static let minimumSelectableDimension: CGFloat = 16.0

    /// Exclusive upper bound on `CGWindowLevel` (retains normal `0`, floating `3`, modal `8`, utility `19`,
    /// Spotlight/status popovers `20..25`, popup/context menus `101`, and tooltips `102..200`, while excluding
    /// drag proxies `500`, screen savers / software dimmers `1000`, and shield / cursor layers `>= 1000`).
    static let maximumSelectableLayer: Int = 500

    /// Fraction of a display's area above which a window is considered full-display / near-full-display.
    private static let fullDisplayCoverageThreshold: CGFloat = 0.85

    /// System desktop & compositor daemons that never own user-selectable application windows.
    private static let excludedSystemBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.windowmanager",
        "com.apple.cursoruiviewservice",
        "com.apple.screencaptureui",
        "com.apple.screencapture",
        "com.apple.osduihelper",
        "com.apple.universalcontrol",
        "com.apple.accessibility.universalaccessauthwarn"
    ]

    private static let excludedSystemBundleIDPrefixes: [String] = [
        "com.apple.wallpaper"
    ]

    /// Fallback owner names used when `bundleIdentifier` is `nil` (such as `Window Server`) or belongs to `com.apple.*`.
    private static let excludedSystemOwnerNames: Set<String> = [
        "window server",
        "windowserver",
        "dock",
        "程序坞",
        "windowmanager",
        "wallpaper",
        "wallpaperagent",
        "墙纸",
        "cursoruiviewservice",
        "screencaptureui",
        "screencapture",
        "osduihelper",
        "universalcontrol"
    ]

    /// System UI agents whose bounded popovers/banners/dialogs (e.g. open Control Center popover,
    /// Spotlight search bar, Notification banner, Force Quit window) remain selectable, while their
    /// full-display background containers / click-outside dismissal shields are excluded.
    private static let systemUIAgentBundleIDs: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.spotlight",
        "com.apple.loginwindow",
        "com.apple.textinputmenuagent",
        "com.apple.textinputswitcher",
        "com.apple.talagent",
        "com.apple.airplayuiagent"
    ]

    private static let systemUIAgentOwnerNames: Set<String> = [
        "control center",
        "controlcenter",
        "控制中心",
        "notification center",
        "notificationcenter",
        "通知中心",
        "systemuiserver",
        "spotlight",
        "聚焦",
        "textinputmenuagent",
        "textinputswitcher"
    ]

    /// Merges front-to-back `CGWindowList` entries with `ScreenCaptureKit` shareable windows and filters out
    /// non-selectable desktop, Dock, menu-bar, and full-display system/agent shield surfaces.
    ///
    /// - When `scWindows` is non-empty: keeps only shareable windows confirmed by `ScreenCaptureKit` in
    ///   `cgWindows` Z-order (enriching metadata from both sources), and appends any `scWindows` not seen in
    ///   `cgWindows` unless `CGWindowList` explicitly rejected them (e.g., `alpha <= 0.05` or `sharingState == 0`).
    /// - When `scWindows` is empty: falls back to `cgWindows`.
    static func mergeAndFilter(
        cgWindows: [WindowInfo],
        rejectedCGWindowIDs: Set<CGWindowID> = [],
        scWindows: [WindowInfo],
        displays: [DisplayInfo],
        excludingSelf: Bool,
        selfPID: pid_t,
        isNonRegularProcess: ((WindowInfo) -> Bool)? = nil
    ) -> [WindowInfo] {
        let merged: [WindowInfo]
        if !scWindows.isEmpty {
            if cgWindows.isEmpty {
                merged = scWindows.filter { !rejectedCGWindowIDs.contains($0.windowID) }
            } else {
                let scByID = Dictionary(uniqueKeysWithValues: scWindows.map { ($0.windowID, $0) })
                var combined: [WindowInfo] = []
                combined.reserveCapacity(min(cgWindows.count, scWindows.count))
                var seen = Set<CGWindowID>()

                for cgWin in cgWindows {
                    guard !seen.contains(cgWin.windowID) else { continue }
                    seen.insert(cgWin.windowID)
                    guard let scWin = scByID[cgWin.windowID] else {
                        // Omitted by `SCShareableContent(excludingDesktopWindows: true)` -> unshareable or desktop surface.
                        continue
                    }
                    combined.append(enrich(scWin: scWin, fallbackCGWin: cgWin))
                }

                // Do not append unmatched `scWindows`: `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements])`
                // already defines the visible non-desktop set, so omitted SCWindows are off-screen, cross-Space, or desktop containers.
                merged = combined
            }
        } else {
            merged = cgWindows
        }

        return filter(
            merged,
            displays: displays,
            excludingSelf: excludingSelf,
            selfPID: selfPID,
            isNonRegularProcess: isNonRegularProcess
        )
    }

    /// Filters `windows` in place order (preserving authoritative front-to-back Z-order).
    static func filter(
        _ windows: [WindowInfo],
        displays: [DisplayInfo],
        excludingSelf: Bool,
        selfPID: pid_t,
        isNonRegularProcess: ((WindowInfo) -> Bool)? = nil
    ) -> [WindowInfo] {
        let nonRegularChecker = isNonRegularProcess ?? Self.defaultIsNonRegularProcess
        return windows.filter { window in
            isSelectable(
                window,
                displays: displays,
                excludingSelf: excludingSelf,
                selfPID: selfPID,
                isNonRegularProcess: nonRegularChecker
            )
        }
    }

    /// Evaluates whether a single `WindowInfo` is a valid user-selectable window candidate.
    static func isSelectable(
        _ window: WindowInfo,
        displays: [DisplayInfo],
        excludingSelf: Bool,
        selfPID: pid_t,
        isNonRegularProcess: (WindowInfo) -> Bool = Self.defaultIsNonRegularProcess
    ) -> Bool {
        if excludingSelf && window.ownerPID == selfPID {
            return false
        }

        guard window.isOnScreen,
              window.frame.width >= minimumSelectableDimension,
              window.frame.height >= minimumSelectableDimension,
              window.layer >= 0,
              window.layer < maximumSelectableLayer else {
            return false
        }

        let trimmedBundleID = window.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let bundleID = (trimmedBundleID?.isEmpty == false) ? trimmedBundleID : nil
        let ownerLower = window.ownerName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // 1. Always exclude desktop/compositor shell daemons (Dock / 程序坞, WindowManager, Wallpaper, Window Server).
        if isExcludedDesktopOrCompositorDaemon(bundleID: bundleID, ownerLower: ownerLower) {
            return false
        }

        // 2. Exclude top menu-bar background strips and menu-bar status item icon slots (24–44pt tall at display top).
        if isMenuBarStripOrStatusItem(window, displays: displays) {
            return false
        }

        // 3. Check full-display / near-full-display container & dismissal-shield overlays.
        if coversNearlyEntireDisplay(window.frame, displays: displays) {
            // System UI agents (NotificationCenter widgets/banners canvas, ControlCenter/Spotlight shields, etc.)
            if isSystemUIAgent(bundleID: bundleID, ownerLower: ownerLower) {
                return false
            }
            // Finder normal windows live at layer == 0; exclude any full-display layer > 0 desktop/shield overlay
            // as well as untitled layer == 0 desktop containers spanning the raw display frame including the menu bar.
            if bundleID == "com.apple.finder" {
                if window.layer > 0 {
                    return false
                }
                if window.layer == 0,
                   window.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   coversEntireRawDisplayFrameIncludingMenuBar(window.frame, displays: displays) {
                    return false
                }
            }
            // Non-regular background/menu-bar processes (.accessory / .prohibited) never own legitimate full-display
            // windows floating above normal app windows (layer > 0), nor untitled full-bleed desktop frames covering the menu bar.
            if isNonRegularProcess(window) {
                if window.layer > 0 {
                    return false
                }
                let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedTitle.isEmpty && coversEntireRawDisplayFrameIncludingMenuBar(window.frame, displays: displays) {
                    return false
                }
            }
        }

        return true
    }

    /// Returns all selectable windows containing `quartzPoint` in front-to-back Z-order.
    static func windowsContaining(
        _ quartzPoint: CGPoint,
        in windows: [WindowInfo]
    ) -> [WindowInfo] {
        windows.filter { $0.isOnScreen && $0.frame.contains(quartzPoint) }
    }

    /// Returns the topmost selectable window containing `quartzPoint` (or the cycled candidate when `cycleIndex > 0`).
    static func hitTest(
        at quartzPoint: CGPoint,
        in windows: [WindowInfo],
        cycleIndex: Int = 0
    ) -> WindowInfo? {
        if cycleIndex <= 0 {
            return windows.first { $0.isOnScreen && $0.frame.contains(quartzPoint) }
        }
        let matches = windowsContaining(quartzPoint, in: windows)
        guard !matches.isEmpty else { return nil }
        return matches[cycleIndex % matches.count]
    }

    // MARK: - Private Classification Helpers

    private static func enrich(scWin: WindowInfo, fallbackCGWin: WindowInfo) -> WindowInfo {
        let resolvedTitle = scWin.title.isEmpty ? fallbackCGWin.title : scWin.title
        let resolvedOwner = scWin.ownerName.isEmpty ? fallbackCGWin.ownerName : scWin.ownerName
        let resolvedBundleID = (scWin.bundleIdentifier?.isEmpty == false)
            ? scWin.bundleIdentifier
            : fallbackCGWin.bundleIdentifier
        let resolvedPID = scWin.ownerPID != 0 ? scWin.ownerPID : fallbackCGWin.ownerPID
        let fallbackHasValidSize =
            fallbackCGWin.frame.width >= minimumSelectableDimension &&
            fallbackCGWin.frame.height >= minimumSelectableDimension
        let scFrameInflated =
            scWin.frame.width > fallbackCGWin.frame.width * 1.25 + 8.0 ||
            scWin.frame.height > fallbackCGWin.frame.height * 1.25 + 8.0
        let resolvedFrame = (fallbackHasValidSize && scFrameInflated)
            ? fallbackCGWin.frame
            : scWin.frame
        return WindowInfo(
            windowID: scWin.windowID,
            title: resolvedTitle,
            ownerName: resolvedOwner,
            ownerPID: resolvedPID,
            bundleIdentifier: resolvedBundleID,
            frame: resolvedFrame,
            layer: scWin.layer,
            isOnScreen: scWin.isOnScreen && fallbackCGWin.isOnScreen
        )
    }

    private static func isExcludedDesktopOrCompositorDaemon(
        bundleID: String?,
        ownerLower: String
    ) -> Bool {
        if let bundleID {
            if excludedSystemBundleIDs.contains(bundleID) {
                return true
            }
            if excludedSystemBundleIDPrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                return true
            }
            if bundleID.hasPrefix("com.apple.") && excludedSystemOwnerNames.contains(ownerLower) {
                return true
            }
            return false
        }

        // No bundle identifier (e.g. `Window Server` or unbundled BSD/daemon process)
        if ownerLower.isEmpty || excludedSystemOwnerNames.contains(ownerLower) {
            return true
        }
        return false
    }

    private static func isSystemUIAgent(
        bundleID: String?,
        ownerLower: String
    ) -> Bool {
        if let bundleID {
            if systemUIAgentBundleIDs.contains(bundleID) {
                return true
            }
            if bundleID.hasPrefix("com.apple.") && systemUIAgentOwnerNames.contains(ownerLower) {
                return true
            }
            return false
        }
        return systemUIAgentOwnerNames.contains(ownerLower)
    }

    private static func isMenuBarStripOrStatusItem(
        _ window: WindowInfo,
        displays: [DisplayInfo]
    ) -> Bool {
        let maxMenuBarHeight: CGFloat = 44.0
        guard window.frame.height <= maxMenuBarHeight else {
            return false
        }

        let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)

        if displays.isEmpty {
            let atPrimaryTop = abs(window.frame.minY) <= 4.0 && window.frame.maxY <= 48.0
            return atPrimaryTop && window.layer >= 24
        }

        for display in displays where display.frame.width > 0 && display.frame.height > 0 {
            let alignedWithTop = abs(window.frame.minY - display.frame.minY) <= 4.0
                && window.frame.maxY <= display.frame.minY + 48.0
            let horizontallyOnDisplay = window.frame.maxX > display.frame.minX
                && window.frame.minX < display.frame.maxX
            guard alignedWithTop && horizontallyOnDisplay else { continue }

            // Menu bar background (`kCGMainMenuWindowLevel == 24`) or status item icons (`kCGStatusWindowLevel == 25`).
            if window.layer >= 24 {
                return true
            }
            // Untitled full-width menu bar tracking strips occasionally created by apps across the top edge.
            if trimmedTitle.isEmpty && window.frame.width >= display.frame.width * 0.9 {
                return true
            }
        }

        return false
    }

    private static func coversNearlyEntireDisplay(
        _ windowFrame: CGRect,
        displays: [DisplayInfo]
    ) -> Bool {
        let validDisplays = displays.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        if validDisplays.isEmpty {
            return windowFrame.width >= 1024.0 && windowFrame.height >= 640.0
        }
        for display in validDisplays {
            let inter = windowFrame.intersection(display.frame)
            guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
            let displayArea = display.frame.width * display.frame.height
            let interArea = inter.width * inter.height
            if interArea >= displayArea * fullDisplayCoverageThreshold {
                return true
            }
        }
        return false
    }

    private static func coversEntireRawDisplayFrameIncludingMenuBar(
        _ windowFrame: CGRect,
        displays: [DisplayInfo]
    ) -> Bool {
        let validDisplays = displays.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        if validDisplays.isEmpty {
            return abs(windowFrame.minY) <= 1.0 && windowFrame.width >= 1024.0 && windowFrame.height >= 640.0
        }
        for display in validDisplays {
            let inter = windowFrame.intersection(display.frame)
            guard !inter.isNull else { continue }
            if inter.width >= display.frame.width - 2.0 && inter.height >= display.frame.height - 2.0 {
                return true
            }
        }
        return false
    }

    private static func defaultIsNonRegularProcess(_ window: WindowInfo) -> Bool {
        if let app = NSRunningApplication(processIdentifier: window.ownerPID) {
            return app.activationPolicy != .regular
        }
        // When `NSRunningApplication` cannot resolve the PID (e.g. non-AppKit daemon without a bundle ID),
        // treat missing bundle IDs as non-regular while treating explicit app bundle IDs (including unit-test
        // mock PIDs) as regular applications.
        let hasBundleID = (window.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        return !hasBundleID
    }
}
