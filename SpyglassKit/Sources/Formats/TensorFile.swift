import Foundation

/// What a machine-learning tensor file holds, read from its header alone:
/// safetensors, GGUF, NumPy `.npy` and `.npz`. The tensor data itself is
/// never read, so multi-gigabyte models open as fast as tiny ones.
public struct TensorFile: Sendable {
    public struct Tensor: Equatable, Sendable {
        public var name: String
        /// In the format's own vocabulary: "F16", "Q4_K", "float32".
        public var dtype: String
        /// nil when the header couldn't be read (a damaged `.npz` member).
        public var shape: [UInt64]?
        /// Bytes the data takes on disk, when known.
        public var byteCount: UInt64?

        public init(name: String, dtype: String, shape: [UInt64]?, byteCount: UInt64?) {
            self.name = name
            self.dtype = dtype
            self.shape = shape
            self.byteCount = byteCount
        }

        public var parameterCount: UInt64? { shape.flatMap(TensorFile.product) }
    }

    public struct Entry: Equatable, Sendable {
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public var format: TensorFormat
    /// "safetensors", "GGUF v3", "NumPy 1.0".
    public var formatName: String
    /// Labeled facts worth seeing first, such as a GGUF model's architecture.
    public var highlights: [Entry]
    /// Every metadata key and value, in file order.
    public var metadata: [Entry]
    public var tensors: [Tensor]
    /// How many tensors the file says it has; more than `tensors.count`
    /// when the listing stopped at a limit.
    public var declaredTensorCount: UInt64
    /// What couldn't be read, for a banner.
    public var notes: [String]

    /// Above any real header (the largest models' run to a few megabytes),
    /// small enough to read in one go.
    static let maxSafetensorsHeader: UInt64 = 100 << 20
    static let maxTensors = 200_000
    static let maxArchiveMembers = 10_000

    /// Reads the file's header. `format` comes from the extension; the
    /// leading bytes win when they clearly name another tensor format.
    public static func read(at url: URL, format: TensorFormat) throws -> TensorFile {
        let file = try FileBytes(url: url)
        let head = try file.read(at: 0, count: 8)
        let sniffed: TensorFormat?
        if head.starts(with: GGUF.magic) {
            sniffed = .gguf
        } else if head.starts(with: NumPyHeader.magic) {
            sniffed = .npy
        } else if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            sniffed = .npz
        } else {
            sniffed = nil
        }
        switch sniffed ?? format {
        case .safetensors: return try readSafetensors(file)
        case .gguf: return try GGUF.read(file)
        case .npy: return try readNumPy(file)
        case .npz: return try readNPZ(url)
        }
    }

    // MARK: - Totals

    /// Elements across every tensor whose shape is known.
    public var totalParameters: UInt64 {
        tensors.reduce(0) { $0 &+ ($1.parameterCount ?? 0) }
    }

    /// Bytes across every tensor whose size is known.
    public var totalBytes: UInt64 {
        tensors.reduce(0) { $0 &+ ($1.byteCount ?? 0) }
    }

    /// Each dtype's share of the bytes, largest first. Falls back to
    /// parameter counts when no sizes are known.
    public var dtypeShares: [(dtype: String, fraction: Double)] {
        let useBytes = tensors.contains { $0.byteCount != nil }
        var totals: [String: Double] = [:]
        for tensor in tensors {
            guard let amount = useBytes ? tensor.byteCount : tensor.parameterCount else { continue }
            totals[tensor.dtype, default: 0] += Double(amount)
        }
        let sum = totals.values.reduce(0, +)
        guard sum > 0 else { return [] }
        return totals.map { ($0.key, $0.value / sum) }
            .sorted { $0.fraction != $1.fraction ? $0.fraction > $1.fraction : $0.dtype < $1.dtype }
    }

    /// Product of the dimensions; 1 for a scalar, nil on overflow.
    static func product(_ shape: [UInt64]) -> UInt64? {
        var result: UInt64 = 1
        for dim in shape {
            let (next, overflow) = result.multipliedReportingOverflow(by: dim)
            if overflow { return nil }
            result = next
        }
        return result
    }

    // MARK: - safetensors

