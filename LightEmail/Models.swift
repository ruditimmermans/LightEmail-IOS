import Foundation
import Security

struct EmailMessage: Codable, Identifiable, Hashable {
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

struct AttachmentInfo: Codable, Hashable, Identifiable {
    var partIndex: String
    var fileName: String
    var mimeType: String
    var size: Int
    var id: String { partIndex }
}

struct Contact: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var email: String
}

struct FolderInfo: Codable, Hashable, Identifiable {
    var name: String
    var messageCount: Int
    var unreadCount: Int
    var id: String { name }

    var displayName: String {
        let decoded = ImapFolders.decode(name)
        return decoded.split(whereSeparator: { "/.".contains($0) }).last.map(String.init) ?? decoded
    }
}

enum SecurityMode: String, Codable, CaseIterable, Identifiable {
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

struct Account: Codable, Equatable {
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
