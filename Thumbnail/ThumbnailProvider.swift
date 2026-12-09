import CoreGraphics
import OSLog
import QuickLookThumbnailing
import SpyglassKit

private let log = Logger(subsystem: "com.spyglass.app.thumbnail", category: "thumbnail")

/// Finder thumbnails. Google Drive stubs show the first page of the
/// document, drawn from the PDF the app cached for Drive users. Other files
/// Spyglass previews show the top of the rendered document, a model, a
/// cover, an app icon, a design file's preview or a video frame (see
/// `ThumbnailRenderer`), while format previews are unlocked
/// and the file's group is switched on. Otherwise it declines and Finder
/// keeps its usual icon.
final class ThumbnailProvider: QLThumbnailProvider {

    enum Failure: Error { case noRenderedPreview }

    override func provideThumbnail(for request: QLFileThumbnailRequest,
                                   _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        if let stub = try? StubParser.parse(fileAt: request.fileURL) {
            provideStubThumbnail(stub, for: request, handler)
            return
        }

        let url = request.fileURL
        let uti = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
        guard let kind = PreviewKind.route(filename: url.lastPathComponent, uti: uti),
              ThumbnailRenderer.supports(kind), let group = kind.group,
              LicenseStore().access().allowsFormats else {
            handler(nil, Failure.noRenderedPreview)
            return
        }
        let settings = PreviewSettings.load()
        guard settings.isEnabled(group) else {
            handler(nil, Failure.noRenderedPreview)
            return
        }

        let maximumSize = request.maximumSize
        let pixelSize = CGSize(width: maximumSize.width * request.scale, height: maximumSize.height * request.scale)
        // The web views behind rendered thumbnails live on the main thread.
        Task { @MainActor in
            guard let thumbnail = await ThumbnailRenderer.thumbnail(for: url, kind: kind, maximumPixelSize: pixelSize,
                                                                    settings: settings) else {
                handler(nil, Failure.noRenderedPreview)
                return
            }
            let size = thumbnail.contextSize(fitting: maximumSize)
            handler(QLThumbnailReply(contextSize: size) { context in
                Self.scaleToBitmap(context, pointSize: size)
                thumbnail.draw(in: context, size: size)
                return true
            }, nil)
            log.notice("Thumbnail drawn for \(url.lastPathComponent, privacy: .public)")
        }
    }

    /// The first page of the cached Drive PDF, or a decline when there's no
    /// license or no cached copy.
    private func provideStubThumbnail(_ stub: Stub, for request: QLFileThumbnailRequest,
                                      _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        guard let data = DriveCache.licensedPDF(docID: stub.docID),
              let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              let page = document.page(at: 1) else {
            handler(nil, Failure.noRenderedPreview)
            return
        }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else {
            handler(nil, Failure.noRenderedPreview)
            return
        }
        let scale = min(request.maximumSize.width / box.width, request.maximumSize.height / box.height)
        let size = CGSize(width: (box.width * scale).rounded(), height: (box.height * scale).rounded())

        handler(QLThumbnailReply(contextSize: size) { context in
            Self.scaleToBitmap(context, pointSize: size)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.minX, y: -box.minY)
            context.drawPDFPage(page)
            return true
        }, nil)
        log.notice("Thumbnail drawn for \(request.fileURL.lastPathComponent, privacy: .public)")
    }

    /// Quick Look hands over a bitmap of `pointSize` times the request's
    /// scale, but without scaling the context to match, so drawing in points
    /// would fill only a corner. Scale it up to cover the whole bitmap.
    private static func scaleToBitmap(_ context: CGContext, pointSize: CGSize) {
        let drawn = pointSize.width * context.ctm.a
        guard drawn > 0, context.width > 0 else { return }
        let factor = CGFloat(context.width) / drawn
        if abs(factor - 1) > 0.01 { context.scaleBy(x: factor, y: factor) }
    }
}
