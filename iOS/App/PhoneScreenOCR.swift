import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Screenshot decoding and recognition belong off the Intent's main actor. Only the bounded, oriented
/// thumbnail is decoded; the screenshot is neither retained by this module nor sent to a service.
enum PhoneScreenOCR {
    enum Failure: LocalizedError, Equatable {
        case imageTooLarge
        case invalidImage
        case recognitionFailed

        var errorDescription: String? {
            switch self {
            case .imageTooLarge:
                return "截屏过大：图像数据不能超过 20 MiB，原始图像不能超过 4000 万像素。"
            case .invalidImage:
                return "无法读取截屏：请提供有效的图像。"
            case .recognitionFailed:
                return "无法识别截屏中的文字。"
            }
        }
    }

    static func contexts(for query: String, imageData: Data) async throws -> [SentenceContext] {
        try Task.checkCancellation()
        let cancellation = ScreenText.VisionCancellation()
        return try await PhoneLookupPolicy.ocrWorker(cancelRecognition: { cancellation.cancel() }) {
            try autoreleasepool {
                try Task.checkCancellation()
                let image = try thumbnail(from: imageData)
                try Task.checkCancellation()
                let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let lines: [RecognisedLine]
                do {
                    try Task.checkCancellation()
                    lines = try ScreenText.recognise(image, band: page, known: [query], cancellation: cancellation)
                    try Task.checkCancellation()
                } catch {
                    if ScreenText.isVisionCancellation(error) || cancellation.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    throw Failure.recognitionFailed
                }
                let found = ScreenText.reads(of: query, in: lines, band: page).compactMap(\.context)
                try Task.checkCancellation()
                return found
            }
        }
    }

    /// IntentFile currently supplies Data, so the compressed buffer has already been materialized. Reject it
    /// before ImageIO opens it, and inspect uncached metadata before any pixel decoding.
    private static func thumbnail(from data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard data.count <= PhoneLookupPolicy.screenshotByteLimit else { throw Failure.imageTooLarge }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source),
              UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions as CFDictionary) as? [CFString: Any],
              let width = integer(properties[kCGImagePropertyPixelWidth]),
              let height = integer(properties[kCGImagePropertyPixelHeight]),
              width > 0, height > 0 else { throw Failure.invalidImage }
        guard PhoneLookupPolicy.acceptsImageDimensions(width: width, height: height) else {
            throw Failure.imageTooLarge
        }
        // ImageIO applies this orientation in the thumbnail transform, including mirrored orientations.
        if let rawOrientation = properties[kCGImagePropertyOrientation] {
            guard let orientation = integer(rawOrientation), (1...8).contains(orientation) else {
                throw Failure.invalidImage
            }
        }
        try Task.checkCancellation()
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: PhoneLookupPolicy.screenshotMaxDimension,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              image.width > 0, image.height > 0,
              max(image.width, image.height) <= PhoneLookupPolicy.screenshotMaxDimension else {
            throw Failure.invalidImage
        }
        try Task.checkCancellation()
        return image
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        return Int(exactly: number.doubleValue)
    }
}
