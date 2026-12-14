import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO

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

    /// Reconstructs an editable `ScreenshotDocument` from a decoded `EditableDocumentSidecar` and its base image.
    nonisolated public static func restoreDocument(
        from sidecar: EditableDocumentSidecar,
        baseImage: CGImage,
        savedURL: URL? = nil
    ) -> ScreenshotDocument {
        ScreenshotDocument(
            id: sidecar.documentID,
            baseImage: baseImage,
            scaleFactor: sidecar.scaleFactor,
            cropRect: sidecar.cropRect,
            rotation: sidecar.rotation,
            extendedCanvas: sidecar.extendedCanvas,
            annotations: sidecar.annotations,
            backdrop: sidecar.backdrop,
            metadata: sidecar.metadata,
            isDirty: false,
            lastSavedURL: savedURL ?? sidecar.metadata.fileURL,
            nextCounterValue: sidecar.nextCounterValue
        )
    }

    /// Loads an `EditableDocumentSidecar` manifest JSON (and its sibling base image) into an editable `ScreenshotDocument`.
    nonisolated public static func loadDocument(
        fromSidecarURL manifestURL: URL,
        savedURL: URL? = nil,
        imageEncoding: (any ImageEncodingServicing)? = nil
    ) throws -> ScreenshotDocument {
        let data = try Data(contentsOf: manifestURL)
        let sidecar = try JSONDecoder().decode(EditableDocumentSidecar.self, from: data)
        let baseImageURL = manifestURL.deletingLastPathComponent().appendingPathComponent(sidecar.baseImageFileName)

        let baseImage: CGImage
        if let imageEncoding, let decoded = try? imageEncoding.decodeImage(from: baseImageURL) {
            baseImage = decoded.image
        } else if let source = CGImageSourceCreateWithURL(baseImageURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            baseImage = cgImage
        } else {
            throw JiestError.imageDecodingFailed("Could not decode sidecar base image at \(baseImageURL.path).")
        }

        return restoreDocument(from: sidecar, baseImage: baseImage, savedURL: savedURL)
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
