import Foundation
import UniformTypeIdentifiers

/// A TextBundle (textbundle.org): a folder package holding one text
/// document, `text.*`, the images it references under `assets/`, and
/// `info.json`, whose optional `type` is the text's UTI (Markdown when
/// absent).
public enum TextBundle {

    /// `info.json` is read only when it's at most this long.
    static let infoLimit = 64 * 1024

    /// The bundle's text document; nil when it has none.
    public static func textFile(in bundle: URL) -> URL? {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: bundle, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        let files = entries
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
            .map(\.lastPathComponent)
        let type = declaredType(in: bundle.appendingPathComponent("info.json"))
        return textFileName(among: files, type: type).map { bundle.appendingPathComponent($0) }
    }

    /// Which of `names` holds the text: a `text.*` file whose extension is
    /// that of `type`, else one Spyglass previews as Markdown, else any.
    static func textFileName(among names: [String], type: String?) -> String? {
        let candidates = names.filter { $0.count > 5 && $0.lowercased().hasPrefix("text.") }.sorted()
        func fileExtension(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
        if let type = type.flatMap({ UTType($0) }),
           let match = candidates.first(where: { UTType(filenameExtension: fileExtension($0)) == type }) {
            return match
        }
        return candidates.first { PreviewKind.byExtension[fileExtension($0)] == .markdown } ?? candidates.first
    }

    /// The `type` that `info.json` names, if any.
    static func declaredType(in info: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: info) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: infoLimit + 1), data.count <= infoLimit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["type"] as? String
    }
}
