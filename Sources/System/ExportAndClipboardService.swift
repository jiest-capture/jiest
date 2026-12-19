import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Retained-delegate subclass of `NSFilePromiseProvider`.
///
/// `NSFilePromiseProvider.delegate` is `weak` in AppKit; retaining our delegate here guarantees
/// drag-and-drop file promises remain alive for the duration of the drag session with zero retain cycle
/// (the delegate does not hold a reference back to the provider).
public final class ScreenshotFilePromiseProvider: NSFilePromiseProvider {
    private let retainedDelegate: ScreenshotFilePromiseDelegate

    public init(fileType: String, delegate: ScreenshotFilePromiseDelegate) {
        self.retainedDelegate = delegate
        super.init()
        self.fileType = fileType
        self.delegate = delegate
    }
}

/// Lazily encodes and writes a screenshot file onto disk when dropped onto Finder, Slack, Chrome, Notes, etc.
public final class ScreenshotFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    public let suggestedFilename: String
    public let resolvedFormat: ImageExportFormat

    private let image: CGImage
    private let quality: Double
    private let scaleFactor: CGFloat
    private let downscaleTo1x: Bool
    private let imageEncoding: any ImageEncodingServicing
    private let workQueue: OperationQueue

    public init(
        image: CGImage,
        suggestedFilename: String,
        resolvedFormat: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool,
        imageEncoding: any ImageEncodingServicing
    ) {
        self.image = image
        self.suggestedFilename = suggestedFilename
        self.resolvedFormat = resolvedFormat
        self.quality = quality
        self.scaleFactor = scaleFactor
        self.downscaleTo1x = downscaleTo1x
        self.imageEncoding = imageEncoding

        let queue = OperationQueue()
        queue.name = "com.jiest.file-promise-writer"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        self.workQueue = queue
        super.init()
    }

    @MainActor
    public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        _ = (filePromiseProvider, fileType)
        return suggestedFilename
    }

    @MainActor
    public func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        _ = filePromiseProvider
        return workQueue
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        _ = filePromiseProvider
        do {
            let formatFromDestination = ImageExportFormat.fromFileExtension(url.pathExtension) ?? resolvedFormat
            let encoded = try imageEncoding.encode(
                image,
                format: formatFromDestination,
                quality: quality,
                scaleFactor: scaleFactor,
                downscaleTo1x: downscaleTo1x
            )
            let parent = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try encoded.data.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

/// Dedicated printable AppKit view rendering a `CGImage` scaled crisply with aspect-fit inside page bounds.
@MainActor
public final class PrintableScreenshotView: NSView {
    public let image: CGImage
    public let scaleFactor: CGFloat

    public init(image: CGImage, scaleFactor: CGFloat, frame: NSRect) {
        self.image = image
        self.scaleFactor = max(scaleFactor, 1.0)
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func draw(_ dirtyRect: NSRect) {
        _ = dirtyRect
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.interpolationQuality = .high
        let drawRect = Self.aspectFitRect(
            imageSize: CGSize(width: image.width, height: image.height),
            in: bounds
        )
        context.draw(image, in: drawRect)
        context.restoreGState()
    }

    public static func aspectFitRect(imageSize: CGSize, in container: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let originX = container.minX + (container.width - width) * 0.5
        let originY = container.minY + (container.height - height) * 0.5
        return CGRect(x: originX, y: originY, width: width, height: height)
    }
}

/// Format selector accessory view for `NSSavePanel` that updates the filename extension when changed
/// while still preserving any explicit extension typed by the user in the filename field.
@MainActor
private final class SaveAsFormatAccessoryController: NSObject {
    let view: NSView
    private weak var savePanel: NSSavePanel?
    private let popupButton: NSPopUpButton
    private let formats: [ImageExportFormat] = [.png, .jpeg, .webp, .heic]
    private(set) var selectedFormat: ImageExportFormat

    init(savePanel: NSSavePanel, initialFormat: ImageExportFormat) {
        self.savePanel = savePanel
        self.selectedFormat = initialFormat == .autoPngJpeg ? .png : initialFormat

        let label = NSTextField(labelWithString: L10n.tr("save_panel.format_label"))
        label.font = .systemFont(ofSize: 13)
        label.translatesAutoresizingMaskIntoConstraints = false

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        for format in formats {
            popup.addItem(withTitle: format.displayName)
        }
        if let initialIdx = formats.firstIndex(of: self.selectedFormat) {
            popup.selectItem(at: initialIdx)
        }
        self.popupButton = popup

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 38))
        container.addSubview(label)
        container.addSubview(popup)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            popup.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            popup.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 140)
        ])
        self.view = container
        super.init()

        popup.target = self
        popup.action = #selector(formatSelectionChanged(_:))
    }

    @objc private func formatSelectionChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard formats.indices.contains(index) else { return }
        selectedFormat = formats[index]

        guard let panel = savePanel else { return }
        let currentName = panel.nameFieldStringValue
        let baseName = (currentName as NSString).deletingPathExtension
        let effectiveBase = baseName.isEmpty ? "Screenshot" : baseName
        panel.nameFieldStringValue = "\(effectiveBase).\(selectedFormat.fileExtension)"
    }
}

