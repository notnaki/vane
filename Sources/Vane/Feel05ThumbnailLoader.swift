import AppKit
import ImageIO

/// The actor orders and cancels requests; the decode itself leaves it, so a wall of pictures
/// decodes in parallel instead of popping in one tile at a time.
actor Feel05ThumbnailLoader {
    struct Result: @unchecked Sendable {
        // The freshly decoded image is handed to the main actor; it is never mutated here.
        let image: NSImage?
        let signature: String
        let bytes: Int
        let unchanged: Bool
    }

    private var cancelled: Result { Result(image: nil, signature: "", bytes: 0, unchanged: true) }
    /// ponytail: fixed decode width. A PNG cannot be subsampled, so each decode briefly holds
    /// the full bitmap (~60 MB for a 5K screenshot); three bounds that and leaves the shared
    /// pool free for the rest of the app. Raise it if walls of small JPEGs feel slow.
    private static let decodeWidth = 3
    private var decoding = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func load(_ url: URL, knownSignature: String?) async -> Result {
        guard !Task.isCancelled else { return cancelled }
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let values = try? freshURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey])
        let signature = values.map {
            "\($0.contentModificationDate?.timeIntervalSince1970 ?? 0)|\($0.fileSize ?? 0)|\(String(describing: $0.fileResourceIdentifier))"
        } ?? "missing"
        if signature == knownSignature {
            return Result(image: nil, signature: signature, bytes: 0, unchanged: true)
        }
        guard !Task.isCancelled else { return cancelled }
        while decoding >= Self.decodeWidth { await withCheckedContinuation { waiting.append($0) } }
        // Scrolled off while queued: hand the turn on rather than holding up visible tiles.
        guard !Task.isCancelled else { wakeNext(); return cancelled }
        decoding += 1
        let result = await Self.decode(url, signature: signature)
        decoding -= 1
        wakeNext()
        return result
    }

    private func wakeNext() {
        if decoding < Self.decodeWidth, !waiting.isEmpty { waiting.removeFirst().resume() }
    }

    @concurrent private static func decode(_ url: URL, signature: String) async -> Result {
        guard !Task.isCancelled else { return Result(image: nil, signature: "", bytes: 0, unchanged: true) }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                // Decode here, not on the main thread at first draw.
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Look.mediaPixels,
              ] as CFDictionary) else {
            return Result(image: nil, signature: signature, bytes: 0, unchanged: false)
        }
        return Result(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)),
                      signature: signature, bytes: cg.width * cg.height * 4, unchanged: false)
    }
}
