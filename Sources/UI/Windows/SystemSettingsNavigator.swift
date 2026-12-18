import AppKit
import CoreGraphics
import Foundation

/// Exact Privacy & Security sub-panes inside macOS System Settings.
enum SystemPrivacyPane: Sendable, Equatable {
    case screenRecording
    case accessibility
    case microphone
    case automation

    var settingsURL: URL? {
        switch self {
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .automation:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        }
    }

    var localizedTitle: String {
        switch self {
        case .screenRecording:
            return L10n.tr("permissions.screen_recording.title")
        case .accessibility:
            return L10n.tr("permissions.accessibility.title")
        case .microphone:
            return L10n.tr("permissions.microphone.title")
        case .automation:
            return L10n.tr("permissions.automation.title")
        }
    }
}

/// Navigates directly to exact System Settings Privacy panes and locates the live System Settings
/// window bounds (without requiring Accessibility or Screen Recording permissions) so the Codex-style
/// draggable app guide dock can anchor right underneath the apps list.
@MainActor
enum SystemSettingsNavigator {
    static let systemSettingsBundleID = "com.apple.systempreferences"

    static func open(_ pane: SystemPrivacyPane) {
        guard !UIRuntimeEnvironment.isUnitTestHost,
              let url = pane.settingsURL else {
            return
        }
        NSWorkspace.shared.open(url)

        // Ensure System Settings comes to the front even if it was already open on another pane or Space.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: systemSettingsBundleID).first {
                app.activate(options: [.activateAllWindows])
            }
        }
    }

    /// Returns the main System Settings window frame in AppKit global coordinates (bottom-left origin),
    /// or `nil` if System Settings is not currently visible on screen.
    /// Note: `CGWindowListCopyWindowInfo` returns `kCGWindowBounds` & `kCGWindowOwnerPID` without
    /// requiring either Accessibility or Screen Recording permissions.
    static func systemSettingsWindowFrameAppKit() -> CGRect? {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return nil }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: systemSettingsBundleID)
        let pids = Set(apps.filter { !$0.isTerminated && !$0.isHidden }.map(\.processIdentifier))
        guard !pids.isEmpty else { return nil }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var bestQuartzFrame: CGRect?
        var bestArea: CGFloat = 0

        for entry in list {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                  pids.contains(ownerPID) else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard layer == 0,
                  alpha > 0.1,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 420,
                  bounds.height >= 320 else {
                continue
            }
            let area = bounds.width * bounds.height
            if area > bestArea {
                bestArea = area
                bestQuartzFrame = bounds
            }
        }

        guard let quartzFrame = bestQuartzFrame else { return nil }
        let primaryHeight = CaptureCoordinateConverter.currentPrimaryDisplayHeight()
        return CaptureCoordinateConverter.quartzToAppKit(
            rect: quartzFrame,
            primaryDisplayHeight: primaryHeight
        )
    }

    static var isSystemSettingsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: systemSettingsBundleID).isEmpty
    }

    static var isSystemSettingsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == systemSettingsBundleID
    }
}
