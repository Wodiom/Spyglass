import AppKit
import Combine
import SwiftUI
import SpyglassKit

/// `.log`: the end of the file, opened at the bottom, with each entry's
/// level colored and its timestamp dimmed. A bar on top filters by level
/// and hides timestamps; ⌘F searches.
@MainActor
struct LogRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let fontSize = settings.codeFontSize
        let (log, initial) = try await Task.detached(priority: .userInitiated) { () -> (LogText, AttributedBox) in
            let log = try LogText.read(at: url)
            let options = LogStyler.Options(filter: .all, hideTimestamps: false, fontSize: fontSize)
            return (log, AttributedBox(LogStyler.attributed(log, options: options)))
        }.value
        let view = LogView(log: log, initial: initial.value, fontSize: fontSize)
        return FallbackViews.withNote(view, note: Self.note(for: log))
    }

    nonisolated static func note(for log: LogText) -> String? {
        guard log.omittedBytes > 0 else { return nil }
        let shown = log.fileSize - log.omittedBytes
        return "Showing the last \(PreviewNote.size(shown)) of \(PreviewNote.size(log.fileSize))"
    }
}

/// NSAttributedString isn't Sendable, but a finished one is never mutated,
/// so it can cross from the parsing task to the main actor.
struct AttributedBox: @unchecked Sendable {
    let value: NSAttributedString
    init(_ value: NSAttributedString) { self.value = value }
}

enum LogFilter: Hashable {
    case all, warningsAndErrors, errors

    func includes(_ level: LogText.Level?) -> Bool {
        switch self {
        case .all: return true
        case .warningsAndErrors: return level.map { $0 >= .warning } ?? false
        case .errors: return level == .error
        }
    }
}

/// Builds the styled text for a filter. Pure and thread-safe, so the first
/// build runs off the main thread.
enum LogStyler {
    struct Options: Sendable {
        var filter: LogFilter
        var hideTimestamps: Bool
        var fontSize: Double
    }

    static func color(for level: LogText.Level) -> NSColor {
        switch level {
        case .error: return .systemRed
        case .warning: return .systemOrange
        case .info: return .systemBlue
        case .debug: return .secondaryLabelColor
        case .trace: return .tertiaryLabelColor
        }
    }

    static func attributed(_ log: LogText, options: Options) -> NSAttributedString {
        let source = log.text as NSString
        let font = NSFont.monospacedSystemFont(ofSize: options.fontSize, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: options.fontSize, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        // Wrapped lines indent a little, so entries stay easy to tell apart.
        paragraph.headIndent = options.fontSize
        let base: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]

        let wholeFile = options.filter == .all && !options.hideTimestamps
        let output = NSMutableString(capacity: wholeFile ? source.length : source.length / 2)
        // Styling ranges in output coordinates, applied once the text is in.
        var styles: [(NSRange, [NSAttributedString.Key: Any])] = []
        let errorBackground = NSColor.systemRed.withAlphaComponent(0.08)

        for entry in log.entries where options.filter.includes(entry.level) {
            let start = output.length
            // Map a range in the source to where it lands in the output,
            // allowing for a removed timestamp before it.
            var shift = start - entry.range.location
            if options.hideTimestamps, let stamp = entry.timestamp {
                output.append(source.substring(with: NSRange(location: entry.range.location,
                                                             length: stamp.location - entry.range.location)))
                let rest = stamp.upperBound
                output.append(source.substring(with: NSRange(location: rest, length: entry.range.upperBound - rest)))
            } else {
                output.append(source.substring(with: entry.range))
                if let stamp = entry.timestamp {
                    styles.append((NSRange(location: stamp.location + shift, length: stamp.length),
                                   [.foregroundColor: NSColor.secondaryLabelColor]))
                }
            }
            let length = output.length - start
            if let level = entry.level {
                if level == .error {
                    styles.append((NSRange(location: start, length: length), [.backgroundColor: errorBackground]))
                }
                if level <= .debug {
                    styles.append((NSRange(location: start, length: length), [.foregroundColor: color(for: level)]))
                }
                if var token = entry.levelRange {
                    if options.hideTimestamps, let stamp = entry.timestamp, stamp.location < token.location {
                        shift -= stamp.length
                    }
                    token.location += shift
                    styles.append((token, [.foregroundColor: color(for: level), .font: bold]))
                }
            }
        }

        let result = NSMutableAttributedString(string: output as String, attributes: base)
        result.beginEditing()
        for (range, attributes) in styles where range.upperBound <= result.length {
            result.addAttributes(attributes, range: range)
        }
        result.endEditing()
        return result
    }
}

