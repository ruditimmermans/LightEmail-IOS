import SwiftUI
import UIKit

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

    var onWidgetPreferencesChanged: (() -> Void)?

    @Published var account: Account { didSet { save(account, key: "account"); onWidgetPreferencesChanged?() } }
    @Published var themeMode: ThemeMode { didSet { defaults.set(themeMode.rawValue, forKey: "themeMode") } }
    @Published var blackMode: Bool { didSet { defaults.set(blackMode, forKey: "blackMode"); onWidgetPreferencesChanged?() } }
    @Published var useColorMode: Bool { didSet { defaults.set(useColorMode, forKey: "useColorMode"); onWidgetPreferencesChanged?() } }
    @Published var textSize: Double { didSet { defaults.set(textSize, forKey: "textSize") } }
    @Published var headerTextSize: Double { didSet { defaults.set(headerTextSize, forKey: "headerTextSize") } }
    @Published var signature: String { didSet { defaults.set(signature, forKey: "signature") } }
    @Published var usePhotoSignature: Bool { didSet { defaults.set(usePhotoSignature, forKey: "usePhotoSignature") } }
    @Published var signaturePhotoWidth: Double { didSet { defaults.set(signaturePhotoWidth, forKey: "signaturePhotoWidth") } }
    @Published private(set) var signatureImage: SignatureImage?
    @Published private(set) var signaturePreviewImage: UIImage?
    @Published var requireLock: Bool { didSet { defaults.set(requireLock, forKey: "requireLock") } }
    @Published var showWidgetPreviews: Bool { didSet { defaults.set(showWidgetPreviews, forKey: "showWidgetPreviews"); onWidgetPreferencesChanged?() } }
    @Published var enableNotifications: Bool { didSet { defaults.set(enableNotifications, forKey: "enableNotifications") } }
    @Published var backgroundKeepAlive: Bool { didSet { defaults.set(backgroundKeepAlive, forKey: "backgroundKeepAlive") } }
    @Published var notifyOnForceClose: Bool { didSet { defaults.set(notifyOnForceClose, forKey: "notifyOnForceClose") } }

    private var cachedPassword: String = ""

    var password: String {
        get {
            if !cachedPassword.isEmpty {
                return cachedPassword
            }
            let pass = Keychain.get("password")
            if !pass.isEmpty {
                cachedPassword = pass
            }
            return pass
        }
        set {
            cachedPassword = newValue
            Keychain.set(newValue, for: "password")
            objectWillChange.send()
        }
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
        usePhotoSignature = d.bool(forKey: "usePhotoSignature")
        signaturePhotoWidth = d.object(forKey: "signaturePhotoWidth") as? Double ?? 200
        let loadedSignatureImage = LocalStore.load(SignatureImage.self, name: Self.signatureImageFileName)
        signatureImage = loadedSignatureImage
        signaturePreviewImage = loadedSignatureImage.flatMap { UIImage(data: $0.data) }
        enableNotifications = d.object(forKey: "enableNotifications") as? Bool ?? true
        backgroundKeepAlive = d.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        notifyOnForceClose = d.bool(forKey: "notifyOnForceClose")
        requireLock = d.object(forKey: "requireLock") as? Bool ?? true
        showWidgetPreviews = d.object(forKey: "showWidgetPreviews") as? Bool ?? true
        Keychain.ensureAccessibleAfterFirstUnlock("password")
        let pass = Keychain.get("password")
        if !pass.isEmpty {
            cachedPassword = pass
        }
    }

    private func save(_ account: Account, key: String) {
        if let data = try? JSONEncoder().encode(account) { defaults.set(data, forKey: key) }
    }

    private static let signatureImageFileName = "signature-image.json"

    var activeSignatureImage: SignatureImage? {
        usePhotoSignature ? signatureImage : nil
    }

    func setSignatureImage(_ image: SignatureImage?) {
        signatureImage = image
        signaturePreviewImage = image.flatMap { UIImage(data: $0.data) }
        if let image {
            LocalStore.save(image, name: Self.signatureImageFileName)
        } else {
            LocalStore.remove(name: Self.signatureImageFileName)
        }
    }

    func clearSignatureImage() {
        setSignatureImage(nil)
    }

    func inlineSignatureImage() -> InlineImage? {
        guard let img = activeSignatureImage else { return nil }
        let targetWidth = max(40, Int(signaturePhotoWidth.rounded()))
        let displayWidth = img.pixelWidth > 0 ? min(targetWidth, img.pixelWidth) : targetWidth
        return InlineImage(
            contentId: "signature-\(UUID().uuidString)@lightemail",
            fileName: img.fileName,
            mimeType: img.mimeType,
            data: img.data,
            displayWidth: displayWidth,
            altText: "Signature"
        )
    }

    var isConfigured: Bool { account.isConfigured && !password.isEmpty }

    // MARK: Backup (password is intentionally never exported)

    struct Backup: Codable {
        var account: Account
        var themeMode: String
        var blackMode: Bool
        var useColorMode: Bool
        var textSize: Double
        var headerTextSize: Double
        var signature: String
        var usePhotoSignature: Bool?
        var signaturePhotoWidth: Double?
        var signatureImage: SignatureImage?
        var showWidgetPreviews: Bool?
        var contacts: [Contact]
    }

    func makeBackup(contacts: [Contact]) -> Backup {
        Backup(account: account, themeMode: themeMode.rawValue, blackMode: blackMode, useColorMode: useColorMode,
               textSize: textSize, headerTextSize: headerTextSize, signature: signature,
               usePhotoSignature: usePhotoSignature, signaturePhotoWidth: signaturePhotoWidth,
               signatureImage: signatureImage, showWidgetPreviews: showWidgetPreviews, contacts: contacts)
    }

    func apply(_ b: Backup) {
        var cleanAccount = b.account
        if !(1...65535).contains(cleanAccount.imapPort) {
            cleanAccount.imapPort = cleanAccount.imapSecurity == .sslTls ? 993 : 143
        }
        if !(1...65535).contains(cleanAccount.smtpPort) {
            cleanAccount.smtpPort = cleanAccount.smtpSecurity == .sslTls ? 465 : 587
        }
        account = cleanAccount
        themeMode = ThemeMode(rawValue: b.themeMode) ?? .system
        blackMode = b.blackMode
        useColorMode = b.useColorMode
        textSize = min(max(b.textSize.isFinite ? b.textSize : 16, 12), 28)
        headerTextSize = min(max(b.headerTextSize.isFinite ? b.headerTextSize : 18, 12), 30)
        signature = b.signature
        usePhotoSignature = b.usePhotoSignature ?? false
        let width = b.signaturePhotoWidth ?? 200
        signaturePhotoWidth = min(max(width.isFinite ? width : 200, 80), 400)
        showWidgetPreviews = b.showWidgetPreviews ?? true
        setSignatureImage(b.signatureImage)
    }
}

