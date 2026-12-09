import CryptoKit
import Foundation

public enum CertificateFileError: Error, Equatable {
    case empty
    case unrecognized
}

/// What a `.pem`, `.crt`, `.cer`, `.der`, `.csr`, `.p12` or `.pfx` file
/// holds: certificates, requests and keys in file order. Private keys are
/// described by type and size only; their material is never kept.
public struct CertificateFile: Equatable, Sendable {

    public enum Item: Equatable, Sendable {
        case certificate(Certificate)
        case request(CertificateRequest)
        case privateKey(PrivateKeySummary)
        case publicKey(KeyInfo)
        /// A PKCS #7 bundle's certificates.
        case pkcs7([Certificate])
        case pkcs12(PKCS12Contents)
        /// A PEM block that is none of the above, or couldn't be read.
        case other(label: String, detail: String?)
    }

    /// How a bundle's certificates relate, checked by name.
    public enum Chain: Equatable, Sendable {
        /// Each certificate was issued by the one after it (leaf first).
        case leafFirst
        /// Each certificate issued the one after it (root first).
        case rootFirst
        /// Certificate `index + 1` didn't issue certificate `index`, and the
        /// list doesn't read as a chain the other way round either.
        case broken(index: Int)
    }

    public var items: [Item]

    /// Every certificate in the file, bundles included, in file order.
    public var certificates: [Certificate] {
        items.flatMap { item -> [Certificate] in
            switch item {
            case .certificate(let certificate): return [certificate]
            case .pkcs7(let certificates): return certificates
            case .pkcs12(let contents): return contents.certificates
            default: return []
            }
        }
    }

    /// Nil when the file holds fewer than two certificates.
    public var chain: Chain? {
        let certs = certificates
        guard certs.count >= 2 else { return nil }
        let pairs = zip(certs, certs.dropFirst())
        if pairs.allSatisfy({ $0.issuer.der == $1.subject.der }) { return .leafFirst }
        if pairs.allSatisfy({ $0.subject.der == $1.issuer.der }) { return .rootFirst }
        let index = pairs.enumerated().first { $0.element.0.issuer.der != $0.element.1.subject.der }?.offset ?? 0
        return .broken(index: index)
    }

    /// Larger files aren't certificates; a CA bundle is a few hundred KB.
    public static let sizeLimit = 8 * 1024 * 1024

    public static func read(at url: URL) throws -> CertificateFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: sizeLimit + 1) ?? Data()
        guard data.count <= sizeLimit else { throw CertificateFileError.unrecognized }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> CertificateFile {
        guard !data.isEmpty else { throw CertificateFileError.empty }
        let bytes = [UInt8](data)
        if let blocks = PEM.blocks(in: bytes) {
            guard !blocks.isEmpty else { throw CertificateFileError.unrecognized }
            return CertificateFile(items: blocks.map(item(for:)))
        }
        return CertificateFile(items: [try derItem(bytes)])
    }

    private static func item(for block: PEM.Block) -> Item {
        do {
            switch block.label {
            case "CERTIFICATE", "X509 CERTIFICATE", "TRUSTED CERTIFICATE":
                return .certificate(try Certificate(der: block.body))
            case "CERTIFICATE REQUEST", "NEW CERTIFICATE REQUEST":
                return .request(try CertificateRequest(der: block.body))
            case "PRIVATE KEY":
                return .privateKey(PrivateKeySummary(format: "PKCS #8", key: try KeyInfo(pkcs8: DER.parse(block.body))))
            case "ENCRYPTED PRIVATE KEY":
                return .privateKey(try PrivateKeySummary(encryptedPKCS8: DER.parse(block.body)))
            case "RSA PRIVATE KEY", "EC PRIVATE KEY", "DSA PRIVATE KEY":
                return .privateKey(try PrivateKeySummary(legacy: block))
            case "OPENSSH PRIVATE KEY":
                return .privateKey(try PrivateKeySummary(openSSH: block.body))
            case "PUBLIC KEY":
                return .publicKey(try KeyInfo(spki: DER.parse(block.body)))
            case "RSA PUBLIC KEY":
                let modulus = try DER.parse(block.body).child(0)
                return .publicKey(KeyInfo(algorithm: "RSA", bits: try modulus.unsignedBitLength()))
            case "PKCS7", "CMS", "PKCS #7 SIGNED DATA":
                return .pkcs7(try PKCS7.certificates(in: DER.parse(block.body)))
            case "EC PARAMETERS":
                let curve = try? Curves.name(for: DER.parse(block.body).oidString())
                return .other(label: "EC parameters", detail: curve)
            default:
                return .other(label: block.label, detail: nil)
            }
        } catch {
            return .other(label: block.label, detail: "Couldn't be read")
        }
    }

    /// A binary file: whichever structure it parses as.
    private static func derItem(_ bytes: [UInt8]) throws -> Item {
        guard let root = try? DER.parse(bytes), root.tag == DERElement.sequence else {
            throw CertificateFileError.unrecognized
        }
        if let certificate = try? Certificate(der: bytes) { return .certificate(certificate) }
        if let request = try? CertificateRequest(der: bytes) { return .request(request) }
        if let contents = try? PKCS12Contents(root: root) { return .pkcs12(contents) }
        if let certificates = try? PKCS7.certificates(in: root) { return .pkcs7(certificates) }
        if let key = try? KeyInfo(pkcs8: root) { return .privateKey(PrivateKeySummary(format: "PKCS #8", key: key)) }
        if let key = try? PrivateKeySummary(encryptedPKCS8: root) { return .privateKey(key) }
        if let key = try? KeyInfo(spki: root) { return .publicKey(key) }
        throw CertificateFileError.unrecognized
    }
}