/// The filter bar above the text view.
@MainActor
final class LogBarModel: ObservableObject {
    @Published var filter: LogFilter = .all
    @Published var hideTimestamps = false
}

private struct LogBar: View {
    @ObservedObject var model: LogBarModel
    let counts: [LogText.Level: Int]
    let hasTimestamps: Bool

    var body: some View {
        HStack(spacing: 14) {
            Picker("Show", selection: $model.filter) {
                Text("All").tag(LogFilter.all)
                Text("Warnings and errors").tag(LogFilter.warningsAndErrors)
                Text("Errors").tag(LogFilter.errors)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            // Narrow windows drop the quieter levels' counts first.
            ViewThatFits(in: .horizontal) {
                counts(for: LogText.Level.allCases.reversed())
                counts(for: [.error, .warning])
                Color.clear.frame(width: 0, height: 0)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer(minLength: 8)

            if hasTimestamps {
                Toggle("Hide timestamps", isOn: $model.hideTimestamps)
                    .toggleStyle(.checkbox)
                    .fixedSize()
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func counts(for levels: [LogText.Level]) -> some View {
        HStack(spacing: 10) {
            ForEach(levels, id: \.self) { level in
                count(level)
            }
        }
    }

    @ViewBuilder
    private func count(_ level: LogText.Level) -> some View {
        if let n = counts[level], n > 0 {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color(nsColor: LogStyler.color(for: level)))
                    .frame(width: 7, height: 7)
                Text(Self.label(level, n))
            }
            .fixedSize()
        }
    }

    private static func label(_ level: LogText.Level, _ n: Int) -> String {
        let count = n.formatted()
        switch level {
        case .error: return "\(count) \(n == 1 ? "error" : "errors")"
        case .warning: return "\(count) \(n == 1 ? "warning" : "warnings")"
        case .info: return "\(count) info"
        case .debug: return "\(count) debug"
        case .trace: return "\(count) trace"
        }
    }
}

/// Bar plus a read-only text view; rebuilds the text when the bar changes.
@MainActor
final class LogView: NSView {
    private let log: LogText
    private let fontSize: Double
    private let model = LogBarModel()
    private let textView: NSTextView
    private let scrollView: NSScrollView
    private var observers: [AnyCancellable] = []
    private var rebuild: Task<Void, Never>?
    private var scrolledToEnd = false

    init(log: LogText, initial: NSAttributedString, fontSize: Double) {
        self.log = log
        self.fontSize = fontSize
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as! NSTextView
        super.init(frame: .zero)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textStorage?.setAttributedString(initial)
        if initial.length == 0 { show(initial, filter: .all) }

        let bar = NSHostingView(rootView: LogBar(model: model, counts: log.counts,
                                                 hasTimestamps: log.entries.contains { $0.timestamp != nil }))
        let separator = NSBox()
        separator.boxType = .separator
        for view in [bar, separator, scrollView] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: bar.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        observers.append(model.$filter.dropFirst().sink { [weak self] filter in
            self?.restyle(filter: filter, hideTimestamps: self?.model.hideTimestamps ?? false)
        })
        observers.append(model.$hideTimestamps.dropFirst().sink { [weak self] hide in
            self?.restyle(filter: self?.model.filter ?? .all, hideTimestamps: hide)
        })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Logs are read from the end: open at the newest entry.
    override func layout() {
        super.layout()
        guard !scrolledToEnd, window != nil, bounds.height > 0 else { return }
        scrolledToEnd = true
        textView.scrollToEndOfDocument(nil)
    }

    private func restyle(filter: LogFilter, hideTimestamps: Bool) {
        rebuild?.cancel()
        let options = LogStyler.Options(filter: filter, hideTimestamps: hideTimestamps, fontSize: fontSize)
        let log = self.log
        rebuild = Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) {
                AttributedBox(LogStyler.attributed(log, options: options))
            }.value
            guard let self, !Task.isCancelled else { return }
            self.show(box.value, filter: filter)
        }
    }

    private func show(_ text: NSAttributedString, filter: LogFilter) {
        if text.length == 0 {
            let message: String
            switch filter {
            case .all: message = "This log is empty."
            case .warningsAndErrors: message = "No warnings or errors."
            case .errors: message = "No errors."
            }
            textView.textStorage?.setAttributedString(NSAttributedString(string: message, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            return
        }
        textView.textStorage?.setAttributedString(text)
        textView.scrollToEndOfDocument(nil)
    }
}