/// Production clipboard, file save, Save As, drag-out file promise, print, and share sheet service (SPEC §11).
@MainActor
public final class ExportAndClipboardService: ExportAndClipboardServicing {
    private let imageEncoding: any ImageEncodingServicing
    private let imageProcessing: any ImageProcessingServicing
    private let pasteboard: NSPasteboard
    private let fileManager: FileManager
    private let filenameEngine: FilenameTemplateEngine

    /// Total number of images successfully saved by this service instance.
    public private(set) var saveCount: Int = 0

    public init(
        imageEncoding: any ImageEncodingServicing,
        imageProcessing: any ImageProcessingServicing,
        pasteboard: NSPasteboard? = nil,
        fileManager: FileManager = .default,
        filenameEngine: FilenameTemplateEngine = FilenameTemplateEngine()
    ) {
        self.imageEncoding = imageEncoding
        self.imageProcessing = imageProcessing
        self.pasteboard = pasteboard ?? UIRuntimeEnvironment.pasteboard
        self.fileManager = fileManager
        self.filenameEngine = filenameEngine
    }

    // MARK: - Clipboard Copy

    /// Pixel count threshold above which uncompressed TIFF is skipped on pasteboard writes
    /// to prevent UI stalls and slow paste into IM/browser apps.
    public nonisolated static let tiffSkipPixelThreshold: Int = 8_000_000

    public struct ClipboardPayload: Sendable {
        public let pngData: Data
        public let tiffData: Data?
    }

