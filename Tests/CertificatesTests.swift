import XCTest
@testable import SpyglassKit

/// Throwaway keys generated for these tests; none protects anything.
private enum Fixtures {
    static let encryptedEmptyPassword = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBCq/4qD/IhJg3ARC9Xy
    kB6lAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQBCiieImWMiDIHiu3
    kvJ2uwSBkOwMz/MEyg+XveOQkMNBE/Dhwhg+K/PXZsr1pk2oc2RLEuCDbZzAgJQK
    L6+weP83UkUJTgTXysYKPhDu4rsk3lcU0phrpHgXk3MHTlAO/6b0HHyBXuQFM3mx
    qmZDKgjvl91EvjTE+h+hLcHzj8tQ261OsyM7IjF5488HzTVAvia/yuIPf4XWb/bu
    pWpNUXkFrg==
    -----END ENCRYPTED PRIVATE KEY-----
    """

    static let encryptedWithPassword = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBB0pkGiwXNRIfs+60Hk
    rlRJAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBAgQQb349BPZuQB1G61HQ
    58HOLwSBkB9UorTaoSEB90S2jq6Xk9d0YiCa4y2BsDPUI8Hnk36nUQBNkS3mZLMa
    dRPYuwZSyZIp8lmwGZTtlEK8EuqIDeIxegaqszWADcbgqEmlMaQ+c1KcjqVUQ6n0
    y9Oz7MEMEOxVtT0JN/41fBd94XFGC/9riffP8I7J5Ef4zutqYLzkIUU+rvgSe7Yo
    U6Z9t/cuUw==
    -----END ENCRYPTED PRIVATE KEY-----
    """

    static let legacyEncrypted = """
    -----BEGIN EC PRIVATE KEY-----
    Proc-Type: 4,ENCRYPTED
    DEK-Info: AES-256-CBC,D3A264B8936079D0299149D331AC2254

    Y1TyzYztmx/ATd76u7aaDaWAgKZEizaQ4qM6lQSXY0u8IAXXGS/oybmWZ9EkiNAz
    iiT6jRUn9Dwsy5l+kG8QX2hr0Lj1gARPAbDE13P1RszPbbcFN2oiYdNTUJTWJHCP
    Ad/zIhVvUKPzAU0UBueKnhILehkeXZBZqwG95DEsiQk=
    -----END EC PRIVATE KEY-----
    """

    static let sec1 = """
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEIAFq+OHViWONxK772jmettVwqXM3Cpm1Y5vBp451GeiToAoGCCqGSM49
    AwEHoUQDQgAE7fYOJxAkv5sEp/+u5GxyobIXITMY24XmhXaC69CRqFRu6ENpHAaM
    LhJZS/29iBkChmm1rlNzdPaqRCt5LkDcfA==
    -----END EC PRIVATE KEY-----
    """

    static let rsaPKCS1 = """
    -----BEGIN RSA PRIVATE KEY-----
    MIICXQIBAAKBgQCigjRfZDgOSiTI5crYC47u2mDh3nMFnBQVBpsoiSSk6URjtEEf
    4/YH/bereGv5cwq408kSZA0dPUg6++uxnOqAztOBmWUrsGtdWy/AWWoQSKqC7Sv4
    Cb5zpW4MpGsKzHO5vl4pm6gm0hpmWhptFJpP7pntneRXrA1xKW5dHvXFBwIDAQAB
    AoGBAJhqnGpXmce1PJj8BWrqNE3LnhBaTfEV+TPbNU0oi6jsa8tDtc0ORqQqD8kQ
    Md0NTCIb6LuKAU7KOmOwAdhc/wb/XGw6LNS4rLKeuuFF+C8FRF70Mf13HVsJ8c/D
    JXfIRxol3lBwWT+CtbYCCbP0rdXO0g0MMs3JakbqCmAU7MOZAkEA1pKk1JTF0Q9N
    fLZYrZgv4AfggOHiklIuZfznZ6yJn0QrMfFvRyNa+WKMz9my6OEKmUjMHRFlauwT
    fclwMCbmKwJBAMHiQ5Vo3m4OwurxEawOKaMdxWavCniMVb5VKcO/EkFnAXTcwJmB
    osCWD8aNc63px+PL60v9ULQjSvgTfBkMapUCQETxLxbCimCmmw4EBLAaIt/HiCHA
    8ixzTUcloDBWZo2OuJY+bbOcr4FLYdTyrKJYlDA2DKcWTNCy83xJ+cru5KsCQCap
    xUptMDYIUYxiaGDELj9t92iDrXXenlanSv3TA4PxU5QHVY0HEfqPsjOpD5F11jux
    9YkgydAyXYfc8tlX5YUCQQDKtBVXGqYjOPmBP2yU+Xv/a9qxeYyrICH3rlmtQ9ps
    og/JRB9pdXczMxAHP138KRXy10YOm+Bvq7XWRiXeWcLE
    -----END RSA PRIVATE KEY-----
    """

