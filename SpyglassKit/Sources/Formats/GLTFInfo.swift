import Foundation

/// What a glTF 2.0 model holds, read from its JSON alone: counts for a
/// one-line summary, the extensions it needs and the files it points to.
/// Reads both `.gltf` (JSON) and `.glb` (the binary container, whose JSON
/// chunk comes first); mesh and image data are never loaded.
public struct GLTFInfo: Equatable, Sendable {
    /// `asset.version`, such as "2.0".
    public var version: String
    /// `asset.generator`: the tool that wrote the file.
    public var generator: String?
    /// A GLB container rather than a JSON file.
    public var isBinary: Bool
    public var meshCount: Int
    /// Triangles over every mesh primitive, each mesh counted once however
    /// many nodes draw it. Points and lines add none.
    public var triangleCount: Int
    /// Vertices in the meshes' `POSITION` data, each accessor counted once
    /// even when several primitives share it.
    public var vertexCount: Int
    public var materialCount: Int
    public var textureCount: Int
    public var animationCount: Int
    public var extensionsUsed: [String]
    public var extensionsRequired: [String]
    /// Buffer and image URIs that point outside the file, as written, each
    /// once. Embedded `data:` URIs are left out.
    public var externalURIs: [String]
}

public enum GLTFError: Error, Equatable, CustomStringConvertible {
    case unreadable
    /// Neither a GLB container nor glTF JSON.
    case notGLTF(String)
    /// A glTF version this can't read, such as "1.0".
    case unsupportedVersion(String)
    /// A GLB container that is cut short or out of order.
    case malformed(String)
    /// The JSON is over the size limit.
    case tooLarge

    public var description: String {
        switch self {
        case .unreadable: return "the file can't be read"
        case .notGLTF(let why), .malformed(let why): return why
        case .unsupportedVersion(let version): return "glTF \(version) isn't supported"
        case .tooLarge: return "the model's JSON is too large"
        }
    }
}

extension GLTFInfo {

    /// JSON past this size is refused; `.gltf` files that embed their
    /// buffers as base64 get this large.
    public static let defaultMaxJSONSize = 100_000_000

