import CommonCrypto
import CryptoKit
import Foundation

/// What a `.p12` / `.pfx` shows without its password. Nothing is imported
/// into a keychain: the ASN.1 is read directly. Encrypted parts are opened
/// only when the file uses an empty password; otherwise they're counted.
public struct PKCS12Contents: Equatable, Sendable {
    public var certificates: [Certificate] = []
    /// Every key bag, including ones whose type is locked (`key == nil`).
    public var keys: [PrivateKeySummary] = []
    /// Friendly names from bag attributes, which stay readable even when
    /// the bag itself is encrypted.
    public var friendlyNames: [String] = []
    /// Encrypted sections (usually holding the certificates) that couldn't
    /// be opened.
    public var lockedSections = 0
    /// Something was encrypted, and the empty password opened it.
    public var opensWithEmptyPassword = false
    /// Ciphers used, in order of first use: "AES-256-CBC", "3DES".
    public var encryption: [String] = []
    /// "HMAC-SHA-256", or nil when the file has no integrity check.
    public var integrity: String?

    public var isPasswordProtected: Bool {
        lockedSections > 0 || keys.contains { $0.key == nil }
    }

    init(root: DERElement) throws {
        let pfx = try root.expect(DERElement.sequence).children()
        guard pfx.count >= 2, try pfx[0].intValue() == 3 else { throw DERError.unexpected("not PKCS #12") }
        let authSafe = try pfx[1].expect(DERElement.sequence).children()
        guard authSafe.count == 2, authSafe[1].isContext(0) else { throw DERError.unexpected("auth safe") }
        let content: ArraySlice<UInt8>
        switch try authSafe[0].oidString() {
        case PKCS12Contents.data:
            content = try authSafe[1].child(0).octets()
        case PKCS7.signedData:
            // Public-key integrity mode: the safes sit inside SignedData.
            let encapsulated = try authSafe[1].child(0).child(2).children()
            guard encapsulated.count == 2 else { throw DERError.unexpected("signed auth safe") }
            content = try encapsulated[1].child(0).octets()
            integrity = "Digital signature"
        default:
            throw DERError.unexpected("unknown auth safe")
        }
        if pfx.count > 2, let mac = try? pfx[2].child(0).child(0), let (oid, _) = try? Algorithms.identifier(mac) {
            integrity = "HMAC-" + (Algorithms.digestNames[oid] ?? oid)
        }

        for info in try DER.parse(content).children() {
            let parts = try info.children()
            guard parts.count >= 1 else { continue }
            switch try parts[0].oidString() {
            case PKCS12Contents.data:
                guard parts.count == 2 else { continue }
                try readBags(DER.parse(parts[1].child(0).octets()).children())
            case PKCS12Contents.encryptedData:
                guard parts.count == 2 else { continue }
                let encrypted = try parts[1].child(0).child(1).children()
                guard encrypted.count >= 3 else { lockedSections += 1; continue }
                note(PBE.describe(encrypted[1]))
                if let plain = PBE.decryptWithEmptyPassword(encrypted[1], ciphertext: try encrypted[2].octets()),
                   let bags = try? DER.parse(plain).children() {
                    opensWithEmptyPassword = true
                    try readBags(bags)
                } else {
                    lockedSections += 1
                }
            default:
                // envelopedData: encrypted to someone's public key.
                note("Public-key encryption")
                lockedSections += 1
            }
        }
    }

    private static let data = "1.2.840.113549.1.7.1"
    private static let encryptedData = "1.2.840.113549.1.7.6"
    private static let bagPrefix = "1.2.840.113549.1.12.10.1."

    private mutating func note(_ cipher: String) {
        if !encryption.contains(cipher) { encryption.append(cipher) }
    }

    private mutating func readBags(_ bags: [DERElement], depth: Int = 0) throws {
        guard depth < 8 else { return }
        for bag in bags {
            let parts = try bag.children()
            guard parts.count >= 2, parts[1].isContext(0) else { continue }
            if let attributes = parts.dropFirst(2).first, attributes.tag == DERElement.set {
                for attribute in (try? attributes.children()) ?? [] {
                    guard let pair = try? attribute.children(), pair.count == 2,
                          (try? pair[0].oidString()) == "1.2.840.113549.1.9.20",
                          let name = try? pair[1].child(0).stringValue(),
                          !friendlyNames.contains(name) else { continue }
                    friendlyNames.append(name)
                }
            }
            let value = try parts[1].child(0)
            switch try parts[0].oidString() {
            case Self.bagPrefix + "1":
                keys.append(PrivateKeySummary(format: "PKCS #8", key: try? KeyInfo(pkcs8: value)))
            case Self.bagPrefix + "2":
                let key = try PrivateKeySummary(encryptedPKCS8: value)
                if let cipher = key.encryption { note(cipher) }
                if key.opensWithEmptyPassword { opensWithEmptyPassword = true }
                keys.append(key)
            case Self.bagPrefix + "3":
                let cert = try value.children()
                guard cert.count == 2, try cert[0].oidString() == "1.2.840.113549.1.9.22.1" else { continue }
                certificates.append(try Certificate(der: cert[1].child(0).octets()))
            case Self.bagPrefix + "6":
                try readBags(value.children(), depth: depth + 1)
            default:
                continue
            }
        }
    }
}

