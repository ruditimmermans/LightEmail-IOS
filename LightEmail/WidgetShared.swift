import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

struct WidgetEmailSummary: Codable, Identifiable, Hashable, Sendable {
    var uid: Int
    var folder: String
    var senderName: String
    var subject: String
    var date: Date?
    var isRead: Bool
    var hasAttachments: Bool

    var id: String { "\(folder)#\(uid)" }
}

struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let maxMessages = 8

    var isConfigured: Bool
    var accountEmail: String
    var unreadCount: Int
    var totalCount: Int
    var messages: [WidgetEmailSummary]
    var updatedAt: Date
    var useColorMode: Bool
    var blackMode: Bool
    var showPreviews: Bool

    static func empty(
        useColorMode: Bool = false,
        blackMode: Bool = false,
        showPreviews: Bool = true,
        updatedAt: Date = Date()
    ) -> WidgetSnapshot {
        WidgetSnapshot(
            isConfigured: false,
            accountEmail: "",
            unreadCount: 0,
            totalCount: 0,
            messages: [],
            updatedAt: updatedAt,
            useColorMode: useColorMode,
            blackMode: blackMode,
            showPreviews: showPreviews
        )
    }

    static func make(
        isConfigured: Bool,
        accountEmail: String,
        unreadCount: Int,
        totalCount: Int,
        messages: [WidgetEmailSummary],
        useColorMode: Bool,
        blackMode: Bool,
        showPreviews: Bool,
        updatedAt: Date = Date()
    ) -> WidgetSnapshot {
        guard isConfigured else {
            return .empty(
                useColorMode: useColorMode,
                blackMode: blackMode,
                showPreviews: showPreviews,
                updatedAt: updatedAt
            )
        }
        let storedMessages = showPreviews ? Array(messages.prefix(maxMessages)) : []
        return WidgetSnapshot(
            isConfigured: true,
            accountEmail: accountEmail,
            unreadCount: max(0, unreadCount),
            totalCount: max(0, totalCount),
            messages: storedMessages,
            updatedAt: updatedAt,
            useColorMode: useColorMode,
            blackMode: blackMode,
            showPreviews: showPreviews
        )
    }

    /// Compares all visible snapshot data while ignoring `updatedAt`, so unchanged
    /// syncs do not consume iOS WidgetKit's daily timeline reload budget.
    func contentMatches(_ other: WidgetSnapshot) -> Bool {
        isConfigured == other.isConfigured &&
        accountEmail == other.accountEmail &&
        unreadCount == other.unreadCount &&
        totalCount == other.totalCount &&
        messages == other.messages &&
        useColorMode == other.useColorMode &&
        blackMode == other.blackMode &&
        showPreviews == other.showPreviews
    }
}

enum WidgetDeepLink: Equatable, Hashable, Sendable {
    static let scheme = "lightmail"

    case inbox
    case compose
    case email(uid: Int)

    var url: URL {
        switch self {
        case .inbox:
            return URL(string: "\(Self.scheme)://inbox")!
        case .compose:
            return URL(string: "\(Self.scheme)://compose")!
        case .email(let uid):
            return URL(string: "\(Self.scheme)://email/\(uid)")!
        }
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        let host = (url.host ?? "").lowercased()
        switch host {
        case "inbox", "":
            self = .inbox
        case "compose":
            self = .compose
        case "email":
            let parts = url.pathComponents.filter { $0 != "/" }
            if let first = parts.first, let uid = Int(first), uid > 0 {
                self = .email(uid: uid)
            } else {
                self = .inbox
            }
        default:
            return nil
        }
    }
}

enum WidgetStore {
    static let defaultAppGroupIdentifier = "group.com.light.lightemail"
    static let widgetKind = "LightMailInboxWidget"
    static let snapshotFileName = "widget-snapshot.json"

    /// Resolves the active App Group container directory.
    /// Supports both standard Xcode signing and sideload resigners (AltStore, SideStore, BariStore)
    /// that remap App Group identifiers in `ALTAppGroups` or `embedded.mobileprovision`.
    static func sharedContainerDirectory(fileManager: FileManager = .default) -> URL? {
        for candidate in candidateAppGroupIdentifiers() {
            if let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: candidate) {
                return url
            }
        }
        return nil
    }

    static func candidateAppGroupIdentifiers(bundle: Bundle = .main) -> [String] {
        var candidates: [String] = []
        func appendUnique(_ id: String) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !candidates.contains(trimmed) {
                candidates.append(trimmed)
            }
        }

        if let altGroups = bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            for group in altGroups { appendUnique(group) }
        }

        if let provisionURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let provisionData = try? Data(contentsOf: provisionURL) {
            for group in parseAppGroups(fromMobileProvisionData: provisionData) {
                appendUnique(group)
            }
        }

        if let bundleID = bundle.bundleIdentifier, !bundleID.isEmpty {
            let mainBundleID: String
            if bundleID.hasSuffix(".widget") {
                mainBundleID = String(bundleID.dropLast(".widget".count))
            } else {
                mainBundleID = bundleID
            }
            if !mainBundleID.isEmpty {
                appendUnique("group.\(mainBundleID)")
            }
        }

        appendUnique(defaultAppGroupIdentifier)
        return candidates
    }

    /// Extracts `com.apple.security.application-groups` entries from a CMS-signed
    /// `embedded.mobileprovision` blob.
    static func parseAppGroups(fromMobileProvisionData data: Data) -> [String] {
        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return []
        }
        let plistData = data[startRange.lowerBound..<endRange.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @discardableResult
    static func save(_ snapshot: WidgetSnapshot, in directory: URL? = nil, fileManager: FileManager = .default) -> Bool {
        guard let dir = directory ?? sharedContainerDirectory(fileManager: fileManager) else { return false }
        let fileURL = dir.appendingPathComponent(snapshotFileName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return false }
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    static func load(from directory: URL? = nil, fileManager: FileManager = .default) -> WidgetSnapshot? {
        guard let dir = directory ?? sharedContainerDirectory(fileManager: fileManager) else { return nil }
        let fileURL = dir.appendingPathComponent(snapshotFileName)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    static func clear(in directory: URL? = nil, fileManager: FileManager = .default) {
        guard let dir = directory ?? sharedContainerDirectory(fileManager: fileManager) else { return }
        try? fileManager.removeItem(at: dir.appendingPathComponent(snapshotFileName))
    }

    static func reloadTimelines() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        #endif
    }
}
