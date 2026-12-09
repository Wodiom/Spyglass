import AppKit
import SwiftUI
import SpyglassKit

/// Certificates, requests, keys and PKCS #12 files: one card per item in
/// file order, read with SpyglassKit's own parser. Nothing touches the
/// keychain, and private keys show only their type and size.
@MainActor
struct CertificateRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let file = try await Task.detached(priority: .userInitiated) {
            try CertificateFile.read(at: url)
        }.value
        let model = CertificateCards(file: file, title: url.lastPathComponent, now: Date())
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        return NSHostingView(rootView: CertificateFileView(model: model, icon: icon))
    }
}

/// Everything the view shows, as text.
struct CertificateCards {
    enum Tone { case normal, good, caution, bad }

    struct Row: Identifiable {
        let id = UUID()
        var label: String
        var value: String
        var tone: Tone = .normal
        var monospaced = false
    }

    struct Card: Identifiable {
        let id = UUID()
        var symbol: String
        var title: String
        var badges: [String] = []
        var rows: [Row]
    }

    var title: String
    var subtitle: String
    var cards: [Card] = []

    init(file: CertificateFile, title: String, now: Date) {
        self.title = title
        let certificates = file.certificates
        var parts: [String] = []
        if !certificates.isEmpty {
            parts.append(Self.count(certificates.count, "certificate", "certificates"))
        }
        let others = file.items.filter {
            if case .certificate = $0 { return false }
            if case .pkcs7 = $0 { return false }
            return true
        }
        for item in others {
            switch item {
            case .request: parts.append("Certificate request")
            case .privateKey: parts.append("Private key")
            case .publicKey: parts.append("Public key")
            case .pkcs12: parts.append("PKCS #12")
            default: break
            }
        }
        if let chain = file.chain {
            switch chain {
            case .leafFirst, .rootFirst: parts.append("Forms a chain")
            case .broken: parts.append("Not a chain")
            }
        }
        subtitle = parts.isEmpty ? "Certificate file" : parts.joined(separator: " · ")

        var number = 0
        let numbered = certificates.count > 1
        func certificateCard(_ cert: Certificate) -> Card {
            number += 1
            return Self.card(for: cert, number: numbered ? number : nil, now: now)
        }
        for item in file.items {
            switch item {
            case .certificate(let cert):
                cards.append(certificateCard(cert))
            case .pkcs7(let certs):
                cards.append(contentsOf: certs.map(certificateCard))
            case .request(let request):
                cards.append(Self.card(for: request))
            case .privateKey(let key):
                cards.append(Self.card(for: key))
            case .publicKey(let key):
                cards.append(Card(symbol: "key", title: "Public key", rows: [Row(label: "Type", value: key.summary)]))
            case .pkcs12(let contents):
                cards.append(Self.card(for: contents))
                cards.append(contentsOf: contents.certificates.map(certificateCard))
                for (index, key) in contents.keys.enumerated() where key.key != nil {
                    var card = Self.card(for: key)
                    if contents.keys.count > 1 { card.title += " \(index + 1)" }
                    cards.append(card)
                }
            case .other(let label, let detail):
                cards.append(Card(symbol: "doc.text", title: Self.sentenceCase(label),
                                  rows: detail.map { [Row(label: "Contents", value: $0)] } ?? []))
            }
        }

        if case .broken(let index)? = file.chain, certificates.count > index + 1 {
            let issuer = certificates[index].issuer.commonName ?? certificates[index].issuer.summary
            let next = certificates[index + 1].subject.commonName ?? certificates[index + 1].subject.summary
            cards.insert(Card(symbol: "link", title: "Chain", rows: [
                Row(label: "Order", value: "Certificate \(index + 1) was issued by \(issuer), but the next one is \(next).",
                    tone: .caution),
            ]), at: 0)
        }
    }