    static let publicKey = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7fYOJxAkv5sEp/+u5GxyobIXITMY
    24XmhXaC69CRqFRu6ENpHAaMLhJZS/29iBkChmm1rlNzdPaqRCt5LkDcfA==
    -----END PUBLIC KEY-----
    """

    static let openSSH = """
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
    QyNTUxOQAAACABVtFA2tFz6NVAr+kNO3AzQPQWG8lJ7B3Xf3Fx4MZjNQAAAJAQ8l2aEPJd
    mgAAAAtzc2gtZWQyNTUxOQAAACABVtFA2tFz6NVAr+kNO3AzQPQWG8lJ7B3Xf3Fx4MZjNQ
    AAAEBeDDhgiaFVZha10CyYhqB0kYiulcONmAZPJY1Icn+i0QFW0UDa0XPo1UCv6Q07cDNA
    9BYbyUnsHdd/cXHgxmM1AAAABnNhbXBsZQECAwQFBgc=
    -----END OPENSSH PRIVATE KEY-----
    """

    static let ed25519 = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEIAVHmTv9wPfpQPtV8UbcWUGWQXOB0gUtUcwLvzA+GNGh
    -----END PRIVATE KEY-----
    """
}

final class CertificatesTests: XCTestCase {

    private func sample(_ name: String) throws -> CertificateFile {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/formats/\(name)")
        return try CertificateFile.read(at: url)
    }

    private func parse(_ pem: String) throws -> CertificateFile {
        try CertificateFile.parse(Data(pem.utf8))
    }

    private func onlyKey(_ pem: String) throws -> PrivateKeySummary {
        guard case .privateKey(let key)? = try parse(pem).items.first else {
            XCTFail("not a private key")
            throw CertificateFileError.unrecognized
        }
        return key
    }

    func testChainBundle() throws {
        let file = try sample("chain.pem")
        let certs = file.certificates
        XCTAssertEqual(certs.map(\.subject.commonName),
                       ["leaf.example.com", "Spyglass Sample Intermediate CA", "Spyglass Sample Root CA"])
        XCTAssertEqual(file.chain, .leafFirst)

        let leaf = certs[0]
        XCTAssertEqual(leaf.version, 3)
        XCTAssertEqual(leaf.serialNumber.replacingOccurrences(of: ":", with: ""), "2B9A04D48184C190BDDD0093EA6522C35D0D6C0B")
        XCTAssertEqual(leaf.sha256Fingerprint,
                       "14:11:29:F4:54:6F:D4:C3:A9:13:27:85:D6:75:BE:6B:28:60:83:DF:C7:62:F0:76:A0:3B:E6:BD:7E:13:83:78")
        XCTAssertEqual(leaf.subject.summary, "CN=leaf.example.com, O=Spyglass Samples, C=US")
        XCTAssertEqual(leaf.issuer.commonName, "Spyglass Sample Intermediate CA")
        XCTAssertEqual(leaf.subjectAlternativeNames,
                       ["DNS: leaf.example.com", "DNS: www.example.com", "IP: 127.0.0.1", "IP: ::1"])
        XCTAssertEqual(leaf.keyUsage, ["Digital signature", "Key agreement"])
        XCTAssertEqual(leaf.extendedKeyUsage, ["Server authentication", "Client authentication"])
        XCTAssertEqual(leaf.basicConstraints, BasicConstraints(isCA: false, pathLength: nil))
        XCTAssertEqual(leaf.publicKey, KeyInfo(algorithm: "EC", bits: 256, curve: "P-256"))
        XCTAssertEqual(leaf.signatureAlgorithm, "SHA-256 with ECDSA")
        XCTAssertFalse(leaf.isSelfSigned)

        let intermediate = certs[1]
        XCTAssertEqual(intermediate.basicConstraints, BasicConstraints(isCA: true, pathLength: 0))
        XCTAssertEqual(intermediate.publicKey.summary, "EC P-384")
        XCTAssertEqual(intermediate.signatureAlgorithm, "SHA-256 with RSA")
        XCTAssertEqual(intermediate.keyUsage, ["Certificate signing", "CRL signing"])

        let root = certs[2]
        XCTAssertTrue(root.isSelfSigned)
        XCTAssertEqual(root.publicKey.summary, "RSA 2048-bit")
    }

