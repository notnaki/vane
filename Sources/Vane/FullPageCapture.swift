import AppKit
import PDFKit
import WebKit

extension PageCapture {
    /// PDF rendering includes the document outside the viewport without moving the live page.
    package static func fullPage(in web: WKWebView) async throws -> NSImage {
        let dimensions: [Double] = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript("""
            (() => {
              const d = document.documentElement, b = document.body;
              return [Math.max(d.scrollWidth, b?.scrollWidth || 0, innerWidth),
                      Math.max(d.scrollHeight, b?.scrollHeight || 0, innerHeight)];
            })()
            """, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    if let values = value as? [Double], values.count == 2 { continuation.resume(returning: values) }
                    else { continuation.resume(throwing: Failure.rendering) }
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        let zoom = web.pageZoom
        let size = CGSize(width: max(web.bounds.width, dimensions[0] * zoom),
                          height: max(web.bounds.height, dimensions[1] * zoom))
        let scale = web.window?.backingScaleFactor ?? 2
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              size.width * scale <= 32768, size.height * scale <= 32768,
              size.width * size.height * scale * scale <= 64_000_000 else { throw Failure.tooLarge }
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(origin: .zero, size: size)
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            web.createPDF(configuration: configuration) { continuation.resume(with: $0) }
        }
        try Task.checkCancellation()
        guard let document = PDFDocument(data: data), document.pageCount == 1,
              let page = document.page(at: 0),
              let cg = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.rendering }
        cg.scaleBy(x: scale, y: scale)
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(origin: .zero, size: size))
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { throw Failure.rendering }
        cg.scaleBy(x: size.width / box.width, y: size.height / box.height)
        cg.translateBy(x: -box.minX, y: -box.minY)
        page.draw(with: .mediaBox, to: cg)
        guard let pixels = cg.makeImage() else { throw Failure.rendering }
        let bitmap = NSBitmapImageRep(cgImage: pixels)
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    package enum Failure: LocalizedError {
        case tooLarge, rendering, encoding
        package var errorDescription: String? {
            switch self {
            case .tooLarge: "This page is too large to capture at full resolution. Capture a smaller region instead."
            case .rendering: "The page could not be rendered. Try capturing a region instead."
            case .encoding: "The captured image could not be converted to PNG. Please try again."
            }
        }
    }
}
