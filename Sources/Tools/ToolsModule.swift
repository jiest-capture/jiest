import Foundation

/// Module entry point owned by `tools-eng` (`Sources/Tools/`).
/// Provides production Vision OCR/QR, CoreImage/Accelerate conceal/smart-erase/transforms/color-sampling/GIF,
/// and multi-format PNG/JPEG/Auto/WebP/HEIC/Base64 encoding services (`SPEC §3, §5, §6, §7, §11`).
@MainActor
public enum ToolsModule {
    public static func makeServices(preferencesStore: PreferencesStore) -> ToolsModuleServices {
        let ocr = VisionOCRService(preferencesStore: preferencesStore)
        let imageProcessing = CoreImageProcessingService()
        let imageEncoding = MultiFormatImageEncodingService(imageProcessing: imageProcessing)
        return ToolsModuleServices(
            ocr: ocr,
            imageProcessing: imageProcessing,
            imageEncoding: imageEncoding
        )
    }
}
