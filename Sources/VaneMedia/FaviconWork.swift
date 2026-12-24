import AppKit
import CryptoKit
import ImageIO
import vane

final class FaviconRequestPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(FaviconWork.redirect(from: response.url, to: request))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}

/// Favicon network fetches, decoding and disk pruning, reached from `Favicons` in vane
/// through `MediaHooks`. All of it runs on detached or background tasks, never in a row's body.
enum FaviconWork {
    nonisolated static func fetch(_ url: URL, session: URLSession) async -> Data? {
        guard !Task.isCancelled, var req = cleanRequest(URLRequest(url: url)) else { return nil }
        req.timeoutInterval = 8
        // An icon is small and already compressed, so asking for it uncompressed costs
        // nothing — and it sidesteps a class of misconfigured server that answers a
        // gzip-accepting request for /favicon.ico with its cached, gzipped index page.
        // Seen on a school portal: the same url gave curl the icon and URLSession the html,
        // and the html decoded to no image, so the host was filed as a miss.
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: req, delegate: FaviconRequestPolicy())
            // Stop the underlying transfer on every early return, including unknown-length
            // and chunked responses. The old data(for:) buffered everything before checking.
            defer { bytes.task.cancel() }
            guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  response.expectedContentLength <= Int64(Favicons.maxBytes) else { return nil }
            var data = Data()
            if response.expectedContentLength > 0 {
                data.reserveCapacity(Int(response.expectedContentLength))
            }
            for try await byte in bytes {
                guard data.count < Favicons.maxBytes, !Task.isCancelled else { return nil }
                data.append(byte)
            }
            return data.isEmpty ? nil : data
        } catch { return nil }
    }

    /// A favicon never follows an HTTPS response down to plain HTTP.
    nonisolated static func redirect(from source: URL?, to request: URLRequest) -> URLRequest? {
        if source?.scheme?.lowercased() == "https", request.url?.scheme?.lowercased() != "https" { return nil }
        if HTTPSOnly.reachesLocal(request.url, from: source?.host()) { return nil }
        return cleanRequest(request)
    }

    nonisolated static func cleanRequest(_ request: URLRequest) -> URLRequest? {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var clean = request
        clean.httpShouldHandleCookies = false
        clean.cachePolicy = .reloadIgnoringLocalCacheData
        for header in ["Cookie", "Authorization", "Proxy-Authorization"] {
            clean.setValue(nil, forHTTPHeaderField: header)
        }
        return clean
    }

    /// A dark mark on transparency (such as GitHub's favicon) is an alpha mask, so let
    /// AppKit/SwiftUI draw it with the surrounding ink in both light and dark chrome.
    /// Colored artwork, light details, and opaque tiles keep their original pixels.
    /// Applied on decode so old disk entries benefit without changing the cached bytes.
    nonisolated static func image(from data: Data) -> NSImage? {
        guard !data.isEmpty, data.count <= Favicons.maxBytes else { return nil }
        guard let bitmap = thumbnail(from: data) ?? vectorBitmap(from: data),
              bitmap.width > 0, bitmap.height > 0,
              bitmap.width <= Favicons.maxPixelDimension, bitmap.height <= Favicons.maxPixelDimension else { return nil }
        return displayImage(bitmap)
    }

    private nonisolated static func thumbnail(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Favicons.maxPixelDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary), bitmap.width > 0, bitmap.height > 0,
              bitmap.width <= Favicons.maxPixelDimension, bitmap.height <= Favicons.maxPixelDimension else { return nil }
        return bitmap
    }

    private nonisolated static func displayImage(_ bitmap: CGImage) -> NSImage {
        let image = NSImage(cgImage: bitmap, size: NSSize(width: 16, height: 16))
        image.isTemplate = isFlatMark(image)
        // Pin the point size regardless of the site's bitmap resolution.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    /// ImageIO does not decode SVG. AppKit's SVG representation is a vector; draw it
    /// into our own small bitmap rather than asking it to create an intrinsic-size image.
    /// Production callers use a worker for this path, including pre-existing disk entries.
    private nonisolated static func vectorBitmap(from data: Data) -> CGImage? {
        guard let vector = NSImage(data: data),
              vector.size.width.isFinite, vector.size.height.isFinite,
              vector.size.width > 0, vector.size.height > 0,
              vector.size.width <= 16_384, vector.size.height <= 16_384,
              !vector.representations.isEmpty,
              vector.representations.allSatisfy({ $0.pixelsWide == 0 && $0.pixelsHigh == 0 }),
              let context = CGContext(data: nil, width: Favicons.maxPixelDimension, height: Favicons.maxPixelDimension,
                bitsPerComponent: 8, bytesPerRow: Favicons.maxPixelDimension * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        vector.draw(in: NSRect(x: 0, y: 0, width: Favicons.maxPixelDimension, height: Favicons.maxPixelDimension),
                    from: .zero, operation: .copy, fraction: 1)
        return context.makeImage()
    }

    private nonisolated static func isFlatMark(_ image: NSImage) -> Bool {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
        context.draw(source, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        var visible = 0
        var transparent = 0
        var solid = 0
        var lowerInk = 0.0
        var upperInk = 1.0
        for pixel in 0..<(32 * 32) {
            let offset = pixel * 4
            let alpha = Double(bytes[offset + 3])
            if alpha < 16 { transparent += 1; continue }
            visible += 1
            let red = Double(bytes[offset])
            let green = Double(bytes[offset + 1])
            let blue = Double(bytes[offset + 2])
            let high = max(red, green, blue)
            let low = min(red, green, blue)
            // Components are premultiplied: compare against alpha, not 255, so a
            // translucent colored logo is never mistaken for a dark gray mark.
            // Near-black or near-white: GitHub's dark-mode octocat is white, and a white
            // mark cached in dark mode must not vanish on a light sidebar. Its light-mode
            // one is #24292E, a hint of blue: 5% keeps both variants drawing alike.
            guard high <= alpha * 0.35 || low >= alpha * 0.85,
                  high - low <= alpha * 0.05 + 1 else { return false }
            // Require one flat ink, not merely a collection of dark gray tones.
            // Allow one byte of rounding at antialiased edges after unpremultiplying.
            let ink = (red + green + blue) / (3 * alpha)
            lowerInk = max(lowerInk, ink - 1 / alpha)
            upperInk = min(upperInk, ink + 1 / alpha)
            guard lowerInk - upperInk <= 0.025 else { return false }
            if alpha >= 127 { solid += 1 }
        }
        return visible >= 32 && transparent >= 32 && solid >= 32
    }

    /// Decode workers compare rendered artwork, so URL/encoding changes do not restart
    /// every mounted image transition. The bounded bytes share the image's LRU lifetime.
    nonisolated static func canonicalArtwork(_ image: NSImage) -> Data? {
        let side = Favicons.maxPixelDimension
        guard let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(bitmap, in: CGRect(x: 0, y: 0, width: side, height: side))
        var artwork = Data(bytes: bytes, count: side * side * 4)
        artwork.append(image.isTemplate ? 1 : 0)
        return Data(SHA256.hash(data: artwork))
    }

    /// Oldest-first eviction once the directory gets silly, back to three quarters of either
    /// limit. Modification date is the only access record kept, which makes this LRU-by-write
    /// rather than true LRU: so the limits leave room for every icon of a very full sidebar.
    nonisolated static func prune(in directory: URL, maxFiles: Int = 4_000, maxBytes: Int = 64_000_000) {
        let fm = FileManager.default, keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        let files = urls.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return (url: url, date: values?.contentModificationDate ?? .distantPast, size: values?.fileSize ?? 0)
        }
        var count = files.count, bytes = files.reduce(0) { $0 + $1.size }
        guard count > maxFiles || bytes > maxBytes else { return }
        for file in files.sorted(by: { $0.date < $1.date }) {
            guard count > maxFiles / 4 * 3 || bytes > maxBytes / 4 * 3 else { return }
            try? fm.removeItem(at: file.url)
            count -= 1; bytes -= file.size
        }
    }
}
