import Foundation
import Security

struct EmailMessage: Codable, Identifiable, Hashable, Sendable {
    var uid: Int
    var folder: String
    var subject: String
    var sender: String
    var replyTo: String?
    var to: String?
    var cc: String?
    var date: Date?
    var text: String = ""
    var html: String?
    var isRead: Bool
    var hasAttachments: Bool
    var contentLoaded: Bool = false
    var attachments: [AttachmentInfo] = []

    var id: String { "\(folder)#\(uid)" }
}

struct AttachmentInfo: Codable, Hashable, Identifiable, Sendable {
    var partIndex: String
    var fileName: String
    var mimeType: String
    var size: Int
    var id: String { partIndex }
}

struct Contact: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var email: String
}

struct FolderInfo: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var messageCount: Int
    var unreadCount: Int
    var id: String { name }

    var displayName: String {
        let decoded = ImapFolders.decode(name)
        return decoded.split(whereSeparator: { "/.".contains($0) }).last.map(String.init) ?? decoded
    }
}

enum SecurityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case sslTls
    case startTls

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sslTls: return "SSL/TLS"
        case .startTls: return "STARTTLS"
        }
    }
}

struct Account: Codable, Equatable, Sendable {
    var email = ""
    var imapHost = ""
    var imapPort = 993
    var imapSecurity: SecurityMode = .sslTls
    var smtpHost = ""
    var smtpPort = 465
    var smtpSecurity: SecurityMode = .sslTls
    var senderName = ""
    var isConfigured: Bool { !email.isEmpty && !imapHost.isEmpty && !smtpHost.isEmpty }
}

extension Account {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        imapHost = try c.decodeIfPresent(String.self, forKey: .imapHost) ?? ""
        imapPort = try c.decodeIfPresent(Int.self, forKey: .imapPort) ?? 993
        imapSecurity = try c.decodeIfPresent(SecurityMode.self, forKey: .imapSecurity) ?? .sslTls
        smtpHost = try c.decodeIfPresent(String.self, forKey: .smtpHost) ?? ""
        let decodedSmtpPort = try c.decodeIfPresent(Int.self, forKey: .smtpPort) ?? 465
        smtpPort = decodedSmtpPort
        smtpSecurity = try c.decodeIfPresent(SecurityMode.self, forKey: .smtpSecurity)
            ?? (decodedSmtpPort == 465 ? .sslTls : .startTls)
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
    }
}

struct EmailProvider: Identifiable, Hashable {
    let id: String
    let name: String
    let domains: [String]
    let imapHost: String
    let imapPort: Int
    let imapSecurity: SecurityMode
    let smtpHost: String
    let smtpPort: Int
    let smtpSecurity: SecurityMode
    let setupNote: String?

