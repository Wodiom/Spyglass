import AppKit
import SwiftUI
import SpyglassKit

/// `.cbz`, `.cbr`, `.cb7` and `.cbt`: a page-at-a-time reader that opens on
/// the cover. A zip comic lists every page up front; the other formats are
/// read front to back, so the reader opens on what the first second found
/// and the rest of the pages arrive in the background.
@MainActor
struct ComicRenderer: PreviewRenderer {
    /// How long the first pass over a RAR, 7-Zip or tar comic may take
    /// before the reader opens with the pages found so far.
    nonisolated static let firstPassSeconds: TimeInterval = 1

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        guard case .comic(let format) = kind else { throw RenderError.unsupported("Not a comic book") }
        let (source, cover) = try await Task.detached(priority: .userInitiated) { () throws -> (ComicPages, CGImage?) in
            let source: ComicPages
            if format == .zip {
                source = try ZipComic(url: url)
            } else {
                let streamed = try StreamedComic(url: url)
                try streamed.advance(until: ProcessInfo.processInfo.systemUptime + Self.firstPassSeconds)
                source = streamed
            }
            guard let first = source.pages.first else {
                guard source.isComplete else { return (source, nil) }
                throw RenderError.unsupported("The archive holds no pages")
            }
            let cover = downsampledImage(try source.pageData(first), maxPixelSize: ComicReader.maxPixelSize)
            return (source, cover)
        }.value
        let reader = ComicReader(source: source, cover: cover)
        let view = ComicHostingView(rootView: ComicReaderView(reader: reader))
        view.onTurn = { [weak reader] step in reader?.turn(step) ?? false }
        return view
    }
}

/// Takes the arrow keys, which SwiftUI views only see once focused. Past
/// the first or last page they go on to Quick Look, which may use them to
/// move to the next file.
private final class ComicHostingView: NSHostingView<ComicReaderView> {
    var onTurn: ((Int) -> Bool)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // After Quick Look has finished setting up its own responders.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        let step: Int
        switch event.keyCode {
        case 123, 116: step = -1    // left arrow, page up
        case 124, 121: step = 1     // right arrow, page down
        default: step = 0
        }
        if step == 0 || onTurn?(step) != true { super.keyDown(with: event) }
    }
}

/// Which page is showing, and the decoded pages around it. Pages are
/// tracked by path, since a streamed comic's list can still gain pages
/// that sort before the current one.
@MainActor
final class ComicReader: ObservableObject {
    /// Pages are decoded no larger than this on their longer side.
    nonisolated static let maxPixelSize = 2_400
    private static let cacheLimit = 5

    let source: ComicPages
    @Published private(set) var pages: [String]
    @Published private(set) var isComplete: Bool
    @Published private(set) var stopReason: String?
    @Published private(set) var info: ComicInfo?
    @Published private(set) var current: String?
    @Published private(set) var image: CGImage?

    /// Until the reader turns a page, it stays on whatever sorts first.
    private var turned = false
    private var cache: [String: CGImage] = [:]
    private var cacheOrder: [String] = []
    private var decoding: Set<String> = []
    private var loader: Task<Void, Never>?

