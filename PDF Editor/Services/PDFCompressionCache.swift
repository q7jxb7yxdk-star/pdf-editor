import CryptoKit
import Foundation

/// A compression window owns this cache for both modes. Files contain only
/// lossless candidates and are discarded when the source or window changes.
nonisolated final class PDFCompressionCache: @unchecked Sendable {
    enum Lookup {
        case miss
        case found(PDFImageCompressionCandidate?)
    }

    private struct ImageKey: Hashable {
        let digest: SHA256Digest
        let width: Int
        let height: Int
        let components: Int
        let isJPEG: Bool

        init(image: PDFImageCompressionSource, digest: SHA256Digest) {
            self.digest = digest
            width = image.width
            height = image.height
            components = image.components
            isJPEG = image.encoding == .jpeg
        }
    }

    private enum StoredFormat {
        case deflatedJPEG
        case flate(usesPNGPredictor: Bool)

        func candidate(with data: Data) -> PDFImageCompressionCandidate {
            switch self {
            case .deflatedJPEG: .deflatedJPEG(data)
            case let .flate(usesPNGPredictor): .flate(data: data, usesPNGPredictor: usesPNGPredictor)
            }
        }
    }

    private struct StoredCandidate {
        let url: URL
        let format: StoredFormat
        let count: Int
        let digest: SHA256Digest
    }

    private enum Entry {
        case noCandidate
        case file(StoredCandidate)
    }

    private static let byteLimit = 128 * 1024 * 1024
    private static let entryLimit = 4096

    private let lock = NSLock()
    private var source: SHA256Digest?
    private var directory: URL?
    private var entries: [ImageKey: Entry] = [:]
    private var storedBytes = 0

    deinit {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func useSource(_ digest: SHA256Digest) {
        lock.withLock {
            guard source != digest else { return }
            if let directory {
                try? FileManager.default.removeItem(at: directory)
            }
            directory = nil
            entries.removeAll()
            storedBytes = 0
            source = digest
        }
    }

    func lookup(
        for image: PDFImageCompressionSource,
        imageDigest: SHA256Digest,
        sourceDigest: SHA256Digest
    ) -> Lookup {
        lock.withLock {
            let key = ImageKey(image: image, digest: imageDigest)
            guard source == sourceDigest, let entry = entries[key] else { return .miss }
            switch entry {
            case .noCandidate:
                return .found(nil)
            case let .file(file):
                guard let size = try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size == file.count,
                      let data = try? Data(contentsOf: file.url),
                      data.count == file.count,
                      SHA256.hash(data: data) == file.digest else {
                    entries.removeValue(forKey: key)
                    if (try? FileManager.default.removeItem(at: file.url)) != nil {
                        storedBytes -= file.count
                    }
                    return .miss
                }
                return .found(file.format.candidate(with: data))
            }
        }
    }

    func store(
        _ candidate: PDFImageCompressionCandidate?,
        for image: PDFImageCompressionSource,
        imageDigest: SHA256Digest,
        sourceDigest: SHA256Digest
    ) {
        lock.withLock {
            let key = ImageKey(image: image, digest: imageDigest)
            guard source == sourceDigest, entries[key] == nil,
                  entries.count < Self.entryLimit else { return }

            let data: Data
            let format: StoredFormat
            switch candidate {
            case nil:
                entries[key] = .noCandidate
                return
            case let .deflatedJPEG(encoded):
                data = encoded
                format = .deflatedJPEG
            case let .flate(encoded, usesPNGPredictor):
                data = encoded
                format = .flate(usesPNGPredictor: usesPNGPredictor)
            case .jpeg:
                return
            }

            guard !data.isEmpty, data.count <= Self.byteLimit - storedBytes,
                  let directory = try? cacheDirectory() else { return }
            let url = directory.appendingPathComponent(UUID().uuidString)
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                return
            }
            entries[key] = .file(
                StoredCandidate(url: url, format: format, count: data.count, digest: SHA256.hash(data: data))
            )
            storedBytes += data.count
        }
    }

    /// Must be called under the cache lock.
    private func cacheDirectory() throws -> URL {
        if let directory { return directory }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(
            "PDF-Compression-\(UUID().uuidString)", isDirectory: true
        )
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.directory = directory
        return directory
    }
}
