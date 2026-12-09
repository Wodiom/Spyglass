import AppKit
import SwiftUI
import SpyglassKit

/// `.env` files: one row per variable with its value hidden until clicked,
/// so a preview on a shared screen doesn't give away secrets. Comments
/// stay in place, dimmed.
@MainActor
struct EnvRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let file = try await Task.detached(priority: .userInitiated) {
            try EnvFile.read(at: url)
        }.value
        guard !file.lines.isEmpty else { throw RenderError.unsupported("empty .env file") }
        return NSHostingView(rootView: EnvFileView(file: file, fontSize: settings.codeFontSize))
    }
}

private struct EnvFileView: View {
    let file: EnvFile
    let fontSize: Double
    @State private var revealAll = false
    @State private var revealed: Set<Int> = []

    private var count: Int { file.variables.count }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(count.formatted()) \(count == 1 ? "variable" : "variables")")
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Reveal all", isOn: $revealAll)
                    .toggleStyle(.checkbox)
                    .onChange(of: revealAll) { _, on in if on { revealed = [] } }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(file.lines.enumerated()), id: \.offset) { index, line in
                        row(index: index, line: line)
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var mono: Font { .system(size: fontSize, design: .monospaced) }

    @ViewBuilder
    private func row(index: Int, line: EnvFile.Line) -> some View {
        switch line {
        case .blank:
            Color.clear.frame(height: fontSize * 0.8)
        case .comment(let text):
            Text("# " + text)
                .font(mono)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
        case .variable(let variable):
            EnvRow(key: variable.key, value: variable.value, comment: variable.comment, isExported: variable.isExported,
                   isRevealed: revealAll || revealed.contains(index), font: mono,
                   toggle: { toggle(index) })
        case .invalid(_, let text):
            EnvRow(key: nil, value: text, comment: nil, isExported: false,
                   isRevealed: revealAll || revealed.contains(index), font: mono,
                   toggle: { toggle(index) })
        }
    }

    private func toggle(_ index: Int) {
        if revealAll {
            // Hiding one row while everything is shown: show the others
            // individually instead.
            revealAll = false
            revealed = Set(file.lines.indices).subtracting([index])
            return
        }
        if revealed.contains(index) { revealed.remove(index) } else { revealed.insert(index) }
    }
}

private struct EnvRow: View {
    /// Nil for a line that isn't `KEY=value`.
    let key: String?
    let value: String
    let comment: String?
    let isExported: Bool
    let isRevealed: Bool
    let font: Font
    let toggle: () -> Void
    @State private var hovering = false

    /// The same length for every value, so the mask doesn't give away how
    /// long a secret is.
    private static let mask = String(repeating: "•", count: 10)

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Group {
                if let key {
                    Text(key).fontWeight(.medium)
                        .help(isExported ? "Exported" : "")
                } else {
                    Text("Not a variable").italic().foregroundStyle(.secondary)
                }
            }
            .font(font)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: 220, alignment: .leading)
            .textSelection(.enabled)

            valueView
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: copy) {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(key == nil ? "Copy line" : "Copy value")
            .opacity(value.isEmpty ? 0 : 1)
            .disabled(value.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(hovering ? Color.primary.opacity(0.04) : .clear)
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var valueView: some View {
        if value.isEmpty, key != nil {
            Text("Empty").font(font).foregroundStyle(.tertiary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if isRevealed {
                        Text(value).textSelection(.enabled)
                    } else {
                        Text(Self.mask).foregroundStyle(.secondary)
                    }
                }
                .font(font)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggle)
                .help(isRevealed ? "Click to hide" : "Click to reveal")
                if let comment, !comment.isEmpty {
                    Text("# " + comment).font(font).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}