// MARK: - Certificates

public struct DistinguishedName: Equatable, Sendable {
    public struct Attribute: Equatable, Sendable {
        /// Short name ("CN", "O") or the dotted OID of an unknown type.
        public var type: String
        public var value: String

        public init(type: String, value: String) {
            self.type = type
            self.value = value
        }
    }

    /// In encoded order: most general (country) first.
    public var attributes: [Attribute]
    /// The encoded name, what issuer/subject matching compares.
    var der: [UInt8]

    public var commonName: String? {
        attributes.last { $0.type == "CN" }?.value
    }

    /// "CN=leaf.example.com, O=Example, C=US": most specific first, the way
    /// RFC 4514 writes names.
    public var summary: String {
        attributes.reversed().map { "\($0.type)=\($0.value)" }.joined(separator: ", ")
    }

    init(_ element: DERElement) throws {
        der = Array(try element.expect(DERElement.sequence).encoded)
        var attributes: [Attribute] = []
        for rdn in try element.children() {
            for pair in try rdn.children() {
                let parts = try pair.children()
                guard parts.count == 2 else { continue }
                let oid = try parts[0].oidString()
                let value = parts[1].stringValue() ?? "#" + Hex.plain(parts[1].value)
                attributes.append(Attribute(type: Self.names[oid] ?? oid, value: value))
            }
        }
        self.attributes = attributes
    }

    private static let names: [String: String] = [
        "2.5.4.3": "CN", "2.5.4.4": "SN", "2.5.4.5": "serialNumber", "2.5.4.6": "C", "2.5.4.7": "L",
        "2.5.4.8": "ST", "2.5.4.9": "STREET", "2.5.4.10": "O", "2.5.4.11": "OU", "2.5.4.12": "title",
        "2.5.4.15": "businessCategory", "2.5.4.17": "postalCode", "2.5.4.42": "GN", "2.5.4.43": "initials",
        "2.5.4.44": "generationQualifier", "2.5.4.46": "dnQualifier", "2.5.4.65": "pseudonym",
        "2.5.4.97": "organizationIdentifier", "1.2.840.113549.1.9.1": "emailAddress",
        "0.9.2342.19200300.100.1.25": "DC", "0.9.2342.19200300.100.1.1": "UID",
        "1.3.6.1.4.1.311.60.2.1.3": "jurisdictionC", "1.3.6.1.4.1.311.60.2.1.2": "jurisdictionST",
        "1.3.6.1.4.1.311.60.2.1.1": "jurisdictionL",
    ]
}

/// A public key's algorithm and strength.
public struct KeyInfo: Equatable, Sendable {
    /// "RSA", "EC", "Ed25519", "DSA", or the dotted OID of an unknown one.
    public var algorithm: String
    public var bits: Int?
    /// Named curve of an EC key, "P-256".
    public var curve: String?

    public init(algorithm: String, bits: Int? = nil, curve: String? = nil) {
        self.algorithm = algorithm
        self.bits = bits
        self.curve = curve
    }

    /// "RSA 2048-bit", "EC P-256", "Ed25519".
    public var summary: String {
        if let curve { return "\(algorithm) \(curve)" }
        if let bits { return "\(algorithm) \(bits)-bit" }
        return algorithm
    }

