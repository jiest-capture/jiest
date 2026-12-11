import AppKit
import CoreGraphics
import Foundation

/// Module entry point owned by `ui-eng` (`Sources/UI/`).
/// Wires native macOS Menu Bar + Library Popover, Editor Window + Toolbars + Backdrop Inspector,
/// Quick Preview Thumbnail, 4-Tab Preferences Window, Uploads Window, HUD Notifications,
/// Permission Onboarding Sheet, Always-On-Top Floating Pinned Windows, and Capture Stack Staging Window.
@MainActor
public enum UIModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices
    ) -> UIModuleServices {
        let menuBar = MenuBarManager(
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system
        )
        let editorWindows = EditorWindowManager(
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system
        )
        let pinnedWindows = PinnedWindowManager(
            preferencesStore: preferencesStore,
            system: system
        )
        let captureStack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system
        )
        return UIModuleServices(
            menuBar: menuBar,
            editorWindows: editorWindows,
            pinnedWindows: pinnedWindows,
            captureStack: captureStack
        )
    }
}
