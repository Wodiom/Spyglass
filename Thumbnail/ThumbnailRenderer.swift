import AppKit
import ImageIO
import OSLog
import SpyglassKit
import WebKit

private let log = Logger(subsystem: "com.spyglass.app.thumbnail", category: "render")

/// A finished Finder thumbnail and the way it sits in its tile.
struct Thumbnail {
    enum Style {
        /// The top of a document, drawn on a white page.
        case page
        /// A picture shown as it is: a book cover, a model on a clear background.
        case picture
        /// An iOS app icon, masked to the rounded square iOS draws it in.
        case appIcon
    }

    var image: CGImage
    var style: Style

    /// The context to ask Quick Look for: the image's proportions, as large
    /// as fits in `maximumSize`.
    func contextSize(fitting maximumSize: CGSize) -> CGSize {
        var width = CGFloat(image.width)
        var height = CGFloat(image.height)
        if style == .appIcon { width = max(width, height); height = width }
        guard width > 0, height > 0 else { return .zero }
        let scale = min(maximumSize.width / width, maximumSize.height / height)
        return CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
    }

    /// Draws into `context`, which is `size` points large.
    func draw(in context: CGContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        context.interpolationQuality = .high
        switch style {
        case .page:
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(rect)
            context.draw(image, in: rect)
            // A hairline edge, so a mostly white page still reads as a page
            // on a white Finder window.
            let line = max(size.width, size.height) / 400
            context.setStrokeColor(CGColor(gray: 0, alpha: 0.15))
            context.setLineWidth(line)
            context.stroke(rect.insetBy(dx: line / 2, dy: line / 2))
        case .picture:
            context.draw(image, in: rect)
        case .appIcon:
            // Home-screen icons are stored square; iOS rounds the corners
            // by about 22% of the side.
            let radius = min(size.width, size.height) * 0.2237
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
            context.draw(image, in: rect)
        }
    }
}

/// Makes Finder thumbnails for the formats Spyglass previews, from the same
/// code the previews use. Rendered formats (Markdown, notebooks, Mermaid,
/// glTF) are drawn by an offscreen web view and snapshotted; the others
/// come from an image the file already carries (a cover, an icon, a page).
@MainActor
enum ThumbnailRenderer {

    /// The whole thumbnail, from reading the file to the snapshot, gives up
    /// after this long and Finder keeps its icon.
    static let timeout: Duration = .seconds(6)

    /// The layout size of a document page, in CSS pixels: US Letter's
    /// proportions. The outline and other chrome are off in thumbnail mode.
    static let pageSize = CGSize(width: 600, height: 776)

    /// The square a Mermaid diagram is fitted into before it's cropped.
    static let diagramArea = CGSize(width: 800, height: 800)

    /// A thumbnail shows only the top of a document, so a long Markdown file
    /// is read only this far.
    nonisolated static let textLimit = 256 * 1024

    /// Notebooks: the first cells and a modest image budget are plenty for
    /// the top of the first page.
    nonisolated static let notebookLimits = Notebook.Limits(maxCells: 60, maxFileSize: 8_000_000,
                                                            imageBudget: 4_000_000)

    /// Whether `kind` gets a thumbnail. Everything else is left to Finder.
    nonisolated static func supports(_ kind: PreviewKind) -> Bool {
        switch kind {
        case .markdown, .notebook, .mermaid, .model3d, .epub, .comic, .design, .media, .bundle(.ipa): return true
        default: return false
        }
    }

