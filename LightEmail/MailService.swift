import Foundation
import UIKit
import Network
import Contacts
import UserNotifications
import BackgroundTasks
import os

private let bgLogger = Logger(subsystem: "com.light.lightemail", category: "BackgroundRefresh")
private let bgLastAttemptDateKey = "bgLastRefreshDate"
private let bgLastAttemptOutcomeKey = "bgLastRefreshOutcome"
private let bgLastSubmitErrorKey = "bgLastSubmitError"

enum BackgroundRefreshOutcome: String, Equatable {
    case success
    case failed
    case expired
}

struct InboxSyncResult: Equatable {
    let succeeded: Bool
    let hasNewMessages: Bool
}

enum IdleStatus: Equatable {
    case stopped
    case connecting
    case idle
    case polling
    case waitingForNetwork
    case error(String)
}

@MainActor
final class MailService: ObservableObject {
    static let shared = MailService()
    static let refreshTaskId = "com.light.lightemail.refresh"
    static let refreshTaskId2 = "com.light.lightemail.refresh2"
    static let processingTaskId = "com.light.lightemail.processing"
    static let forceCloseNotificationId = "com.light.lightemail.forceCloseReminder"
    private static let syncLimit = 50
    private static let fallbackPollSeconds: UInt64 = 60
    private static let idleRefreshSeconds: TimeInterval = 4 * 60
    private static let pathDebounceSeconds: UInt64 = 1_500_000_000

    let settings = AppSettings()

    @Published var folders: [FolderInfo] = []
    @Published var currentFolder = "INBOX"
    @Published var emails: [EmailMessage] = []
    @Published var isLoading = false
    @Published private(set) var isRefreshingFolders = false
    @Published var errorMessage: String?
    @Published var pendingMailto: MailtoDraft?
    @Published var pendingWidgetAction: WidgetDeepLink?
    @Published var contacts: [Contact] = []
    @Published private(set) var systemContacts: [Contact] = []
    @Published private(set) var contactsAuthorizationStatus: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    @Published private(set) var idleStatus: IdleStatus = .stopped
    @Published private(set) var backgroundRefreshRegistered = true
    @Published private(set) var backgroundRefreshStatus: UIBackgroundRefreshStatus = UIApplication.shared.backgroundRefreshStatus
    @Published private(set) var backgroundRefreshLastAttempt: Date?
    @Published private(set) var backgroundRefreshLastOutcome: BackgroundRefreshOutcome?
    @Published private(set) var backgroundRefreshLastSubmitError: String?

    private var cache: [String: [EmailMessage]] = [:]
    private var folderAttributes: [String: [String]] = [:]
    private var folderUidValidity: [String: Int] = [:]
    private var accountGeneration: UInt64 = 0
    private var refreshLoadingCount = 0
    private var setReadGenerations: [String: UInt64] = [:]
    private var idleTask: Task<Void, Never>?
    private var idleGeneration: UInt64 = 0
    private var activeIdleHandle: ImapCancelHandle?
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastPathSignature: String?
    private var networkSatisfied = true
    private var activeInboxSyncTask: Task<InboxSyncResult, Never>?
    private var activeInboxSyncGeneration: UInt64 = 0
    private var inboxSyncPending = false
    private var activeFolderRefreshTask: Task<Void, Never>?
    private var folderRefreshGeneration: UInt64 = 0
    private var folderRefreshShouldShowErrors = false
    private var hasActivatedOnce = false
    private var serverSupportsIdle: Bool?
    private var pendingRecoveryRefresh = false
    private var idleNeedsReconnect = false
    private var lastIdleRestartDate: Date?
    private let backgroundTaskGuard = BackgroundTaskGuard()
    private var backgroundSyncTask: Task<Void, Never>?
    private var contactsChangeObserver: NSObjectProtocol?
    private var lastWidgetSnapshot: WidgetSnapshot?

