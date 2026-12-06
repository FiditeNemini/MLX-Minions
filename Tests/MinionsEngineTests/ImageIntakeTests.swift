import CoreGraphics
import Foundation
import ImageIO
import MinionsCore
import Testing
import UniformTypeIdentifiers

@testable import MinionsEngine

// rt-006 (D-076): images are untrusted input; only sanitised PNGs reach a model.

private func jpeg(width: Int, height: Int, withGPS: Bool = false) -> Data {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    let meta: [CFString: Any] =
        withGPS ? [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5]] : [:]
    CGImageDestinationAddImage(dest, context.makeImage()!, meta as CFDictionary)
    CGImageDestinationFinalize(dest)
    return data as Data
}

@Suite struct ImageIntakeTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)")

    @Test func aPhotoBecomesAMetadataFreePNGStoredOnce() throws {
        let image = try ImageIntake.intake(
            jpeg(width: 40, height: 30, withGPS: true),
            source: "attached",
            into: folder
        )
        // Small images are scaled up (at most 4x) so the model has enough of them to read.
        #expect(image.mediaType == "image/png" && image.width == 160 && image.height == 120)
        #expect(image.file.pathExtension == "png")
        let saved = try Data(contentsOf: image.file)
        let props =
            CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(saved as CFData, nil)!, 0, nil)
            as? [CFString: Any]
        #expect(props?[kCGImagePropertyGPSDictionary] == nil)
        let again = try ImageIntake.intake(jpeg(width: 40, height: 30), source: "x", into: folder)
        #expect(again.file == image.file)
    }

    @Test func bigImagesAreScaledToTheBudget() throws {
        let image = try ImageIntake.intake(jpeg(width: 3000, height: 2000), source: "s", into: folder)
        #expect(image.width * image.height <= ImageIntake.maxPixels)
        #expect(image.width > image.height)
    }

    // D-088: below about 1 MP the vision models misread text (a 512x512 word read as "47",
    // "dub", "hello"; the same image at 1024x1024 read right on both models), so small images
    // are scaled up towards `minPixels`, keeping their shape, never past `maxPixels` or 4x.
    @Test func smallImagesAreScaledUpForTheModel() throws {
        let image = try ImageIntake.intake(jpeg(width: 512, height: 512), source: "s", into: folder)
        #expect(image.width == image.height)
        #expect(image.width * image.height >= ImageIntake.minPixels)
        #expect(image.width * image.height <= ImageIntake.maxPixels)
        let wide = try ImageIntake.intake(jpeg(width: 1280, height: 400), source: "s", into: folder)
        #expect(wide.width * wide.height >= ImageIntake.minPixels && wide.width > 3 * wide.height)
        let roomy = try ImageIntake.intake(jpeg(width: 1280, height: 900), source: "s", into: folder)
        #expect(roomy.width == 1280 && roomy.height == 900)  // already big enough: unchanged
    }

    @Test func notAnImageIsRefused() {
        #expect(throws: ImageIntake.Problem.self) {
            try ImageIntake.intake(Data("<script>alert(1)</script>".utf8), source: "s", into: folder)
        }
        #expect(throws: ImageIntake.Problem.self) {
            try ImageIntake.intake(Data(), source: "s", into: folder)
        }
    }
}
