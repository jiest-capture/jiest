import Foundation

/// Wires all feature modules (`Capture`, `Canvas`, `Tools`, `UI`, `System`) into a single `AppCoordinator`.
/// Feature engineers replace stub implementations inside their own `*Module.makeServices(...)` factories
/// without modifying this file.
@MainActor
enum AppBootstrap {
    static func makeCoordinator(preferencesStore: PreferencesStore = PreferencesStore()) -> AppCoordinator {
        let tools = ToolsModule.makeServices(preferencesStore: preferencesStore)
        let capture = CaptureModule.makeServices(preferencesStore: preferencesStore)
        let canvas = CanvasModule.makeServices(preferencesStore: preferencesStore, tools: tools)
        let system = SystemModule.makeServices(preferencesStore: preferencesStore, tools: tools)
        let ui = UIModule.makeServices(
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system
        )

        return AppCoordinator(
            preferencesStore: preferencesStore,
            captureServices: capture,
            canvasServices: canvas,
            toolsServices: tools,
            uiServices: ui,
            systemServices: system
        )
    }
}
