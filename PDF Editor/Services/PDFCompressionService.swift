import CPDFiumBridge
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import zlib

nonisolated enum PDFCompressionMode: CaseIterable, Hashable, Sendable {
    case standard
    case stronger

    var title: String {
        switch self {
        case .standard: "Standard"
        case .stronger: "Stronger"
        }
    }

    var detail: String {
        "Above \(targetPixelsPerInch) ppi, compare JPEG \(jpegQuality) and lossless compression. At or below the target, use lossless compression."
    }

    var targetPixelsPerInch: Int {
        switch self {
        case .standard: 300
        case .stronger: 200
        }
    }

    var jpegQuality: Double {
        switch self {
        case .standard: 0.85
        case .stronger: 0.75
        }
    }

    var filenameSuffix: String {
        "\(title.lowercased())-\(targetPixelsPerInch)ppi"
    }
}

nonisolated struct PDFCompressionResult: Sendable {
    let mode: PDFCompressionMode
    let originalByteCount: Int
    let exportData: Data?
}

nonisolated enum PDFCompressionProgress: Sendable {
    case preparingDocument
    case scanningPages(completed: Int, total: Int)
    case findingImages
    case compressingImages(completed: Int, total: Int)
    case verifyingPages(completed: Int, total: Int)
    case verifyingDetails
}

typealias PDFCompressionProgressHandler = @MainActor (PDFCompressionProgress) -> Void

nonisolated enum PDFCompressionError: LocalizedError {
    case protectedPDF
    case signedPDF
    case noPages
    case preparationFailed
    case verificationFailed
    case originalDestination

    var errorDescription: String? {
        switch self {
        case .protectedPDF: "Compression is unavailable for password-protected PDFs."
        case .signedPDF: "Compression would invalidate the PDF’s digital signatures."
        case .noPages: "There are no pages to compress."
        case .preparationFailed: "The PDF could not be compressed."
        case .verificationFailed: "The compressed PDF did not pass the content checks. Try a different compression level."
        case .originalDestination: "Choose a different name or location for the compressed copy."
        }
    }
}

enum PDFCompressionService {
    @MainActor
    static func compress(
        data: Data, mode: PDFCompressionMode, cache: PDFCompressionCache,
        onProgress: @escaping PDFCompressionProgressHandler
    ) async throws -> PDFCompressionResult {
        let (progress, continuation) = AsyncStream<PDFCompressionProgress>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let progressTask = Task { @MainActor in
            for await update in progress {
                guard !Task.isCancelled else { return }
                onProgress(update)
            }
        }
        defer { progressTask.cancel() }

        let worker = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            return try makeCandidate(data: data, mode: mode, cache: cache) { update in
                _ = continuation.yield(update)
            }
        }
        let result = try await withTaskCancellationHandler {
            let result = try await worker.value
            await progressTask.value
            return result
        } onCancel: {
            worker.cancel()
            progressTask.cancel()
        }
        try Task.checkCancellation()