/// Password-based encryption as PKCS #5 and #12 use it: naming the
/// cipher, and trying the empty password.
enum PBE {
    private static let pbes2 = "1.2.840.113549.1.5.13"
    private static let pbkdf2 = "1.2.840.113549.1.5.12"
    /// Past this many iterations, trying the empty password would eat the
    /// preview's time budget.
    private static let iterationLimit = 300_000

    private struct Cipher {
        var name: String
        var algorithm: CCAlgorithm
        var keyLength: Int
        var blockSize: Int
    }

    private static let pbes2Ciphers: [String: Cipher] = [
        "2.16.840.1.101.3.4.1.2": Cipher(name: "AES-128-CBC", algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: 16, blockSize: 16),
        "2.16.840.1.101.3.4.1.22": Cipher(name: "AES-192-CBC", algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: 24, blockSize: 16),
        "2.16.840.1.101.3.4.1.42": Cipher(name: "AES-256-CBC", algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: 32, blockSize: 16),
        "1.2.840.113549.3.7": Cipher(name: "3DES", algorithm: CCAlgorithm(kCCAlgorithm3DES), keyLength: 24, blockSize: 8),
        "1.3.14.3.2.7": Cipher(name: "DES", algorithm: CCAlgorithm(kCCAlgorithmDES), keyLength: 8, blockSize: 8),
    ]

    /// PKCS #12 appendix C schemes. Two-key 3DES is expanded to three keys.
    private static let pkcs12Ciphers: [String: Cipher] = [
        "1.2.840.113549.1.12.1.1": Cipher(name: "RC4-128", algorithm: CCAlgorithm(kCCAlgorithmRC4), keyLength: 16, blockSize: 0),
        "1.2.840.113549.1.12.1.2": Cipher(name: "RC4-40", algorithm: CCAlgorithm(kCCAlgorithmRC4), keyLength: 5, blockSize: 0),
        "1.2.840.113549.1.12.1.3": Cipher(name: "3DES", algorithm: CCAlgorithm(kCCAlgorithm3DES), keyLength: 24, blockSize: 8),
        "1.2.840.113549.1.12.1.4": Cipher(name: "2-key 3DES", algorithm: CCAlgorithm(kCCAlgorithm3DES), keyLength: 16, blockSize: 8),
        "1.2.840.113549.1.12.1.5": Cipher(name: "RC2-128", algorithm: CCAlgorithm(kCCAlgorithmRC2), keyLength: 16, blockSize: 8),
        "1.2.840.113549.1.12.1.6": Cipher(name: "RC2-40", algorithm: CCAlgorithm(kCCAlgorithmRC2), keyLength: 5, blockSize: 8),
    ]

    private static let pbes1Names: [String: String] = [
        "1.2.840.113549.1.5.3": "DES (MD5)", "1.2.840.113549.1.5.10": "DES (SHA-1)",
        "1.2.840.113549.1.5.6": "RC2 (MD5)", "1.2.840.113549.1.5.11": "RC2 (SHA-1)",
    ]

    static func describe(_ algorithm: DERElement) -> String {
        guard let (oid, parameters) = try? Algorithms.identifier(algorithm) else { return "Unknown cipher" }
        if oid == pbes2,
           let scheme = try? parameters?.child(1),
           let (cipher, _) = try? Algorithms.identifier(scheme) {
            return pbes2Ciphers[cipher]?.name ?? cipher
        }
        return pkcs12Ciphers[oid]?.name ?? pbes1Names[oid] ?? oid
    }

    /// The plaintext, if `ciphertext` decrypts with the empty password into
    /// something that parses as DER.
    static func decryptWithEmptyPassword(_ algorithm: DERElement, ciphertext: ArraySlice<UInt8>) -> [UInt8]? {
        guard let (oid, parameters) = try? Algorithms.identifier(algorithm), let parameters else { return nil }
        let candidates: [[UInt8]]
        if oid == pbes2 {
            guard let plain = try? pbes2Decrypt(parameters, ciphertext: Array(ciphertext)) else { return nil }
            candidates = [plain]
        } else if let cipher = pkcs12Ciphers[oid] {
            // OpenSSL writes an empty password as a lone BMP terminator;
            // some tools use no bytes at all.
            candidates = [[0, 0], []].compactMap {
                try? pkcs12Decrypt(cipher, parameters: parameters, password: $0, ciphertext: Array(ciphertext))
            }
        } else {
            return nil
        }
        return candidates.first { plain in
            guard let element = try? DER.parse(plain) else { return false }
            return element.tag == DERElement.sequence && element.encoded.count >= plain.count - 16
        }
    }

