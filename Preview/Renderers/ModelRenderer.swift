import AppKit
import OSLog
import SpyglassKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private let log = Logger(subsystem: "com.spyglass.app.preview", category: "model")

/// `.gltf` and `.glb`: the model in a 3D view you can orbit, zoom and pan
/// (three.js on `Web/model.html`), under a one-line summary of what it
/// contains. A model that needs a decoder the page doesn't bundle, or that
/// is too large, gets a message instead of the view.
@MainActor
struct ModelRenderer: PreviewRenderer {

    /// URL scheme the model page loads the model and its files from.
    nonisolated static let scheme = "spyglass-model"

    /// The most the page loads: the model file plus the buffers and images
    /// it references.
    nonisolated static let maxLoadSize = 100_000_000

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let model = try await Task.detached(priority: .userInitiated) { try Self.prepare(url) }.value
        let content: NSView
        switch model.content {
        case .viewer(let modelURL, let files):
            var payload = WebPayload(mode: .model, settings: settings)
            payload.modelURL = modelURL
            content = try await WebRenderer.makeView(payload, settings: settings, page: "model.html",
                                                     schemeHandlers: [Self.scheme: ModelFileLoader(files: files)])
        case .message(let title, let detail):
            log.notice("Model not shown: \(detail, privacy: .public)")
            content = NSHostingView(rootView: ModelMessage(title: title, detail: detail))
        }
        return Self.withSummary(model.summary, content: content)
    }

    struct Prepared: Sendable {
        enum Content: Sendable {
            /// The model page for `modelURL`, which may load `files`
            /// (standardized paths) and nothing else.
            case viewer(modelURL: String, files: Set<String>)
            case message(title: String, detail: String)
        }

        var summary: String?
        var content: Content
    }

    /// Reads the model's JSON and decides between the viewer and a message.
    /// Throws for files that aren't glTF, which then fall back to text or a
    /// file card.
    nonisolated static func prepare(_ url: URL) throws -> Prepared {
        let info: GLTFInfo
        do {
            info = try GLTFInfo.read(at: url, maxJSONSize: maxLoadSize)
        } catch GLTFError.unsupportedVersion(let version) {
            return Prepared(content: .message(title: cantShow,
                                              detail: "It's a glTF \(version) file. Spyglass shows glTF 2.0 models."))
        } catch GLTFError.tooLarge {
            return Prepared(content: tooLarge(fileSize(url)))
        }
        if let reason = unsupportedReason(info) {
            return Prepared(summary: info.summary, content: .message(title: cantShow, detail: reason))
        }

        let model = url.standardizedFileURL
        let folder = model.deletingLastPathComponent()
        var files: Set<String> = [model.path]
        var total = fileSize(model)
        for uri in info.externalURIs {
            guard let file = GLTFInfo.fileURL(for: uri, relativeTo: folder), files.insert(file.path).inserted else {
                continue
            }
            total += fileSize(file)
        }
        guard total <= maxLoadSize else { return Prepared(summary: info.summary, content: tooLarge(total)) }
        return Prepared(summary: info.summary, content: .viewer(modelURL: pageURL(for: model), files: files))
    }

    private nonisolated static let cantShow = "Can't show this model"

    /// Why the page can't draw the model, if it can't. three.js reads Draco
    /// and meshopt geometry and KTX2 textures only through decoders the page
    /// doesn't include. A Draco model fails even when the extension is
    /// optional; for the others the page falls back to plain data when the
    /// file has it, so only required ones count.
    nonisolated static func unsupportedReason(_ info: GLTFInfo) -> String? {
        let decoded = "which Spyglass can't decode."
        if info.extensionsUsed.contains("KHR_draco_mesh_compression") {
            return "It uses Draco mesh compression, \(decoded)"
        }
        let required = Set(info.extensionsRequired)
        if !required.isDisjoint(with: ["EXT_meshopt_compression", "KHR_meshopt_compression"]) {
            return "It uses meshopt compression, \(decoded)"
        }
        if required.contains("KHR_texture_basisu") {
            return "Its textures are in KTX2 format, \(decoded)"
        }
        return nil
    }

    private nonisolated static func tooLarge(_ size: Int) -> Prepared.Content {
        .message(title: "Too large to preview",
                 detail: "This model and its files take \(PreviewNote.size(size)). "
                     + "Spyglass previews models up to \(PreviewNote.size(maxLoadSize)).")
    }

    private nonisolated static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// `spyglass-model:///path/to/model.glb`, percent-encoded. The page
    /// resolves the model's relative URIs against it, so its buffers and
    /// images come through the same scheme.
    nonisolated static func pageURL(for file: URL) -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = ""
        components.path = file.path
        return components.string ?? ""
    }

    /// `content` under the summary in small secondary text, like the archive
    /// view's. The full summary is in the tooltip when it's cut.
    private static func withSummary(_ summary: String?, content: NSView) -> NSView {
        guard let summary else { return content }
        let container = NSView()
        let label = NSTextField(labelWithString: summary)
        label.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.isSelectable = true
        label.toolTip = summary
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [label, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }
}

/// What shows in place of a model the preview can't draw.
private struct ModelMessage: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.headline).foregroundStyle(.secondary)
            Text(detail).font(.callout).foregroundStyle(.tertiary).textSelection(.enabled)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Serves `spyglass-model:` requests from the model page: the model file and
/// the buffers and images it references, nothing else. The page is a file:
/// URL, so to it these are cross-origin fetches and every response allows
/// any origin.
@MainActor
final class ModelFileLoader: NSObject, WKURLSchemeHandler {

    private let files: Set<String>
    private var running: [ObjectIdentifier: any WKURLSchemeTask] = [:]

    init(files: Set<String>) {
        self.files = files
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let path = URL(fileURLWithPath: url.path).standardizedFileURL.path
        guard files.contains(path) else {
            log.notice("Refused a file the model doesn't reference")
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let key = ObjectIdentifier(urlSchemeTask)
        running[key] = urlSchemeTask
        Task {
            let result = await Task.detached(priority: .userInitiated) { Self.readFile(atPath: path) }.value
            // A task the web view stopped meanwhile must not be answered.
            guard let task = running.removeValue(forKey: key) else { return }
            switch result {
            case .success(let file):
                let headers = ["Content-Type": file.mimeType,
                               "Content-Length": String(file.data.count),
                               "Access-Control-Allow-Origin": "*"]
                guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                     headerFields: headers)
                else {
                    task.didFailWithError(URLError(.cannotParseResponse))
                    return
                }
                task.didReceive(response)
                task.didReceive(file.data)
                task.didFinish()
                log.notice("Loaded a model file (\(file.data.count) bytes)")
            case .failure(let error):
                log.notice("Model file unavailable: \(error.localizedDescription, privacy: .public)")
                task.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        running[ObjectIdentifier(urlSchemeTask)] = nil
    }

    struct File: Sendable {
        var data: Data
        var mimeType: String
    }

    nonisolated static func readFile(atPath path: String) -> Result<File, Error> {
        let url = URL(fileURLWithPath: path)
        do {
            let values = try url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= ModelRenderer.maxLoadSize else {
                throw URLError(.resourceUnavailable)
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return .success(File(data: data, mimeType: values.contentType?.preferredMIMEType ?? "application/octet-stream"))
        } catch {
            return .failure(error)
        }
    }
}