    /// SubjectPublicKeyInfo.
    init(spki element: DERElement) throws {
        let parts = try element.expect(DERElement.sequence).children()
        guard parts.count == 2 else { throw DERError.unexpected("public key info") }
        let (oid, parameters) = try Algorithms.identifier(parts[0])
        let key = try parts[1].bits().bytes
        switch oid {
        case Algorithms.rsa, Algorithms.rsaPSS:
            let modulus = try DER.parse(key).child(0)
            self.init(algorithm: oid == Algorithms.rsa ? "RSA" : "RSA-PSS", bits: try modulus.unsignedBitLength())
        case Algorithms.ec:
            self = Self.ec(parameters: parameters, fallbackBits: key.count > 1 ? (key.count - 1) / 2 * 8 : nil)
        case Algorithms.dsa:
            let prime = try parameters?.child(0)
            self.init(algorithm: "DSA", bits: try prime?.unsignedBitLength())
        default:
            self.init(algorithm: Algorithms.keyNames[oid] ?? oid)
        }
    }

    /// PKCS #8 PrivateKeyInfo, unencrypted.
    init(pkcs8 element: DERElement) throws {
        let parts = try element.expect(DERElement.sequence).children()
        guard parts.count >= 3, parts[0].tag == DERElement.integer else { throw DERError.unexpected("private key info") }
        let (oid, parameters) = try Algorithms.identifier(parts[1])
        let key = try parts[2].octets()
        switch oid {
        case Algorithms.rsa, Algorithms.rsaPSS:
            let modulus = try DER.parse(key).child(1)
            self.init(algorithm: oid == Algorithms.rsa ? "RSA" : "RSA-PSS", bits: try modulus.unsignedBitLength())
        case Algorithms.ec:
            if parameters?.tag == DERElement.oid {
                self = Self.ec(parameters: parameters, fallbackBits: nil)
            } else {
                self = try Self.sec1(DER.parse(key))
            }
        case Algorithms.dsa:
            self.init(algorithm: "DSA", bits: try parameters?.child(0).unsignedBitLength())
        default:
            self.init(algorithm: Algorithms.keyNames[oid] ?? oid)
        }
    }

    /// SEC 1 ECPrivateKey (`EC PRIVATE KEY`).
    static func sec1(_ element: DERElement) throws -> KeyInfo {
        let parts = try element.expect(DERElement.sequence).children()
        guard parts.count >= 2 else { throw DERError.unexpected("EC private key") }
        let parameters = try parts.first { $0.isContext(0) }?.child(0)
        return ec(parameters: parameters, fallbackBits: try parts[1].octets().count * 8)
    }

    private static func ec(parameters: DERElement?, fallbackBits: Int?) -> KeyInfo {
        if let parameters, parameters.tag == DERElement.oid, let oid = try? parameters.oidString() {
            if let curve = Curves.known[oid] { return KeyInfo(algorithm: "EC", bits: curve.bits, curve: curve.name) }
            return KeyInfo(algorithm: "EC", bits: fallbackBits, curve: oid)
        }
        return KeyInfo(algorithm: "EC", bits: fallbackBits)
    }
}

public struct BasicConstraints: Equatable, Sendable {
    public var isCA: Bool
    public var pathLength: Int?

    public init(isCA: Bool, pathLength: Int?) {
        self.isCA = isCA
        self.pathLength = pathLength
    }
}

/// Where a moment falls in a certificate's validity period. Day counts
/// round down, so "0" means less than a day.
public enum ValidityStatus: Equatable, Sendable {
    case notYetValid(daysUntilStart: Int)
    case valid(daysLeft: Int)
    case expired(daysAgo: Int)
}

public struct Certificate: Equatable, Sendable {
    public var version: Int
    /// Colon-separated hex, "0A:1B:…".
    public var serialNumber: String
    public var signatureAlgorithm: String
    public var issuer: DistinguishedName
    public var subject: DistinguishedName
    public var notBefore: Date
    public var notAfter: Date
    public var publicKey: KeyInfo
    /// "DNS: example.com", "IP: 10.0.0.1", "Email: …", "URI: …".
    public var subjectAlternativeNames: [String]
    public var keyUsage: [String]
    public var extendedKeyUsage: [String]
    public var basicConstraints: BasicConstraints?
    public var subjectKeyID: String?
    public var authorityKeyID: String?
    public var sha256Fingerprint: String
    public var sha1Fingerprint: String

    /// Issued by its own subject (and, where both key IDs are present, by
    /// its own key).
    public var isSelfSigned: Bool {
        guard subject.der == issuer.der else { return false }
        guard let subjectKeyID, let authorityKeyID else { return true }
        return subjectKeyID == authorityKeyID
    }

    public func status(at date: Date = Date()) -> ValidityStatus {
        let day = 86_400.0
        if date < notBefore { return .notYetValid(daysUntilStart: Int(notBefore.timeIntervalSince(date) / day)) }
        if date > notAfter { return .expired(daysAgo: Int(date.timeIntervalSince(notAfter) / day)) }
        return .valid(daysLeft: Int(notAfter.timeIntervalSince(date) / day))
    }