    public func copyImageToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences
    ) throws {
        try copyImageToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferences,
            forceDownscaleTo1x: nil
        )
    }

    public func copyImageToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool?
    ) throws {
        let payload = try Self.prepareClipboardPayload(
            image: image,
            scaleFactor: scaleFactor,
            preferences: preferences,
            forceDownscaleTo1x: forceDownscaleTo1x,
            imageEncoding: imageEncoding,
            tiffSkipPixelThreshold: Self.tiffSkipPixelThreshold
        )
        try writeClipboardPayloadToPasteboard(payload)
    }

    /// Encodes PNG/TIFF off the main thread and writes the resulting payload to `NSPasteboard` on `@MainActor`.
    public func copyImageToClipboardAsync(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool? = nil
    ) async throws {
        let encoder = imageEncoding
        let threshold = Self.tiffSkipPixelThreshold
        let payload = try await Task.detached(priority: .userInitiated) {
            try Self.prepareClipboardPayload(
                image: image,
                scaleFactor: scaleFactor,
                preferences: preferences,
                forceDownscaleTo1x: forceDownscaleTo1x,
                imageEncoding: encoder,
                tiffSkipPixelThreshold: threshold
            )
        }.value
        try writeClipboardPayloadToPasteboard(payload)
    }

    private func writeClipboardPayloadToPasteboard(_ payload: ClipboardPayload) throws {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(payload.pngData, forType: .png)
        if let tiffData = payload.tiffData {
            item.setData(tiffData, forType: .tiff)
        }
        guard pasteboard.writeObjects([item]) else {
            throw JiestError.fileWriteFailed(L10n.tr("error.pasteboard_write_failed"))
        }
    }

    public nonisolated static func prepareClipboardPayload(
        image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool?,
        imageEncoding: any ImageEncodingServicing,
        tiffSkipPixelThreshold: Int = ExportAndClipboardService.tiffSkipPixelThreshold
    ) throws -> ClipboardPayload {
        let safeScale = max(scaleFactor, 1.0)
        let shouldDownscale = forceDownscaleTo1x ?? preferences.downscaleRetinaTo1x
        let effectiveScale: CGFloat = shouldDownscale ? 1.0 : safeScale

        var encoded = try imageEncoding.encode(
            image,
            format: .png,
            quality: preferences.lossyQuality,
            scaleFactor: safeScale,
            downscaleTo1x: shouldDownscale
        )

        var effectiveImage = (try? imageEncoding.decodeImage(from: encoded.data)) ?? image

        // Defensive 1x downscale fallback in case an injected/stub encoder does not downscale.
        if shouldDownscale, safeScale > 1.0 {
            let expectedWidth = max(1, Int((CGFloat(image.width) / safeScale).rounded()))
            let expectedHeight = max(1, Int((CGFloat(image.height) / safeScale).rounded()))
            if effectiveImage.width == image.width, expectedWidth < image.width {
                if let downscaled = Self.downscaleImage(image, toWidth: expectedWidth, height: expectedHeight) {
                    effectiveImage = downscaled
                    if let reencodedPNG = Self.encodeImageWithDPI(downscaled, utType: .png, dpi: 72.0) {
                        encoded = (reencodedPNG, .png)
                    }
                }
            }
        }

        let targetDPI = 72.0 * effectiveScale
        if effectiveScale > 1.0,
           Self.extractDPIScaleFactor(fromData: encoded.data) == nil,
           let pngWithDPI = Self.encodeImageWithDPI(effectiveImage, utType: .png, dpi: targetDPI) {
            encoded = (pngWithDPI, .png)
        }

        let pixelCount = effectiveImage.width * effectiveImage.height
        let tiffData: Data?
        if pixelCount <= tiffSkipPixelThreshold {
            tiffData = Self.encodeTIFFWithDPI(effectiveImage, scaleFactor: effectiveScale, dpi: targetDPI)
        } else {
            tiffData = nil
        }

        return ClipboardPayload(pngData: encoded.data, tiffData: tiffData)
    }

    public func copyTextToClipboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public func copyBase64ToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences
    ) throws {
        try copyBase64ToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferences,
            forceDownscaleTo1x: nil
        )
    }

    public func copyBase64ToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool?
    ) throws {
        let dataURI = try imageEncoding.encodeBase64DataURI(
            image,
            format: preferences.saveFormat,
            quality: preferences.lossyQuality,
            scaleFactor: max(scaleFactor, 1.0),
            downscaleTo1x: forceDownscaleTo1x ?? preferences.downscaleRetinaTo1x
        )
        copyTextToClipboard(dataURI)
    }

    public func copyBase64ToClipboardAsync(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool? = nil
    ) async throws {
        let encoder = imageEncoding
        let shouldDownscale = forceDownscaleTo1x ?? preferences.downscaleRetinaTo1x
        let dataURI = try await Task.detached(priority: .userInitiated) {
            try encoder.encodeBase64DataURI(
                image,
                format: preferences.saveFormat,
                quality: preferences.lossyQuality,
                scaleFactor: max(scaleFactor, 1.0),
                downscaleTo1x: shouldDownscale
            )
        }.value
        copyTextToClipboard(dataURI)
    }

    // MARK: - Clipboard & File Open

    public func readImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)? {
        let candidateTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            .tiff
        ]

        for pasteboardType in candidateTypes {
            if let data = pasteboard.data(forType: pasteboardType),
               let decoded = Self.decodeImageAndScale(from: data) {
                return decoded
            }
        }

        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for fileURL in urls {
                if let loaded = try? openImageFromFile(fileURL) {
                    return loaded
                }
            }
        }

        if let nsImage = NSImage(pasteboard: pasteboard),
           let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let inferredScale: CGFloat
            if nsImage.size.width > 0 {
                inferredScale = max(1.0, (CGFloat(cgImage.width) / nsImage.size.width).rounded())
            } else {
                inferredScale = 1.0
            }
            return (cgImage, inferredScale)
        }

        return nil
    }

    /// Convenience alias matching SPEC naming.
    public func openImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)? {
        readImageFromClipboard()
    }

    public func openImageFromFile(_ url: URL) throws -> (image: CGImage, scaleFactor: CGFloat) {
        guard fileManager.fileExists(atPath: url.path) else {
            throw JiestError.imageDecodingFailed(L10n.tr("error.file_not_found", url.lastPathComponent))
        }
        let decoded = try imageEncoding.decodeImage(from: url)
        let dpiScale = Self.readDPIScaleFactor(from: url)
        let effectiveScale = max(decoded.scaleFactor, dpiScale ?? 1.0)
        return (decoded.image, effectiveScale)
    }

    // MARK: - Save & Save As

    public func saveImage(
        _ image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        customURL: URL?
    ) throws -> URL {
        try saveImage(
            image,
            metadata: metadata,
            preferences: preferences,
            customURL: customURL,
            forceDownscaleTo1x: nil
        )
    }

    public func saveImage(
        _ image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        customURL: URL?,
        forceDownscaleTo1x: Bool?
    ) throws -> URL {
        let safeScale = max(metadata.backingScaleFactor, 1.0)
        let shouldDownscale = forceDownscaleTo1x ?? preferences.downscaleRetinaTo1x
        let requestedFormat: ImageExportFormat
        if let ext = customURL?.pathExtension, !ext.isEmpty,
           let explicitFormat = ImageExportFormat.fromFileExtension(ext) {
            requestedFormat = explicitFormat
        } else {
            requestedFormat = preferences.saveFormat
        }

        var encoded = try imageEncoding.encode(
            image,
            format: requestedFormat,
            quality: preferences.lossyQuality,
            scaleFactor: safeScale,
            downscaleTo1x: shouldDownscale
        )

        // Ensure accurate exported pixel size for %w / %h template tokens.
        var exportedPixelSize = CGSize(width: image.width, height: image.height)
        if shouldDownscale, safeScale > 1.0 {
            let targetW = max(1, Int((CGFloat(image.width) / safeScale).rounded()))
            let targetH = max(1, Int((CGFloat(image.height) / safeScale).rounded()))
            exportedPixelSize = CGSize(width: targetW, height: targetH)
            if let decoded = try? imageEncoding.decodeImage(from: encoded.data) {
                if decoded.width == image.width, targetW < image.width,
                   let downscaled = Self.downscaleImage(image, toWidth: targetW, height: targetH) {
                    encoded = try imageEncoding.encode(
                        downscaled,
                        format: encoded.resolvedFormat,
                        quality: preferences.lossyQuality,
                        scaleFactor: 1.0,
                        downscaleTo1x: false
                    )
                } else {
                    exportedPixelSize = CGSize(width: decoded.width, height: decoded.height)
                }
            }
        }

        let targetURL: URL
        if let customURL {
            let parent = customURL.deletingLastPathComponent()
            do {
                try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw JiestError.fileWriteFailed(error.localizedDescription)
            }
            targetURL = customURL
        } else {
            let expandedFolderPath = (preferences.saveFolderPath as NSString).expandingTildeInPath
            let folderURL = URL(fileURLWithPath: expandedFolderPath, isDirectory: true)
            do {
                try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
            } catch {
                throw JiestError.fileWriteFailed(error.localizedDescription)
            }
            let context = FilenameTemplateEngine.Context(
                date: metadata.capturedAt,
                metadata: metadata,
                pixelSize: exportedPixelSize
            )
            targetURL = filenameEngine.makeUniqueFileURL(
                in: folderURL,
                template: preferences.filenameTemplate,
                format: encoded.resolvedFormat,
                context: context,
                fileManager: fileManager
            )
        }

        do {
            try encoded.data.write(to: targetURL, options: .atomic)
            saveCount += 1
            BSLog.system.info("Saved screenshot #\(self.saveCount) to \(targetURL.lastPathComponent, privacy: .public)")
            return targetURL
        } catch {
            throw JiestError.fileWriteFailed(error.localizedDescription)
        }
    }

    /// Resolves the final file URL & format for Save As, always preserving explicit user-typed extensions
    /// (`.png`, `.jpg`, `.jpeg`, `.webp`, `.heic`).
    public static func resolveSaveAsTarget(
        url: URL,
        selectedFormat: ImageExportFormat
    ) -> (url: URL, format: ImageExportFormat) {
        let ext = url.pathExtension
        if !ext.isEmpty, let explicitFormat = ImageExportFormat.fromFileExtension(ext) {
            return (url, explicitFormat)
        }
        if ext.isEmpty {
            let resolvedFormat = selectedFormat == .autoPngJpeg ? .png : selectedFormat
            return (url.appendingPathExtension(resolvedFormat.fileExtension), resolvedFormat)
        }
        return (url, selectedFormat)
    }

    public func presentSaveAsPanel(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) {
        let initialFormat = resolvedConcreteFormat(for: image, requested: preferences.saveFormat)
        let panel = NSSavePanel()
        panel.title = L10n.tr("save_panel.title")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.png, .jpeg, .webP, .heic]

        let expandedFolder = (preferences.saveFolderPath as NSString).expandingTildeInPath
        let folderURL = URL(fileURLWithPath: expandedFolder, isDirectory: true)
        if fileManager.fileExists(atPath: folderURL.path) {
            panel.directoryURL = folderURL
        }

        let exportedPixelSize = exportedSize(
            for: image,
            scaleFactor: metadata.backingScaleFactor,
            downscaleTo1x: preferences.downscaleRetinaTo1x
        )
        let context = FilenameTemplateEngine.Context(
            date: metadata.capturedAt,
            metadata: metadata,
            pixelSize: exportedPixelSize
        )
        let baseName = filenameEngine.renderBaseName(template: preferences.filenameTemplate, context: context)
        panel.nameFieldStringValue = "\(baseName).\(initialFormat.fileExtension)"

        let accessory = SaveAsFormatAccessoryController(savePanel: panel, initialFormat: initialFormat)
        panel.accessoryView = accessory.view

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(.failure(JiestError.captureCancelled))
                    return
                }
                guard response == .OK, let rawURL = panel.url else {
                    completion(.failure(JiestError.captureCancelled))
                    return
                }
                let resolved = Self.resolveSaveAsTarget(url: rawURL, selectedFormat: accessory.selectedFormat)
                var effectivePreferences = preferences
                effectivePreferences.saveFormat = resolved.format
                do {
                    let saved = try self.saveImage(
                        image,
                        metadata: metadata,
                        preferences: effectivePreferences,
                        customURL: resolved.url
                    )
                    completion(.success(saved))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Drag-Out File Promise

    public func makeFilePromiseProvider(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences
    ) -> NSFilePromiseProvider {
        let resolvedFormat = resolvedConcreteFormat(for: image, requested: preferences.saveFormat)
        let exportedPixelSize = exportedSize(
            for: image,
            scaleFactor: metadata.backingScaleFactor,
            downscaleTo1x: preferences.downscaleRetinaTo1x
        )
        let context = FilenameTemplateEngine.Context(
            date: metadata.capturedAt,
            metadata: metadata,
            pixelSize: exportedPixelSize
        )
        let baseName = filenameEngine.renderBaseName(template: preferences.filenameTemplate, context: context)
        let suggestedFilename = "\(baseName).\(resolvedFormat.fileExtension)"

        let delegate = ScreenshotFilePromiseDelegate(
            image: image,
            suggestedFilename: suggestedFilename,
            resolvedFormat: resolvedFormat,
            quality: preferences.lossyQuality,
            scaleFactor: max(metadata.backingScaleFactor, 1.0),
            downscaleTo1x: preferences.downscaleRetinaTo1x,
            imageEncoding: imageEncoding
        )
        return ScreenshotFilePromiseProvider(
            fileType: resolvedFormat.utType.identifier,
            delegate: delegate
        )
    }

    // MARK: - Print

    public func makePrintOperation(for image: CGImage, scaleFactor: CGFloat) -> NSPrintOperation {
        let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        printInfo.orientation = image.width > image.height ? .landscape : .portrait
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .fit
        printInfo.isHorizontallyCentered = true
        printInfo.isVerticallyCentered = true
        printInfo.topMargin = 24
        printInfo.bottomMargin = 24
        printInfo.leftMargin = 24
        printInfo.rightMargin = 24

        let pageBounds = printInfo.imageablePageBounds
        let printableSize = (pageBounds.width > 0 && pageBounds.height > 0)
            ? pageBounds.size
            : CGSize(
                width: max(100, printInfo.paperSize.width - printInfo.leftMargin - printInfo.rightMargin),
                height: max(100, printInfo.paperSize.height - printInfo.topMargin - printInfo.bottomMargin)
            )
        let fittedRect = PrintableScreenshotView.aspectFitRect(
            imageSize: CGSize(width: image.width, height: image.height),
            in: CGRect(origin: .zero, size: printableSize)
        )
        let viewRect = CGRect(origin: .zero, size: fittedRect.size)
        let printableView = PrintableScreenshotView(image: image, scaleFactor: scaleFactor, frame: viewRect)

        let operation = NSPrintOperation(view: printableView, printInfo: printInfo)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.jobTitle = L10n.tr("print.job_title")
        return operation
    }

    public func printImage(_ image: CGImage, scaleFactor: CGFloat) {
        let operation = makePrintOperation(for: image, scaleFactor: scaleFactor)
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            _ = operation.run()
        }
    }

    // MARK: - Share Sheet

    public func makeSharePicker(for image: CGImage, fileURL: URL?) -> NSSharingServicePicker {
        let items: [Any]
        if let fileURL, fileManager.fileExists(atPath: fileURL.path) {
            items = [fileURL]
        } else {
            let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            items = [nsImage]
        }
        return NSSharingServicePicker(items: items)
    }

    public func presentShareSheet(for image: CGImage, fileURL: URL?, relativeTo view: NSView?) {
        let picker = makeSharePicker(for: image, fileURL: fileURL)
        if let view {
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let contentView = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView {
            let anchorRect = NSRect(
                x: contentView.bounds.midX - 1,
                y: contentView.bounds.midY - 1,
                width: 2,
                height: 2
            )
            picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
        } else {
            BSLog.system.warning("Cannot display share picker without an anchor view or active window.")
        }
    }

    // MARK: - Finder & Trash

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @discardableResult
    public func moveToTrash(_ url: URL) throws -> URL? {
        guard fileManager.fileExists(atPath: url.path) else {
            throw JiestError.fileWriteFailed(L10n.tr("error.file_not_found", url.lastPathComponent))
        }
        var trashedURL: NSURL?
        do {
            try fileManager.trashItem(at: url, resultingItemURL: &trashedURL)
            return trashedURL as URL?
        } catch {
            throw JiestError.fileWriteFailed(error.localizedDescription)
        }
    }

    // MARK: - Internal Helpers

    private func resolvedConcreteFormat(for image: CGImage, requested: ImageExportFormat) -> ImageExportFormat {
        guard requested == .autoPngJpeg else { return requested }
        return imageProcessing.shouldPreferPNG(for: image) ? .png : .jpeg
    }

    private func exportedSize(for image: CGImage, scaleFactor: CGFloat, downscaleTo1x: Bool) -> CGSize {
        let safeScale = max(scaleFactor, 1.0)
        if downscaleTo1x, safeScale > 1.0 {
            return CGSize(
                width: max(1, (CGFloat(image.width) / safeScale).rounded()),
                height: max(1, (CGFloat(image.height) / safeScale).rounded())
            )
        }
        return CGSize(width: image.width, height: image.height)
    }

    private nonisolated static func downscaleImage(_ image: CGImage, toWidth width: Int, height: Int) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private nonisolated static func encodeImageWithDPI(_ image: CGImage, utType: UTType, dpi: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, utType.identifier as CFString, 1, nil) else {
            return nil
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private nonisolated static func encodeTIFFWithDPI(_ image: CGImage, scaleFactor: CGFloat, dpi: CGFloat) -> Data? {
        let data = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) {
            let tiffDict: [CFString: Any] = [
                kCGImagePropertyTIFFXResolution: dpi,
                kCGImagePropertyTIFFYResolution: dpi,
                kCGImagePropertyTIFFResolutionUnit: 2 // Inches
            ]
            let properties: [CFString: Any] = [
                kCGImagePropertyDPIWidth: dpi,
                kCGImagePropertyDPIHeight: dpi,
                kCGImagePropertyTIFFDictionary: tiffDict
            ]
            CGImageDestinationAddImage(dest, image, properties as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                return data as Data
            }
        }

        // Fallback via NSBitmapImageRep preserving logical point size.
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(
            width: CGFloat(image.width) / max(scaleFactor, 1.0),
            height: CGFloat(image.height) / max(scaleFactor, 1.0)
        )
        return rep.tiffRepresentation
    }

    private static func decodeImageAndScale(from data: Data) -> (image: CGImage, scaleFactor: CGFloat)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let scale = extractDPIScaleFactor(from: source) ?? 1.0
        return (cgImage, scale)
    }

    private static func readDPIScaleFactor(from url: URL) -> CGFloat? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return extractDPIScaleFactor(from: source)
    }

    private nonisolated static func extractDPIScaleFactor(fromData data: Data) -> CGFloat? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return extractDPIScaleFactor(from: source)
    }

    private nonisolated static func extractDPIScaleFactor(from source: CGImageSource) -> CGFloat? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        if let dpiWidth = props[kCGImagePropertyDPIWidth] as? Double, dpiWidth > 0 {
            let rawScale = dpiWidth / 72.0
            let rounded = rawScale.rounded()
            if abs(rawScale - rounded) < 0.15 {
                return max(1.0, CGFloat(rounded))
            }
            return max(1.0, CGFloat(rawScale))
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let xRes = tiff[kCGImagePropertyTIFFXResolution] as? Double, xRes > 0 {
            return max(1.0, CGFloat((xRes / 72.0).rounded()))
        }
        return nil
    }
}


