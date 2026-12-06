import CryptoKit
import Foundation
import ImageIO
import MinionsCore
import UniformTypeIdentifiers

/// rt-006 (D-076): every image a model will see passes here first, whatever its source (an
/// attachment, `view_image`, a web screenshot, a PDF page). Images are untrusted input: decoded
/// with ImageIO, refused unless they are a real still image, scaled down to a pixel budget, and
/// re-encoded as PNG without metadata (no EXIF, GPS or colour-profile tricks reach the model).
/// The PNG is saved by its SHA-256 in `folder`, so the same image is stored once.
public enum ImageIntake {
    /// Bytes accepted before decoding.
    public static let maxInputBytes = 25 << 20
    /// Pixels kept (longest side scaled to fit); about what the vision models use anyway.
    public static let maxPixels = 2_000_000
    /// D-088: smaller images are scaled up towards this (at most `maxUpscale`), because the
    /// vision models split an image into 32-pixel patches and too few patches lose text: a
    /// 512x512 word was misread by both Qwen3.5 models and read right at 1024x1024.
    public static let minPixels = 1_000_000
    public static let maxUpscale = 4.0

    /// Where images tools and attachments are kept: `$MINIONS_DATA/images`, else Application
    /// Support/MLX-Minions/Images (messages point at these files, so they must outlive a task).
    public static var defaultFolder: URL {
        if let data = ProcessInfo.processInfo.environment["MINIONS_DATA"], !data.isEmpty {
            return URL(fileURLWithPath: data).appendingPathComponent("images", isDirectory: true)
        }
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("MLX-Minions/Images", isDirectory: true)
    }

    public struct Problem: LocalizedError, Equatable {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    public static func intake(_ data: Data, source: String, into folder: URL) throws -> ChatImage {
        guard !data.isEmpty, data.count <= maxInputBytes else {
            throw Problem("The image is empty or larger than \(maxInputBytes >> 20) MB.")
        }
        guard let reader = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(reader) as String?,
            let utType = UTType(type), utType.conforms(to: .image),
            CGImageSourceGetCount(reader) >= 1
        else { throw Problem("That isn't an image MLX-Minions can read.") }
        let properties = CGImageSourceCopyPropertiesAtIndex(reader, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else { throw Problem("The image has no size.") }
        // The thumbnail API decodes straight to the target size and applies EXIF orientation.
        let scale = min(1, (Double(maxPixels) / Double(width * height)).squareRoot())
        // 0.995: the short side is rounded up by the decoder; stay under the budget.
        let longest = max(
            1,
            Int((Double(max(width, height)) * scale * (scale < 1 ? 0.995 : 1)).rounded(.down))
        )
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(reader, 0, options as CFDictionary) else {
            throw Problem("The image couldn't be decoded.")
        }
        return try save(upscaled(image), source: source, into: folder)
    }

    /// The scale that brings `width`×`height` up towards `minPixels` (1 when it is big enough).
    static func upscale(width: Int, height: Int) -> Double {
        let area = Double(width * height)
        guard area > 0, area < Double(minPixels) else { return 1 }
        // 1.001: rounding the sides down must not land under the minimum.
        let wanted = (Double(minPixels) / area).squareRoot() * 1.001
        let ceiling = (Double(maxPixels) / area).squareRoot() * 0.995
        return max(1, min(wanted, maxUpscale, ceiling))
    }

    /// Small images redrawn larger (smooth interpolation); others unchanged.
    static func upscaled(_ image: CGImage) -> CGImage {
        let scale = upscale(width: image.width, height: image.height)
        guard scale > 1 else { return image }
        let width = Int((Double(image.width) * scale).rounded(.down))
        let height = Int((Double(image.height) * scale).rounded(.down))
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    /// A rendered PDF page and how many pages the document has.
    public struct PDFPage: Sendable, Equatable {
        public var image: ChatImage
        public var pageCount: Int
    }

    /// Whether `data` starts like a PDF (`%PDF-`).
    public static func looksLikePDF(_ data: Data) -> Bool {
        data.prefix(5) == Data("%PDF-".utf8)
    }

    /// Renders one page (1-based) of a PDF on white, at 2x (144 dpi) or less to stay inside
    /// `maxPixels`, then saves it like any other image. CoreGraphics draws the page; nothing in
    /// the PDF runs (no JavaScript, links or forms), and encrypted documents are refused.
    public static func intakePDF(_ data: Data, page number: Int, source: String, into folder: URL) throws
        -> PDFPage
    {
        guard !data.isEmpty, data.count <= maxInputBytes else {
            throw Problem("The PDF is empty or larger than \(maxInputBytes >> 20) MB.")
        }
        guard looksLikePDF(data), let provider = CGDataProvider(data: data as CFData),
            let document = CGPDFDocument(provider)
        else { throw Problem("That isn't a PDF MLX-Minions can read.") }
        guard !document.isEncrypted || document.isUnlocked else {
            throw Problem("The PDF is password-protected.")
        }
        let count = document.numberOfPages
        guard count > 0 else { throw Problem("The PDF has no pages.") }
        guard number >= 1, number <= count, let page = document.page(at: number) else {
            throw Problem("There is no page \(number): the PDF has \(count) page\(count == 1 ? "" : "s").")
        }
        // The crop box as shown (rotation applied): what a viewer displays.
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let points = CGSize(
            width: rotated ? box.height : box.width,
            height: rotated ? box.width : box.height
        )
        guard points.width >= 1, points.height >= 1 else { throw Problem("The PDF page has no size.") }
        // 2x (144 dpi), more for a small page so it reaches `minPixels` (D-088), never past
        // `maxPixels`. Drawn at that size, not scaled up afterwards: vector text stays sharp.
        let area = Double(points.width * points.height)
        let budget = (Double(maxPixels) / area).squareRoot() * 0.995
        let wanted = max(2, (Double(minPixels) / area).squareRoot() * 1.001)
        let scale = min(wanted, budget)
        let width = max(1, Int((points.width * scale).rounded(.down)))
        let height = max(1, Int((points.height * scale).rounded(.down)))
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { throw Problem("The PDF page couldn't be rendered.") }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.concatenate(
            page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true)
        )
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { throw Problem("The PDF page couldn't be rendered.") }
        return PDFPage(image: try save(image, source: source, into: folder), pageCount: count)
    }

    /// Re-encodes as PNG without metadata and stores it by SHA-256.
    private static func save(_ image: CGImage, source: String, into folder: URL) throws -> ChatImage {
        let png = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw Problem("The image couldn't be re-encoded.") }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Problem("The image couldn't be re-encoded.") }
        let bytes = png as Data
        let name = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + ".png"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: file.path) { try bytes.write(to: file, options: .atomic) }
        return ChatImage(
            file: file,
            mediaType: "image/png",
            width: image.width,
            height: image.height,
            source: String(source.prefix(300))
        )
    }
}