    private static func card(for cert: Certificate, number: Int?, now: Date) -> Card {
        let name = cert.subject.commonName ?? cert.subject.summary
        var badges: [String] = []
        if cert.isSelfSigned { badges.append("Self-signed") }
        if cert.basicConstraints?.isCA == true { badges.append("CA") }

        var rows: [Row] = []
        let (status, tone) = statusText(cert.status(at: now))
        rows.append(Row(label: "Status", value: status, tone: tone))
        rows.append(Row(label: "Subject", value: cert.subject.summary))
        rows.append(Row(label: "Issuer", value: cert.issuer.summary))
        rows.append(Row(label: "Valid from", value: date(cert.notBefore)))
        rows.append(Row(label: "Valid until", value: date(cert.notAfter)))
        if !cert.subjectAlternativeNames.isEmpty {
            rows.append(Row(label: "Alternative names", value: cert.subjectAlternativeNames.joined(separator: "\n")))
        }
        rows.append(Row(label: "Public key", value: cert.publicKey.summary))
        rows.append(Row(label: "Signature", value: cert.signatureAlgorithm))
        if !cert.keyUsage.isEmpty {
            rows.append(Row(label: "Key usage", value: cert.keyUsage.joined(separator: ", ")))
        }
        if !cert.extendedKeyUsage.isEmpty {
            rows.append(Row(label: "Extended key usage", value: cert.extendedKeyUsage.joined(separator: ", ")))
        }
        if let constraints = cert.basicConstraints {
            var text = constraints.isCA ? "Certificate authority" : "Not a certificate authority"
            if constraints.isCA, let length = constraints.pathLength {
                text += length == 0 ? ", can't issue other CAs" : ", up to \(length) CAs below it"
            }
            rows.append(Row(label: "Basic constraints", value: text))
        }
        rows.append(Row(label: "Serial number", value: cert.serialNumber, monospaced: true))
        rows.append(Row(label: "SHA-256", value: halves(cert.sha256Fingerprint), monospaced: true))
        rows.append(Row(label: "SHA-1", value: cert.sha1Fingerprint, monospaced: true))
        if cert.version != 3 { rows.append(Row(label: "Version", value: "X.509 v\(cert.version)")) }

        let title = number.map { "\($0). \(name)" } ?? name
        return Card(symbol: "checkmark.seal", title: title, badges: badges, rows: rows)
    }

    private static func card(for request: CertificateRequest) -> Card {
        var rows = [
            Row(label: "Subject", value: request.subject.summary),
            Row(label: "Public key", value: request.publicKey.summary),
            Row(label: "Signature", value: request.signatureAlgorithm),
        ]
        if !request.requestedNames.isEmpty {
            rows.append(Row(label: "Requested names", value: request.requestedNames.joined(separator: "\n")))
        }
        if !request.keyUsage.isEmpty {
            rows.append(Row(label: "Key usage", value: request.keyUsage.joined(separator: ", ")))
        }
        if !request.extendedKeyUsage.isEmpty {
            rows.append(Row(label: "Extended key usage", value: request.extendedKeyUsage.joined(separator: ", ")))
        }
        let name = request.subject.commonName.map { "Request for \($0)" } ?? "Certificate request"
        return Card(symbol: "doc.badge.ellipsis", title: name, rows: rows)
    }

    private static func card(for key: PrivateKeySummary) -> Card {
        var rows = [Row(label: "Type", value: key.key?.summary ?? "Unknown until unlocked")]
        rows.append(Row(label: "Format", value: key.format))
        if let cipher = key.encryption {
            let protection = key.opensWithEmptyPassword ? "Encrypted with an empty password (\(cipher))" : "Password protected (\(cipher))"
            rows.append(Row(label: "Protection", value: protection, tone: key.opensWithEmptyPassword ? .caution : .normal))
        } else {
            rows.append(Row(label: "Protection", value: "Not encrypted", tone: .caution))
        }
        return Card(symbol: "key.fill", title: "Private key", rows: rows)
    }