    public init<C: Collection>(der bytes: C) throws where C.Element == UInt8 {
        let root = try DER.parse(bytes)
        let parts = try root.expect(DERElement.sequence).children()
        guard parts.count >= 3, parts[2].tag == DERElement.bitString else { throw DERError.unexpected("certificate") }
        let tbs = try parts[0].expect(DERElement.sequence).children()
        var index = 0
        version = 1
        if tbs.first?.isContext(0) == true {
            version = try tbs[0].child(0).intValue() + 1
            index = 1
        }
        guard tbs.count >= index + 6 else { throw DERError.unexpected("certificate fields") }
        serialNumber = Hex.colon(Hex.trimmedInteger(try tbs[index].expect(DERElement.integer).value))
        _ = try Algorithms.identifier(tbs[index + 1])
        issuer = try DistinguishedName(tbs[index + 2])
        let validity = try tbs[index + 3].expect(DERElement.sequence).children()
        guard validity.count == 2 else { throw DERError.unexpected("validity") }
        notBefore = try ASN1Time.date(validity[0])
        notAfter = try ASN1Time.date(validity[1])
        subject = try DistinguishedName(tbs[index + 4])
        publicKey = try KeyInfo(spki: tbs[index + 5])
        signatureAlgorithm = try Algorithms.signatureName(parts[1])

        var extensions = Extensions()
        if let wrapper = tbs.dropFirst(index + 6).first(where: { $0.isContext(3) }) {
            extensions = try Extensions(wrapper.child(0).children())
        }
        subjectAlternativeNames = extensions.alternativeNames
        keyUsage = extensions.keyUsage
        extendedKeyUsage = extensions.extendedKeyUsage
        basicConstraints = extensions.basicConstraints
        subjectKeyID = extensions.subjectKeyID
        authorityKeyID = extensions.authorityKeyID

        let encoded = Data(root.encoded)
        sha256Fingerprint = Hex.colon(SHA256.hash(data: encoded))
        sha1Fingerprint = Hex.colon(Insecure.SHA1.hash(data: encoded))
    }
}

/// PKCS #10 certificate signing request.
public struct CertificateRequest: Equatable, Sendable {
    public var subject: DistinguishedName
    public var publicKey: KeyInfo
    public var signatureAlgorithm: String
    public var requestedNames: [String]
    public var keyUsage: [String]
    public var extendedKeyUsage: [String]

    public init<C: Collection>(der bytes: C) throws where C.Element == UInt8 {
        let parts = try DER.parse(bytes).expect(DERElement.sequence).children()
        guard parts.count >= 3, parts[2].tag == DERElement.bitString else { throw DERError.unexpected("request") }
        let info = try parts[0].expect(DERElement.sequence).children()
        guard info.count >= 3, info[0].tag == DERElement.integer else { throw DERError.unexpected("request info") }
        subject = try DistinguishedName(info[1])
        publicKey = try KeyInfo(spki: info[2])
        signatureAlgorithm = try Algorithms.signatureName(parts[1])

        var extensions = Extensions()
        if let attributes = info.dropFirst(3).first(where: { $0.isContext(0) }) {
            for attribute in try attributes.children() {
                let pair = try attribute.children()
                // extensionRequest; a challengePassword is a secret and skipped.
                guard pair.count == 2, try pair[0].oidString() == "1.2.840.113549.1.9.14",
                      let list = try pair[1].children().first else { continue }
                extensions = try Extensions(list.children())
            }
        }
        requestedNames = extensions.alternativeNames
        keyUsage = extensions.keyUsage
        extendedKeyUsage = extensions.extendedKeyUsage
    }
}

/// A private key's type, never its material.
public struct PrivateKeySummary: Equatable, Sendable {
    /// "PKCS #8", "PKCS #1", "SEC 1", "OpenSSH".
    public var format: String
    /// Nil when the key is encrypted and couldn't be opened.
    public var key: KeyInfo?
    /// The cipher, "AES-256-CBC"; nil for an unencrypted key.
    public var encryption: String?
    /// Encrypted, but with an empty password.
    public var opensWithEmptyPassword = false

    public init(format: String, key: KeyInfo?, encryption: String? = nil, opensWithEmptyPassword: Bool = false) {
        self.format = format
        self.key = key
        self.encryption = encryption
        self.opensWithEmptyPassword = opensWithEmptyPassword
    }