    /// An 8-byte little-endian length, then that many bytes of JSON mapping
    /// tensor names to dtype, shape and data offsets, plus `__metadata__`.
    static func readSafetensors(_ file: FileBytes) throws -> TensorFile {
        guard file.size >= 8 else { throw ArchiveError.truncated("The safetensors header is cut short") }
        let lengthBytes = try file.readExactly(at: 0, count: 8, "safetensors header")
        let length = lengthBytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
        guard length >= 2, length <= maxSafetensorsHeader else {
            throw ArchiveError.corrupt("The safetensors header length is impossible")
        }
        guard length <= file.size - 8 else { throw ArchiveError.truncated("The file ends inside the safetensors header") }
        let json = try file.readExactly(at: 8, count: Int(length), "safetensors header")
        guard json.first == UInt8(ascii: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(json)),
              let root = object as? [String: Any] else {
            throw ArchiveError.corrupt("The safetensors header isn't a JSON object")
        }

        var metadata: [Entry] = []
        if let raw = root["__metadata__"] as? [String: Any] {
            metadata = raw.map { Entry(key: $0.key, value: ($0.value as? String) ?? "\($0.value)") }
                .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        }

        let dataSize = file.size - 8 - length
        var located: [(start: UInt64, tensor: Tensor)] = []
        var pastEnd = false
        for (name, value) in root where name != "__metadata__" {
            guard let info = value as? [String: Any],
                  let dtype = info["dtype"] as? String,
                  let rawShape = info["shape"] as? [Any],
                  let shape = unsignedArray(rawShape),
                  let offsets = (info["data_offsets"] as? [Any]).flatMap(unsignedArray), offsets.count == 2,
                  offsets[0] <= offsets[1] else {
                throw ArchiveError.corrupt("Tensor \(name) has a malformed entry")
            }
            if offsets[1] > dataSize { pastEnd = true }
            located.append((offsets[0], Tensor(name: name, dtype: dtype, shape: shape,
                                               byteCount: offsets[1] - offsets[0])))
        }
        // JSON objects have no order; the data's order is the file's own.
        located.sort { $0.start != $1.start ? $0.start < $1.start : $0.tensor.name < $1.tensor.name }
        var notes: [String] = []
        if pastEnd { notes.append("The file is shorter than its tensors need; it may be an unfinished download") }
        let declared = UInt64(located.count)
        if located.count > maxTensors {
            located.removeLast(located.count - maxTensors)
            notes.append("Only the first \(maxTensors.formatted()) tensors are listed")
        }
        return TensorFile(format: .safetensors, formatName: "safetensors", highlights: [], metadata: metadata,
                          tensors: located.map(\.tensor), declaredTensorCount: declared, notes: notes)
    }

    /// Non-negative JSON integers; nil when any item is something else.
    private static func unsignedArray(_ values: [Any]) -> [UInt64]? {
        var result: [UInt64] = []
        result.reserveCapacity(values.count)
        for value in values {
            // JSONSerialization makes Bools NSNumbers too.
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), number.int64Value >= 0 else { return nil }
            result.append(number.uint64Value)
        }
        return result
    }

    // MARK: - NumPy

    static func readNumPy(_ file: FileBytes) throws -> TensorFile {
        let prefix = try file.read(at: 0, count: 12)
        let end = try NumPyHeader.headerEnd(prefix)
        let header = try NumPyHeader(try file.readExactly(at: 0, count: end, "NumPy header"))
        let tensor = Tensor(name: "array", dtype: header.dtype.name, shape: header.shape, byteCount: header.dataSize)
        var notes: [String] = []
        if let size = header.dataSize, UInt64(header.dataOffset) + size > file.size {
            notes.append("The file is shorter than its array needs; it may be cut short")
        }
        return TensorFile(format: .npy, formatName: "NumPy \(header.majorVersion).\(header.minorVersion)",
                          highlights: numPyHighlights(header), metadata: [], tensors: [tensor],
                          declaredTensorCount: 1, notes: notes)
    }

    private static func numPyHighlights(_ header: NumPyHeader) -> [Entry] {
        var rows = [
            Entry(key: "Data type", value: header.dtype.name),
            Entry(key: "Shape", value: shapeText(header.shape)),
            Entry(key: "Memory order", value: header.fortranOrder ? "Column-major (Fortran)" : "Row-major (C)"),
        ]
        if header.dtype.itemSize == nil {
            rows.append(Entry(key: "Note", value: "Python objects, stored with pickle"))
        }
        return rows
    }

    /// "(3, 4)", "()" for a scalar, "(5,)" for one dimension, as NumPy writes them.
    public static func shapeText(_ shape: [UInt64]) -> String {
        shape.count == 1 ? "(\(shape[0]),)" : "(" + shape.map(String.init).joined(separator: ", ") + ")"
    }

    /// A ZIP of `.npy` members, as `numpy.savez` writes. Only each member's
    /// header is inflated.
    static func readNPZ(_ url: URL) throws -> TensorFile {
        let zip = try ZipReader(url: url, maxEntries: maxArchiveMembers)
        var tensors: [Tensor] = []
        var compressed = false
        var unreadable = 0
        for entry in zip.entries where !entry.isDirectory {
            if entry.method == 8 { compressed = true }
            let name = entry.path.hasSuffix(".npy") ? String(entry.path.dropLast(4)) : entry.path
            do {
                var bytes = [UInt8](try zip.prefix(of: entry, length: 4_096))
                let end = try NumPyHeader.headerEnd(bytes)
                if end > bytes.count { bytes = [UInt8](try zip.prefix(of: entry, length: end)) }
                let header = try NumPyHeader(bytes)
                tensors.append(Tensor(name: name, dtype: header.dtype.name, shape: header.shape,
                                      byteCount: header.dataSize))
            } catch {
                unreadable += 1
                tensors.append(Tensor(name: name, dtype: "?", shape: nil, byteCount: nil))
            }
        }
        var notes: [String] = []
        if zip.hitEntryLimit { notes.append("Only the first \(maxArchiveMembers.formatted()) arrays are listed") }
        if let damage = zip.damage { notes.append(damage) }
        if unreadable > 0 {
            notes.append("\(unreadable.formatted()) \(unreadable == 1 ? "member isn't" : "members aren't") a readable NumPy array")
        }
        let declared = max(zip.declaredEntryCount, UInt64(tensors.count))
        return TensorFile(format: .npz, formatName: compressed ? "NumPy archive, compressed" : "NumPy archive",
                          highlights: [], metadata: [], tensors: tensors, declaredTensorCount: declared, notes: notes)
    }
}