    func testChainOrder() throws {
        var file = try sample("chain.pem")
        file.items.reverse()
        XCTAssertEqual(file.chain, .rootFirst)
        file.items.swapAt(0, 1)
        // Intermediate, root, leaf: the leaf didn't issue the root.
        XCTAssertEqual(file.chain, .broken(index: 1))
        XCTAssertNil(try sample("expired.crt").chain)
    }

    func testValidityStatus() throws {
        let cert = try XCTUnwrap(try sample("expired.crt").certificates.first)
        let day = 86_400.0
        XCTAssertEqual(cert.notBefore, Date(timeIntervalSince1970: 1_577_836_800))  // 2020-01-01
        XCTAssertEqual(cert.notAfter, Date(timeIntervalSince1970: 1_609_459_200))   // 2021-01-01
        XCTAssertEqual(cert.status(at: cert.notAfter + 3 * day + 60), .expired(daysAgo: 3))
        XCTAssertEqual(cert.status(at: cert.notAfter - 10 * day - 60), .valid(daysLeft: 10))
        XCTAssertEqual(cert.status(at: cert.notBefore - 2 * day - 60), .notYetValid(daysUntilStart: 2))
        XCTAssertTrue(cert.isSelfSigned)
        XCTAssertEqual(cert.subjectAlternativeNames, ["DNS: expired.example.com"])
    }

    func testDERCertificate() throws {
        let file = try sample("root.cer")
        guard case .certificate(let cert)? = file.items.first else { return XCTFail("not a certificate") }
        XCTAssertEqual(cert.sha1Fingerprint, "D0:C6:4F:AB:94:FF:F0:40:D5:BB:96:39:23:C1:30:46:64:2C:F3:92")
        XCTAssertEqual(cert.subject.commonName, "Spyglass Sample Root CA")
    }

    func testRequest() throws {
        guard case .request(let request)? = try sample("request.csr").items.first else { return XCTFail("not a CSR") }
        XCTAssertEqual(request.subject.commonName, "leaf.example.com")
        XCTAssertEqual(request.publicKey.summary, "EC P-256")
        XCTAssertEqual(request.requestedNames, [
            "DNS: leaf.example.com", "DNS: www.example.com", "IP: 127.0.0.1", "IP: ::1", "Email: admin@example.com",
        ])
    }

    func testPKCS7Bundle() throws {
        let file = try sample("chain-pkcs7.pem")
        guard case .pkcs7(let certs)? = file.items.first else { return XCTFail("not PKCS #7") }
        XCTAssertEqual(certs.count, 3)
        XCTAssertEqual(file.chain, .leafFirst)
    }

    func testPrivateKeysDescribeTypeOnly() throws {
        XCTAssertEqual(try onlyKey(Fixtures.sec1), PrivateKeySummary(format: "SEC 1", key: KeyInfo(algorithm: "EC", bits: 256, curve: "P-256")))
        XCTAssertEqual(try onlyKey(Fixtures.rsaPKCS1).key, KeyInfo(algorithm: "RSA", bits: 1024))
        XCTAssertEqual(try onlyKey(Fixtures.ed25519), PrivateKeySummary(format: "PKCS #8", key: KeyInfo(algorithm: "Ed25519")))
        XCTAssertEqual(try sample("ec-key.pem").items, [.privateKey(PrivateKeySummary(
            format: "PKCS #8", key: KeyInfo(algorithm: "EC", bits: 256, curve: "P-256")))])
    }

    func testEncryptedKeys() throws {
        let empty = try onlyKey(Fixtures.encryptedEmptyPassword)
        XCTAssertEqual(empty.encryption, "AES-256-CBC")
        XCTAssertTrue(empty.opensWithEmptyPassword)
        XCTAssertEqual(empty.key?.summary, "EC P-256")

        let locked = try onlyKey(Fixtures.encryptedWithPassword)
        XCTAssertEqual(locked.encryption, "AES-128-CBC")
        XCTAssertFalse(locked.opensWithEmptyPassword)
        XCTAssertNil(locked.key)

        let legacy = try onlyKey(Fixtures.legacyEncrypted)
        XCTAssertEqual(legacy, PrivateKeySummary(format: "SEC 1", key: KeyInfo(algorithm: "EC"), encryption: "AES-256-CBC"))
    }

    func testOpenSSHKey() throws {
        XCTAssertEqual(try onlyKey(Fixtures.openSSH), PrivateKeySummary(format: "OpenSSH", key: KeyInfo(algorithm: "Ed25519")))
    }

    func testPublicKey() throws {
        XCTAssertEqual(try parse(Fixtures.publicKey).items, [.publicKey(KeyInfo(algorithm: "EC", bits: 256, curve: "P-256"))])
    }