    static let presets: [EmailProvider] = [
        EmailProvider(
            id: "posteo",
            name: "Posteo",
            domains: [
                "posteo.de", "posteo.net", "posteo.org", "posteo.at", "posteo.ch",
                "posteo.eu", "posteo.nl", "posteo.be", "posteo.uk", "posteo.co.uk",
                "posteo.me", "posteo.com", "posteo.info", "posteo.fr", "posteo.es",
                "posteo.it", "posteo.pl", "posteo.se", "posteo.no", "posteo.dk",
                "posteo.fi", "posteo.ie", "posteo.cz", "posteo.hu", "posteo.gr",
                "posteo.pt", "posteo.ro", "posteo.lu", "posteo.is", "posteo.li",
                "posteo.us", "posteo.ca", "posteo.jp"
            ],
            imapHost: "posteo.de",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "posteo.de",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: nil
        ),
        EmailProvider(
            id: "gmail",
            name: "Gmail",
            domains: ["gmail.com", "googlemail.com"],
            imapHost: "imap.gmail.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.gmail.com",
            smtpPort: 465,
            smtpSecurity: .sslTls,
            setupNote: "Requires IMAP enabled in Gmail and a Google App Password (with 2-Step Verification enabled)."
        ),
        EmailProvider(
            id: "mailfence",
            name: "Mailfence",
            domains: ["mailfence.com"],
            imapHost: "imap.mailfence.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.mailfence.com",
            smtpPort: 465,
            smtpSecurity: .sslTls,
            setupNote: "Requires a paid Mailfence plan with IMAP/SMTP enabled. Use a service-specific password if 2FA is enabled."
        ),
        EmailProvider(
            id: "mail_ch",
            name: "Mail.ch",
            domains: ["mail.ch"],
            imapHost: "imap.mail.ch",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.mail.ch",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: nil
        ),
        EmailProvider(
            id: "mailbox_org",
            name: "Mailbox.org",
            domains: ["mailbox.org"],
            imapHost: "imap.mailbox.org",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.mailbox.org",
            smtpPort: 465,
            smtpSecurity: .sslTls,
            setupNote: nil
        ),
        EmailProvider(
            id: "icloud",
            name: "iCloud Mail",
            domains: ["icloud.com", "me.com", "mac.com"],
            imapHost: "imap.mail.me.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.mail.me.com",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: "Requires an App-Specific Password created in your Apple Account settings."
        ),
        EmailProvider(
            id: "fastmail",
            name: "Fastmail",
            domains: [
                "fastmail.com", "fastmail.fm", "fastmail.org", "fastmail.net",
                "fastmail.de", "fastmail.nl", "fastmail.co.uk", "fastmail.us"
            ],
            imapHost: "imap.fastmail.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.fastmail.com",
            smtpPort: 465,
            smtpSecurity: .sslTls,
            setupNote: "Requires an app password created in your Fastmail settings."
        ),
        EmailProvider(
            id: "infomaniak",
            name: "Infomaniak",
            domains: ["ik.me", "ikmail.com", "etik.com", "infomaniak.com", "infomaniak.ch"],
            imapHost: "mail.infomaniak.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "mail.infomaniak.com",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: nil
        ),
        EmailProvider(
            id: "gmx_net",
            name: "GMX (.net / .de / .at / .ch)",
            domains: ["gmx.net", "gmx.de", "gmx.at", "gmx.ch", "gmx.eu", "gmx.info", "gmx.org"],
            imapHost: "imap.gmx.net",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "mail.gmx.net",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: "Enable IMAP/SMTP access in your GMX webmail settings first."
        ),
        EmailProvider(
            id: "gmx_com",
            name: "GMX (.com)",
            domains: ["gmx.com", "gmx.us", "gmx.co.uk", "gmx.fr", "gmx.es"],
            imapHost: "imap.gmx.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "mail.gmx.com",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: "Enable IMAP/SMTP access in your GMX webmail settings first."
        ),
        EmailProvider(
            id: "web_de",
            name: "WEB.DE",
            domains: ["web.de"],
            imapHost: "imap.web.de",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.web.de",
            smtpPort: 587,
            smtpSecurity: .startTls,
            setupNote: "Enable IMAP/SMTP access in your WEB.DE webmail settings first."
        ),
        EmailProvider(
            id: "yahoo",
            name: "Yahoo Mail",
            domains: ["yahoo.com", "yahoo.de", "yahoo.co.uk", "yahoo.fr", "yahoo.nl", "ymail.com"],
            imapHost: "imap.mail.yahoo.com",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "smtp.mail.yahoo.com",
            smtpPort: 465,
            smtpSecurity: .sslTls,
            setupNote: "Requires a Yahoo App Password created in your account security settings."
        ),
    ]

    func matches(
        imapHost: String,
        imapPort: Int,
        imapSecurity: SecurityMode,
        smtpHost: String,
        smtpPort: Int,
        smtpSecurity: SecurityMode
    ) -> Bool {
        imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == self.imapHost
            && imapPort == self.imapPort
            && imapSecurity == self.imapSecurity
            && smtpHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == self.smtpHost
            && smtpPort == self.smtpPort
            && smtpSecurity == self.smtpSecurity
    }