    private init() {
        cache = LocalStore.load([String: [EmailMessage]].self, name: "emails.json") ?? [:]
        folders = LocalStore.load([FolderInfo].self, name: "folders.json") ?? []
        folderAttributes = LocalStore.load([String: [String]].self, name: "folderAttributes.json") ?? [:]
        folderUidValidity = LocalStore.load([String: Int].self, name: "folderUidValidity.json") ?? [:]
        contacts = LocalStore.load([Contact].self, name: "contacts.json") ?? []
        emails = cache[currentFolder] ?? []
        lastWidgetSnapshot = WidgetStore.load()
        reloadBackgroundRefreshDiagnostics()
        settings.onWidgetPreferencesChanged = { [weak self] in
            Task { @MainActor in
                self?.syncWidgetSnapshot()
            }
        }
        BackgroundAudioKeepAlive.shared.onPlaybackRecovered = { [weak self] in
            self?.handleBackgroundKeepAliveRecovered()
        }
        syncWidgetSnapshot()
        contactsChangeObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                _ = await self.loadSystemContacts(requestPermissionIfNeeded: false)
            }
        }
    }

    var account: Account { settings.account }

    func handleIncomingURL(_ url: URL) {
        if let draft = MailtoDraft(url: url) {
            pendingMailto = draft
            return
        }
        if let widgetAction = WidgetDeepLink(url: url) {
            pendingWidgetAction = widgetAction
        }
    }

    func inboxEmail(uid: Int) -> EmailMessage? {
        let inbox = ImapFolders.inbox(in: folders)
        return cache[inbox]?.first(where: { $0.uid == uid })
    }

    private func isInboxFolder(_ folder: String) -> Bool {
        folder == ImapFolders.inbox(in: folders) || folder.uppercased() == "INBOX"
    }

    func syncWidgetSnapshot(forceReload: Bool = false) {
        let inboxName = ImapFolders.inbox(in: folders)
        let inboxInfo = folders.first(where: { $0.name == inboxName })
        let inboxEmails = cache[inboxName] ?? []
        let summaries = inboxEmails.prefix(WidgetSnapshot.maxMessages).map { message in
            WidgetEmailSummary(
                uid: message.uid,
                folder: message.folder,
                senderName: MimeText.displayName(message.sender),
                subject: message.subject,
                date: message.date,
                isRead: message.isRead,
                hasAttachments: message.hasAttachments
            )
        }
        let snapshot = WidgetSnapshot.make(
            isConfigured: settings.isConfigured,
            accountEmail: settings.account.email,
            unreadCount: inboxUnreadCount(),
            totalCount: inboxInfo?.messageCount ?? inboxEmails.count,
            messages: Array(summaries),
            useColorMode: settings.useColorMode,
            blackMode: settings.blackMode,
            showPreviews: settings.showWidgetPreviews
        )
        let changed = lastWidgetSnapshot.map { !$0.contentMatches(snapshot) } ?? true
        guard changed || forceReload else { return }
        lastWidgetSnapshot = snapshot
        WidgetStore.save(snapshot)
        WidgetStore.reloadTimelines()
    }

    private func connectionInfo() throws -> (Account, String) {
        guard settings.isConfigured else { throw MailError(String(localized: "Add an account in Settings first.")) }
        return (settings.account, settings.password)
    }

    private func withImap<T>(
        retryOnDisconnect: Bool = true,
        maxAttempts: Int = 3,
        shouldRetry: (Error) -> Bool = { MailConnection.isTransientNetworkError($0) },
        onOpen: ((ImapClient) -> Void)? = nil,
        _ body: (ImapClient) async throws -> T
    ) async throws -> T {
        let (acc, pw) = try connectionInfo()
        if retryOnDisconnect {
            return try await ImapClient.withReconnectingSession(
                account: acc,
                password: pw,
                maxAttempts: maxAttempts,
                shouldRetry: shouldRetry,
                onOpen: onOpen,
                body
            )
        }
        return try await ImapClient.withSession(account: acc, password: pw, onOpen: onOpen, body)
    }

    private func persistCache() { LocalStore.saveAsync(cache, name: "emails.json") }

    private func isTrash(_ folder: String) -> Bool {
        folder == specialFolder("trash")
    }

    func specialFolder(_ kind: String) -> String? {
        ImapFolders.special(kind, attributes: folderAttributes, names: folders.map(\.name))
    }

    private func clearCachedMailboxState() {
        accountGeneration &+= 1
        serverSupportsIdle = nil
        pendingRecoveryRefresh = false
        idleNeedsReconnect = false
        lastIdleRestartDate = nil
        cache = [:]
        folders = []
        emails = []
        folderAttributes = [:]
        folderUidValidity = [:]
        setReadGenerations = [:]
        ["emails.json", "folders.json", "folderAttributes.json", "folderUidValidity.json"].forEach(LocalStore.remove)
        LocalStore.clearAttachmentsDirectory()
        UserDefaults.standard.removeObject(forKey: "lastNotifiedUid")
        UserDefaults.standard.removeObject(forKey: "lastNotifiedUidValidity")
        resetActiveSyncTask()
        folderRefreshGeneration &+= 1
        activeFolderRefreshTask?.cancel()
        activeFolderRefreshTask = nil
        folderRefreshShouldShowErrors = false
        isRefreshingFolders = false
        refreshLoadingCount = 0
        isLoading = false
        currentFolder = "INBOX"
    }

    // MARK: Account

    func resetAll() {
        stopIdle()
        BackgroundAudioKeepAlive.shared.stop()
        clearForceCloseReminderNotification()
        clearCachedMailboxState()
        settings.password = ""
        settings.account = Account()
        UserDefaults.standard.removeObject(forKey: bgLastAttemptDateKey)
        UserDefaults.standard.removeObject(forKey: bgLastAttemptOutcomeKey)
        UserDefaults.standard.removeObject(forKey: bgLastSubmitErrorKey)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskId)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskId2)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskId)
        backgroundRefreshLastAttempt = nil
        backgroundRefreshLastOutcome = nil
        backgroundRefreshLastSubmitError = nil
        updateAppBadge()
        syncWidgetSnapshot(forceReload: true)
    }

    /// Verifies credentials by logging in and listing folders.
    func verifyAndSave(account: Account, password: String) async throws {
        let listed = try await ImapClient.withReconnectingSession(
            account: account,
            password: password,
            maxAttempts: 2,
            retryDelay: 0.5,
            shouldRetry: { MailConnection.isConnectionDropped($0) }
        ) { try await $0.listFolders() }
        guard !listed.isEmpty else { throw MailError(String(localized: "No folders found")) }
        let previous = settings.account
        let accountChanged = previous.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            != account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            || previous.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            != account.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if accountChanged {
            stopIdle()
            clearCachedMailboxState()
        } else {
            resetActiveSyncTask()
            folderRefreshGeneration &+= 1
            activeFolderRefreshTask?.cancel()
            activeFolderRefreshTask = nil
            isRefreshingFolders = false
            serverSupportsIdle = nil
        }
        settings.account = account
        settings.password = password
        await refreshFolders()
        await refreshEmails()
        syncBackgroundKeepAlive()
        restartIdle()
        scheduleBackgroundRefresh()
    }

    // MARK: Folders

    func refreshFolders(showErrors: Bool = true) async {
        guard settings.isConfigured else { return }
        if showErrors { folderRefreshShouldShowErrors = true }
        if let existing = activeFolderRefreshTask {
            await existing.value
            return
        }
        folderRefreshGeneration &+= 1
        let generation = folderRefreshGeneration
        let accGen = accountGeneration
        isRefreshingFolders = true
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: ([FolderInfo], [String: [String]]) = try await self.withImap { c in
                    let listed = try await c.listFolders()
                    var infos: [FolderInfo] = []
                    var attrs: [String: [String]] = [:]
                    for f in listed {
                        let st: (messages: Int, unseen: Int)
                        do {
                            st = try await c.status(f.name)
                        } catch {
                            if Task.isCancelled || MailConnection.isCancellation(error) || MailConnection.isTransientNetworkError(error) {
                                throw error
                            }
                            st = (0, 0)
                        }
                        infos.append(FolderInfo(name: f.name, messageCount: st.0, unreadCount: st.1))
                        attrs[f.name] = f.attributes
                    }
                    return (infos, attrs)
                }
                guard self.folderRefreshGeneration == generation,
                      self.accountGeneration == accGen,
                      !Task.isCancelled else { return }
                var sorted = result.0
                sorted.sort { a, b in
                    if a.name.uppercased() == "INBOX" { return true }
                    if b.name.uppercased() == "INBOX" { return false }
                    return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
                }
                self.folders = sorted
                self.folderAttributes = result.1
                LocalStore.save(self.folders, name: "folders.json")
                LocalStore.save(self.folderAttributes, name: "folderAttributes.json")
                self.updateAppBadge()
                self.syncWidgetSnapshot()
            } catch {
                if self.folderRefreshGeneration == generation,
                   self.accountGeneration == accGen,
                   !Task.isCancelled,
                   !MailConnection.isCancellation(error) {
                    if MailConnection.isTransientNetworkError(error) {
                        self.scheduleReconnectAfterDrop()
                    }
                    if self.folderRefreshShouldShowErrors && !MailConnection.isConnectionDropped(error) {
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
        activeFolderRefreshTask = task
        await task.value
        if folderRefreshGeneration == generation {
            activeFolderRefreshTask = nil
            folderRefreshShouldShowErrors = false
            isRefreshingFolders = false
        }
    }

    func selectFolder(_ name: String) {
        currentFolder = name
        emails = cache[name] ?? []
        Task { await refreshEmails() }
    }

    // MARK: Sync

    private struct SyncFolderResult {
        let fresh: [EmailMessage]
        let uidValidity: Int?
    }

    /// Syncs a folder and returns the newly discovered unread messages.
    @discardableResult
    func sync(folder: String) async throws -> [EmailMessage] {
        try await syncWithMetadata(folder: folder, isBackground: false).fresh
    }

    private func syncWithMetadata(folder: String, isBackground: Bool) async throws -> SyncFolderResult {
        let handle = ImapCancelHandle()
        let ioTimeout: TimeInterval = isBackground ? 12 : 20
        let commandTimeout: TimeInterval = isBackground ? 12 : 30
        let maxAttempts = isBackground ? 2 : 3
        let retryDelay: TimeInterval = isBackground ? 0.5 : 0.75
        let accGen = accountGeneration
        let (acc, pw) = try connectionInfo()
        let (folderStatus, uidValidity, summaries): ((messages: Int, unseen: Int)?, Int?, [HeaderSummary]) = try await withTaskCancellationHandler {
            try await ImapClient.withReconnectingSession(
                account: acc,
                password: pw,
                ioTimeout: ioTimeout,
                commandTimeout: commandTimeout,
                maxAttempts: maxAttempts,
                retryDelay: retryDelay,
                onOpen: { client in handle.attach(client) }
            ) { c in
                let st: (messages: Int, unseen: Int)?
                do {
                    st = try await c.status(folder)
                } catch {
                    if Task.isCancelled || MailConnection.isCancellation(error) || MailConnection.isTransientNetworkError(error) {
                        throw error
                    }
                    st = nil
                }
                try await c.select(folder, readOnly: true)
                return (st, c.selectedUidValidity, try await c.fetchLatestSummaries(limit: Self.syncLimit))
            }
        } onCancel: {
            handle.cancel()
        }
        guard accGen == accountGeneration else {
            throw CancellationError()
        }
        if let uidValidity {
            let previousValidity = folderUidValidity[folder]
            if let previousValidity, previousValidity != uidValidity {
                cache[folder] = nil
            }
            if previousValidity != uidValidity {
                folderUidValidity[folder] = uidValidity
                LocalStore.saveAsync(folderUidValidity, name: "folderUidValidity.json")
            }
        }
        var existing = Dictionary((cache[folder] ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        var fresh: [EmailMessage] = []
        var seen = Set<Int>()
        for s in summaries where !s.flags.contains(where: { $0.lowercased() == "\\deleted" }) {
            seen.insert(s.uid)
            let isRead = s.flags.contains { $0.lowercased() == "\\seen" }
            if var cached = existing[s.uid] {
                cached.isRead = isRead
                existing[s.uid] = cached
            } else {
                let h = s.headers
                let type = (h["content-type"] ?? "").lowercased()
                let msg = EmailMessage(
                    uid: s.uid, folder: folder,
                    subject: h["subject"].map(MimeText.decodeHeader) ?? String(localized: "(No Subject)"),
                    sender: h["from"].map(MimeText.decodeHeader) ?? String(localized: "Unknown"),
                    replyTo: h["reply-to"].map(MimeText.decodeHeader),
                    to: h["to"].map(MimeText.decodeHeader), cc: h["cc"].map(MimeText.decodeHeader),
                    date: MimeText.parseDate(h["date"]), isRead: isRead,
                    hasAttachments: type.contains("multipart/mixed") || type.contains("multipart/signed"))
                existing[s.uid] = msg
                if !isRead { fresh.append(msg) }
            }
        }
        // Drop cached messages inside the synced window that no longer exist on the server.
        if let minUid = summaries.map(\.uid).min() {
            existing = existing.filter { $0.key < minUid || seen.contains($0.key) }
        } else {
            existing = [:]
        }
        let merged = existing.values.sorted { $0.uid > $1.uid }
        cache[folder] = Array(merged.prefix(Self.syncLimit * 2))
        persistCache()
        if let folderStatus {
            updateFolderCounts(folder: folder, messageCount: folderStatus.messages, unreadCount: folderStatus.unseen)
        } else if summaries.count < Self.syncLimit {
            updateFolderCounts(folder: folder, messageCount: merged.count, unreadCount: merged.filter { !$0.isRead }.count)
        }
        if folder == currentFolder { emails = cache[folder] ?? [] }
        if isInboxFolder(folder) {
            updateAppBadge()
            syncWidgetSnapshot()
        }
        return SyncFolderResult(fresh: fresh, uidValidity: uidValidity)
    }

    func refreshEmails(showLoading: Bool = true, showErrors: Bool = true) async {
        guard settings.isConfigured else { return }
        let targetFolder = currentFolder
        let accGen = accountGeneration
        if showLoading {
            refreshLoadingCount += 1
            isLoading = true
        }
        defer {
            if showLoading {
                refreshLoadingCount = max(0, refreshLoadingCount - 1)
                isLoading = refreshLoadingCount > 0
            }
        }
        do {
            let result = try await syncWithMetadata(folder: targetFolder, isBackground: false)
            guard accGen == accountGeneration else { return }
            if isInboxFolder(targetFolder) {
                await notify(about: result.fresh, uidValidity: result.uidValidity)
            }
        } catch {
            if Task.isCancelled || MailConnection.isCancellation(error) || accGen != accountGeneration { return }
            if MailConnection.isTransientNetworkError(error) {
                scheduleReconnectAfterDrop()
            }
            if showErrors && !MailConnection.isConnectionDropped(error) {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Used by background refresh and IDLE: always syncs the inbox.
    /// Coalesces concurrent requests, and re-runs once if another change arrives mid-sync.
    @discardableResult
    func syncInbox(isBackground: Bool = false) async -> Bool {
        await syncInboxWithResult(isBackground: isBackground).succeeded
    }

    func syncInboxWithResult(isBackground: Bool = false) async -> InboxSyncResult {
        guard settings.isConfigured else { return InboxSyncResult(succeeded: false, hasNewMessages: false) }
        if let existing = activeInboxSyncTask {
            inboxSyncPending = true
            return await existing.value
        }
        activeInboxSyncGeneration &+= 1
        let generation = activeInboxSyncGeneration
        let accGen = accountGeneration
        let task = Task<InboxSyncResult, Never> { @MainActor [weak self] in
            guard let self else { return InboxSyncResult(succeeded: false, hasNewMessages: false) }
            var lastResult = InboxSyncResult(succeeded: false, hasNewMessages: false)
            var sawNewMessages = false
            repeat {
                self.inboxSyncPending = false
                guard self.accountGeneration == accGen else { break }
                let inbox = ImapFolders.inbox(in: self.folders)
                do {
                    let syncResult = try await self.syncWithMetadata(folder: inbox, isBackground: isBackground)
                    guard self.accountGeneration == accGen else { break }
                    if !syncResult.fresh.isEmpty {
                        sawNewMessages = true
                    }
                    await self.notify(about: syncResult.fresh, uidValidity: syncResult.uidValidity)
                    lastResult = InboxSyncResult(succeeded: true, hasNewMessages: sawNewMessages)
                } catch {
                    lastResult = InboxSyncResult(succeeded: false, hasNewMessages: sawNewMessages)
                }
            } while self.inboxSyncPending && !Task.isCancelled && self.accountGeneration == accGen
            return lastResult
        }
        activeInboxSyncTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeInboxSyncGeneration == generation {
            activeInboxSyncTask = nil
        }
        return result
    }

    // MARK: Message actions

    func loadContent(_ email: EmailMessage) async -> EmailMessage {
        await loadContentWithStatus(email).message
    }

    func loadContentWithStatus(_ email: EmailMessage) async -> (message: EmailMessage, succeeded: Bool) {
        if let cached = cache[email.folder]?.first(where: { $0.uid == email.uid }), cached.contentLoaded {
            if !cached.isRead { setRead(cached, true) }
            return (cached, true)
        }
        let accGen = accountGeneration
        do {
            let raw: Data = try await withImap { c in
                try await c.select(email.folder)
                let data = try await c.fetchRawMessage(uid: email.uid)
                if !email.isRead { try? await c.setSeen(uid: email.uid, seen: true) }
                return data
            }
            let parsed = await Task.detached(priority: .userInitiated) {
                MimeExtractor.extract(from: raw)
            }.value
            guard accGen == accountGeneration else {
                return (email, false)
            }
            var updated = email
            updated.text = parsed.text
            updated.html = parsed.html
            updated.attachments = parsed.attachments
            updated.hasAttachments = !parsed.attachments.isEmpty
            updated.contentLoaded = true
            updated.isRead = true
            replace(updated)
            if !email.isRead { adjustFolderUnreadCount(folder: email.folder, delta: -1) }
            return (updated, true)
        } catch {
            if !Task.isCancelled && !MailConnection.isCancellation(error) && accGen == accountGeneration {
                if MailConnection.isTransientNetworkError(error) {
                    scheduleReconnectAfterDrop()
                }
                errorMessage = error.localizedDescription
            }
            var failed = email
            failed.text = String(localized: "Error reading content")
            return (failed, false)
        }
    }

    private func replace(_ message: EmailMessage) {
        guard var list = cache[message.folder], let i = list.firstIndex(where: { $0.uid == message.uid }) else { return }
        list[i] = message
        cache[message.folder] = list
        persistCache()
        if message.folder == currentFolder { emails = list }
        if isInboxFolder(message.folder) { syncWidgetSnapshot() }
    }

    func setRead(_ email: EmailMessage, _ read: Bool) {
        let currentCached = cache[email.folder]?.first(where: { $0.uid == email.uid }) ?? email
        let delta = currentCached.isRead == read ? 0 : (read ? -1 : 1)
        var updated = currentCached
        updated.isRead = read
        setReadGenerations[email.id, default: 0] &+= 1
        let toggleGeneration = setReadGenerations[email.id, default: 0]
        let accGen = accountGeneration
        replace(updated)
        if delta != 0 { adjustFolderUnreadCount(folder: email.folder, delta: delta) }
        Task {
            do {
                try await withImap { c in
                    try await c.select(email.folder)
                    try await c.setSeen(uid: email.uid, seen: read)
                }
            } catch {
                guard accGen == accountGeneration,
                      setReadGenerations[email.id] == toggleGeneration else { return }
                replace(currentCached)
                if delta != 0 { adjustFolderUnreadCount(folder: email.folder, delta: -delta) }
                if !Task.isCancelled && !MailConnection.isCancellation(error) {
                    if MailConnection.isTransientNetworkError(error) {
                        scheduleReconnectAfterDrop()
                    }
                    if !MailConnection.isConnectionDropped(error) {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func removeLocal(_ email: EmailMessage) {
        cache[email.folder]?.removeAll { $0.uid == email.uid }
        persistCache()
        if email.folder == currentFolder { emails = cache[email.folder] ?? [] }
        if isInboxFolder(email.folder) { syncWidgetSnapshot() }
    }

    @discardableResult
    func delete(_ email: EmailMessage) async -> Bool {
        let accGen = accountGeneration
        do {
            let trash = specialFolder("trash")
            var copied = false
            try await withImap { c in
                try await c.select(email.folder)
                if let trash, trash != email.folder {
                    if (try? await c.supportsMove()) == true {
                        try await c.move(uid: email.uid, to: trash)
                        return
                    }
                    if !copied {
                        try await c.copy(uid: email.uid, to: trash)
                        copied = true
                    }
                }
                try await c.delete(uid: email.uid)
            }
            guard accGen == accountGeneration else { return false }
            removeLocal(email)
            if let trash, trash != email.folder {
                cache[trash] = nil
                adjustFolderCounts(folder: trash, messageDelta: 1, unreadDelta: email.isRead ? 0 : 1)
            }
            adjustFolderCounts(folder: email.folder, messageDelta: -1, unreadDelta: email.isRead ? 0 : -1)
            return true
        } catch {
            if Task.isCancelled || MailConnection.isCancellation(error) || accGen != accountGeneration { return false }
            if MailConnection.isTransientNetworkError(error) {
                scheduleReconnectAfterDrop()
            }
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func move(_ email: EmailMessage, to target: String) async -> Bool {
        let accGen = accountGeneration
        do {
            var copied = false
            try await withImap { c in
                try await c.select(email.folder)
                if (try? await c.supportsMove()) == true {
                    try await c.move(uid: email.uid, to: target)
                    return
                }
                if !copied {
                    try await c.copy(uid: email.uid, to: target)
                    copied = true
                }
                try await c.delete(uid: email.uid)
            }
            guard accGen == accountGeneration else { return false }
            removeLocal(email)
            cache[target] = nil // refreshed on next visit
            adjustFolderCounts(folder: email.folder, messageDelta: -1, unreadDelta: email.isRead ? 0 : -1)
            adjustFolderCounts(folder: target, messageDelta: 1, unreadDelta: email.isRead ? 0 : 1)
            return true
        } catch {
            if Task.isCancelled || MailConnection.isCancellation(error) || accGen != accountGeneration { return false }
            if MailConnection.isTransientNetworkError(error) {
                scheduleReconnectAfterDrop()
            }
            errorMessage = error.localizedDescription
            return false
        }
    }

    func emptyTrash() async {
        guard let trash = specialFolder("trash") else { return }
        let accGen = accountGeneration
        do {
            try await withImap { c in
                try await c.select(trash)
                try await c.expungeAll()
            }
            guard accGen == accountGeneration else { return }
            cache[trash] = []
            persistCache()
            if currentFolder == trash { emails = [] }
            await refreshFolders()
        } catch {
            if Task.isCancelled || MailConnection.isCancellation(error) || accGen != accountGeneration { return }
            if MailConnection.isTransientNetworkError(error) {
                scheduleReconnectAfterDrop()
            }
            errorMessage = error.localizedDescription
        }
    }

    func isCurrentFolderTrash() -> Bool { isTrash(currentFolder) }

    func downloadAttachment(_ attachment: AttachmentInfo, of email: EmailMessage) async -> URL? {
        do {
            let raw: Data = try await withImap { c in
                try await c.select(email.folder, readOnly: true)
                return try await c.fetchRawMessage(uid: email.uid)
            }
            let partIndex = attachment.partIndex
            let extracted = await Task.detached(priority: .userInitiated) {
                MimeExtractor.attachmentData(in: raw, partIndex: partIndex)
            }.value
            guard let (data, _) = extracted else {
                throw MailError(String(localized: "Attachment not found"))
            }
            let baseName = (attachment.fileName as NSString).lastPathComponent
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let safeName = (baseName.isEmpty || baseName == "." || baseName == "..")
                ? "attachment-\(attachment.partIndex)"
                : baseName
            let itemDir = LocalStore.attachmentsDirectory
                .appendingPathComponent("\(email.uid)-\(attachment.partIndex)", isDirectory: true)
            try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
            let url = itemDir.appendingPathComponent(safeName)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            if !Task.isCancelled && !MailConnection.isCancellation(error) {
                if MailConnection.isTransientNetworkError(error) {
                    scheduleReconnectAfterDrop()
                }
                errorMessage = error.localizedDescription
            }
            return nil
        }
    }

    // MARK: Sending

    func send(to: String, cc: String, bcc: String, subject: String, body: String,
              attachments: [OutgoingAttachment],
              inlineSignature: InlineImage? = nil,
              quotedMarker: String? = nil) async -> Bool {
        do {
            let (acc, pw) = try connectionInfo()
            let toList = MimeText.addresses(in: to), ccList = MimeText.addresses(in: cc), bccList = MimeText.addresses(in: bcc)
            guard !toList.isEmpty else { throw MailError(String(localized: "Enter a recipient")) }
            let message = MimeBuilder.build(from: acc.email, fromName: acc.senderName, to: toList, cc: ccList,
                                            subject: subject, body: body, attachments: attachments,
                                            inlineSignature: inlineSignature, quotedMarker: quotedMarker)
            try await SmtpClient.send(account: acc, password: pw, recipients: toList + ccList + bccList, message: message)
            if let sent = specialFolder("sent") {
                var bodyWritten = false
                _ = try? await ImapClient.withReconnectingSession(
                    account: acc,
                    password: pw,
                    shouldRetry: { !bodyWritten && MailConnection.isTransientNetworkError($0) }
                ) {
                    try await $0.append(message: message, to: sent, onBeforeBodyWrite: { bodyWritten = true })
                }
            }
            return true
        } catch {
            if !Task.isCancelled && !MailConnection.isCancellation(error) {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    // MARK: Push replacement (persistent IMAP IDLE while the app is active)

    private enum SessionExit {
        case unsupported
        case bye
        case stopped
    }

    func syncBackgroundKeepAlive() {
        if settings.isConfigured && settings.backgroundKeepAlive {
            BackgroundAudioKeepAlive.shared.start()
        } else {
            BackgroundAudioKeepAlive.shared.stop()
        }
    }

    func handleAppDidBecomeActive() {
        clearForceCloseReminderNotification()
        endBackgroundTaskAssertion()
        refreshBackgroundRefreshStatus()
        syncBackgroundKeepAlive()
        let shouldSyncOnResume = hasActivatedOnce
        hasActivatedOnce = true
        if settings.isConfigured {
            startPathMonitor()
            if !networkSatisfied {
                idleStatus = .waitingForNetwork
            } else if shouldSyncOnResume {
                switch idleStatus {
                case .error, .stopped:
                    restartIdleLoop()
                default:
                    if idleNeedsReconnect {
                        restartIdleLoop()
                    } else {
                        startIdleLoop()
                    }
                }
            } else {
                startIdleLoop()
            }
        }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.loadSystemContacts(requestPermissionIfNeeded: false)
        }
        if shouldSyncOnResume && settings.isConfigured {
            Task { [weak self] in
                guard let self else { return }
                await self.syncInbox()
                if !self.isInboxFolder(self.currentFolder) {
                    await self.refreshEmails(showLoading: false, showErrors: false)
                }
                await self.refreshFolders(showErrors: false)
            }
        }
    }

    private func handleBackgroundKeepAliveRecovered() {
        guard settings.isConfigured, settings.backgroundKeepAlive, BackgroundAudioKeepAlive.shared.isRunning else { return }
        startPathMonitor()
        if networkSatisfied {
            restartIdleLoop()
        } else {
            idleNeedsReconnect = true
        }
    }

    func resetActiveSyncTask() {
        activeInboxSyncGeneration &+= 1
        activeInboxSyncTask?.cancel()
        activeInboxSyncTask = nil
        inboxSyncPending = false
    }

    func handleAppDidEnterBackground() {
        scheduleBackgroundRefresh()
        guard settings.isConfigured else {
            stopIdle()
            BackgroundAudioKeepAlive.shared.stop()
            return
        }

        if settings.backgroundKeepAlive {
            BackgroundAudioKeepAlive.shared.start()
            if BackgroundAudioKeepAlive.shared.isRunning {
                endBackgroundTaskAssertion()
                startIdle()
                return
            }
        } else {
            BackgroundAudioKeepAlive.shared.stop()
        }

        // Fallback when keep-alive is disabled or audio could not be activated.
        stopIdle()
        backgroundSyncTask?.cancel()
        backgroundSyncTask = nil
        backgroundTaskGuard.end()

        let app = UIApplication.shared
        let guardRef = backgroundTaskGuard
        let taskID = app.beginBackgroundTask(withName: "com.light.lightemail.backgroundSync") { [weak self] in
            self?.backgroundSyncTask?.cancel()
            guardRef.end()
        }
        guardRef.set(taskID)
        guard taskID != .invalid else { return }

        backgroundSyncTask = Task { @MainActor [weak self] in
            guard let self else {
                guardRef.end()
                return
            }
            defer {
                self.backgroundSyncTask = nil
                guardRef.end()
            }
            guard !Task.isCancelled else { return }
            _ = await self.syncInboxWithResult(isBackground: true)
            if !Task.isCancelled, UIApplication.shared.applicationState == .background {
                self.scheduleBackgroundRefresh()
            }
        }
    }

    private func endBackgroundTaskAssertion() {
        backgroundSyncTask?.cancel()
        backgroundSyncTask = nil
        backgroundTaskGuard.end()
    }

    func startIdle() {
        guard settings.isConfigured else { return }
        startPathMonitor()
        guard networkSatisfied else {
            idleStatus = .waitingForNetwork
            return
        }
        startIdleLoop()
    }

    private func scheduleReconnectAfterDrop() {
        pendingRecoveryRefresh = true
        guard settings.isConfigured else { return }
        let shouldKeepIdle = UIApplication.shared.applicationState != .background
            || (settings.backgroundKeepAlive && BackgroundAudioKeepAlive.shared.isRunning)
        guard shouldKeepIdle else { return }
        startPathMonitor()
        guard networkSatisfied else {
            idleStatus = .waitingForNetwork
            return
        }
        if idleTask == nil || idleStatus == .stopped {
            startIdleLoop()
            return
        }
        let recentlyRestarted = lastIdleRestartDate.map { Date().timeIntervalSince($0) < 10 } ?? false
        guard !recentlyRestarted else { return }
        switch idleStatus {
        case .idle, .error:
            restartIdleLoop()
        case .connecting, .polling, .waitingForNetwork, .stopped:
            break
        }
    }

    private func performPendingRecoveryRefresh() async {
        guard pendingRecoveryRefresh else { return }
        pendingRecoveryRefresh = false
        if !isInboxFolder(currentFolder) {
            await refreshEmails(showLoading: false, showErrors: false)
        }
        await refreshFolders(showErrors: false)
    }

    private func startIdleLoop() {
        guard idleTask == nil, settings.isConfigured, networkSatisfied else { return }
        idleGeneration &+= 1
        let generation = idleGeneration
        idleNeedsReconnect = false
        lastIdleRestartDate = Date()
        idleTask = Task { [weak self] in
            defer {
                if let self, self.idleGeneration == generation {
                    self.activeIdleHandle = nil
                    self.idleTask = nil
                }
            }
            var backoffSeconds: TimeInterval = 5
            var lastSyncedState: MailboxState?
            var needsPostReconnectSync = false
            while !Task.isCancelled {
                guard let self, self.idleGeneration == generation else { return }
                guard self.networkSatisfied else {
                    self.idleStatus = .waitingForNetwork
                    return
                }
                if self.serverSupportsIdle == false {
                    self.idleStatus = .polling
                    let pollSeconds: UInt64 = self.pendingRecoveryRefresh ? 5 : Self.fallbackPollSeconds
                    try? await Task.sleep(nanoseconds: pollSeconds * 1_000_000_000)
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    if self.networkSatisfied {
                        let synced = await self.syncInbox()
                        if synced && self.pendingRecoveryRefresh {
                            Task { [weak self] in
                                await self?.performPendingRecoveryRefresh()
                            }
                        }
                    }
                    continue
                }
                let inbox = ImapFolders.inbox(in: self.folders)
                let knownCount = self.folders.first(where: { $0.name == inbox })?.messageCount
                let handle = ImapCancelHandle()
                self.activeIdleHandle = handle
                self.idleStatus = .connecting
                var reachedIdle = false
                do {
                    let exit: SessionExit = try await withTaskCancellationHandler {
                        try await self.withImap(retryOnDisconnect: false, onOpen: { client in
                            handle.attach(client)
                        }) { c in
                            if self.serverSupportsIdle == nil {
                                let supported = try await c.supportsIdle()
                                if !supported { return .unsupported }
                            }
                            self.serverSupportsIdle = true
                            try await c.select(inbox, readOnly: true)
                            // Reuse this authenticated session across IDLE refreshes and syncs.
                            while !Task.isCancelled && self.idleGeneration == generation {
                                let currentState = c.mailboxState
                                let needsInitialSync: Bool
                                if needsPostReconnectSync || self.pendingRecoveryRefresh {
                                    needsInitialSync = true
                                } else if let lastSyncedState {
                                    needsInitialSync = (currentState != lastSyncedState)
                                } else if let knownCount {
                                    needsInitialSync = (currentState.exists != knownCount)
                                } else {
                                    needsInitialSync = false
                                }
                                if needsInitialSync {
                                    let shouldRunRecovery = self.pendingRecoveryRefresh
                                    let synced = await self.syncInbox()
                                    guard !Task.isCancelled, self.idleGeneration == generation else { return .stopped }
                                    if synced {
                                        lastSyncedState = currentState
                                        needsPostReconnectSync = false
                                        if shouldRunRecovery {
                                            Task { [weak self] in
                                                await self?.performPendingRecoveryRefresh()
                                            }
                                        }
                                        try await c.noop() // pick up any change that arrived during sync
                                    } else {
                                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                                    }
                                    continue
                                }
                                backoffSeconds = 5
                                reachedIdle = true
                                self.idleStatus = .idle
                                let outcome = try await c.idle(maxSeconds: Self.idleRefreshSeconds)
                                guard !Task.isCancelled, self.idleGeneration == generation else { return .stopped }
                                switch outcome {
                                case .changed:
                                    let stateBeforeSync = c.mailboxState
                                    let synced = await self.syncInbox()
                                    guard !Task.isCancelled, self.idleGeneration == generation else { return .stopped }
                                    if synced {
                                        lastSyncedState = stateBeforeSync
                                        try await c.noop()
                                    } else {
                                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                                    }
                                case .timeout:
                                    // End-to-end keepalive probe + flush any queued untagged updates.
                                    try await c.noop()
                                case .bye:
                                    return .bye
                                }
                            }
                            return .stopped
                        }
                    } onCancel: {
                        handle.cancel()
                    }
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    self.activeIdleHandle = nil
                    switch exit {
                    case .unsupported:
                        self.serverSupportsIdle = false
                        self.idleStatus = .polling
                    case .bye:
                        needsPostReconnectSync = true
                        backoffSeconds = 5
                        self.idleStatus = .connecting
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    case .stopped:
                        return
                    }
                } catch is IdleNotSupportedError {
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    self.activeIdleHandle = nil
                    self.serverSupportsIdle = false
                    self.idleStatus = .polling
                } catch {
                    self.activeIdleHandle = nil
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    self.activeIdleHandle = nil
                    if MailConnection.isAuthenticationError(error) {
                        self.idleStatus = .error(error.localizedDescription)
                        self.errorMessage = error.localizedDescription
                        return
                    }
                    guard self.networkSatisfied else {
                        self.idleStatus = .waitingForNetwork
                        return
                    }
                    needsPostReconnectSync = true
                    self.idleStatus = .error(error.localizedDescription)
                    let delay: TimeInterval
                    if reachedIdle && MailConnection.isConnectionDropped(error) {
                        // Healthy session was dropped by the server; reconnect quickly.
                        delay = 2.0 * Double.random(in: 0.8...1.2)
                        backoffSeconds = 5
                    } else {
                        delay = backoffSeconds * Double.random(in: 0.8...1.2)
                        backoffSeconds = min(60, backoffSeconds * 2)
                    }
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    private func pauseIdleForOffline() {
        idleGeneration &+= 1
        activeIdleHandle?.cancel()
        activeIdleHandle = nil
        idleTask?.cancel()
        idleTask = nil
        idleStatus = .waitingForNetwork
    }

    private func restartIdleLoop() {
        idleGeneration &+= 1
        activeIdleHandle?.cancel()
        activeIdleHandle = nil
        idleTask?.cancel()
        idleTask = nil
        startIdleLoop()
    }

    func stopIdle() {
        idleGeneration &+= 1
        activeIdleHandle?.cancel()
        activeIdleHandle = nil
        idleTask?.cancel()
        idleTask = nil
        stopPathMonitor()
        networkSatisfied = true
        idleStatus = .stopped
    }

    func restartIdle() {
        stopIdle()
        startIdle()
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        lastPathSignature = nil
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let signature = "\(satisfied)|\(path.isExpensive)|\(interfaces)"
            Task { @MainActor [weak self] in
                guard let self, self.pathMonitor === monitor else { return }
                self.networkSatisfied = satisfied
                guard let previous = self.lastPathSignature else {
                    self.lastPathSignature = signature
                    if !satisfied {
                        self.pauseIdleForOffline()
                    }
                    return
                }
                guard previous != signature else { return }
                self.lastPathSignature = signature
                let shouldKeepIdle = UIApplication.shared.applicationState != .background
                    || (self.settings.backgroundKeepAlive && BackgroundAudioKeepAlive.shared.isRunning)
                guard self.settings.isConfigured else { return }
                guard shouldKeepIdle else {
                    if !satisfied {
                        if self.idleTask != nil { self.pauseIdleForOffline() }
                    } else {
                        self.idleNeedsReconnect = true
                    }
                    return
                }
                self.pathDebounceTask?.cancel()
                if !satisfied {
                    self.pauseIdleForOffline()
                    return
                }
                // Debounce rapid Wi-Fi/cellular interface transitions before reconnecting.
                self.pathDebounceTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: Self.pathDebounceSeconds)
                    guard !Task.isCancelled, let self,
                          self.pathMonitor === monitor,
                          self.networkSatisfied,
                          self.settings.isConfigured else { return }
                    let stillKeepIdle = UIApplication.shared.applicationState != .background
                        || (self.settings.backgroundKeepAlive && BackgroundAudioKeepAlive.shared.isRunning)
                    guard stillKeepIdle else {
                        self.idleNeedsReconnect = true
                        return
                    }
                    self.restartIdleLoop()
                    _ = await self.syncInbox(isBackground: UIApplication.shared.applicationState != .active)
                }
            }
        }
        pathMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "com.light.lightemail.pathmonitor"))
    }

    private func stopPathMonitor() {
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
    }

    // MARK: Notifications & background refresh

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
    }

    private func inboxUnreadCount() -> Int {
        let inbox = ImapFolders.inbox(in: folders)
        if let info = folders.first(where: { $0.name == inbox }) {
            return max(0, info.unreadCount)
        }
        return cache[inbox]?.filter { !$0.isRead }.count ?? 0
    }

    private func updateFolderCounts(folder: String, messageCount: Int, unreadCount: Int) {
        guard let i = folders.firstIndex(where: { $0.name == folder }) else { return }
        folders[i].messageCount = max(0, messageCount)
        folders[i].unreadCount = max(0, unreadCount)
        LocalStore.saveAsync(folders, name: "folders.json")
    }

    private func adjustFolderUnreadCount(folder: String, delta: Int) {
        adjustFolderCounts(folder: folder, messageDelta: 0, unreadDelta: delta)
    }

    private func adjustFolderCounts(folder: String, messageDelta: Int, unreadDelta: Int) {
        guard messageDelta != 0 || unreadDelta != 0 else { return }
        if let i = folders.firstIndex(where: { $0.name == folder }) {
            folders[i].messageCount = max(0, folders[i].messageCount + messageDelta)
            folders[i].unreadCount = max(0, folders[i].unreadCount + unreadDelta)
            LocalStore.saveAsync(folders, name: "folders.json")
        }
        if isInboxFolder(folder) {
            if unreadDelta != 0 { updateAppBadge() }
            syncWidgetSnapshot()
        }
    }

    func updateAppBadge() {
        let count = settings.isConfigured ? inboxUnreadCount() : 0
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }

    private func notify(about fresh: [EmailMessage], uidValidity: Int?) async {
        let count = settings.isConfigured ? inboxUnreadCount() : 0
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
        let defaults = UserDefaults.standard
        let inboxName = ImapFolders.inbox(in: folders)
        let inboxEmails = cache[inboxName] ?? fresh
        let newest = inboxEmails.map(\.uid).max() ?? fresh.map(\.uid).max()

        if let uidValidity {
            let storedValidity = defaults.object(forKey: "lastNotifiedUidValidity") as? Int
            if let storedValidity, storedValidity != uidValidity {
                defaults.set(uidValidity, forKey: "lastNotifiedUidValidity")
                if let newest {
                    defaults.set(newest, forKey: "lastNotifiedUid")
                } else {
                    defaults.removeObject(forKey: "lastNotifiedUid")
                }
                return
            } else if storedValidity == nil {
                defaults.set(uidValidity, forKey: "lastNotifiedUidValidity")
            }
        }

        let last = defaults.object(forKey: "lastNotifiedUid") as? Int
        guard let newest else { return }

        // Initial launch baseline setup
        guard let last else {
            defaults.set(newest, forKey: "lastNotifiedUid")
            return
        }

        let unreadFromCache = inboxEmails.filter { !$0.isRead && $0.uid > last }
        let candidateMap = Dictionary(grouping: fresh + unreadFromCache, by: \.uid)
        let unseen = candidateMap.values.compactMap(\.first).sorted { $0.uid > $1.uid }

        guard let latest = unseen.first else { return }
        guard settings.enableNotifications else {
            defaults.set(max(latest.uid, last), forKey: "lastNotifiedUid")
            return
        }

        let inForeground = UIApplication.shared.applicationState == .active
        if inForeground, NotificationSound.play() {
            defaults.set(max(latest.uid, last), forKey: "lastNotifiedUid")
            return
        }

        let content = UNMutableNotificationContent()
        content.title = unseen.count == 1
            ? String(localized: "New Email from \(MimeText.displayName(latest.sender))")
            : String(localized: "\(unseen.count) new emails")
        content.body = latest.subject
        content.sound = NotificationSound.notificationSound
        content.badge = NSNumber(value: count)

        let requestIdentifier = "email-\(latest.id)"
        do {
            try await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: requestIdentifier, content: content, trigger: nil))
            defaults.set(max(latest.uid, last), forKey: "lastNotifiedUid")
        } catch {
            bgLogger.error("Failed to post notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setBackgroundRefreshRegistered(_ registered: Bool) {
        backgroundRefreshRegistered = registered
    }

    func refreshBackgroundRefreshStatus() {
        backgroundRefreshStatus = UIApplication.shared.backgroundRefreshStatus
        reloadBackgroundRefreshDiagnostics()
    }

    private func reloadBackgroundRefreshDiagnostics() {
        let defaults = UserDefaults.standard
        if let timestamp = defaults.object(forKey: bgLastAttemptDateKey) as? Double {
            backgroundRefreshLastAttempt = Date(timeIntervalSince1970: timestamp)
        } else {
            backgroundRefreshLastAttempt = nil
        }
        if let raw = defaults.string(forKey: bgLastAttemptOutcomeKey) {
            backgroundRefreshLastOutcome = BackgroundRefreshOutcome(rawValue: raw)
        } else {
            backgroundRefreshLastOutcome = nil
        }
        backgroundRefreshLastSubmitError = defaults.string(forKey: bgLastSubmitErrorKey)
    }

    func recordBackgroundRefreshAttempt(outcome: BackgroundRefreshOutcome) {
        Self.persistBackgroundRefreshAttempt(outcome: outcome)
        reloadBackgroundRefreshDiagnostics()
    }

    /// Safe to call synchronously from BGTask.expirationHandler before setTaskCompleted.
    nonisolated static func persistBackgroundRefreshAttempt(outcome: BackgroundRefreshOutcome) {
        let defaults = UserDefaults.standard
        defaults.set(Date().timeIntervalSince1970, forKey: bgLastAttemptDateKey)
        defaults.set(outcome.rawValue, forKey: bgLastAttemptOutcomeKey)
        switch outcome {
        case .success:
            bgLogger.info("Background refresh completed successfully")
        case .failed:
            bgLogger.error("Background refresh sync failed")
        case .expired:
            bgLogger.warning("Background refresh task expired before completion")
        }
    }

    func scheduleBackgroundRefresh() {
        backgroundRefreshStatus = UIApplication.shared.backgroundRefreshStatus
        guard settings.isConfigured else { return }
        guard backgroundRefreshRegistered else {
            let message = "Task identifier is not registered with BGTaskScheduler."
            bgLogger.error("\(message, privacy: .public)")
            UserDefaults.standard.set(message, forKey: bgLastSubmitErrorKey)
            backgroundRefreshLastSubmitError = message
            return
        }
        guard backgroundRefreshStatus == .available else {
            bgLogger.notice("Skipping BGAppRefreshTask submission; backgroundRefreshStatus=\(self.backgroundRefreshStatus.rawValue, privacy: .public)")
            UserDefaults.standard.removeObject(forKey: bgLastSubmitErrorKey)
            backgroundRefreshLastSubmitError = nil
            return
        }
        let submitError = Self.submitBackgroundRefreshRequests()
        if let submitError {
            UserDefaults.standard.set(submitError, forKey: bgLastSubmitErrorKey)
            backgroundRefreshLastSubmitError = submitError
        } else {
            UserDefaults.standard.removeObject(forKey: bgLastSubmitErrorKey)
            backgroundRefreshLastSubmitError = nil
        }
    }

    /// Safe to call from BGTask.expirationHandler on any queue (touches no UIKit or MainActor state).
    @discardableResult
    nonisolated static func submitBackgroundRefreshRequests() -> String? {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskId2)

        let refreshRequest = BGAppRefreshTaskRequest(identifier: Self.refreshTaskId)
        refreshRequest.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)

        let processingRequest = BGProcessingTaskRequest(identifier: Self.processingTaskId)
        processingRequest.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
        processingRequest.requiresNetworkConnectivity = true
        processingRequest.requiresExternalPower = false

        var lastErrorMessage: String?

        let requests: [BGTaskRequest] = [refreshRequest, processingRequest]
        for req in requests {
            do {
                try BGTaskScheduler.shared.submit(req)
                bgLogger.debug("Successfully scheduled \(req.identifier, privacy: .public)")
            } catch let error as NSError {
                if error.domain == BGTaskScheduler.errorDomain,
                   let code = BGTaskScheduler.Error.Code(rawValue: error.code) {
                    switch code {
                    case .unavailable:
                        lastErrorMessage = "Background refresh is unavailable on this device."
                        bgLogger.error("BGTaskScheduler unavailable for \(req.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    case .tooManyPendingTaskRequests:
                        lastErrorMessage = "Too many pending background tasks."
                        bgLogger.error("Too many pending tasks for \(req.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    case .notPermitted:
                        lastErrorMessage = "Background task identifier is not permitted in Info.plist."
                        bgLogger.error("Task not permitted \(req.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    @unknown default:
                        lastErrorMessage = error.localizedDescription
                        bgLogger.error("Failed to schedule \(req.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                } else {
                    lastErrorMessage = error.localizedDescription
                    bgLogger.error("Failed to schedule \(req.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        return lastErrorMessage
    }

    func sendTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Light Mail Notification Test")
        content.body = String(localized: "Background notifications are working properly.")
        content.sound = NotificationSound.notificationSound
        content.badge = NSNumber(value: inboxUnreadCount())

        let request = UNNotificationRequest(
            identifier: "test-notification-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false))
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Task { @MainActor in self.errorMessage = error.localizedDescription }
            }
        }
    }

    func clearForceCloseReminderNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.forceCloseNotificationId])
        center.removeDeliveredNotifications(withIdentifiers: [Self.forceCloseNotificationId])
    }

    /// Best-effort local notification when iOS terminates the running app (e.g. swiped away in App Switcher).
    /// Blocks briefly so the XPC request reaches `usernoted` before the process exits.
    func handleAppWillTerminate() {
        guard settings.notifyOnForceClose, settings.isConfigured else { return }

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Light Mail was closed")
        content.body = String(localized: "Tap to reopen Light Mail so new emails keep arriving in the background.")
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: Self.forceCloseNotificationId,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )

        let semaphore = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                bgLogger.error("Failed to schedule force-close reminder: \(error.localizedDescription, privacy: .public)")
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
    }

    // MARK: Contacts

    static func hasContactsAccess(_ status: CNAuthorizationStatus) -> Bool {
        // Raw value 4 is CNAuthorizationStatus.limited (iOS 18+); checked by rawValue for Xcode 15 SDK compatibility.
        status == .authorized || status.rawValue == 4
    }

    var isContactsAccessGranted: Bool {
        Self.hasContactsAccess(contactsAuthorizationStatus)
    }

    var isContactsAccessDenied: Bool {
        contactsAuthorizationStatus == .denied || contactsAuthorizationStatus == .restricted
    }

    /// Combined contacts from the local address book and the iOS Contacts app, deduplicated by email address.
    var allContacts: [Contact] {
        var byEmail: [String: Contact] = [:]
        for contact in systemContacts {
            let key = contact.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty { byEmail[key] = contact }
        }
        for contact in contacts {
            let key = contact.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty { byEmail[key] = contact }
        }
        return byEmail.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Contacts retrieved from the iOS Contacts app that are not already stored in the local address book.
    var systemOnlyContacts: [Contact] {
        let localEmails = Set(contacts.map { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return systemContacts.filter {
            !localEmails.contains($0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    func localContact(forEmail email: String) -> Contact? {
        let target = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        return contacts.first { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target }
    }

    func systemContact(forEmail email: String) -> Contact? {
        let target = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        return systemContacts.first { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target }
    }

    private func saveContacts() {
        contacts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        LocalStore.save(contacts, name: "contacts.json")
    }

    func addContact(name: String, email: String) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else { return }
        let resolvedName = trimmedName.isEmpty ? trimmedEmail : trimmedName
        if let i = contacts.firstIndex(where: {
            $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmedEmail.lowercased()
        }) {
            contacts[i].name = resolvedName
            contacts[i].email = trimmedEmail
        } else {
            contacts.append(Contact(name: resolvedName, email: trimmedEmail))
        }
        saveContacts()
    }

    func update(_ contact: Contact) {
        if let i = contacts.firstIndex(where: { $0.id == contact.id }) { contacts[i] = contact; saveContacts() }
    }

    func delete(_ contact: Contact) {
        contacts.removeAll { $0.id == contact.id }
        saveContacts()
    }

    nonisolated private static func requestContactsAccess() async -> Bool {
        let store = CNContactStore()
        return (try? await store.requestAccess(for: .contacts)) ?? false
    }

    nonisolated private static func fetchSystemContactsFromStore() async throws -> [Contact] {
        try await Task.detached(priority: .userInitiated) {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactNicknameKey as CNKeyDescriptor,
                CNContactEmailAddressesKey as CNKeyDescriptor,
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            request.unifyResults = true
            var results: [Contact] = []
            var seen = Set<String>()
            try store.enumerateContacts(with: request) { c, _ in
                let formatted = CNContactFormatter.string(from: c, style: .fullName)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedName: String
                if !formatted.isEmpty {
                    resolvedName = formatted
                } else {
                    let parts = [c.givenName, c.familyName]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !parts.isEmpty {
                        resolvedName = parts
                    } else if !c.organizationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        resolvedName = c.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        resolvedName = c.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                for value in c.emailAddresses {
                    let email = (value.value as String).trimmingCharacters(in: .whitespacesAndNewlines)
                    let normalized = email.lowercased()
                    if !email.isEmpty, seen.insert(normalized).inserted {
                        results.append(Contact(name: resolvedName.isEmpty ? email : resolvedName, email: email))
                    }
                }
            }
            results.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return results
        }.value
    }

    /// Retrieves email addresses from the iOS Contacts app; requests permission if needed when `requestPermissionIfNeeded` is true.
    @discardableResult
    func loadSystemContacts(requestPermissionIfNeeded: Bool = false) async -> Bool {
        var status = CNContactStore.authorizationStatus(for: .contacts)
        contactsAuthorizationStatus = status
        if status == .notDetermined {
            guard requestPermissionIfNeeded else { return false }
            let granted = await Self.requestContactsAccess()
            status = CNContactStore.authorizationStatus(for: .contacts)
            contactsAuthorizationStatus = status
            guard granted || Self.hasContactsAccess(status) else { return false }
        } else if !Self.hasContactsAccess(status) {
            systemContacts = []
            return false
        }
        do {
            let fetched = try await Self.fetchSystemContactsFromStore()
            let existingIDs = Dictionary(
                systemContacts.map { ($0.email.lowercased(), $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
            systemContacts = fetched.map { c in
                var copy = c
                if let id = existingIDs[c.email.lowercased()] { copy.id = id }
                return copy
            }
            return true
        } catch {
            return false
        }
    }

    /// Copies email addresses from the iOS Contacts app into the local address book; returns the number of new contacts.
    func importSystemContacts() async -> Int? {
        guard await loadSystemContacts(requestPermissionIfNeeded: true) else { return nil }
        var known = Set(contacts.map { $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
        var added = 0
        for contact in systemContacts {
            let email = contact.email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !email.isEmpty, known.insert(email.lowercased()).inserted {
                contacts.append(Contact(name: contact.name, email: email))
                added += 1
            }
        }
        if added > 0 {
            saveContacts()
        }
        return added
    }

    // MARK: Backup

    func exportBackup() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(settings.makeBackup(contacts: contacts))
    }

    func importBackup(_ data: Data) -> Bool {
        guard let backup = try? JSONDecoder().decode(AppSettings.Backup.self, from: data) else { return false }
        let previous = settings.account
        let accountChanged = previous.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            != backup.account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            || previous.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            != backup.account.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if accountChanged {
            stopIdle()
            clearCachedMailboxState()
            settings.password = ""
        }
        settings.apply(backup)
        contacts = backup.contacts
        saveContacts()
        updateAppBadge()
        syncWidgetSnapshot(forceReload: true)
        return true
    }
}

/// Thread-safe guard ensuring UIBackgroundTaskIdentifier is ended exactly once
/// even if the background sync task completes at the same instant iOS expires it.
private final class BackgroundTaskGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func set(_ newID: UIBackgroundTaskIdentifier) {
        lock.lock()
        let previous = identifier
        identifier = newID
        lock.unlock()
        if previous != .invalid && previous != newID {
            UIApplication.shared.endBackgroundTask(previous)
        }
    }

    func end() {
        lock.lock()
        let current = identifier
        identifier = .invalid
        lock.unlock()
        if current != .invalid {
            UIApplication.shared.endBackgroundTask(current)
        }
    }
}

/// Thread-safe bridge so task cancellation can close the IMAP socket even while
/// connecting, negotiating TLS, logging in, or selecting a mailbox.
private final class ImapCancelHandle: @unchecked Sendable {
    private let lock = NSLock()
    private weak var client: ImapClient?
    private var cancelled = false

    func attach(_ client: ImapClient) {
        lock.lock()
        self.client = client
        let shouldClose = cancelled
        lock.unlock()
        if shouldClose { client.closeNow() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = client
        lock.unlock()
        current?.closeNow()
    }
}
