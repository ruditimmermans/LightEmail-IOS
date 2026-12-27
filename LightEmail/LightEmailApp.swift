import SwiftUI
import UIKit
import BackgroundTasks
import LocalAuthentication
import UserNotifications
import os

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let logger = Logger(subsystem: "com.light.lightemail", category: "BackgroundRefresh")

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.setMinimumBackgroundFetchInterval(UIApplication.backgroundFetchIntervalMinimum)

        let registeredRefresh = registerBackgroundTask(identifier: MailService.refreshTaskId)
        let registeredRefresh2 = registerBackgroundTask(identifier: MailService.refreshTaskId2)
        let registeredProcessing = registerBackgroundTask(identifier: MailService.processingTaskId)

        if !registeredRefresh {
            Self.logger.error("Failed to register BGAppRefreshTask identifier \(MailService.refreshTaskId, privacy: .public)")
        }
        if !registeredRefresh2 {
            Self.logger.warning("Failed to register legacy BGAppRefreshTask identifier \(MailService.refreshTaskId2, privacy: .public)")
        }
        if !registeredProcessing {
            Self.logger.warning("Failed to register BGProcessingTask identifier \(MailService.processingTaskId, privacy: .public)")
        }
        MailService.shared.setBackgroundRefreshRegistered(registeredRefresh || registeredProcessing)
        return true
    }

    private func registerBackgroundTask(identifier: String) -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { task in
            _ = MailService.submitBackgroundRefreshRequests()
            let completion = TaskCompletionGuard(task: task)
            let work = Task { @MainActor in
                let result = await MailService.shared.syncInboxWithResult(isBackground: true)
                if completion.tryBegin() {
                    MailService.shared.recordBackgroundRefreshAttempt(outcome: result.succeeded ? .success : .failed)
                    MailService.shared.scheduleBackgroundRefresh()
                    completion.finish(success: result.succeeded)
                }
            }
            task.expirationHandler = {
                work.cancel()
                if completion.tryBegin() {
                    MailService.persistBackgroundRefreshAttempt(outcome: .expired)
                    _ = MailService.submitBackgroundRefreshRequests()
                    completion.finish(success: false)
                }
            }
        }
    }

    func application(
        _ application: UIApplication,
        performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Task { @MainActor in
            let result = await MailService.shared.syncInboxWithResult(isBackground: true)
            MailService.shared.recordBackgroundRefreshAttempt(outcome: result.succeeded ? .success : .failed)
            MailService.shared.scheduleBackgroundRefresh()
            if !result.succeeded {
                completionHandler(.failed)
            } else {
                completionHandler(result.hasNewMessages ? .newData : .noData)
            }
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        MailService.shared.handleAppWillTerminate()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        return [.banner, .sound, .badge]
    }
}

@main
struct LightEmailApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var service = MailService.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLocked = true

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                    .environmentObject(service)
                    .environmentObject(service.settings)
                    .preferredColorScheme(service.settings.themeMode.colorScheme)
                    .tint(service.settings.accent)
                if isLocked && service.settings.requireLock {
                    LockView(unlock: { isLocked = false })
                        .environmentObject(service.settings)
                }
            }
            .onChange(of: service.settings.requireLock) { _, _ in isLocked = false }
            .onOpenURL { url in
                service.handleIncomingURL(url)
            }
            .task {
                if scenePhase == .active {
                    activateForegroundServices()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    isLocked = true
                    service.handleAppDidEnterBackground()
                case .active:
                    activateForegroundServices()
                default:
                    break
                }
            }
        }
    }

    private func activateForegroundServices() {
        service.requestNotificationPermission()
        service.updateAppBadge()
        service.scheduleBackgroundRefresh()
        service.handleAppDidBecomeActive()
    }
}

/// Ensures BGTask completion and outcome recording happen exactly once across async work and expiration.
private final class TaskCompletionGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private let task: BGTask

    init(task: BGTask) { self.task = task }

    func tryBegin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return false }
        started = true
        return true
    }

    func finish(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}

/// Authentication is required on launch and whenever the app returns from the background.
struct LockView: View {
    let unlock: () -> Void
    @EnvironmentObject var settings: AppSettings
    @Environment(\.scenePhase) private var scenePhase
    @State private var failed = false
    @State private var inFlight = false

    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: "lock.fill").font(.system(size: 44))
                Text("Light Mail is locked")
                if failed {
                    Button("Unlock") { authenticate() }.buttonStyle(.bordered)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { authenticate() }
        }
        .task { if scenePhase == .active { authenticate() } }
    }

    private func authenticate() {
        guard !inFlight else { return }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            unlock() // device has no passcode set; nothing to authenticate against
            return
        }
        inFlight = true
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: String(localized: "Unlock your email")) { success, _ in
            DispatchQueue.main.async {
                inFlight = false
                if success { unlock() } else { failed = true }
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Group {
            if settings.isConfigured {
                HomeView()
            } else {
                NavigationStack { AccountSetupView(isFirstRun: true) }
            }
        }
        .alert("Error", isPresented: Binding(get: { service.errorMessage != nil },
                                              set: { if !$0 { service.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(service.errorMessage ?? "")
        }
    }
}

extension View {
    /// True black backgrounds for OLED screens when "Black Mode" is enabled in dark mode.
    func themedBackground() -> some View { modifier(ThemedBackground()) }
}

struct ThemedBackground: ViewModifier {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if settings.blackMode && colorScheme == .dark {
            content.scrollContentBackground(.hidden).background(Color.black)
        } else {
            content
        }
    }
}