    init(source: ComicPages, cover: CGImage?) {
        self.source = source
        pages = source.pages
        isComplete = source.isComplete
        stopReason = source.stopReason
        info = source.info
        current = pages.first
        if let current, let cover {
            image = cover
            remember(cover, for: current)
        }
        if let streamed = source as? StreamedComic, !streamed.isComplete {
            loader = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled, !streamed.isComplete {
                    try? streamed.advance(until: ProcessInfo.processInfo.systemUptime + 0.3)
                    await self?.refresh()
                }
            }
        }
        if let current, image == nil { show(current) }
        prefetch()
    }

    deinit {
        loader?.cancel()
    }

    var index: Int? { current.flatMap { pages.firstIndex(of: $0) } }

    /// Moves `step` pages; false when there's no page there.
    @discardableResult
    func turn(_ step: Int) -> Bool {
        guard let index else { return false }
        let target = index + step
        guard pages.indices.contains(target) else { return false }
        turned = true
        show(pages[target])
        prefetch()
        return true
    }

    private func refresh() {
        pages = source.pages
        isComplete = source.isComplete
        stopReason = source.stopReason
        info = source.info
        if !turned, let first = pages.first, first != current {
            show(first)
        }
        prefetch()
    }

    private func show(_ path: String) {
        current = path
        if let cached = cache[path] {
            image = cached
        } else {
            image = nil
            decode(path)
        }
    }

    /// Decodes the pages either side of the current one ahead of time.
    private func prefetch() {
        guard let index else { return }
        for neighbor in [index + 1, index - 1] where pages.indices.contains(neighbor) {
            decode(pages[neighbor])
        }
    }

    private func decode(_ path: String) {
        guard cache[path] == nil, !decoding.contains(path) else { return }
        decoding.insert(path)
        let source = self.source
        Task.detached(priority: .userInitiated) { [weak self] in
            let image = (try? source.pageData(path)).flatMap { downsampledImage($0, maxPixelSize: Self.maxPixelSize) }
            await self?.decoded(image, for: path)
        }
    }

    private func decoded(_ decoded: CGImage?, for path: String) {
        decoding.remove(path)
        guard let decoded else { return }
        remember(decoded, for: path)
        if current == path { image = decoded }
    }

    private func remember(_ image: CGImage, for path: String) {
        cache[path] = image
        cacheOrder.removeAll { $0 == path }
        cacheOrder.append(path)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            if evicted != current { cache[evicted] = nil } else { cacheOrder.append(evicted) }
        }
    }
}

struct ComicReaderView: View {
    @ObservedObject var reader: ComicReader

    var body: some View {
        VStack(spacing: 0) {
            if let info = reader.info { header(info) }
            page
            footer
        }
    }

    // MARK: - Header

    private func header(_ info: ComicInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let heading = Self.heading(info) {
                Text(heading)
                    .font(.headline)
                    .textSelection(.enabled)
            }
            if let title = info.title, info.series != nil {
                Text(title)
                    .textSelection(.enabled)
            }
            if let credits = Self.credits(info) {
                Text(credits)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let summary = info.summary {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(summary)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// "Series #12", or the title when there's no series.
    private static func heading(_ info: ComicInfo) -> String? {
        guard let series = info.series else { return info.title }
        guard let number = info.number else { return series }
        return "\(series) #\(number)"
    }

    private static func credits(_ info: ComicInfo) -> String? {
        let parts = [
            info.writer.map { "Written by \($0)" },
            info.penciller.map { "Art by \($0)" },
            info.year.map(String.init),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Page

    private var page: some View {
        GeometryReader { geometry in
            ZStack {
                if let image = reader.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                        .padding(16)
                        .accessibilityLabel(reader.index.map { "Page \($0 + 1)" } ?? "Page")
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                reader.turn(location.x < geometry.size.width / 2 ? -1 : 1)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button { reader.turn(-1) } label: { Image(systemName: "chevron.left") }
                .disabled((reader.index ?? 0) == 0)
                .help("Previous page")
            Text(counter)
                .monospacedDigit()
                .frame(minWidth: 96)
            Button { reader.turn(1) } label: { Image(systemName: "chevron.right") }
                .disabled((reader.index ?? reader.pages.count) >= reader.pages.count - 1)
                .help("Next page")
            if !reader.isComplete {
                ProgressView()
                    .controlSize(.small)
                    .help("Finding pages")
            } else if reader.stopReason != nil {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .help("Some pages couldn't be read")
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var counter: String {
        guard let index = reader.index else { return reader.isComplete ? "No pages" : "Loading pages" }
        return "Page \((index + 1).formatted()) of \(reader.pages.count.formatted())"
    }
}