    func matches(
        imapHost: String,
        imapPort: String,
        imapSecurity: SecurityMode,
        smtpHost: String,
        smtpPort: String,
        smtpSecurity: SecurityMode
    ) -> Bool {
        guard let parsedImapPort = Int(imapPort.trimmingCharacters(in: .whitespacesAndNewlines)),
              let parsedSmtpPort = Int(smtpPort.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return matches(
            imapHost: imapHost,
            imapPort: parsedImapPort,
            imapSecurity: imapSecurity,
            smtpHost: smtpHost,
            smtpPort: parsedSmtpPort,
            smtpSecurity: smtpSecurity
        )
    }

    func matches(account: Account) -> Bool {
        matches(
            imapHost: account.imapHost,
            imapPort: account.imapPort,
            imapSecurity: account.imapSecurity,
            smtpHost: account.smtpHost,
            smtpPort: account.smtpPort,
            smtpSecurity: account.smtpSecurity
        )
    }

    static func matching(email: String) -> EmailProvider? {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let atIndex = trimmed.lastIndex(of: "@") else { return nil }
        let localPart = trimmed[..<atIndex]
        let domain = String(trimmed[trimmed.index(after: atIndex)...])
        guard !localPart.isEmpty, !domain.isEmpty else { return nil }
        return presets.first { $0.domains.contains(domain) }
    }

    static func matching(account: Account) -> EmailProvider? {
        presets.first { $0.matches(account: account) }
    }

    static func matching(
        imapHost: String,
        imapPort: String,
        imapSecurity: SecurityMode,
        smtpHost: String,
        smtpPort: String,
        smtpSecurity: SecurityMode
    ) -> EmailProvider? {
        presets.first {
            $0.matches(
                imapHost: imapHost,
                imapPort: imapPort,
                imapSecurity: imapSecurity,
                smtpHost: smtpHost,
                smtpPort: smtpPort,
                smtpSecurity: smtpSecurity
            )
        }
    }
}

struct OutgoingAttachment: Identifiable {
    var id = UUID()
    var fileName: String
    var mimeType: String
    var data: Data
}

struct SignatureImage: Codable, Equatable {
    var fileName: String
    var mimeType: String
    var data: Data
    var pixelWidth: Int
    var pixelHeight: Int
}

struct InlineImage: Equatable {
    var contentId: String
    var fileName: String
    var mimeType: String
    var data: Data
    var displayWidth: Int?
    var altText: String = "Signature"
}

/// Parsed fields from an RFC 6068 `mailto:` URL.
struct MailtoDraft: Equatable {
    var to: String = ""
    var cc: String = ""
    var bcc: String = ""
    var subject: String = ""
    var body: String = ""

    init(to: String = "", cc: String = "", bcc: String = "", subject: String = "", body: String = "") {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        var toList: [String] = []
        var ccList: [String] = []
        var bccList: [String] = []
        var subjectValue = ""
        var bodyParts: [String] = []

        func appendAddresses(_ raw: String, into list: inout [String]) {
            for part in raw.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    list.append(trimmed)
                }
            }
        }

        if let path = components?.path, !path.isEmpty {
            appendAddresses(path, into: &toList)
        }
        for item in components?.queryItems ?? [] {
            let value = item.value ?? ""
            switch item.name.lowercased() {
            case "to":
                appendAddresses(value, into: &toList)
            case "cc":
                appendAddresses(value, into: &ccList)
            case "bcc":
                appendAddresses(value, into: &bccList)
            case "subject":
                if subjectValue.isEmpty { subjectValue = value }
            case "body":
                if !value.isEmpty { bodyParts.append(value) }
            default:
                break
            }
        }

        self.to = toList.joined(separator: ", ")
        self.cc = ccList.joined(separator: ", ")
        self.bcc = bccList.joined(separator: ", ")
        self.subject = subjectValue
        self.body = bodyParts.joined(separator: "\n")
    }
}

struct MailError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Keychain {
    private static let service = "com.light.lightemail"

    static func set(_ value: String, for key: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        guard !value.isEmpty else {
            SecItemDelete(base as CFDictionary)
            return
        }
        let attrs: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            for (k, v) in attrs { item[k] = v }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    /// Updates an existing Keychain entry to AfterFirstUnlock without deleting it.
    static func ensureAccessibleAfterFirstUnlock(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attrs = result as? [String: Any] else { return }
        let current = attrs[kSecAttrAccessible as String] as? String
        if current == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String) { return }
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let update: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemUpdate(match as CFDictionary, update as CFDictionary)
    }

    static func get(_ key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