        if let exportData = result.exportData {
            let bookmarks = PDFBookmarkService()
            guard let source = PDFDocument(data: data),
                  let compressed = PDFDocument(data: exportData),
                  bookmarks.snapshots(in: source) == bookmarks.snapshots(in: compressed) else {
                throw PDFCompressionError.verificationFailed
            }
        }
        return result
    }

    nonisolated private static func makeCandidate(
        data: Data, mode: PDFCompressionMode, cache: PDFCompressionCache,
        onProgress: (PDFCompressionProgress) -> Void
    ) throws -> PDFCompressionResult {
        try Task.checkCancellation()
        guard let source = PDFDocument(data: data) else {
            throw PDFCompressionError.preparationFailed
        }
        guard !source.isEncrypted, !source.isLocked else {
            throw PDFCompressionError.protectedPDF
        }
        guard data.range(of: Data("/ByteRange".utf8)) == nil else {
            throw PDFCompressionError.signedPDF
        }
        guard source.pageCount > 0 else { throw PDFCompressionError.noPages }

        let sourceDigest = SHA256.hash(data: data)
        cache.useSource(sourceDigest)
        let pageCount = source.pageCount
        onProgress(.scanningPages(completed: 0, total: pageCount))
        let placements = try imagePlacements(in: data, source: source) { completed in
            onProgress(.scanningPages(completed: completed, total: pageCount))
        }
        onProgress(.findingImages)
        let candidate = try PDFImageStreamRewriter().rewrite(data, onImageProgress: { completed, total in
            onProgress(.compressingImages(completed: completed, total: total))
        }) { image in
            try Task.checkCancellation()
            let imageDigest = SHA256.hash(data: image.data)
            return try autoreleasepool {
                try compressionCandidates(
                    for: image, placement: placements[imageDigest], mode: mode,
                    cache: cache, imageDigest: imageDigest, sourceDigest: sourceDigest
                )
            }
        }
        var exportData: Data?
        if let candidate, candidate.count < data.count {
            try verifyPagesAndForms(source: source, compressedData: candidate, onProgress: onProgress)
            exportData = candidate
        }
        try Task.checkCancellation()
        return PDFCompressionResult(mode: mode, originalByteCount: data.count, exportData: exportData)
    }

    nonisolated private static func imagePlacements(
        in data: Data, source: PDFDocument, onPageCompleted: (Int) -> Void
    ) throws -> [SHA256Digest: CGSize] {
        // UserUnit scales the physical size of a coordinate on each page.
        let userUnits: [CGFloat] = try (0..<source.pageCount).map { index in
            try Task.checkCancellation()
            if let dictionary = source.page(at: index)?.pageRef?.dictionary {
                var unit: CGPDFReal = 1
                if CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit), unit.isFinite, unit > 0 {
                    return unit
                }
            }
            return 1
        }

        let session = try PDFiumEditingSession(originalData: data, password: nil)
        guard !session.hasDigitalSignatures else { throw PDFCompressionError.signedPDF }
        var placements: [SHA256Digest: CGSize] = [:]
        try session.visitImagePlacements(pageCount: source.pageCount, onPageCompleted: onPageCompleted) { pageIndex, encodedImage, displaySize in
            guard !Task.isCancelled else { return false }
            var hasher = SHA256()
            hasher.update(bufferPointer: encodedImage)
            let key = hasher.finalize()
            // One stream can be drawn multiple times. Preserve the resolution
            // needed by the largest placement along either image axis.
            let previous = placements[key] ?? .zero
            let userUnit = userUnits[pageIndex]
            let validSize = displaySize.width.isFinite && displaySize.height.isFinite
                && displaySize.width > 0 && displaySize.height > 0
            placements[key] = validSize
                ? CGSize(
                    width: max(previous.width, displaySize.width * userUnit),
                    height: max(previous.height, displaySize.height * userUnit)
                )
                : CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
            return true
        }
        return placements
    }

    nonisolated private static func compressionCandidates(
        for image: PDFImageCompressionSource, placement: CGSize?, mode: PDFCompressionMode,
        cache: PDFCompressionCache, imageDigest: SHA256Digest, sourceDigest: SHA256Digest
    ) throws -> [PDFImageCompressionCandidate] {
        let downsamplingScale = jpegScale(for: image, placement: placement, mode: mode)
        var decodedPixels: (pixels: Data, bytesPerRow: Int)?
        let lossless: PDFImageCompressionCandidate?
        switch cache.lookup(for: image, imageDigest: imageDigest, sourceDigest: sourceDigest) {
        case let .found(cached):
            lossless = cached
        case .miss:
            switch image.encoding {
            case .jpeg:
                // Flate wraps the original JPEG without changing its samples.
                lossless = deflate(image.data, smallerThan: image.data.count).map {
                    .deflatedJPEG($0)
                }
            case .flate:
                decodedPixels = inflatePixels(
                    image.data, width: image.width, height: image.height, components: image.components
                )
                if let decodedPixels {
                    lossless = try compressLosslessly(
                        decodedPixels.pixels, bytesPerRow: decodedPixels.bytesPerRow, image: image
                    )
                } else {
                    cache.store(nil, for: image, imageDigest: imageDigest, sourceDigest: sourceDigest)
                    return []
                }
            }
            try Task.checkCancellation()
            cache.store(lossless, for: image, imageDigest: imageDigest, sourceDigest: sourceDigest)
        }

        // List lossless first so an exact size tie keeps the original samples.
        var candidates = lossless.map { [$0] } ?? []
        try Task.checkCancellation()
        guard let downsamplingScale, image.canReencodeAsJPEG else { return candidates }
        switch image.encoding {
        case .jpeg:
            if let jpeg = reencodeJPEG(image, scale: downsamplingScale, quality: mode.jpegQuality) {
                candidates.append(jpeg)
            }
        case .flate:
            // On a hit, only decode Flate samples when JPEG needs them.
            if let (pixels, bytesPerRow) = decodedPixels ?? inflatePixels(
                image.data, width: image.width, height: image.height, components: image.components
            ),
               let jpeg = encodeFlateImageAsJPEG(
                pixels, bytesPerRow: bytesPerRow, source: image,
                scale: downsamplingScale, quality: mode.jpegQuality
               ) {
                candidates.append(jpeg)
            }
        }
        return candidates
    }

    nonisolated private static func jpegScale(
        for image: PDFImageCompressionSource, placement: CGSize?, mode: PDFCompressionMode
    ) -> Double? {
        guard let placement, image.width > 0, image.height > 0 else { return nil }
        let pixelsPerPoint = Double(mode.targetPixelsPerInch) / 72
        let scale = max(
            Double(placement.width) * pixelsPerPoint / Double(image.width),
            Double(placement.height) * pixelsPerPoint / Double(image.height)
        )
        guard scale.isFinite, scale > 0, scale < 1 else { return nil }
        // A soft mask retains its original dimensions and bytes. Only the
        // color samples of a qualifying masked image may be re-encoded.
        return image.isMasked ? 1 : scale
    }

    nonisolated private static func reencodeJPEG(
        _ image: PDFImageCompressionSource, scale: Double, quality: Double
    ) -> PDFImageCompressionCandidate? {
        let targetLength = scaledDimension(max(image.width, image.height), scale: scale)
        guard let source = CGImageSourceCreateWithData(image.data as CFData, nil),
              CGImageSourceGetType(source) == (UTType.jpeg.identifier as CFString),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyColorModel] as? String) == jpegColorModel(components: image.components),
              (properties[kCGImagePropertyPixelWidth] as? Int) == image.width,
              (properties[kCGImagePropertyPixelHeight] as? Int) == image.height else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetLength,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        let resized = targetLength < max(image.width, image.height)
            ? CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
            : CGImageSourceCreateImageAtIndex(source, 0, nil)
        guard let resized, resized.width <= image.width, resized.height <= image.height,
              let encoded = encodeJPEG(
                resized, components: image.components, quality: quality, limit: image.data.count
              ) else {
            return nil
        }
        return .jpeg(data: encoded, width: resized.width, height: resized.height)
    }

    nonisolated private static func encodeFlateImageAsJPEG(
        _ pixels: Data, bytesPerRow: Int, source: PDFImageCompressionSource, scale: Double, quality: Double
    ) -> PDFImageCompressionCandidate? {
        let colorSpace: CGColorSpace
        if let profile = source.iccProfile {
            let profileBytes = profile.isFlateEncoded ? inflate(profile.data, limit: 4 * 1024 * 1024) : profile.data
            guard let profileBytes,
                  let embedded = CGColorSpace(iccData: profileBytes as CFData),
                  embedded.model == (source.components == 1 ? .monochrome : .rgb) else { return nil }
            colorSpace = embedded
        } else {
            colorSpace = source.components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        }

        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                width: source.width, height: source.height,
                bitsPerComponent: 8, bitsPerPixel: source.components * 8,
                bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        let width = scaledDimension(source.width, scale: scale)
        let height = scaledDimension(source.height, scale: scale)
        let resized: CGImage
        if width == source.width, height == source.height {
            resized = image
        } else {
            let alphaInfo: CGImageAlphaInfo = source.components == 1 ? .none : .noneSkipLast
            guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                bitmapInfo: alphaInfo.rawValue
            ) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let rendered = context.makeImage() else { return nil }
            resized = rendered
        }
        guard let encoded = encodeJPEG(
            resized, components: source.components, quality: quality, limit: source.data.count
        ) else {
            return nil
        }
        return .jpeg(data: encoded, width: resized.width, height: resized.height)
    }

    nonisolated private static func scaledDimension(_ dimension: Int, scale: Double) -> Int {
        // Keep scale 1 exact, and round up when reducing a dimension so it
        // does not go below the target just because it falls between pixels.
        guard scale < 1 else { return dimension }
        return max(1, Int(exactly: (Double(dimension) * scale).rounded(.up)) ?? dimension)
    }

    nonisolated private static func compressLosslessly(
        _ pixels: Data, bytesPerRow: Int, image: PDFImageCompressionSource
    ) throws -> PDFImageCompressionCandidate? {
        try Task.checkCancellation()
        let raw = deflate(pixels, smallerThan: image.data.count)

        // Count the PDF dictionary entry as well as the predicted stream.
        let predictorOverhead = " /DecodeParms << /Predictor 15 /Colors \(image.components) /BitsPerComponent 8 /Columns \(image.width) >> ".utf8.count
        let predictorBudget = (raw?.count ?? image.data.count) - predictorOverhead
        let filteredCount = pixels.count + image.height
        if predictorBudget > 0, filteredCount <= 64 * 1024 * 1024 {
            try Task.checkCancellation()
            var filtered = Data(count: filteredCount)
            let predicted = filtered.withUnsafeMutableBytes { destination in
                pixels.withUnsafeBytes { source in
                    PEPDFImageApplyPNGPrediction(
                        source.bindMemory(to: UInt8.self).baseAddress, source.count,
                        bytesPerRow, image.components,
                        destination.bindMemory(to: UInt8.self).baseAddress, destination.count
                    )
                }
            }
            try Task.checkCancellation()
            if predicted, let compressed = deflate(filtered, smallerThan: predictorBudget) {
                return .flate(data: compressed, usesPNGPredictor: true)
            }
        }
        return raw.map { .flate(data: $0, usesPNGPredictor: false) }
    }

    nonisolated private static func inflatePixels(
        _ data: Data, width: Int, height: Int, components: Int
    ) -> (pixels: Data, bytesPerRow: Int)? {
        guard width > 0, height > 0, components == 1 || components == 3 else { return nil }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: components)
        let (byteCount, imageOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !imageOverflow, byteCount <= 64 * 1024 * 1024,
              let pixels = inflate(data, limit: byteCount),
              pixels.count == byteCount else { return nil }
        return (pixels, bytesPerRow)
    }

    nonisolated private static func inflate(_ data: Data, limit: Int) -> Data? {
        guard !data.isEmpty, limit > 0 else { return nil }
        var output = Data(count: limit)
        var decodedCount = uLongf(limit)
        var inputCount = uLong(data.count)
        let status = output.withUnsafeMutableBytes { decoded in
            data.withUnsafeBytes { compressed in
                uncompress2(
                    decoded.bindMemory(to: Bytef.self).baseAddress, &decodedCount,
                    compressed.bindMemory(to: Bytef.self).baseAddress, &inputCount
                )
            }
        }
        guard status == Z_OK, inputCount == data.count else { return nil }
        output.count = Int(decodedCount)
        return output
    }

    nonisolated private static func deflate(_ data: Data, smallerThan limit: Int) -> Data? {
        guard limit > 1 else { return nil }
        let capacity = min(limit - 1, Int(compressBound(uLong(data.count))))
        var output = Data(count: capacity)
        var outputCount = uLongf(capacity)
        let status = output.withUnsafeMutableBytes { encoded in
            data.withUnsafeBytes { source in
                compress2(
                    encoded.bindMemory(to: Bytef.self).baseAddress, &outputCount,
                    source.bindMemory(to: Bytef.self).baseAddress, uLong(source.count),
                    Z_BEST_COMPRESSION
                )
            }
        }
        guard status == Z_OK else { return nil }
        output.count = Int(outputCount)
        return output
    }

    nonisolated private static func encodeJPEG(
        _ image: CGImage, components: Int, quality: Double, limit: Int
    ) -> Data? {
        let encoded = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let encodingOptions = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(writer, image, encodingOptions)
        guard CGImageDestinationFinalize(writer), encoded.length < limit,
              let outputSource = CGImageSourceCreateWithData(encoded, nil),
              let outputProperties = CGImageSourceCopyPropertiesAtIndex(outputSource, 0, nil) as? [CFString: Any],
              (outputProperties[kCGImagePropertyPixelWidth] as? Int) == image.width,
              (outputProperties[kCGImagePropertyPixelHeight] as? Int) == image.height,
              (outputProperties[kCGImagePropertyColorModel] as? String) == jpegColorModel(components: components) else { return nil }
        return encoded as Data
    }

    nonisolated private static func jpegColorModel(components: Int) -> String {
        (components == 1 ? kCGImagePropertyColorModelGray : kCGImagePropertyColorModelRGB) as String
    }

    nonisolated private static func verifyPagesAndForms(
        source: PDFDocument, compressedData: Data, onProgress: (PDFCompressionProgress) -> Void
    ) throws {
        let pageCount = source.pageCount
        onProgress(.verifyingPages(completed: 0, total: pageCount))
        guard let compressed = PDFDocument(data: compressedData),
              !compressed.isEncrypted, !compressed.isLocked,
              pageCount == compressed.pageCount else {
            throw PDFCompressionError.verificationFailed
        }
        let annotationService = PDFAnnotationService()
        for index in 0..<pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let originalPage = source.page(at: index),
                      let compressedPage = compressed.page(at: index),
                      originalPage.rotation == compressedPage.rotation,
                      originalPage.bounds(for: .mediaBox) == compressedPage.bounds(for: .mediaBox),
                      originalPage.bounds(for: .cropBox) == compressedPage.bounds(for: .cropBox),
                      (originalPage.string ?? "") == (compressedPage.string ?? ""),
                      PDFCompressionLinkVerification.preservesLinks(from: originalPage, to: compressedPage),
                      originalPage.annotations.map(\.type) == compressedPage.annotations.map(\.type),
                      annotationService.snapshots(on: originalPage, pageIndex: index)
                        == annotationService.snapshots(on: compressedPage, pageIndex: index) else {
                    throw PDFCompressionError.verificationFailed
                }
            }
            onProgress(.verifyingPages(completed: index + 1, total: pageCount))
        }
        onProgress(.verifyingDetails)
        let forms = PDFAcroFormService()
        let designedForms = PDFFormDesignService()
        guard forms.snapshots(in: source) == forms.snapshots(in: compressed),
              designedForms.fields(in: source) == designedForms.fields(in: compressed) else {
            throw PDFCompressionError.verificationFailed
        }
    }
}