    /// EncryptedPrivateKeyInfo. Tries the empty password, the one thing
    /// that can be tried without asking.
    init(encryptedPKCS8 element: DERElement) throws {
        let parts = try element.expect(DERElement.sequence).children()
        guard parts.count == 2, parts[0].tag == DERElement.sequence else { throw DERError.unexpected("encrypted key") }
        let ciphertext = try parts[1].octets()
        self.init(format: "PKCS #8", key: nil, encryption: PBE.describe(parts[0]))
        if let plain = PBE.decryptWithEmptyPassword(parts[0], ciphertext: ciphertext),
           let key = try? KeyInfo(pkcs8: DER.parse(plain)) {
            self.key = key
            opensWithEmptyPassword = true
        }
    }

    /// `RSA/EC/DSA PRIVATE KEY`, possibly with OpenSSL's legacy encryption
    /// headers, which leave everything but the algorithm unreadable.
    init(legacy block: PEM.Block) throws {
        let algorithm = String(block.label.prefix { $0 != " " })
        let format = algorithm == "EC" ? "SEC 1" : algorithm == "RSA" ? "PKCS #1" : "OpenSSL"
        if block.headers["Proc-Type"]?.contains("ENCRYPTED") == true {
            let cipher = block.headers["DEK-Info"].map { String($0.prefix { $0 != "," }) }
            self.init(format: format, key: KeyInfo(algorithm: algorithm), encryption: cipher ?? "Encrypted")
            return
        }
        let root = try DER.parse(block.body)
        switch algorithm {
        case "EC": self.init(format: format, key: try KeyInfo.sec1(root))
        default: self.init(format: format, key: KeyInfo(algorithm: algorithm, bits: try root.child(1).unsignedBitLength()))
        }
    }

    /// `openssh-key-v1`: the public half and the cipher name are stored in
    /// the clear even when the private half is encrypted.
    init(openSSH bytes: [UInt8]) throws {
        var reader = SSHReader(bytes: bytes[...])
        let magic = Array("openssh-key-v1".utf8) + [0]
        guard bytes.starts(with: magic) else { throw DERError.unexpected("not an OpenSSH key") }
        reader.offset = magic.count
        let cipher = String(decoding: try reader.string(), as: UTF8.self)
        _ = try reader.string()  // kdf name
        _ = try reader.string()  // kdf options
        guard try reader.uint32() >= 1 else { throw DERError.unexpected("no keys") }
        var blob = SSHReader(bytes: try reader.string())
        let type = String(decoding: try blob.string(), as: UTF8.self)
        let key: KeyInfo
        switch type {
        case "ssh-rsa":
            _ = try blob.string()  // e
            let modulus = try blob.string()
            let significant = modulus.drop { $0 == 0 }
            key = KeyInfo(algorithm: "RSA", bits: significant.first.map { (significant.count - 1) * 8 + 8 - $0.leadingZeroBitCount } ?? 0)
        case "ssh-ed25519", "sk-ssh-ed25519@openssh.com":
            key = KeyInfo(algorithm: "Ed25519")
        case "ssh-dss":
            let prime = try blob.string().drop { $0 == 0 }
            key = KeyInfo(algorithm: "DSA", bits: prime.count * 8)
        default:
            if type.hasPrefix("ecdsa-sha2-") || type.hasPrefix("sk-ecdsa-sha2-") {
                let curve = String(decoding: try blob.string(), as: UTF8.self)
                let names = ["nistp256": ("P-256", 256), "nistp384": ("P-384", 384), "nistp521": ("P-521", 521)]
                key = KeyInfo(algorithm: "EC", bits: names[curve]?.1, curve: names[curve]?.0 ?? curve)
            } else {
                key = KeyInfo(algorithm: type)
            }
        }
        self.init(format: "OpenSSH", key: key, encryption: cipher == "none" ? nil : cipher)
    }
}

private struct SSHReader {
    let bytes: ArraySlice<UInt8>
    var offset = 0

