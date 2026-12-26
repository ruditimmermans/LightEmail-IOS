import SwiftUI

enum ThemeMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// User preferences. Only the password lives in the Keychain; everything else is UserDefaults.
final class AppSettings: ObservableObject {
    static let postGreen = Color(red: 0x75 / 255, green: 0xB1 / 255, blue: 0x28 / 255)
    private let defaults = UserDefaults.standard

    @Published var account: Account { didSet { save(account, key: "account") } }
    @Published var themeMode: ThemeMode { didSet { defaults.set(themeMode.rawValue, forKey: "themeMode") } }
    @Published var blackMode: Bool { didSet { defaults.set(blackMode, forKey: "blackMode") } }
    @Published var useColorMode: Bool { didSet { defaults.set(useColorMode, forKey: "useColorMode") } }
    @Published var textSize: Double { didSet { defaults.set(textSize, forKey: "textSize") } }
    @Published var headerTextSize: Double { didSet { defaults.set(headerTextSize, forKey: "headerTextSize") } }
    @Published var signature: String { didSet { defaults.set(signature, forKey: "signature") } }
    @Published var requireLock: Bool { didSet { defaults.set(requireLock, forKey: "requireLock") } }
    @Published var enableNotifications: Bool { didSet { defaults.set(enableNotifications, forKey: "enableNotifications") } }
    @Published var enablePushNotifications: Bool { didSet { defaults.set(enablePushNotifications, forKey: "enablePushNotifications") } }
    @Published var pushRelayURL: String { didSet { defaults.set(pushRelayURL, forKey: "pushRelayURL") } }

    var password: String {
        get { Keychain.get("password") }
        set { Keychain.set(newValue, for: "password"); objectWillChange.send() }
    }

    /// Optional bearer token for authenticating with a self-hosted push relay. Stored in Keychain.
    var pushRelayAuthToken: String {
        get { Keychain.get("pushRelayAuthToken") }
        set { Keychain.set(newValue, for: "pushRelayAuthToken"); objectWillChange.send() }
    }

    var accent: Color { useColorMode ? Self.postGreen : .primary }
    var isBlack: Bool { blackMode && themeMode != .light }

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "account"), let acc = try? JSONDecoder().decode(Account.self, from: data) {
            account = acc
        } else { account = Account() }
        themeMode = ThemeMode(rawValue: d.string(forKey: "themeMode") ?? "") ?? .system
        blackMode = d.bool(forKey: "blackMode")
        useColorMode = d.bool(forKey: "useColorMode")
        textSize = d.object(forKey: "textSize") as? Double ?? 16
        headerTextSize = d.object(forKey: "headerTextSize") as? Double ?? 18
        signature = d.string(forKey: "signature") ?? ""
        enableNotifications = d.object(forKey: "enableNotifications") as? Bool ?? true
        enablePushNotifications = d.bool(forKey: "enablePushNotifications")
        pushRelayURL = d.string(forKey: "pushRelayURL") ?? ""
        requireLock = d.object(forKey: "requireLock") as? Bool ?? true
    }

    private func save(_ account: Account, key: String) {
        if let data = try? JSONEncoder().encode(account) { defaults.set(data, forKey: key) }
    }

    var isConfigured: Bool { account.isConfigured && !password.isEmpty }

    // MARK: Backup (password and relay auth token are intentionally never exported)

    struct Backup: Codable {
        var account: Account
        var themeMode: String
        var blackMode: Bool
        var useColorMode: Bool
        var textSize: Double
        var headerTextSize: Double
        var signature: String
        var contacts: [Contact]
        var enablePushNotifications: Bool?
        var pushRelayURL: String?
    }

    func makeBackup(contacts: [Contact]) -> Backup {
        Backup(account: account, themeMode: themeMode.rawValue, blackMode: blackMode, useColorMode: useColorMode,
               textSize: textSize, headerTextSize: headerTextSize, signature: signature, contacts: contacts,
               enablePushNotifications: enablePushNotifications, pushRelayURL: pushRelayURL)
    }

    func apply(_ b: Backup) {
        account = b.account
        themeMode = ThemeMode(rawValue: b.themeMode) ?? .system
        blackMode = b.blackMode
        useColorMode = b.useColorMode
        textSize = b.textSize
        headerTextSize = b.headerTextSize
        signature = b.signature
        if let enablePush = b.enablePushNotifications { enablePushNotifications = enablePush }
        if let relayURL = b.pushRelayURL { pushRelayURL = relayURL }
    }
}

/// Simple JSON persistence in Application Support (the local message cache and address book).
struct LocalStore {
    private static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("LightEmail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func load<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func save<T: Encodable>(_ value: T, name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: directory.appendingPathComponent(name),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    static var attachmentsDirectory: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
