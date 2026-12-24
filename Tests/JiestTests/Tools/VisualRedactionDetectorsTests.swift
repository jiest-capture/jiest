import CoreGraphics
import CoreImage
import XCTest
@testable import Jiest

final class VisualRedactionDetectorsTests: XCTestCase {

    // MARK: - QR Code Detection

    func testQRCodeDetectedOnlyWhenOptInKindEnabled() throws {
        guard let qrImage = makeSyntheticQRCanvas(payload: "JIEST-SECRET-INVITE-TOKEN-999") else {
            XCTFail("Failed to synthesize QR code image")
            return
        }

        // Default config has .qrAndBarcode OFF -> should not emit .qrAndBarcode
        let defaultRegions = try SensitiveEntityScanner.scan(
            in: qrImage,
            config: AutoRedactionConfig(),
            primaryLanguage: "en-US"
        )
        XCTAssertFalse(defaultRegions.contains(where: { $0.kind == .qrAndBarcode }))

        // Explicit opt-in -> should detect QR region
        let optInConfig = AutoRedactionConfig(enabledKinds: [.qrAndBarcode])
        let optInRegions = try SensitiveEntityScanner.scan(
            in: qrImage,
            config: optInConfig,
            primaryLanguage: "en-US"
        )
        let qrRegions = optInRegions.filter { $0.kind == .qrAndBarcode }
        XCTAssertFalse(qrRegions.isEmpty, "Expected QR code region to be detected when .qrAndBarcode is enabled")
        if let box = qrRegions.first?.imageBoundingBox {
            XCTAssertGreaterThan(box.width, 40)
            XCTAssertGreaterThan(box.height, 40)
        }
    }

    // MARK: - Official Red Seal Detection

    func testRedOfficialSealDetectedOnlyWhenOptInKindEnabled() throws {
        guard let sealImage = makeSyntheticRedSealCanvas() else {
            XCTFail("Failed to synthesize red seal image")
            return
        }

        // Default config has .officialSeals OFF -> should not emit .officialSeals
        let defaultRegions = try SensitiveEntityScanner.scan(
            in: sealImage,
            config: AutoRedactionConfig(),
            primaryLanguage: "en-US"
        )
        XCTAssertFalse(defaultRegions.contains(where: { $0.kind == .officialSeals }))

        // Explicit opt-in -> should detect red circular seal
        let optInConfig = AutoRedactionConfig(enabledKinds: [.officialSeals])
        let optInRegions = try SensitiveEntityScanner.scan(
            in: sealImage,
            config: optInConfig,
            primaryLanguage: "en-US"
        )
        let sealRegions = optInRegions.filter { $0.kind == .officialSeals }
        XCTAssertFalse(sealRegions.isEmpty, "Expected red seal region to be detected when .officialSeals is enabled")
    }

    func testSolidRedBannerDoesNotTriggerOfficialSealFalsePositive() throws {
        guard let bannerImage = makeSolidRedBannerCanvas() else {
            XCTFail("Failed to synthesize red banner image")
            return
        }

        let optInConfig = AutoRedactionConfig(enabledKinds: [.officialSeals])
        let regions = try SensitiveEntityScanner.scan(
            in: bannerImage,
            config: optInConfig,
            primaryLanguage: "en-US"
        )
        XCTAssertTrue(
            regions.filter { $0.kind == .officialSeals }.isEmpty,
            "Wide solid red UI banner should not be misclassified as an official seal"
        )
    }

    // MARK: - Synthetic Image Helpers

    private func makeSyntheticQRCanvas(payload: String) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let ciContext = CIContext()
        guard let qrCG = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }

        let width = 420
        let height = 420
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let drawRect = CGRect(
            x: (width - qrCG.width) / 2,
            y: (height - qrCG.height) / 2,
            width: qrCG.width,
            height: qrCG.height
        )
        ctx.interpolationQuality = .none
        ctx.draw(qrCG, in: drawRect)
        return ctx.makeImage()
    }

    private func makeSyntheticRedSealCanvas() -> CGImage? {
        let width = 400
        let height = 400
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw a red circular official seal ring with an inner center emblem
        ctx.setStrokeColor(CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1))
        ctx.setLineWidth(8)
        ctx.strokeEllipse(in: CGRect(x: 130, y: 130, width: 140, height: 140))

        ctx.setFillColor(CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 185, y: 185, width: 30, height: 30))

        return ctx.makeImage()
    }

    private func makeSolidRedBannerCanvas() -> CGImage? {
        let width = 600
        let height = 300
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Wide solid red banner (aspect ratio ~10:1, filled solid)
        ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 220, width: 560, height: 48))

        return ctx.makeImage()
    }
}
