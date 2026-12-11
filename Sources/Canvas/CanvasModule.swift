import AppKit
import Combine
import CoreGraphics
import Foundation

/// Module entry point owned by `canvas-eng` (`Sources/Canvas/`).
/// Wires production `CanvasRenderer`, `CanvasSession`, and `InteractiveCanvasView` behind `CanvasModuleServices`.
@MainActor
public enum CanvasModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices
    ) -> CanvasModuleServices {
        let renderer = CanvasRenderer(
            imageProcessing: tools.imageProcessing,
            imageEncoding: tools.imageEncoding
        )
        let provider = CanvasSessionProvider(
            renderer: renderer,
            preferencesStore: preferencesStore
        )
        return CanvasModuleServices(renderer: renderer, sessionProvider: provider)
    }
}

@MainActor
final class CanvasSessionProvider: CanvasSessionProviding {
    private let renderer: CanvasRenderer
    private let preferencesStore: PreferencesStore

    init(renderer: CanvasRenderer, preferencesStore: PreferencesStore) {
        self.renderer = renderer
        self.preferencesStore = preferencesStore
    }

    func makeSession(
        for document: ScreenshotDocument,
        defaultStyle: AnnotationStyle,
        measurementUnit: MeasurementUnit,
        snapToObjects: Bool,
        tools: ToolsModuleServices
    ) -> any CanvasSessionControlling {
        CanvasSession(
            document: document,
            defaultStyle: defaultStyle,
            measurementUnit: measurementUnit,
            snapToObjects: snapToObjects,
            renderer: renderer,
            tools: tools,
            preferencesStore: preferencesStore
        )
    }

    func makeCanvasView(for session: any CanvasSessionControlling) -> NSView {
        if let concrete = session as? CanvasSession {
            return CanvasContainerScrollView(session: concrete, renderer: renderer)
        }
        // Fallback wrapper if a custom test mock conforms to CanvasSessionControlling
        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyDown
        let rendered = (try? session.renderFinalImage(
            includeBackdrop: session.document.backdrop.isEnabled,
            downscaleTo1x: false
        )) ?? session.document.baseImage
        imageView.image = NSImage(cgImage: rendered, size: session.document.pointSize)
        return imageView
    }
}
