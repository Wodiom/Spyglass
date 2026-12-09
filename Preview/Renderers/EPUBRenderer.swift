import AppKit
import SwiftUI
import SpyglassKit

/// `.epub`, zipped or as a book folder: the cover beside the title,
/// authors, publication details and blurb, then the table of contents.
@MainActor
struct EPUBRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let (book, size) = try await Task.detached(priority: .userInitiated) {
            (try EPUBBook.read(at: url), Self.size(of: url))
        }.value
        let cover = book.cover.flatMap { NSImage(data: $0) }.flatMap { $0.isValid ? $0 : nil }
        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        return NSHostingView(rootView: EPUBBookView(book: book, cover: cover,
                                                    fallbackTitle: fallbackTitle, size: size))
    }

    /// Bytes on disk; for a book folder, the sum of its files. Nil when a
    /// folder is too big to add up quickly.
    nonisolated static func size(of url: URL) -> UInt64? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .isRegularFileKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        guard values.isDirectory == true else { return values.fileSize.map(UInt64.init) }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else {
            return nil
        }
        var total: UInt64 = 0
        var count = 0
        for case let file as URL in walker {
            count += 1
            guard count <= 10_000 else { return nil }
            guard let item = try? file.resourceValues(forKeys: keys), item.isRegularFile == true else { continue }
            total += UInt64(item.fileSize ?? 0)
        }
        return total
    }
}

private struct EPUBBookView: View {
    let book: EPUBBook
    let cover: NSImage?
    let fallbackTitle: String
    let size: UInt64?

    /// Narrower than this, the cover goes above the text.
    private static let sideBySideWidth: CGFloat = 560

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header(narrow: geometry.size.width < Self.sideBySideWidth)
                    if let description = book.description {
                        Text(description)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !book.toc.isEmpty {
                        contents
                    }
                    footer
                }
                .padding(24)
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func header(narrow: Bool) -> some View {
        if narrow {
            VStack(alignment: .leading, spacing: 18) {
                if let cover { coverView(cover, maxWidth: 180) }
                details
            }
        } else {
            HStack(alignment: .top, spacing: 24) {
                if let cover { coverView(cover, maxWidth: 220) }
                details
            }
        }
    }

    private func coverView(_ image: NSImage, maxWidth: CGFloat) -> some View {
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 2.0 / 3.0
        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: maxWidth, maxHeight: maxWidth * 1.6)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            .accessibilityLabel("Cover")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(book.title ?? fallbackTitle)
                .font(.title.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !book.creators.isEmpty {
                Text(authors)
                    .font(.title3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let publication {
                Text(publication)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let protection = book.protection {
                Label("Protected (\(protection))", systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            let facts = self.facts
            if !facts.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(facts, id: \.label) { fact in
                        GridRow {
                            Text(fact.label)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Text(fact.value)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Mara Ellison, illustrated by Tomas Varga" style, authors first.
    private var authors: String {
        let byRole = book.creators.map { creator -> (name: String, role: String?) in
            (creator.name, creator.role.flatMap(Self.roleName))
        }
        let primary = byRole.filter { $0.role == nil }.map(\.name)
        let others = byRole.filter { $0.role != nil }.map { "\($0.name) (\($0.role!))" }
        return (primary + others).joined(separator: ", ")
    }

    /// Plain authors (`aut`, `cre`) get no annotation; known MARC relator
    /// codes get their name; anything else is shown as written.
    private static func roleName(_ code: String) -> String? {
        switch code {
        case "aut", "cre": return nil
        case "ill": return "Illustrator"
        case "trl": return "Translator"
        case "edt": return "Editor"
        case "nrt": return "Narrator"
        case "ctb": return "Contributor"
        case "aui": return "Introduction"
        case "aft": return "Afterword"
        case "pht": return "Photographer"
        case "art": return "Artist"
        case "cov": return "Cover designer"
        case "bkd": return "Book designer"
        case "bkp": return "Book producer"
        case "com": return "Compiler"
        case "adp": return "Adapter"
        case "ann": return "Annotator"
        case "pbl": return "Publisher"
        default: return code
        }
    }

    /// Publisher · date · language.
    private var publication: String? {
        let languages = book.languages.map { code in
            Locale.current.localizedString(forIdentifier: code) ?? code
        }
        let parts = [book.publisher, book.date.map(Self.formatDate),
                     languages.isEmpty ? nil : languages.joined(separator: ", ")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "2024-03-15" reads as a date; a bare year, or anything that isn't
    /// ISO 8601, is shown as written.
    private static func formatDate(_ text: String) -> String {
        let day = String(text.prefix(10))
        guard day.count == 10, let date = try? Date(day + "T12:00:00Z", strategy: .iso8601) else { return text }
        var style = Date.FormatStyle(date: .long, time: .omitted)
        style.timeZone = TimeZone(identifier: "UTC") ?? .current
        return date.formatted(style)
    }

    private struct Fact {
        var label: String
        var value: String
    }

    private var facts: [Fact] {
        var facts: [Fact] = []
        if let isbn = book.isbn { facts.append(Fact(label: "ISBN", value: isbn)) }
        if !book.subjects.isEmpty {
            facts.append(Fact(label: book.subjects.count == 1 ? "Subject" : "Subjects",
                              value: book.subjects.joined(separator: ", ")))
        }
        // Skip the identifier when it is just the ISBN again.
        if let identifier = book.identifier, book.isbn.map({ !identifier.contains($0) }) ?? true {
            facts.append(Fact(label: "Identifier", value: identifier))
        }
        return facts
    }

    // MARK: - Contents

    private struct Line: Identifiable {
        var id: Int
        var title: String
        var depth: Int
        var isHeading: Bool
    }

    private var lines: [Line] {
        var lines: [Line] = []
        func walk(_ entries: [EPUBBook.TOCEntry], depth: Int) {
            for entry in entries {
                lines.append(Line(id: lines.count, title: entry.title, depth: depth,
                                  isHeading: depth == 0 && !entry.children.isEmpty))
                walk(entry.children, depth: depth + 1)
            }
        }
        walk(book.toc, depth: 0)
        return lines
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Contents").font(.headline)
            if book.tocTruncated {
                Text("Showing the first \(EPUBBook.maxTOCEntries.formatted()) entries")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            GroupBox {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(lines) { line in
                        Text(line.title)
                            .fontWeight(line.isHeading ? .semibold : .regular)
                            .foregroundStyle(line.depth > 1 ? .secondary : .primary)
                            .padding(.leading, CGFloat(min(line.depth, 6)) * 18)
                            .padding(.top, line.isHeading && line.id > 0 ? 6 : 0)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        let sections = book.spineCount
        let parts = [
            book.version.map { "EPUB \($0)" } ?? "EPUB",
            sections > 0 ? "\(sections.formatted()) \(sections == 1 ? "section" : "sections")" : nil,
            size.map(byteCountText),
        ].compactMap { $0 }
        return Text(parts.joined(separator: " · "))
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }
}