    private static func pbes2Decrypt(_ parameters: DERElement, ciphertext: [UInt8]) throws -> [UInt8]? {
        let parts = try parameters.children()
        guard parts.count == 2 else { return nil }
        let (kdf, kdfParameters) = try Algorithms.identifier(parts[0])
        let (cipherOID, ivElement) = try Algorithms.identifier(parts[1])
        guard kdf == pbkdf2, let kdfParameters, let cipher = pbes2Ciphers[cipherOID], let ivElement else { return nil }
        let fields = try kdfParameters.children()
        guard fields.count >= 2 else { return nil }
        let salt = Array(try fields[0].octets())
        let iterations = try fields[1].intValue()
        guard iterations > 0, iterations <= iterationLimit else { return nil }
        var prf = "1.2.840.113549.2.7"
        for field in fields.dropFirst(2) where field.tag == DERElement.sequence {
            prf = try Algorithms.identifier(field).0
        }
        let key: [UInt8]
        switch prf {
        case "1.2.840.113549.2.7": key = derive(Insecure.SHA1.self, salt: salt, iterations: iterations, length: cipher.keyLength)
        case "1.2.840.113549.2.9": key = derive(SHA256.self, salt: salt, iterations: iterations, length: cipher.keyLength)
        case "1.2.840.113549.2.10": key = derive(SHA384.self, salt: salt, iterations: iterations, length: cipher.keyLength)
        case "1.2.840.113549.2.11": key = derive(SHA512.self, salt: salt, iterations: iterations, length: cipher.keyLength)
        default: return nil
        }
        return crypt(cipher, key: key, iv: Array(try ivElement.octets()), data: ciphertext)
    }

    /// PBKDF2 with an empty password. CommonCrypto's version rejects an
    /// empty password, so it's spelled out with CryptoKit's HMAC.
    private static func derive<H: HashFunction>(_ hash: H.Type, salt: [UInt8], iterations: Int, length: Int) -> [UInt8] {
        let key = SymmetricKey(data: Data())
        var output: [UInt8] = []
        var block: UInt32 = 1
        while output.count < length {
            var u = Array(HMAC<H>.authenticationCode(for: salt + withUnsafeBytes(of: block.bigEndian, Array.init), using: key))
            var t = u
            for _ in 1..<iterations {
                u = Array(HMAC<H>.authenticationCode(for: u, using: key))
                for index in t.indices { t[index] ^= u[index] }
            }
            output += t
            block += 1
        }
        return Array(output.prefix(length))
    }

    private static func pkcs12Decrypt(_ cipher: Cipher, parameters: DERElement, password: [UInt8],
                                      ciphertext: [UInt8]) throws -> [UInt8]? {
        let fields = try parameters.children()
        guard fields.count == 2 else { return nil }
        let salt = Array(try fields[0].octets())
        let iterations = try fields[1].intValue()
        guard iterations > 0, iterations <= iterationLimit else { return nil }
        var key = pkcs12Key(id: 1, password: password, salt: salt, iterations: iterations, length: cipher.keyLength)
        if cipher.keyLength == 16, cipher.algorithm == CCAlgorithm(kCCAlgorithm3DES) { key += key.prefix(8) }
        let iv = cipher.blockSize > 0
            ? pkcs12Key(id: 2, password: password, salt: salt, iterations: iterations, length: cipher.blockSize)
            : nil
        return crypt(cipher, key: key, iv: iv, data: ciphertext)
    }

    /// RFC 7292 appendix B.2 key derivation, with SHA-1 (all the PKCS #12
    /// ciphers use it).
    static func pkcs12Key(id: UInt8, password: [UInt8], salt: [UInt8], iterations: Int, length: Int) -> [UInt8] {
        let u = 20, v = 64
        func stretch(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let count = v * ((bytes.count + v - 1) / v)
            return (0..<count).map { bytes[$0 % bytes.count] }
        }
        let diversifier = [UInt8](repeating: id, count: v)
        var input = stretch(salt) + stretch(password)
        var output: [UInt8] = []
        while output.count < length {
            var a = Array(Insecure.SHA1.hash(data: diversifier + input))
            for _ in 1..<iterations { a = Array(Insecure.SHA1.hash(data: a)) }
            output += a
            guard output.count < length else { break }
            let b = (0..<v).map { a[$0 % u] }
            // Each v-byte block of the input becomes (block + b + 1) mod 2^(8v).
            for start in stride(from: 0, to: input.count, by: v) {
                var carry = 1
                for offset in (0..<v).reversed() {
                    let sum = Int(input[start + offset]) + Int(b[offset]) + carry
                    input[start + offset] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return Array(output.prefix(length))
    }

    private static func crypt(_ cipher: Cipher, key: [UInt8], iv: [UInt8]?, data: [UInt8]) -> [UInt8]? {
        guard !data.isEmpty else { return nil }
        if cipher.blockSize > 0 {
            guard data.count % cipher.blockSize == 0, iv?.count == cipher.blockSize else { return nil }
        }
        var output = [UInt8](repeating: 0, count: data.count + 32)
        var moved = 0
        let options = cipher.blockSize > 0 ? CCOptions(kCCOptionPKCS7Padding) : 0
        let status = CCCrypt(CCOperation(kCCDecrypt), cipher.algorithm, options, key, key.count, iv,
                             data, data.count, &output, output.count, &moved)
        guard status == kCCSuccess else { return nil }
        return Array(output.prefix(moved))
    }
}