    mutating func uint32() throws -> Int {
        let start = bytes.startIndex + offset
        guard start + 4 <= bytes.endIndex else { throw DERError.truncated }
        offset += 4
        return bytes[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func string() throws -> ArraySlice<UInt8> {
        let length = try uint32()
        let start = bytes.startIndex + offset
        guard length <= bytes.endIndex - start else { throw DERError.truncated }
        offset += length
        return bytes[start..<start + length]
    }
}

// MARK: - Extensions

/// The extensions the preview shows, from a certificate or a request's
/// extensionRequest attribute.
struct Extensions {
    var alternativeNames: [String] = []
    var keyUsage: [String] = []
    var extendedKeyUsage: [String] = []
    var basicConstraints: BasicConstraints?
    var subjectKeyID: String?
    var authorityKeyID: String?

    init() {}

    init(_ list: [DERElement]) throws {
        for item in list {
            let parts = try item.children()
            guard parts.count >= 2, let last = parts.last else { continue }
            let oid = try parts[0].oidString()
            let value = try last.octets()
            // One malformed extension shouldn't hide the certificate.
            switch oid {
            case "2.5.29.17": alternativeNames = (try? Self.generalNames(DER.parse(value))) ?? []
            case "2.5.29.15": keyUsage = (try? Self.keyUsage(DER.parse(value))) ?? []
            case "2.5.29.37": extendedKeyUsage = (try? Self.extendedKeyUsage(DER.parse(value))) ?? []
            case "2.5.29.19": basicConstraints = try? Self.basicConstraints(DER.parse(value))
            case "2.5.29.14": subjectKeyID = (try? DER.parse(value).octets()).map(Hex.colon)
            case "2.5.29.35":
                let identifier = try? DER.parse(value).children().first { $0.tag == 0x80 }
                authorityKeyID = identifier.map { Hex.colon($0.value) }
            default: break
            }
        }
    }

    static func generalNames(_ element: DERElement) throws -> [String] {
        try element.children().map { name -> String in
            switch name.tag {
            case 0x81: return "Email: " + String(decoding: name.value, as: UTF8.self)
            case 0x82: return "DNS: " + String(decoding: name.value, as: UTF8.self)
            case 0x86: return "URI: " + String(decoding: name.value, as: UTF8.self)
            case 0x87: return "IP: " + ipAddress(Array(name.value))
            case 0xA4: return "Directory: " + (try DistinguishedName(name.child(0))).summary
            case 0x88:
                let oid = try DERElement(tag: DERElement.oid, value: name.value, encoded: name.value).oidString()
                return "Registered ID: " + oid
            case 0xA0:
                let parts = try name.children()
                let type = try parts.first?.oidString()
                if type == "1.3.6.1.4.1.311.20.2.3",
                   let value = try parts.dropFirst().first?.child(0).stringValue() {
                    return "UPN: " + value
                }
                return "Other name: " + (type ?? "unknown")
            default:
                return "Other name"
            }
        }
    }

    private static func ipAddress(_ bytes: [UInt8]) -> String {
        switch bytes.count {
        case 4:
            return bytes.map(String.init).joined(separator: ".")
        case 16:
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return bytes.withUnsafeBytes { raw in
                guard inet_ntop(AF_INET6, raw.baseAddress, &buffer, socklen_t(buffer.count)) != nil else {
                    return Hex.plain(bytes[...])
                }
                return String(cString: buffer)
            }
        default:
            return Hex.plain(bytes[...])
        }
    }

    private static let keyUsageNames = [
        "Digital signature", "Content commitment", "Key encipherment", "Data encipherment",
        "Key agreement", "Certificate signing", "CRL signing", "Encipher only", "Decipher only",
    ]

    static func keyUsage(_ element: DERElement) throws -> [String] {
        let (bytes, _) = try element.bits()
        var names: [String] = []
        for (index, name) in keyUsageNames.enumerated() {
            let byteIndex = bytes.startIndex + index / 8
            guard byteIndex < bytes.endIndex else { break }
            if bytes[byteIndex] & (0x80 >> UInt8(index % 8)) != 0 { names.append(name) }
        }
        return names
    }

    private static let purposeNames: [String: String] = [
        "1.3.6.1.5.5.7.3.1": "Server authentication",
        "1.3.6.1.5.5.7.3.2": "Client authentication",
        "1.3.6.1.5.5.7.3.3": "Code signing",
        "1.3.6.1.5.5.7.3.4": "Email protection",
        "1.3.6.1.5.5.7.3.5": "IPsec end system",
        "1.3.6.1.5.5.7.3.6": "IPsec tunnel",
        "1.3.6.1.5.5.7.3.7": "IPsec user",
        "1.3.6.1.5.5.7.3.8": "Time stamping",
        "1.3.6.1.5.5.7.3.9": "OCSP signing",
        "1.3.6.1.5.5.7.3.17": "IPsec IKE",
        "2.5.29.37.0": "Any purpose",
        "1.3.6.1.4.1.311.10.3.3": "Microsoft server gated crypto",
        "1.3.6.1.4.1.311.20.2.2": "Smart card logon",
        "1.3.6.1.4.1.311.10.3.12": "Document signing",
        "2.16.840.1.113730.4.1": "Netscape server gated crypto",
        "1.2.840.113635.100.4.1": "Apple code signing",
        "1.3.6.1.5.2.3.5": "Kerberos KDC",
    ]

    static func extendedKeyUsage(_ element: DERElement) throws -> [String] {
        try element.children().map { item in
            let oid = try item.oidString()
            return purposeNames[oid] ?? oid
        }
    }

    static func basicConstraints(_ element: DERElement) throws -> BasicConstraints {
        var isCA = false
        var pathLength: Int?
        for item in try element.children() {
            if item.tag == DERElement.boolean { isCA = try item.boolValue() }
            if item.tag == DERElement.integer { pathLength = try item.intValue() }
        }
        return BasicConstraints(isCA: isCA, pathLength: pathLength)
    }
}

// MARK: - PKCS #7

enum PKCS7 {
    static let signedData = "1.2.840.113549.1.7.2"

    /// The certificates of a SignedData ContentInfo, as `.p7b` bundles
    /// carry them.
    static func certificates(in contentInfo: DERElement) throws -> [Certificate] {
        let parts = try contentInfo.expect(DERElement.sequence).children()
        guard parts.count == 2, try parts[0].oidString() == signedData, parts[1].isContext(0) else {
            throw DERError.unexpected("not PKCS #7 signed data")
        }
        let fields = try parts[1].child(0).children()
        guard let list = fields.dropFirst(3).first(where: { $0.isContext(0) }) else { return [] }
        return try list.children()
            .filter { $0.tag == DERElement.sequence }
            .map { try Certificate(der: $0.encoded) }
    }
}

// MARK: - PEM

enum PEM {
    struct Block {
        var label: String
        /// RFC 1421 headers, as OpenSSL's legacy encrypted keys have.
        var headers: [String: String]
        var body: [UInt8]
    }

    /// Every `-----BEGIN …-----` block, or nil when the file isn't PEM at
    /// all (no BEGIN line).
    static func blocks(in bytes: [UInt8]) -> [Block]? {
        let marker = Array("-----BEGIN ".utf8)
        guard bytes.firstRange(of: marker) != nil else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        var blocks: [Block] = []
        var cursor = text.startIndex
        while let begin = text.range(of: "-----BEGIN ", range: cursor..<text.endIndex) {
            guard let labelEnd = text.range(of: "-----", range: begin.upperBound..<text.endIndex) else { break }
            let label = String(text[begin.upperBound..<labelEnd.lowerBound])
            guard let end = text.range(of: "-----END \(label)-----", range: labelEnd.upperBound..<text.endIndex) else {
                break
            }
            cursor = end.upperBound
            var headers: [String: String] = [:]
            var base64 = ""
            for line in text[labelEnd.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
                if base64.isEmpty, let colon = line.firstIndex(of: ":") {
                    headers[line[..<colon].trimmingCharacters(in: .whitespaces)] =
                        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                } else {
                    base64 += line.trimmingCharacters(in: .whitespaces)
                }
            }
            guard let body = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
                blocks.append(Block(label: label, headers: headers, body: []))
                continue
            }
            blocks.append(Block(label: label, headers: headers, body: [UInt8](body)))
        }
        return blocks
    }
}

// MARK: - Shared tables

enum Algorithms {
    static let rsa = "1.2.840.113549.1.1.1"
    static let rsaPSS = "1.2.840.113549.1.1.10"
    static let ec = "1.2.840.10045.2.1"
    static let dsa = "1.2.840.10040.4.1"

