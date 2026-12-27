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

        let registeredRefresh = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: MailService.refreshTaskId,
            using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletionGuard(task: task)
            let work = Task { @MainActor in
                MailService.shared.resetActiveSyncTask()
                let success = await MailService.shared.syncInbox()
                if completion.tryBegin() {
                    MailService.shared.recordBackgroundRefreshAttempt(outcome: success ? .success : .failed)
                    MailService.shared.scheduleBackgroundRefresh()
                    completion.finish(success: success)
                }
            }
            task.expirationHandler = {
                work.cancel()
                if completion.tryBegin() {
                    MailService.shared.scheduleBackgroundRefresh()
                    MailService.persistBackgroundRefreshAttempt(outcome: .expired)
                    completion.finish(success: false)
                }
            }
        }

        _ = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: MailService.refreshTaskId2,
            using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletionGuard(task: task)
            let work = Task { @MainActor in
                MailService.shared.resetActiveSyncTask()
                let success = await MailService.shared.syncInbox()
                if completion.tryBegin() {
                    MailService.shared.recordBackgroundRefreshAttempt(outcome: success ? .success : .failed)
                    MailService.shared.scheduleBackgroundRefresh()
                    completion.finish(success: success)
                }
            }
            task.expirationHandler = {
                work.cancel()
                if completion.tryBegin() {
                    MailService.shared.scheduleBackgroundRefresh()
                    MailService.persistBackgroundRefreshAttempt(outcome: .expired)
                    completion.finish(success: false)
                }
            }
        }

        _ = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: MailService.processingTaskId,
            using: nil
        ) { task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletionGuard(task: task)
            let work = Task { @MainActor in
                MailService.shared.resetActiveSyncTask()
                let success = await MailService.shared.syncInbox()
                if completion.tryBegin() {
                    MailService.shared.recordBackgroundRefreshAttempt(outcome: success ? .success : .failed)
                    MailService.shared.scheduleBackgroundRefresh()
                    completion.finish(success: success)
                }
            }
            task.expirationHandler = {
                work.cancel()
                if completion.tryBegin() {
                    MailService.shared.scheduleBackgroundRefresh()
                    MailService.persistBackgroundRefreshAttempt(outcome: .expired)
                    completion.finish(success: false)
                }
            }
        }

        if !registeredRefresh {
            Self.logger.error("Failed to register BGAppRefreshTask identifier \(MailService.refreshTaskId, privacy: .public)")
        }
        MailService.shared.setBackgroundRefreshRegistered(registeredRefresh)
        return true
    }

    func application(
        _ application: UIApplication,
        performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Task { @MainActor in
            MailService.shared.resetActiveSyncTask()
            let success = await MailService.shared.syncInbox()
            MailService.shared.scheduleBackgroundRefresh()
            completionHandler(success ? .newData : .noData)
        }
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
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    isLocked = true
                    service.handleAppDidEnterBackground()
                case .active:
                    service.requestNotificationPermission()
                    service.updateAppBadge()
                    service.scheduleBackgroundRefresh()
                    service.handleAppDidBecomeActive()
                default:
                    break
                }
            }
        }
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
