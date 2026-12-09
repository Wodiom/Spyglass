import Foundation

enum DERError: Error, Equatable {
    case truncated
    case unsupportedTag
    case unexpected(String)
}

/// One ASN.1 element read from DER (or BER, which some PKCS #12 writers
/// use): its tag byte and the bytes of its value. Only low tag numbers are
/// supported, which covers everything in X.509, PKCS #8, #10 and #12.
struct DERElement {
    let tag: UInt8
    /// The value, without tag and length.
    let value: ArraySlice<UInt8>
    /// Tag, length and value together: what fingerprints and name
    /// comparisons are computed over.
    let encoded: ArraySlice<UInt8>

    static let boolean: UInt8 = 0x01
    static let integer: UInt8 = 0x02
    static let bitString: UInt8 = 0x03
    static let octetString: UInt8 = 0x04
    static let null: UInt8 = 0x05
    static let oid: UInt8 = 0x06
    static let sequence: UInt8 = 0x30
    static let set: UInt8 = 0x31

    var isConstructed: Bool { tag & 0x20 != 0 }

    /// Context-specific tag `[n]`, constructed or not.
    func isContext(_ number: UInt8) -> Bool {
        tag & 0xC0 == 0x80 && tag & 0x1F == number
    }

    /// The elements inside a constructed element.
    func children() throws -> [DERElement] {
        guard isConstructed else { throw DERError.unexpected("primitive element has no children") }
        return try DER.elements(in: value)
    }

    func child(_ index: Int) throws -> DERElement {
        let all = try children()
        guard all.indices.contains(index) else { throw DERError.unexpected("missing element \(index)") }
        return all[index]
    }

    func expect(_ tag: UInt8) throws -> DERElement {
        guard self.tag == tag else {
            throw DERError.unexpected(String(format: "expected tag %02X, found %02X", tag, self.tag))
        }
        return self
    }

    /// An OCTET STRING's bytes. BER may split one into a constructed run of
    /// chunks; those are joined.
    func octets() throws -> ArraySlice<UInt8> {
        if tag == Self.octetString { return value }
        if tag == Self.octetString | 0x20 {
            return ArraySlice(try children().flatMap { Array(try $0.octets()) })
        }
        // An implicitly tagged OCTET STRING, as in PKCS #7 encryptedContent.
        if tag & 0xC0 == 0x80 {
            if isConstructed { return ArraySlice(try children().flatMap { Array(try $0.octets()) }) }
            return value
        }
        throw DERError.unexpected("not an octet string")
    }

    /// A BIT STRING's bytes after the unused-bits count.
    func bits() throws -> (bytes: ArraySlice<UInt8>, unused: Int) {
        guard tag == Self.bitString, let first = value.first else { throw DERError.unexpected("not a bit string") }
        return (value.dropFirst(), Int(first))
    }

    /// Dotted form, "1.2.840.113549.1.1.1".
    func oidString() throws -> String {
        guard tag == Self.oid, !value.isEmpty else { throw DERError.unexpected("not an object identifier") }
        var parts: [UInt64] = []
        var current: UInt64 = 0
        for byte in value {
            guard current < (UInt64.max >> 7) else { throw DERError.unexpected("object identifier too long") }
            current = current << 7 | UInt64(byte & 0x7F)
            if byte & 0x80 == 0 {
                parts.append(current)
                current = 0
            }
        }
        guard let first = parts.first else { throw DERError.truncated }
        let head: [UInt64] = first < 40 ? [0, first] : first < 80 ? [1, first - 40] : [2, first - 80]
        return (head + parts.dropFirst()).map(String.init).joined(separator: ".")
    }

    /// An INTEGER that fits in an Int.
    func intValue() throws -> Int {
        guard tag == Self.integer, !value.isEmpty, value.count <= 8 else { throw DERError.unexpected("not a small integer") }
        var result = Int64(Int8(bitPattern: value.first!))
        for byte in value.dropFirst() { result = result << 8 | Int64(byte) }
        return Int(result)
    }

    /// Significant bits of a non-negative INTEGER, the size of an RSA
    /// modulus or DSA prime.
    func unsignedBitLength() throws -> Int {
        guard tag == Self.integer else { throw DERError.unexpected("not an integer") }
        guard let index = value.firstIndex(where: { $0 != 0 }) else { return 0 }
        let top = value[index]
        return (value.endIndex - index - 1) * 8 + (8 - top.leadingZeroBitCount)
    }

    func boolValue() throws -> Bool {
        guard tag == Self.boolean, value.count == 1 else { throw DERError.unexpected("not a boolean") }
        return value.first! != 0
    }

    /// The text of any ASN.1 string type a certificate name can use.
    func stringValue() -> String? {
        switch tag {
        case 0x0C, 0x12, 0x13, 0x16, 0x1A, 0x1B, 0x19:
            return String(decoding: value, as: UTF8.self)
        case 0x14, 0x15:
            // TeletexString: in practice Latin-1.
            return String(bytes: value, encoding: .isoLatin1)
        case 0x1E:
            return String(bytes: value, encoding: .utf16BigEndian)
        case 0x1C:
            return String(bytes: value, encoding: .utf32BigEndian)
        default:
            return nil
        }
    }
}

enum DER {

    /// The single element that makes up `bytes`. Trailing bytes are
    /// allowed: OpenSSL's TRUSTED CERTIFICATE puts extra data after the
    /// certificate.
    static func parse<C: Collection>(_ bytes: C) throws -> DERElement where C.Element == UInt8 {
        let slice = ArraySlice(bytes)
        var index = slice.startIndex
        return try read(slice, at: &index)
    }

    static func elements(in bytes: ArraySlice<UInt8>) throws -> [DERElement] {
        var index = bytes.startIndex
        var result: [DERElement] = []
        while index < bytes.endIndex {
            result.append(try read(bytes, at: &index))
        }
        return result
    }

    /// Reads one element starting at `index` and moves past it.
    private static func read(_ bytes: ArraySlice<UInt8>, at index: inout Int, depth: Int = 0) throws -> DERElement {
        guard depth < 64 else { throw DERError.unexpected("nested too deeply") }
        let start = index
        guard index < bytes.endIndex else { throw DERError.truncated }
        let tag = bytes[index]
        guard tag & 0x1F != 0x1F else { throw DERError.unsupportedTag }
        index += 1
        guard index < bytes.endIndex else { throw DERError.truncated }
        let first = bytes[index]
        index += 1

        if first == 0x80 {
            // BER indefinite length: constructed only, ended by 00 00.
            guard tag & 0x20 != 0 else { throw DERError.unexpected("indefinite length on a primitive element") }
            let valueStart = index
            while true {
                guard index + 1 < bytes.endIndex else { throw DERError.truncated }
                if bytes[index] == 0, bytes[index + 1] == 0 {
                    let valueEnd = index
                    index += 2
                    return DERElement(tag: tag, value: bytes[valueStart..<valueEnd], encoded: bytes[start..<index])
                }
                _ = try read(bytes, at: &index, depth: depth + 1)
            }
        }

        var length = 0
        if first & 0x80 == 0 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            guard count <= 4 else { throw DERError.unexpected("length too large") }
            guard index + count <= bytes.endIndex else { throw DERError.truncated }
            for byte in bytes[index..<index + count] { length = length << 8 | Int(byte) }
            index += count
        }
        guard length <= bytes.endIndex - index else { throw DERError.truncated }
        let value = bytes[index..<index + length]
        index += length
        return DERElement(tag: tag, value: value, encoded: bytes[start..<index])
    }
}
