import CoreGraphics
import CoreImage
import Foundation
import Vision

/// On-device foreground subject extraction (Remove Background) using macOS 14+ Vision Subject Lift (M2-6).
public enum SubjectLiftEngine {
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Extracts all detected foreground subject instances onto a transparent RGBA canvas.
    public static func extractForegroundSubject(from image: CGImage) async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            try extractSync(from: image)
        }.value
    }

    private static func extractSync(from image: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw JiestError.imageProcessingFailed(error.localizedDescription)
        }

        guard let observation = request.results?.first,
              !observation.allInstances.isEmpty else {
            throw JiestError.imageProcessingFailed("No foreground subject detected.")
        }

        do {
            let maskedPixelBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: true
            )
            let ciImage = CIImage(cvPixelBuffer: maskedPixelBuffer)
            guard let outputCGImage = Self.sharedCIContext.createCGImage(ciImage, from: ciImage.extent) else {
                throw JiestError.imageProcessingFailed("Failed to render lifted subject CGImage.")
            }
            return outputCGImage
        } catch let err as JiestError {
            throw err
        } catch {
            throw JiestError.imageProcessingFailed(error.localizedDescription)
        }
    }
}
