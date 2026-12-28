import AppKit
import PDFKit
import WebKit

extension PageCapture {
    /// PDF rendering includes the document outside the viewport without moving the live page.
    package static func fullPage(in web: WKWebView) async throws -> NSImage {
        // A lazy picture nobody has scrolled to has not been loaded, and would be a blank space.
        // Asked for now, before measuring, and waited for a little.
        _ = try? await web.callAsyncJavaScript("""
            const waiting = [...document.querySelectorAll('img[loading="lazy" i]')]
                .filter(image => !image.complete && image.getClientRects().length);
            for (const image of waiting) image.loading = 'eager';
            await Promise.race([Promise.allSettled(waiting.map(image => image.decode())),
                                new Promise(done => setTimeout(done, 3000))]);
            """, contentWorld: .defaultClient)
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
        guard let scale = captureScale(for: size, backing: web.window?.backingScaleFactor ?? 2) else { throw Failure.tooLarge }
        let configuration = WKPDFConfiguration()
        // A pinched page is laid out in the PDF at its magnified size; the drawing below brings it back.
        let pinch = web.magnification
        configuration.rect = CGRect(x: 0, y: 0, width: size.width * pinch, height: size.height * pinch)
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            web.createPDF(configuration: configuration) { continuation.resume(with: $0) }
        }
        try Task.checkCancellation()
        // WebKit starts another PDF page every 14,400 points, the most one may be tall.
        guard let document = PDFDocument(data: data) else { throw Failure.rendering }
        let pages: [PDFPage] = (0..<document.pageCount).compactMap { document.page(at: $0) }
        let boxes: [CGRect] = pages.map { $0.bounds(for: .mediaBox) }
        let width = boxes.map { $0.width }.max() ?? 0, height = boxes.reduce(CGFloat(0)) { $0 + $1.height }
        guard width > 0, height > 0,
              let cg = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.rendering }
        cg.scaleBy(x: scale, y: scale)
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(origin: .zero, size: size))
        cg.scaleBy(x: size.width / width, y: size.height / height)
        cg.translateBy(x: 0, y: height)
        for (page, box) in zip(pages, boxes) {
            cg.translateBy(x: 0, y: -box.height)
            cg.saveGState()
            cg.translateBy(x: -box.minX, y: -box.minY)
            page.draw(with: .mediaBox, to: cg)
            cg.restoreGState()
        }
        guard let pixels = cg.makeImage() else { throw Failure.rendering }
        let bitmap = NSBitmapImageRep(cgImage: pixels)
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    /// Pixels per point for a page of `size`: the screen's own, or as many as the bitmap limits
    /// leave a long page. Nil when even one is too many.
    nonisolated static func captureScale(for size: CGSize, backing: CGFloat) -> CGFloat? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let side: CGFloat = 32768 / max(size.width, size.height)
        let area: CGFloat = 64_000_000 / (size.width * size.height)
        let scale = min(backing, side, area.squareRoot())
        return scale >= 1 ? scale : nil
    }

    package enum Failure: LocalizedError {
        case tooLarge, rendering, encoding
        package var errorDescription: String? {
            switch self {
            case .tooLarge: "This page is too large to capture. Capture a smaller region instead."
            case .rendering: "The page could not be rendered. Try capturing a region instead."
            case .encoding: "The captured image could not be converted to PNG. Please try again."
            }
        }
    }
}