    /// Reads the model at `url`. For a GLB only the header and the JSON
    /// chunk are read, however large its binary chunk is.
    public static func read(at url: URL, maxJSONSize: Int = defaultMaxJSONSize) throws -> GLTFInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw GLTFError.unreadable }
        defer { try? handle.close() }
        do {
            let start = try handle.read(upToCount: glbPrefixLength) ?? Data()
            if start.starts(with: glbMagic) {
                let length = try jsonChunkLength(start)
                guard length <= maxJSONSize else { throw GLTFError.tooLarge }
                let json = try handle.read(upToCount: length) ?? Data()
                guard json.count == length else { throw GLTFError.malformed("the JSON chunk is cut short") }
                return try parseJSON(json, isBinary: true)
            }
            guard start.count <= maxJSONSize else { throw GLTFError.tooLarge }
            let data = start + (try handle.read(upToCount: maxJSONSize + 1 - start.count) ?? Data())
            guard data.count <= maxJSONSize else { throw GLTFError.tooLarge }
            return try parseJSON(data, isBinary: false)
        } catch let error as GLTFError {
            throw error
        } catch {
            throw GLTFError.unreadable
        }
    }

    /// Parses a whole `.gltf` or `.glb` file.
    public static func parse(_ data: Data) throws -> GLTFInfo {
        guard data.starts(with: glbMagic) else { return try parseJSON(data, isBinary: false) }
        let length = try jsonChunkLength(data.prefix(glbPrefixLength))
        guard data.count - glbPrefixLength >= length else { throw GLTFError.malformed("the JSON chunk is cut short") }
        let start = data.startIndex + glbPrefixLength
        return try parseJSON(data[start..<start + length], isBinary: true)
    }

    /// The file a relative `uri` from a model in `folder` points to. nil for
    /// embedded data and for URIs with a scheme, such as web addresses.
    /// The query and fragment are dropped and percent escapes decoded, the
    /// way a browser resolves the URI against the model's own URL.
    public static func fileURL(for uri: String, relativeTo folder: URL) -> URL? {
        let reference = uri.prefix { $0 != "?" && $0 != "#" }
        guard !reference.isEmpty, !hasScheme(reference) else { return nil }
        let path = reference.removingPercentEncoding ?? String(reference)
        return folder.appending(path: path, directoryHint: .notDirectory).standardizedFileURL
    }

    /// "1 mesh · 12 triangles · 24 vertices · 1 material · 1 texture · Made
    /// with Blender". Counts of zero are left out.
    public var summary: String {
        var parts = [meshCount == 0 ? "No meshes" : Self.count(meshCount, "mesh", "meshes")]
        if triangleCount > 0 { parts.append(Self.count(triangleCount, "triangle", "triangles")) }
        if vertexCount > 0 { parts.append(Self.count(vertexCount, "vertex", "vertices")) }
        if materialCount > 0 { parts.append(Self.count(materialCount, "material", "materials")) }
        if textureCount > 0 { parts.append(Self.count(textureCount, "texture", "textures")) }
        if animationCount > 0 { parts.append(Self.count(animationCount, "animation", "animations")) }
        if let generator { parts.append("Made with \(generator)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - GLB container

    /// "glTF", then the version and total length; each chunk starts with
    /// its length and type.
    private static let glbMagic: [UInt8] = [0x67, 0x6C, 0x54, 0x46]
    private static let jsonChunkType: UInt32 = 0x4E4F_534A
    /// The header plus the first chunk's length and type.
    private static let glbPrefixLength = 20

    /// The JSON chunk's length, from the first 20 bytes of a GLB.
    private static func jsonChunkLength(_ prefix: Data) throws -> Int {
        guard prefix.count >= 12 else { throw GLTFError.malformed("the GLB header is cut short") }
        let version = prefix.littleEndianUInt32(at: 4)
        // Version 1 is glTF 1.0's container, laid out differently.
        guard version == 2 else { throw GLTFError.unsupportedVersion("\(version).0") }
        guard prefix.count >= glbPrefixLength else { throw GLTFError.malformed("the GLB has no chunks") }
        guard prefix.littleEndianUInt32(at: 16) == jsonChunkType else {
            throw GLTFError.malformed("the GLB doesn't start with a JSON chunk")
        }
        return Int(prefix.littleEndianUInt32(at: 12))
    }

    // MARK: - JSON

    private static func parseJSON(_ data: Data, isBinary: Bool) throws -> GLTFInfo {
        let text = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        guard let root = (try? JSONSerialization.jsonObject(with: text)) as? [String: Any] else {
            throw GLTFError.notGLTF("the file isn't a JSON object")
        }
        guard let asset = root["asset"] as? [String: Any], let version = asset["version"] as? String else {
            throw GLTFError.notGLTF("the JSON has no glTF asset version")
        }
        if let major = Int(version.prefix { $0 != "." }), major < 2 {
            throw GLTFError.unsupportedVersion(version)
        }

        let accessors = root["accessors"] as? [Any] ?? []
        func elementCount(_ accessor: Any?) -> Int? {
            guard let index = accessor as? Int, accessors.indices.contains(index),
                  let fields = accessors[index] as? [String: Any],
                  let count = fields["count"] as? Int, count >= 0
            else { return nil }
            return count
        }

        let meshes = root["meshes"] as? [Any] ?? []
        var triangles = 0
        var positions = Set<Int>()
        for case let mesh as [String: Any] in meshes {
            for case let primitive as [String: Any] in mesh["primitives"] as? [Any] ?? [] {
                let position = (primitive["attributes"] as? [String: Any])?["POSITION"]
                if let index = position as? Int, elementCount(index) != nil { positions.insert(index) }
                // Indexed primitives draw their indices; the rest draw every vertex.
                let drawn = primitive["indices"] != nil ? elementCount(primitive["indices"]) : elementCount(position)
                triangles = triangles.addingClamped(triangleCount(drawing: drawn ?? 0, mode: primitive["mode"] as? Int ?? 4))
            }
        }
        let vertices = positions.reduce(0) { $0.addingClamped(elementCount($1) ?? 0) }

        let generator = (asset["generator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return GLTFInfo(version: version,
                        generator: generator?.isEmpty == false ? generator : nil,
                        isBinary: isBinary,
                        meshCount: meshes.count,
                        triangleCount: triangles,
                        vertexCount: vertices,
                        materialCount: (root["materials"] as? [Any])?.count ?? 0,
                        textureCount: (root["textures"] as? [Any])?.count ?? 0,
                        animationCount: (root["animations"] as? [Any])?.count ?? 0,
                        extensionsUsed: strings(root["extensionsUsed"]),
                        extensionsRequired: strings(root["extensionsRequired"]),
                        externalURIs: externalURIs(root))
    }

    /// Triangles drawn from `count` vertices or indices: modes 4, 5 and 6 are
    /// triangle lists, strips and fans; the others draw points and lines.
    private static func triangleCount(drawing count: Int, mode: Int) -> Int {
        switch mode {
        case 4: return count / 3
        case 5, 6: return max(count - 2, 0)
        default: return 0
        }
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }

    private static func externalURIs(_ root: [String: Any]) -> [String] {
        var uris: [String] = []
        var seen = Set<String>()
        for key in ["buffers", "images"] {
            for case let item as [String: Any] in root[key] as? [Any] ?? [] {
                guard let uri = item["uri"] as? String, !uri.isEmpty,
                      uri.prefix(5).lowercased() != "data:", seen.insert(uri).inserted
                else { continue }
                uris.append(uri)
            }
        }
        return uris
    }

    /// RFC 3986: a letter, then letters, digits, "+", "-" or ".", then ":".
    private static func hasScheme(_ reference: Substring) -> Bool {
        guard let colon = reference.firstIndex(of: ":"), let first = reference.first,
              first.isASCII, first.isLetter
        else { return false }
        return reference[..<colon].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
    }

    private static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }
}

private extension Data {
    func littleEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return self[start..<start + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }
}

private extension Int {
    func addingClamped(_ other: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