    /// An AlgorithmIdentifier's OID and parameters (nil when absent or NULL).
    static func identifier(_ element: DERElement) throws -> (String, DERElement?) {
        let parts = try element.expect(DERElement.sequence).children()
        guard let first = parts.first else { throw DERError.unexpected("algorithm identifier") }
        let parameters = parts.count > 1 && parts[1].tag != DERElement.null ? parts[1] : nil
        return (try first.oidString(), parameters)
    }

    static let keyNames: [String: String] = [
        rsa: "RSA", rsaPSS: "RSA-PSS", ec: "EC", dsa: "DSA",
        "1.3.101.110": "X25519", "1.3.101.111": "X448", "1.3.101.112": "Ed25519", "1.3.101.113": "Ed448",
        "2.16.840.1.101.3.4.3.17": "ML-DSA-44", "2.16.840.1.101.3.4.3.18": "ML-DSA-65",
        "2.16.840.1.101.3.4.3.19": "ML-DSA-87",
        "2.16.840.1.101.3.4.4.1": "ML-KEM-512", "2.16.840.1.101.3.4.4.2": "ML-KEM-768",
        "2.16.840.1.101.3.4.4.3": "ML-KEM-1024",
    ]

    static let digestNames: [String: String] = [
        "1.3.14.3.2.26": "SHA-1", "2.16.840.1.101.3.4.2.1": "SHA-256", "2.16.840.1.101.3.4.2.2": "SHA-384",
        "2.16.840.1.101.3.4.2.3": "SHA-512", "2.16.840.1.101.3.4.2.4": "SHA-224", "1.2.840.113549.2.5": "MD5",
    ]

