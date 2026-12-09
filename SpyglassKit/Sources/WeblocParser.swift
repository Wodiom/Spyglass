import Foundation

/// Reads the destination URL out of a link file: a `.webloc` bookmark, its
/// `.inetloc` and `.fileloc` siblings, or a Windows `.url` Internet Shortcut.
///
/// A `.webloc` is a property list holding a single `URL` key. Finder writes it
/// as a binary plist; hand-written ones are usually XML. Both decode through
/// `PropertyListSerialization`. `.inetloc` (older Finder links, often `ftp:`
/// or `mailto:`) and `.fileloc` (a `file://` URL) use the same layout.
///
/// These matter because Google's own client is not the only way to mount Drive.
/// Mountain Duck, CloudMounter and ExpanDrive hand you a `.webloc` per document
/// instead of a `.gdoc` stub, so the same document arrives in a different
/// wrapper with the doc id buried in a URL rather than in JSON.
public enum WeblocParser {

    /// Every extension this parser reads, lowercased.
    public static let fileExtensions: Set<String> = ["webloc", "inetloc", "fileloc", "url"]

    /// The URL a link file points at, picking the format from its extension.
    /// `.url` is an INI file; everything else is a plist.
    public static func url(from data: Data, fileExtension: String) -> URL? {
        if fileExtension.lowercased() == "url" {
            return url(fromInternetShortcut: data)
        }
        return url(from: data)
    }

    /// The URL a `.webloc` points at, or nil if the data isn't a plist with a
    /// usable `URL` string.
    public static func url(from data: Data) -> URL? {
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
            let dict = plist as? [String: Any],
            let string = dict["URL"] as? String,
            !string.isEmpty
        else { return nil }
        return URL(string: string)
    }

    /// The `URL=` value from the `[InternetShortcut]` section of a Windows
    /// `.url` file:
    ///
    ///     [InternetShortcut]
    ///     URL=https://example.com/
    ///     IconIndex=0
    ///
    /// Windows writes these in the ANSI code page with CRLF endings, but
    /// UTF-8 and UTF-16 copies with a BOM turn up too. Keys and section names
    /// are case-insensitive, as they are for any INI file.
    public static func url(fromInternetShortcut data: Data) -> URL? {
        guard let text = decodeText(data) else { return nil }

        var inShortcutSection = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inShortcutSection = line.lowercased() == "[internetshortcut]"
                continue
            }
            guard inShortcutSection, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard key.caseInsensitiveCompare("URL") == .orderedSame else { continue }

            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            return URL(string: value)
        }
        return nil
    }

    /// Decodes INI text by its BOM, then as UTF-8, then as Windows-1252, which
    /// accepts any byte sequence. A UTF-16 file without a BOM still gives
    /// itself away with a NUL in every other byte of its ASCII content.
    private static func decodeText(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if bytes.count >= 2 && bytes[0] != 0 && bytes[1] == 0 {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2 && bytes[0] == 0 && bytes[1] != 0 {
            return String(data: data, encoding: .utf16BigEndian)
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
    }
}