    /// The thumbnail for the file at `url`, at most `maximumPixelSize`, or
    /// nil when there isn't a good one to draw.
    static func thumbnail(for url: URL, kind: PreviewKind, maximumPixelSize: CGSize,
                          settings: PreviewSettings) async -> Thumbnail? {
        // Thumbnails are pages, so they're light whatever the preview theme.
        var settings = settings
        settings.theme = .light
        let deadline = ContinuousClock.now + timeout
        do {
            switch kind {
            case .markdown, .notebook, .mermaid:
                return try await document(url, kind: kind, pixelSize: maximumPixelSize,
                                          settings: settings, deadline: deadline)
            case .model3d:
                return try await model(url, pixelSize: maximumPixelSize, settings: settings, deadline: deadline)
            case .epub:
                let image = try await Task.detached(priority: .userInitiated) {
                    try EPUBBook.read(at: url).cover.flatMap { decode($0, maxPixelSize: maximumPixelSize) }
                }.value
                return image.map { Thumbnail(image: $0, style: .picture) }
            case .comic(let format):
                let image = try await Task.detached(priority: .userInitiated) {
                    try ComicBook.coverImageData(at: url, format: format).flatMap { decode($0, maxPixelSize: maximumPixelSize) }
                }.value
                return image.map { Thumbnail(image: $0, style: .picture) }
            case .design(let format):
                let image = try await Task.detached(priority: .userInitiated) {
                    try DesignFile.read(at: url, format: format).previewImage.flatMap { decode($0, maxPixelSize: maximumPixelSize) }
                }.value
                return image.map { Thumbnail(image: $0, style: .picture) }
            case .media(let container):
                let side = Int(max(maximumPixelSize.width, maximumPixelSize.height).rounded(.up))
                let image = await Task.detached(priority: .userInitiated) {
                    MediaThumbnail.firstFrame(of: url, container: container, maxPixelSize: side)
                }.value
                return image.map { Thumbnail(image: $0, style: .picture) }
            case .bundle(.ipa):
                let image = try await Task.detached(priority: .userInitiated) {
                    try BundleInfo.readIPA(at: url).iconData.flatMap { decode($0, maxPixelSize: maximumPixelSize) }
                }.value
                return image.map { Thumbnail(image: $0, style: .appIcon) }
            default:
                return nil
            }
        } catch {
            log.error("No thumbnail for \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Documents

    private static func document(_ url: URL, kind: PreviewKind, pixelSize: CGSize,
                                 settings: PreviewSettings, deadline: ContinuousClock.Instant) async throws -> Thumbnail? {
        var payload = try await Task.detached(priority: .userInitiated) { () throws -> WebPayload in
            switch kind {
            case .notebook:
                return try NotebookRenderer.prepare(url, settings: settings, limits: notebookLimits).0
            case .mermaid:
                return try MermaidRenderer.prepare(url, settings: settings).0
            default:
                let textURL = try MarkdownRenderer.textURL(for: url)
                return MarkdownRenderer.prepare(try FilePrefix.read(textURL, limit: textLimit),
                                                at: textURL, settings: settings).0
            }
        }.value
        payload.thumbnail = true
        // A diagram on its own is cut to its own outline from a square
        // layout, which leaves room for wide and tall ones alike. Documents
        // show the top of a page.
        let isDiagram = payload.mode == .mermaid
        let image = try await snapshot(payload, settings: settings, size: isDiagram ? diagramArea : pageSize,
                                       pixelSize: pixelSize, cropTo: isDiagram ? ".mermaid-view svg" : nil,
                                       servesLocalImages: !isDiagram, deadline: deadline, requiresSignal: false)
        return image.map { Thumbnail(image: $0, style: .page) }
    }

    // MARK: - 3D models

    private static func model(_ url: URL, pixelSize: CGSize, settings: PreviewSettings,
                              deadline: ContinuousClock.Instant) async throws -> Thumbnail? {
        let prepared = try await Task.detached(priority: .userInitiated) { try ModelRenderer.prepare(url) }.value
        // A model the preview can't draw shows a message there; Finder's
        // icon says as much.
        guard case .viewer(let modelURL, let files) = prepared.content else { return nil }
        var payload = WebPayload(mode: .model, settings: settings)
        payload.modelURL = modelURL
        payload.thumbnail = true
        // Square, and laid out at the pixel size: the canvas is drawn at the
        // page's own resolution, so scaling the snapshot up would blur it.
        let side = min(pixelSize.width, pixelSize.height)
        let image = try await snapshot(payload, settings: settings, page: "model.html",
                                       schemeHandlers: [ModelRenderer.scheme: ModelFileLoader(files: files)],
                                       size: CGSize(width: side, height: side), pixelSize: pixelSize,
                                       deadline: deadline, requiresSignal: true)
        return image.map { Thumbnail(image: $0, style: .picture) }
    }

    // MARK: - Web snapshots

    /// Loads `payload` into an offscreen web view of `size` CSS pixels,
    /// waits for the page to say it's done rendering, and returns a
    /// snapshot of the whole view, or of the first element matching
    /// `cropTo` and a margin around it, as large as fits in `pixelSize`.
    /// Past `deadline` it snapshots what is there, unless `requiresSignal`,
    /// in which case it gives up; a page that reports a failure gives nil
    /// either way.
    private static func snapshot(_ payload: WebPayload, settings: PreviewSettings, page: String = "shell.html",
                                 schemeHandlers: [String: any WKURLSchemeHandler] = [:],
                                 size: CGSize, pixelSize: CGSize, cropTo selector: String? = nil,
                                 servesLocalImages: Bool = false,
                                 deadline: ContinuousClock.Instant, requiresSignal: Bool) async throws -> CGImage? {
        let loading = Task { @MainActor in
            try await WebRenderer.makeView(payload, settings: settings, servesLocalImages: servesLocalImages,
                                           page: page, schemeHandlers: schemeHandlers)
        }
        let timer = Task {
            try await Task.sleep(until: deadline)
            loading.cancel()
        }
        defer { timer.cancel() }
        guard let web = try await loading.value as? WKWebView else { return nil }
        web.frame = CGRect(origin: .zero, size: size)
        if payload.mode == .model { web.setValue(false, forKey: "drawsBackground") }
        defer { web.stopLoading() }

        var signal = ""
        while signal.isEmpty, ContinuousClock.now < deadline {
            signal = (try? await web.evaluateJavaScript("document.documentElement.dataset.rendered || ''") as? String) ?? ""
            if signal.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        }
        switch signal {
        case "1": break
        case "": guard !requiresSignal else { throw RenderError.timedOut }
            log.notice("Page didn't finish rendering in time; using what it drew")
        default: throw RenderError.unsupported("the page couldn't render the file")
        }
        // An offscreen view gets no resize event for the frame set above;
        // pages that fit their content to the window (Mermaid) need one.
        _ = try? await web.evaluateJavaScript("window.dispatchEvent(new Event('resize')); ''")

        let bounds = CGRect(origin: .zero, size: size)
        var rect = bounds
        if let selector, let crop = await elementFrame(selector, in: web) {
            rect = crop.insetBy(dx: -cropMargin, dy: -cropMargin).intersection(bounds)
        }
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        // Points, which the snapshot multiplies by the view's backing scale.
        let pixelWidth = min(pixelSize.width, pixelSize.height * rect.width / rect.height)
        let backingScale = web.window?.backingScaleFactor ?? 1
        configuration.snapshotWidth = NSNumber(value: Double(pixelWidth / backingScale))
        let image = try await web.takeSnapshot(configuration: configuration)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// White space kept around a cropped element, in CSS pixels.
    private static let cropMargin: CGFloat = 16

    /// Where the first element matching `selector` sits in the view, in
    /// CSS pixels, or nil when there's none or it has no size.
    private static func elementFrame(_ selector: String, in web: WKWebView) async -> CGRect? {
        let script = """
            const node = document.querySelector(selector);
            if (!node) return '';
            const box = node.getBoundingClientRect();
            return [box.left, box.top, box.width, box.height].join(',');
            """
        guard let result = try? await web.callAsyncJavaScript(script, arguments: ["selector": selector],
                                                              contentWorld: .page) as? String else { return nil }
        let values = result.split(separator: ",").compactMap { Double($0) }
        guard values.count == 4, values[2] > 0, values[3] > 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    // MARK: - Images

    /// `data` decoded to at most `maxPixelSize`, keeping its proportions.
    nonisolated static func decode(_ data: Data, maxPixelSize: CGSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(maxPixelSize.width, maxPixelSize.height).rounded(.up)),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