    func testPKCS12WithEmptyPassword() throws {
        guard case .pkcs12(let contents)? = try sample("empty-password.p12").items.first else { return XCTFail("not PKCS #12") }
        XCTAssertTrue(contents.opensWithEmptyPassword)
        XCTAssertFalse(contents.isPasswordProtected)
        XCTAssertEqual(contents.certificates.map(\.subject.commonName), ["leaf.example.com", "Spyglass Sample Intermediate CA"])
        XCTAssertEqual(contents.keys.map(\.key), [KeyInfo(algorithm: "EC", bits: 256, curve: "P-256")])
        XCTAssertEqual(contents.friendlyNames, ["Sample leaf"])
        XCTAssertEqual(contents.encryption, ["AES-256-CBC"])
        XCTAssertEqual(contents.integrity, "HMAC-SHA-256")
    }

    /// LibreSSL's defaults: RC2-40 for the certificates, 3DES for the key,
    /// both with the PKCS #12 key derivation.
    func testLegacyPKCS12WithEmptyPassword() throws {
        guard case .pkcs12(let contents)? = try sample("legacy-empty-password.pfx").items.first else {
            return XCTFail("not PKCS #12")
        }
        XCTAssertFalse(contents.isPasswordProtected)
        XCTAssertEqual(contents.certificates.map(\.subject.commonName), ["leaf.example.com"])
        XCTAssertEqual(contents.keys.map(\.key?.summary), ["EC P-256"])
        XCTAssertEqual(Set(contents.encryption), ["RC2-40", "3DES"])
        XCTAssertEqual(contents.integrity, "HMAC-SHA-1")
    }

    func testPasswordProtectedPKCS12() throws {
        guard case .pkcs12(let contents)? = try sample("protected.p12").items.first else { return XCTFail("not PKCS #12") }
        XCTAssertTrue(contents.isPasswordProtected)
        XCTAssertFalse(contents.opensWithEmptyPassword)
        XCTAssertTrue(contents.certificates.isEmpty)
        XCTAssertEqual(contents.lockedSections, 1)
        XCTAssertEqual(contents.keys.count, 1)
        XCTAssertNil(contents.keys[0].key)
        // Bag attributes sit outside the encryption.
        XCTAssertEqual(contents.friendlyNames, ["Sample leaf"])
    }

    func testPKCS12KeyDerivationMatchesRFC7292() {
        // Test vector from OpenSSL's pkcs12 KDF tests: password "smeg",
        // salt 0A58CF64530D823F, 1 iteration, ID 1, 24 bytes.
        let password: [UInt8] = [0x00, 0x73, 0x00, 0x6D, 0x00, 0x65, 0x00, 0x67, 0x00, 0x00]
        let salt: [UInt8] = [0x0A, 0x58, 0xCF, 0x64, 0x53, 0x0D, 0x82, 0x3F]
        let key = PBE.pkcs12Key(id: 1, password: password, salt: salt, iterations: 1, length: 24)
        XCTAssertEqual(key.map { String(format: "%02X", $0) }.joined(), "8AAAE6297B6CB04642AB5B077851284EB7128F1A2A7FBCA3")
    }

    func testUnknownAndBrokenBlocks() throws {
        let file = try parse("""
        -----BEGIN DH PARAMETERS-----
        MAYCAQUCAQI=
        -----END DH PARAMETERS-----
        -----BEGIN CERTIFICATE-----
        AAAA
        -----END CERTIFICATE-----
        """)
        XCTAssertEqual(file.items, [
            .other(label: "DH PARAMETERS", detail: nil),
            .other(label: "CERTIFICATE", detail: "Couldn't be read"),
        ])
    }

    func testRejectsNonCertificates() {
        XCTAssertThrowsError(try CertificateFile.parse(Data("hello world".utf8)))
        XCTAssertThrowsError(try CertificateFile.parse(Data()))
        XCTAssertThrowsError(try CertificateFile.parse(Data("-----BEGIN CERTIFICATE-----\nAAAA".utf8)))
    }

    func testDERIndefiniteLength() throws {
        // SEQUENCE (indefinite) { INTEGER 5, OCTET STRING (constructed) { "ab", "c" } } 00 00
        let bytes: [UInt8] = [0x30, 0x80, 0x02, 0x01, 0x05, 0x24, 0x80, 0x04, 0x02, 0x61, 0x62, 0x04, 0x01, 0x63, 0x00, 0x00, 0x00, 0x00]
        let element = try DER.parse(bytes)
        let children = try element.children()
        XCTAssertEqual(try children[0].intValue(), 5)
        XCTAssertEqual(Array(try children[1].octets()), Array("abc".utf8))
        XCTAssertEqual(element.encoded.count, bytes.count)
    }
}