enum SignatureImageProcessor {
    static func prepare(from rawData: Data, maxDimension: CGFloat = 800) -> SignatureImage? {
        guard let image = UIImage(data: rawData) else { return nil }
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let longest = max(pixelWidth, pixelHeight)
        let factor = longest > maxDimension ? maxDimension / longest : 1.0
        let targetWidth = max(1, Int((pixelWidth * factor).rounded()))
        let targetHeight = max(1, Int((pixelHeight * factor).rounded()))
        let targetSize = CGSize(width: targetWidth, height: targetHeight)

        let hasAlpha: Bool = {
            guard let alphaInfo = image.cgImage?.alphaInfo else { return false }
            switch alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                return true
            default:
                return false
            }
        }()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = !hasAlpha
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        if hasAlpha, let png = rendered.pngData() {
            return SignatureImage(
                fileName: "signature.png",
                mimeType: "image/png",
                data: png,
                pixelWidth: targetWidth,
                pixelHeight: targetHeight
            )
        }
        guard let jpeg = rendered.jpegData(compressionQuality: 0.85) else { return nil }
        return SignatureImage(
            fileName: "signature.jpg",
            mimeType: "image/jpeg",
            data: jpeg,
            pixelWidth: targetWidth,
            pixelHeight: targetHeight
        )
    }
}

/// Simple JSON persistence in Application Support (the local message cache and address book).
struct LocalStore {
    private static let ioQueue = DispatchQueue(label: "com.light.lightemail.localstore", qos: .utility)

    private static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LightEmail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: dir.path)
        return dir
    }()

    static func load<T: Decodable>(_ type: T.Type, name: String) -> T? {
        ioQueue.sync {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
    }

    static func save<T: Encodable>(_ value: T, name: String) {
        ioQueue.sync {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: directory.appendingPathComponent(name),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func saveAsync<T: Encodable & Sendable>(_ value: T, name: String) {
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: directory.appendingPathComponent(name),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func remove(name: String) {
        ioQueue.sync {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    static var attachmentsDirectory: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func clearAttachmentsDirectory() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }
}