    private static let signatureNames: [String: String] = [
        "1.2.840.113549.1.1.2": "MD2 with RSA", "1.2.840.113549.1.1.4": "MD5 with RSA",
        "1.2.840.113549.1.1.5": "SHA-1 with RSA", "1.2.840.113549.1.1.14": "SHA-224 with RSA",
        "1.2.840.113549.1.1.11": "SHA-256 with RSA", "1.2.840.113549.1.1.12": "SHA-384 with RSA",
        "1.2.840.113549.1.1.13": "SHA-512 with RSA",
        "1.2.840.10045.4.1": "SHA-1 with ECDSA", "1.2.840.10045.4.3.1": "SHA-224 with ECDSA",
        "1.2.840.10045.4.3.2": "SHA-256 with ECDSA", "1.2.840.10045.4.3.3": "SHA-384 with ECDSA",
        "1.2.840.10045.4.3.4": "SHA-512 with ECDSA",
        "1.2.840.10040.4.3": "SHA-1 with DSA", "2.16.840.1.101.3.4.3.2": "SHA-256 with DSA",
        "1.3.101.112": "Ed25519", "1.3.101.113": "Ed448",
        "2.16.840.1.101.3.4.3.17": "ML-DSA-44", "2.16.840.1.101.3.4.3.18": "ML-DSA-65",
        "2.16.840.1.101.3.4.3.19": "ML-DSA-87",
    ]

    static func signatureName(_ element: DERElement) throws -> String {
        let (oid, parameters) = try identifier(element)
        if oid == rsaPSS {
            // RSASSA-PSS-params: [0] hashAlgorithm, SHA-1 when left out.
            let hash = (try? parameters?.children().first { $0.isContext(0) }?.child(0))
                .flatMap { try? identifier($0).0 }
                .flatMap { digestNames[$0] }
            return "RSA-PSS with \(hash ?? "SHA-1")"
        }
        return signatureNames[oid] ?? oid
    }
}

enum Curves {
    static let known: [String: (name: String, bits: Int)] = [
        "1.2.840.10045.3.1.7": ("P-256", 256), "1.3.132.0.34": ("P-384", 384), "1.3.132.0.35": ("P-521", 521),
        "1.3.132.0.33": ("P-224", 224), "1.2.840.10045.3.1.1": ("P-192", 192), "1.3.132.0.10": ("secp256k1", 256),
        "1.3.36.3.3.2.8.1.1.7": ("brainpoolP256r1", 256), "1.3.36.3.3.2.8.1.1.11": ("brainpoolP384r1", 384),
        "1.3.36.3.3.2.8.1.1.13": ("brainpoolP512r1", 512),
    ]

    static func name(for oid: String) -> String {
        known[oid]?.name ?? oid
    }
}

enum ASN1Time {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// UTCTime or GeneralizedTime. Accepts the offsets and missing seconds
    /// some old certificates use, though DER forbids them.
    static func date(_ element: DERElement) throws -> Date {
        let text = String(decoding: element.value, as: UTF8.self)
        let digits = Array(text.prefix { $0.isASCII && $0.isNumber }).compactMap(\.wholeNumberValue)
        func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + digits[$1] } }
        var components = DateComponents()
        let offset: Int
        switch element.tag {
        case 0x17:
            guard digits.count >= 10 else { throw DERError.unexpected("UTC time") }
            let year = number(0..<2)
            components.year = year < 50 ? 2000 + year : 1900 + year
            offset = 2
        case 0x18:
            guard digits.count >= 12 else { throw DERError.unexpected("generalized time") }
            components.year = number(0..<4)
            offset = 4
        default:
            throw DERError.unexpected("not a time")
        }
        components.month = number(offset..<offset + 2)
        components.day = number(offset + 2..<offset + 4)
        components.hour = number(offset + 4..<offset + 6)
        components.minute = number(offset + 6..<offset + 8)
        components.second = digits.count >= offset + 10 ? number(offset + 8..<offset + 10) : 0
        guard var date = calendar.date(from: components) else { throw DERError.unexpected("bad date") }
        if let sign = text.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            let zone = text[text.index(after: sign)...].compactMap(\.wholeNumberValue)
            if zone.count == 4 {
                let seconds = ((zone[0] * 10 + zone[1]) * 60 + zone[2] * 10 + zone[3]) * 60
                date -= TimeInterval(text[sign] == "+" ? seconds : -seconds)
            }
        }
        return date
    }
}

enum Hex {
    static func plain<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    static func colon<C: Sequence>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// An INTEGER's bytes without the sign-padding zero.
    static func trimmedInteger(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        bytes.count > 1 && bytes.first == 0 ? bytes.dropFirst() : bytes
    }
}