    private static func card(for contents: PKCS12Contents) -> Card {
        var rows: [Row] = []
        if contents.isPasswordProtected {
            var locked: [String] = []
            if contents.lockedSections > 0 { locked.append("certificates") }
            let lockedKeys = contents.keys.filter { $0.key == nil }.count
            if lockedKeys > 0 { locked.append(count(lockedKeys, "private key", "private keys")) }
            rows.append(Row(label: "Protection", value: "Password protected", tone: .caution))
            rows.append(Row(label: "Locked", value: locked.joined(separator: " and ").capitalizedFirst))
            if !contents.certificates.isEmpty {
                rows.append(Row(label: "Readable", value: count(contents.certificates.count, "certificate", "certificates")
                                + ", shown below"))
            }
        } else if contents.opensWithEmptyPassword {
            rows.append(Row(label: "Protection", value: "Empty password", tone: .caution))
        } else {
            rows.append(Row(label: "Protection", value: "Not encrypted", tone: .caution))
        }
        if !contents.friendlyNames.isEmpty {
            rows.append(Row(label: contents.friendlyNames.count == 1 ? "Name" : "Names",
                            value: contents.friendlyNames.joined(separator: "\n")))
        }
        let contained = [
            contents.certificates.isEmpty ? nil : count(contents.certificates.count, "certificate", "certificates"),
            contents.keys.isEmpty ? nil : count(contents.keys.count, "private key", "private keys"),
        ].compactMap { $0 }
        if !contained.isEmpty, !contents.isPasswordProtected {
            rows.append(Row(label: "Contains", value: contained.joined(separator: ", ")))
        }
        if !contents.encryption.isEmpty {
            rows.append(Row(label: "Encryption", value: contents.encryption.joined(separator: ", ")))
        }
        if let integrity = contents.integrity {
            rows.append(Row(label: "Integrity", value: integrity))
        }
        let symbol = contents.isPasswordProtected ? "lock.fill" : "lock.open"
        return Card(symbol: symbol, title: "PKCS #12 archive", rows: rows)
    }

    private static func statusText(_ status: ValidityStatus) -> (String, Tone) {
        switch status {
        case .valid(let days):
            if days == 0 { return ("Valid, expires today", .caution) }
            let text = "Valid, expires in \(count(days, "day", "days"))"
            return (text, days <= 30 ? .caution : .good)
        case .expired(let days):
            return (days == 0 ? "Expired today" : "Expired \(count(days, "day", "days")) ago", .bad)
        case .notYetValid(let days):
            return (days == 0 ? "Not valid until later today" : "Not valid yet, starts in \(count(days, "day", "days"))", .bad)
        }
    }

    /// A SHA-256 fingerprint is too long for one line at most widths; split
    /// it in the middle so it never wraps mid-byte.
    private static func halves(_ fingerprint: String) -> String {
        let bytes = fingerprint.split(separator: ":")
        guard bytes.count > 20 else { return fingerprint }
        let middle = bytes.count / 2
        return bytes[..<middle].joined(separator: ":") + ":\n" + bytes[middle...].joined(separator: ":")
    }

    private static func date(_ value: Date) -> String {
        value.formatted(date: .abbreviated, time: .shortened)
    }

    private static func count(_ n: Int, _ singular: String, _ plural: String) -> String {
        "\(n.formatted()) \(n == 1 ? singular : plural)"
    }

    /// "DH PARAMETERS" → "DH parameters".
    private static func sentenceCase(_ label: String) -> String {
        let words = label.split(separator: " ").map(String.init)
        guard let first = words.first else { return label }
        return ([first] + words.dropFirst().map { $0.count <= 3 ? $0 : $0.lowercased() }).joined(separator: " ")
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Views

private struct CertificateFileView: View {
    let model: CertificateCards
    let icon: NSImage

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 14) {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.title)
                            .font(.title2.weight(.semibold))
                            .textSelection(.enabled)
                        Text(model.subtitle)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(model.cards) { card in
                    CardView(card: card)
                }
            }
            .padding(20)
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct CardView: View {
    let card: CertificateCards.Card

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: card.symbol)
                    .foregroundStyle(.secondary)
                Text(card.title)
                    .font(.headline)
                    .textSelection(.enabled)
                ForEach(card.badges, id: \.self) { badge in
                    Text(badge)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(.separator))
                }
            }
            if !card.rows.isEmpty {
                GroupBox {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
                        ForEach(card.rows) { row in
                            GridRow {
                                Text(row.label)
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 120, alignment: .trailing)
                                    .gridColumnAlignment(.trailing)
                                value(row)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
    }

    @ViewBuilder
    private func value(_ row: CertificateCards.Row) -> some View {
        let text = Text(row.value)
            .font(row.monospaced ? .system(.callout, design: .monospaced) : .body)
            .textSelection(.enabled)
        switch row.tone {
        case .normal:
            text
        case .good, .caution, .bad:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(color(row.tone))
                    .frame(width: 8, height: 8)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                text.foregroundStyle(row.tone == .bad ? color(.bad) : Color.primary)
            }
        }
    }

    private func color(_ tone: CertificateCards.Tone) -> Color {
        switch tone {
        case .good: return Color(nsColor: .systemGreen)
        case .caution: return Color(nsColor: .systemOrange)
        case .bad: return Color(nsColor: .systemRed)
        case .normal: return .primary
        }
    }
}
