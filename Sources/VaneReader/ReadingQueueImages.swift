import Foundation
import ImageIO
import UniformTypeIdentifiers
import vane

struct ReadingQueueImageResult: Sendable {
    var resources: [ReadingArticle.Resource] = []
    var images: [String: Data] = [:]
    var mapping: [String: String] = [:]
    var missingCount = 0
}
protocol ReadingQueueImageLoading: Sendable {
    func collect(urls: [URL]) async -> ReadingQueueImageResult
}

struct ReadingQueueImages: ReadingQueueImageLoading {
    let profileID: UUID
    struct Raster { var resource: ReadingArticle.Resource; var data: Data }
    /// Vane fetches these itself, outside WebKit, so it keeps to what the page could show:
    /// no step down from https, and no hop from a public host onto this Mac or its network.
    static func allowedRedirect(_ url: URL, from previous: URL? = nil, count: Int) -> Bool {
        guard count <= 5, ReadingArticleCodec.webURL(url.absoluteString) != nil else { return false }
        guard let previous else { return true }
        if previous.scheme?.lowercased() == "https", url.scheme?.lowercased() != "https" { return false }
        return !HTTPSOnly.isLocal(url.host() ?? "") || HTTPSOnly.isLocal(previous.host() ?? "")
    }
    /// The address to fetch for an image of `article`, or nil. An https page's http images are
    /// asked for over https, as WebKit upgrades them; a public page cannot point Vane at a LAN
    /// or loopback host. ponytail: host names only; a public name resolving to a LAN address
    /// still gets through. Resolve and check the address if that matters.
    static func fetchable(_ image: URL, article: URL) -> URL? {
        guard ReadingArticleCodec.webURL(image.absoluteString) != nil else { return nil }
        if HTTPSOnly.isLocal(image.host() ?? ""), !HTTPSOnly.isLocal(article.host() ?? "") { return nil }
        guard article.scheme?.lowercased() == "https", image.scheme?.lowercased() == "http",
              var parts = URLComponents(url: image, resolvingAgainstBaseURL: false) else { return image }
        parts.scheme = "https"
        if parts.port == 80 { parts.port = nil }
        return parts.url
    }
    static func raster(_ bytes: Data) -> Raster? {
        guard bytes.count <= ReadingArticleCodec.imageLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "public.webp", "public.heic", "public.avif"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 40_000_000 / h,
              // A thumbnail at full size: the only decode that turns a photo upright, as the page shows it.
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(w, h), kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // A photo stays a JPEG: as a PNG it is several times its size, and soon over the limits.
        let photo = type != "public.png" && type != "com.compuserve.gif"
            && [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let format = photo ? UTType.jpeg : UTType.png
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length <= ReadingArticleCodec.imageLimit else { return nil }
        let output = data as Data
        return Raster(resource: .init(name: UUID().uuidString.lowercased() + (photo ? ".jpg" : ".png"), byteCount: output.count,
            digest: ReadingArticleCodec.digest(output), pixelWidth: image.width, pixelHeight: image.height), data: output)
    }
    func collect(urls: [URL]) async -> ReadingQueueImageResult {
        var result = ReadingQueueImageResult(), seen = Set<String>()
        let unique = urls.filter { seen.insert($0.absoluteString).inserted }
        let deadline = ContinuousClock.now + .seconds(60)
        var remaining = ReadingArticleCodec.snapshotLimit - ReadingArticleCodec.recordLimit
        for (index, url) in unique.enumerated() {
            guard index < 20, !Task.isCancelled, ContinuousClock.now < deadline else {
                result.missingCount = min(20, result.missingCount + unique.count - index); break
            }
            do {
                let time = min(15.0, Double(ContinuousClock.now.duration(to: deadline).components.seconds))
                let data = try await Self.download(url, timeout: max(0.1, time), profileID: profileID)
                if let raster = Self.raster(data), raster.data.count <= remaining {
                    remaining -= raster.data.count
                    result.resources.append(raster.resource)
                    result.images[raster.resource.name] = raster.data
                    result.mapping[url.absoluteString] = "images/" + raster.resource.name
                } else { result.missingCount += 1 }
            } catch { result.missingCount += 1 }
        }
        return result
    }
    static func download(_ url: URL, timeout: Double = 15, profileID: UUID = ProfileManager.defaultID) async throws -> Data {
        guard ReadingArticleCodec.webURL(url.absoluteString) != nil else { throw ReadingQueueFailure.unsupported }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        config.httpAdditionalHeaders = ["User-Agent": InstantLinks.userAgent]
        config.useProxies(of: profileID)
        let delegate = ReadingImageRedirects()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                var request = URLRequest(url: url); request.httpShouldHandleCookies = false
                let (bytes, response) = try await session.bytes(for: request)
                guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode),
                      response.expectedContentLength <= ReadingArticleCodec.imageLimit else { throw ReadingQueueFailure.unsupported }
                var data = Data()
                for try await byte in bytes {
                    if data.count >= ReadingArticleCodec.imageLimit { throw ReadingQueueFailure.tooLarge }
                    try Task.checkCancellation(); data.append(byte)
                }
                return data
            }
            group.addTask { try await Task.sleep(for: .seconds(timeout)); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

private final class ReadingImageRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirects = 0
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); redirects += 1; let count = redirects; lock.unlock()
        guard let url = request.url, ReadingQueueImages.allowedRedirect(url, from: response.url, count: count) else { completionHandler(nil); return }
        var clean = request; clean.httpShouldHandleCookies = false
        clean.setValue(nil, forHTTPHeaderField: "Cookie"); clean.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(clean)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}
