import Foundation
import UIKit

/// Manages optional APNs registration and wakes inbox sync on silent remote notifications.
/// No email credentials or message contents are ever sent to a push relay — only the APNs
/// device token, bundle identifier, account address, and environment name.
@MainActor
final class PushNotificationManager: ObservableObject {
    static let shared = PushNotificationManager()

    enum RegistrationStatus: Equatable {
        case idle
        case registering
        case registered
        case relayNotConfigured
        case failed(String)
    }

    @Published private(set) var deviceTokenHex: String?
    @Published private(set) var status: RegistrationStatus = .idle

    private let tokenDefaultsKey = "apnsDeviceToken"

    private init() {
        deviceTokenHex = UserDefaults.standard.string(forKey: tokenDefaultsKey)
    }

    private var apnsEnvironment: String {
        #if DEBUG
        return "development"
        #else
        return "production"
        #endif
    }

    func registerForRemoteNotificationsIfEnabled(settings: AppSettings) {
        guard settings.isConfigured,
              settings.enableNotifications,
              settings.enablePushNotifications else {
            return
        }
        status = .registering
        UIApplication.shared.registerForRemoteNotifications()
    }

    func didRegisterForRemoteNotifications(deviceToken: Data, settings: AppSettings) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        deviceTokenHex = hex
        UserDefaults.standard.set(hex, forKey: tokenDefaultsKey)
        guard settings.enablePushNotifications else { return }
        Task { await syncRegistration(settings: settings) }
    }

    func didFailToRegisterForRemoteNotifications(error: Error) {
        status = .failed(error.localizedDescription)
    }

    /// Registers the current APNs device token with the configured self-hosted push relay.
    func syncRegistration(settings: AppSettings) async {
        guard settings.enablePushNotifications else { return }
        guard let url = Self.validatedRelayURL(settings.pushRelayURL) else {
            status = .relayNotConfigured
            return
        }
        guard let token = deviceTokenHex, !token.isEmpty else {
            registerForRemoteNotificationsIfEnabled(settings: settings)
            return
        }
        let bundleId = Bundle.main.bundleIdentifier ?? "com.light.lightemail"
        let payload = RegistrationPayload(
            deviceToken: token,
            bundleId: bundleId,
            account: settings.account.email,
            environment: apnsEnvironment
        )
        do {
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let authToken = settings.pushRelayAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !authToken.isEmpty {
                request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try JSONEncoder().encode(payload)
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                status = .failed(String(localized: "Relay returned HTTP \(http.statusCode)"))
                return
            }
            status = .registered
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Best-effort unregistration when disabling push or removing the account.
    func unregister(relayURL: String, authToken: String, accountEmail: String) async {
        guard let token = deviceTokenHex, !token.isEmpty,
              let url = Self.validatedRelayURL(relayURL) else {
            status = .idle
            return
        }
        let payload = UnregistrationPayload(deviceToken: token, account: accountEmail)
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trimmedAuth = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuth.isEmpty {
            request.setValue("Bearer \(trimmedAuth)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try? JSONEncoder().encode(payload)
        _ = try? await URLSession.shared.data(for: request)
        status = .idle
    }

    /// Handles an incoming silent/background APNs wake push by syncing the inbox directly over IMAP.
    func handleRemoteNotification(userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard MailService.shared.settings.isConfigured else { return .noData }
        guard let newCount = await MailService.shared.syncInboxNewUnreadCount() else {
            return .failed
        }
        return newCount > 0 ? .newData : .noData
    }

    static func validatedRelayURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    private struct RegistrationPayload: Encodable {
        let deviceToken: String
        let bundleId: String
        let account: String
        let environment: String
    }

    private struct UnregistrationPayload: Encodable {
        let deviceToken: String
        let account: String
    }
}