// MARK: - Async & 1x-Override Convenience Extensions

public extension ExportAndClipboardServicing {
    func copyImageToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool?
    ) throws {
        if let concrete = self as? ExportAndClipboardService {
            try concrete.copyImageToClipboard(
                image,
                scaleFactor: scaleFactor,
                preferences: preferences,
                forceDownscaleTo1x: forceDownscaleTo1x
            )
            return
        }
        var adjusted = preferences
        if let forceDownscaleTo1x {
            adjusted.downscaleRetinaTo1x = forceDownscaleTo1x
        }
        try copyImageToClipboard(image, scaleFactor: scaleFactor, preferences: adjusted)
    }

    func copyImageToClipboardAsync(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool? = nil
    ) async throws {
        if let concrete = self as? ExportAndClipboardService {
            try await concrete.copyImageToClipboardAsync(
                image,
                scaleFactor: scaleFactor,
                preferences: preferences,
                forceDownscaleTo1x: forceDownscaleTo1x
            )
            return
        }
        try copyImageToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferences,
            forceDownscaleTo1x: forceDownscaleTo1x
        )
    }

    func copyBase64ToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool?
    ) throws {
        if let concrete = self as? ExportAndClipboardService {
            try concrete.copyBase64ToClipboard(
                image,
                scaleFactor: scaleFactor,
                preferences: preferences,
                forceDownscaleTo1x: forceDownscaleTo1x
            )
            return
        }
        var adjusted = preferences
        if let forceDownscaleTo1x {
            adjusted.downscaleRetinaTo1x = forceDownscaleTo1x
        }
        try copyBase64ToClipboard(image, scaleFactor: scaleFactor, preferences: adjusted)
    }

    func copyBase64ToClipboardAsync(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences,
        forceDownscaleTo1x: Bool? = nil
    ) async throws {
        if let concrete = self as? ExportAndClipboardService {
            try await concrete.copyBase64ToClipboardAsync(
                image,
                scaleFactor: scaleFactor,
                preferences: preferences,
                forceDownscaleTo1x: forceDownscaleTo1x
            )
            return
        }
        try copyBase64ToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferences,
            forceDownscaleTo1x: forceDownscaleTo1x
        )
    }
}
