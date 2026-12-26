import Foundation
import UIKit
import Network
import Contacts
import UserNotifications
import BackgroundTasks

enum IdleStatus: Equatable {
    case stopped
    case connecting
    case idle
    case polling
    case error(String)
}

@MainActor
final class MailService: ObservableObject {
    static let shared = MailService()
    static let refreshTaskId = "com.light.lightemail.refresh"
    private static let syncLimit = 50
    private static let fallbackPollSeconds: UInt64 = 60
    private static let idleRefreshSeconds: TimeInterval = 12 * 60

    let settings = AppSettings()

    @Published var folders: [FolderInfo] = []
    @Published var currentFolder = "INBOX"
    @Published var emails: [EmailMessage] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var contacts: [Contact] = []
    @Published private(set) var idleStatus: IdleStatus = .stopped

    private var cache: [String: [EmailMessage]] = [:]
    private var folderAttributes: [String: [String]] = [:]
    private var idleTask: Task<Void, Never>?
    private var idleGeneration: UInt64 = 0
    private var activeIdleHandle: ImapCancelHandle?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    private var activeInboxSyncTask: Task<Int?, Never>?
    private var hasActivatedOnce = false
    private var serverSupportsIdle: Bool?

    private init() {
        cache = LocalStore.load([String: [EmailMessage]].self, name: "emails.json") ?? [:]
        folders = LocalStore.load([FolderInfo].self, name: "folders.json") ?? []
        folderAttributes = LocalStore.load([String: [String]].self, name: "folderAttributes.json") ?? [:]
        contacts = LocalStore.load([Contact].self, name: "contacts.json") ?? []
        emails = cache[currentFolder] ?? []
    }

    var account: Account { settings.account }

    private func connectionInfo() throws -> (Account, String) {
        guard settings.isConfigured else { throw MailError(String(localized: "Add an account in Settings first.")) }
        return (settings.account, settings.password)
    }

    private func withImap<T>(onOpen: ((ImapClient) -> Void)? = nil,
                             _ body: (ImapClient) async throws -> T) async throws -> T {
        let (acc, pw) = try connectionInfo()
        return try await ImapClient.withSession(account: acc, password: pw, onOpen: onOpen, body)
    }

    private func persistCache() { LocalStore.save(cache, name: "emails.json") }

    private func isTrash(_ folder: String) -> Bool {
        folder == specialFolder("trash")
    }

    func specialFolder(_ kind: String) -> String? {
        ImapFolders.special(kind, attributes: folderAttributes, names: folders.map(\.name))
    }

    // MARK: Account

    func resetAll() {
        stopIdle()
        serverSupportsIdle = nil
        let relayURL = settings.pushRelayURL
        let relayToken = settings.pushRelayAuthToken
        let accountEmail = settings.account.email
        if !relayURL.isEmpty {
            Task {
                await PushNotificationManager.shared.unregister(
                    relayURL: relayURL,
                    authToken: relayToken,
                    accountEmail: accountEmail
                )
            }
        }
        cache = [:]; folders = []; emails = []; folderAttributes = [:]
        ["emails.json", "folders.json", "folderAttributes.json"].forEach(LocalStore.remove)
        settings.password = ""
        settings.pushRelayAuthToken = ""
        settings.enablePushNotifications = false
        settings.pushRelayURL = ""
        settings.account = Account()
        UserDefaults.standard.removeObject(forKey: "lastNotifiedUid")
        currentFolder = "INBOX"
        updateAppBadge()
    }

    /// Verifies credentials by logging in and listing folders.
    func verifyAndSave(account: Account, password: String) async throws {
        let listed = try await ImapClient.withSession(account: account, password: password) { try await $0.listFolders() }
        guard !listed.isEmpty else { throw MailError(String(localized: "No folders found")) }
        settings.account = account
        settings.password = password
        serverSupportsIdle = nil
        await refreshFolders()
        await refreshEmails()
        restartIdle()
        scheduleBackgroundRefresh()
    }

    // MARK: Folders

    func refreshFolders() async {
        do {
            let result: ([FolderInfo], [String: [String]]) = try await withImap { c in
                let listed = try await c.listFolders()
                var infos: [FolderInfo] = []
                var attrs: [String: [String]] = [:]
                for f in listed {
                    let st = (try? await c.status(f.name)) ?? (0, 0)
                    infos.append(FolderInfo(name: f.name, messageCount: st.0, unreadCount: st.1))
                    attrs[f.name] = f.attributes
                }
                return (infos, attrs)
            }
            var sorted = result.0
            sorted.sort { a, b in
                if a.name.uppercased() == "INBOX" { return true }
                if b.name.uppercased() == "INBOX" { return false }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }
            folders = sorted
            folderAttributes = result.1
            LocalStore.save(folders, name: "folders.json")
            LocalStore.save(folderAttributes, name: "folderAttributes.json")
            updateAppBadge()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectFolder(_ name: String) {
        currentFolder = name
        emails = cache[name] ?? []
        Task { await refreshEmails() }
    }

    // MARK: Sync

    /// Syncs a folder and returns the newly discovered unread messages.
    @discardableResult
    func sync(folder: String) async throws -> [EmailMessage] {
        let (folderStatus, summaries): ((messages: Int, unseen: Int)?, [HeaderSummary]) = try await withImap { c in
            let st = try? await c.status(folder)
            try await c.select(folder, readOnly: true)
            return (st, try await c.fetchLatestSummaries(limit: Self.syncLimit))
        }
        var existing = Dictionary(uniqueKeysWithValues: (cache[folder] ?? []).map { ($0.uid, $0) })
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
        }
        if folder == currentFolder { emails = cache[folder] ?? [] }
        if folder == ImapFolders.inbox(in: folders) || folder.uppercased() == "INBOX" {
            updateAppBadge()
        }
        return fresh
    }

    func refreshEmails(showLoading: Bool = true) async {
        guard settings.isConfigured else { return }
        if showLoading { isLoading = true }
        defer { isLoading = false }
        do {
            let fresh = try await sync(folder: currentFolder)
            if currentFolder.uppercased() == "INBOX" { await notify(about: fresh) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Used by background refresh, APNs pushes, and IDLE: always syncs the inbox.
    /// Returns true if the sync succeeded.
    @discardableResult
    func syncInbox() async -> Bool {
        return await syncInboxNewUnreadCount() != nil
    }

    /// Coalesces concurrent inbox syncs and returns the number of newly discovered unread messages,
    /// or nil if the sync failed.
    @discardableResult
    func syncInboxNewUnreadCount() async -> Int? {
        guard settings.isConfigured else { return nil }
        if let existing = activeInboxSyncTask {
            return await existing.value
        }
        let task = Task<Int?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let inbox = ImapFolders.inbox(in: self.folders)
            do {
                let fresh = try await self.sync(folder: inbox)
                await self.notify(about: fresh)
                return fresh.count
            } catch {
                return nil
            }
        }
        activeInboxSyncTask = task
        let result = await task.value
        activeInboxSyncTask = nil
        return result
    }

    // MARK: Message actions

    func loadContent(_ email: EmailMessage) async -> EmailMessage {
        if let cached = cache[email.folder]?.first(where: { $0.uid == email.uid }), cached.contentLoaded {
            if !cached.isRead { setRead(cached, true) }
            return cached
        }
        do {
            let raw: Data = try await withImap { c in
                try await c.select(email.folder)
                let data = try await c.fetchRawMessage(uid: email.uid)
                if !email.isRead { try? await c.setSeen(uid: email.uid, seen: true) }
                return data
            }
            let parsed = MimeExtractor.extract(from: raw)
            var updated = email
            updated.text = parsed.text
            updated.html = parsed.html
            updated.attachments = parsed.attachments
            updated.hasAttachments = !parsed.attachments.isEmpty
            updated.contentLoaded = true
            updated.isRead = true
            replace(updated)
            if !email.isRead { adjustFolderUnreadCount(folder: email.folder, delta: -1) }
            return updated
        } catch {
            errorMessage = error.localizedDescription
            var failed = email
            failed.text = String(localized: "Error reading content")
            return failed
        }
    }

    private func replace(_ message: EmailMessage) {
        guard var list = cache[message.folder], let i = list.firstIndex(where: { $0.uid == message.uid }) else { return }
        list[i] = message
        cache[message.folder] = list
        persistCache()
        if message.folder == currentFolder { emails = list }
    }

    func setRead(_ email: EmailMessage, _ read: Bool) {
        let delta = email.isRead == read ? 0 : (read ? -1 : 1)
        var updated = email
        updated.isRead = read
        replace(updated)
        if delta != 0 { adjustFolderUnreadCount(folder: email.folder, delta: delta) }
        Task {
            do {
                try await withImap { c in
                    try await c.select(email.folder)
                    try await c.setSeen(uid: email.uid, seen: read)
                }
            } catch {
                errorMessage = error.localizedDescription
                replace(email)
                if delta != 0 { adjustFolderUnreadCount(folder: email.folder, delta: -delta) }
            }
        }
    }

    private func removeLocal(_ email: EmailMessage) {
        cache[email.folder]?.removeAll { $0.uid == email.uid }
        persistCache()
        if email.folder == currentFolder { emails = cache[email.folder] ?? [] }
    }

    func delete(_ email: EmailMessage) async {
        do {
            let trash = specialFolder("trash")
            try await withImap { c in
                try await c.select(email.folder)
                if let trash, trash != email.folder { try await c.copy(uid: email.uid, to: trash) }
                try await c.delete(uid: email.uid)
            }
            removeLocal(email)
            if !email.isRead { adjustFolderUnreadCount(folder: email.folder, delta: -1) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func move(_ email: EmailMessage, to target: String) async {
        do {
            try await withImap { c in
                try await c.select(email.folder)
                try await c.copy(uid: email.uid, to: target)
                try await c.delete(uid: email.uid)
            }
            removeLocal(email)
            cache[target] = nil // refreshed on next visit
            if !email.isRead {
                adjustFolderUnreadCount(folder: email.folder, delta: -1)
                adjustFolderUnreadCount(folder: target, delta: 1)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func emptyTrash() async {
        guard let trash = specialFolder("trash") else { return }
        do {
            try await withImap { c in
                try await c.select(trash)
                try await c.expungeAll()
            }
            cache[trash] = []
            persistCache()
            if currentFolder == trash { emails = [] }
            await refreshFolders()
        } catch {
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
            guard let (data, _) = MimeExtractor.attachmentData(in: raw, partIndex: attachment.partIndex) else {
                throw MailError(String(localized: "Attachment not found"))
            }
            let safeName = attachment.fileName.replacingOccurrences(of: "/", with: "_")
            let url = LocalStore.attachmentsDirectory.appendingPathComponent("\(email.uid)-\(safeName)")
            try data.write(to: url, options: .completeFileProtection)
            return url
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: Sending

    func send(to: String, cc: String, bcc: String, subject: String, body: String,
              attachments: [OutgoingAttachment]) async -> Bool {
        do {
            let (acc, pw) = try connectionInfo()
            let toList = MimeText.addresses(in: to), ccList = MimeText.addresses(in: cc), bccList = MimeText.addresses(in: bcc)
            guard !toList.isEmpty else { throw MailError(String(localized: "Enter a recipient")) }
            let message = MimeBuilder.build(from: acc.email, fromName: acc.senderName, to: toList, cc: ccList,
                                            subject: subject, body: body, attachments: attachments)
            try await SmtpClient.send(account: acc, password: pw, recipients: toList + ccList + bccList, message: message)
            if let sent = specialFolder("sent") {
                try? await withImap { try await $0.append(message: message, to: sent) }
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: Push replacement (IDLE while the app is active)

    private enum IdleStep {
        case unsupported
        case needsSync(exists: Int)
        case idle(IdleOutcome, exists: Int)
    }

    func handleAppDidBecomeActive() {
        let shouldSyncOnResume = hasActivatedOnce
        hasActivatedOnce = true
        startIdle()
        if shouldSyncOnResume && settings.isConfigured {
            Task { [weak self] in
                guard let self else { return }
                await self.syncInbox()
                if self.currentFolder.uppercased() != "INBOX" {
                    await self.refreshEmails(showLoading: false)
                }
            }
        }
    }

    func handleAppDidEnterBackground() {
        stopIdle()
        scheduleBackgroundRefresh()
    }

    func startIdle() {
        guard idleTask == nil, settings.isConfigured else { return }
        startPathMonitor()
        idleGeneration &+= 1
        let generation = idleGeneration
        idleTask = Task { [weak self] in
            var backoffSeconds: TimeInterval = 5
            var lastSyncedExists: Int?
            while !Task.isCancelled {
                guard let self, self.idleGeneration == generation else { return }
                if self.serverSupportsIdle == false {
                    self.idleStatus = .polling
                    try? await Task.sleep(nanoseconds: Self.fallbackPollSeconds * 1_000_000_000)
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    await self.syncInbox()
                    continue
                }
                let inbox = ImapFolders.inbox(in: self.folders)
                let knownCount = self.folders.first(where: { $0.name == inbox })?.messageCount
                let handle = ImapCancelHandle()
                self.activeIdleHandle = handle
                self.idleStatus = .connecting
                do {
                    let step: IdleStep = try await withTaskCancellationHandler {
                        try await self.withImap(onOpen: { client in
                            handle.attach(client)
                        }) { c in
                            if self.serverSupportsIdle == nil {
                                let supported = try await c.supportsIdle()
                                if !supported { return .unsupported }
                            }
                            try await c.select(inbox, readOnly: true)
                            let currentExists = c.selectedExists
                            if let lastSyncedExists {
                                if currentExists != lastSyncedExists {
                                    return .needsSync(exists: currentExists)
                                }
                            } else if let knownCount, currentExists != knownCount {
                                return .needsSync(exists: currentExists)
                            }
                            if self.idleGeneration == generation {
                                self.idleStatus = .idle
                            }
                            let outcome = try await c.idle(maxSeconds: Self.idleRefreshSeconds)
                            return .idle(outcome, exists: c.selectedExists)
                        }
                    } onCancel: {
                        handle.cancel()
                    }
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    self.activeIdleHandle = nil
                    switch step {
                    case .unsupported:
                        self.serverSupportsIdle = false
                        self.idleStatus = .polling
                    case .needsSync(let exists):
                        backoffSeconds = 5
                        self.serverSupportsIdle = true
                        await self.syncInbox()
                        lastSyncedExists = exists
                    case .idle(.changed, let exists):
                        backoffSeconds = 5
                        self.serverSupportsIdle = true
                        await self.syncInbox()
                        lastSyncedExists = exists
                    case .idle(.timeout, let exists):
                        backoffSeconds = 5
                        self.serverSupportsIdle = true
                        lastSyncedExists = exists
                    case .idle(.bye, _):
                        backoffSeconds = 5
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                } catch is IdleNotSupportedError {
                    guard !Task.isCancelled, self.idleGeneration == generation else { return }
                    self.activeIdleHandle = nil
                    self.serverSupportsIdle = false
                    self.idleStatus = .polling
                } catch {
                    self.activeIdleHandle = nil
                    if Task.isCancelled || self.idleGeneration != generation { return }
                    self.idleStatus = .error(error.localizedDescription)
                    let delay = backoffSeconds
                    backoffSeconds = min(60, backoffSeconds * 2)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    func stopIdle() {
        idleGeneration &+= 1
        activeIdleHandle?.cancel()
        activeIdleHandle = nil
        idleTask?.cancel()
        idleTask = nil
        stopPathMonitor()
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
                guard let self else { return }
                guard let previous = self.lastPathSignature else {
                    self.lastPathSignature = signature
                    return
                }
                guard previous != signature else { return }
                self.lastPathSignature = signature
                guard satisfied, UIApplication.shared.applicationState == .active, self.settings.isConfigured else { return }
                self.restartIdle()
            }
        }
        pathMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "com.light.lightemail.pathmonitor"))
    }

    private func stopPathMonitor() {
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
        folders[i].messageCount = messageCount
        folders[i].unreadCount = max(0, unreadCount)
        LocalStore.save(folders, name: "folders.json")
    }

    private func adjustFolderUnreadCount(folder: String, delta: Int) {
        guard delta != 0 else { return }
        if let i = folders.firstIndex(where: { $0.name == folder }) {
            folders[i].unreadCount = max(0, folders[i].unreadCount + delta)
            LocalStore.save(folders, name: "folders.json")
        }
        if folder == ImapFolders.inbox(in: folders) || folder.uppercased() == "INBOX" {
            updateAppBadge()
        }
    }

    func updateAppBadge() {
        let count = settings.isConfigured ? inboxUnreadCount() : 0
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }

    private func notify(about fresh: [EmailMessage]) async {
        let count = settings.isConfigured ? inboxUnreadCount() : 0
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: "lastNotifiedUid") as? Int
        let newest = (cache[ImapFolders.inbox(in: folders)] ?? fresh).map(\.uid).max() ?? fresh.map(\.uid).max()
        guard let newest else { return }
        defer { defaults.set(max(newest, last ?? 0), forKey: "lastNotifiedUid") }
        guard let last else { return }
        let unseen = fresh.filter { $0.uid > last }.sorted { $0.uid > $1.uid }
        guard let latest = unseen.first else { return }
        guard settings.enableNotifications else { return }
        let inForeground = UIApplication.shared.applicationState == .active
        if inForeground, NotificationSound.play() { return }
        let content = UNMutableNotificationContent()
        content.title = unseen.count == 1
            ? String(localized: "New Email from \(MimeText.displayName(latest.sender))")
            : String(localized: "\(unseen.count) new emails")
        content.body = latest.subject
        content.sound = NotificationSound.notificationSound
        content.badge = NSNumber(value: count)
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "new-mail", content: content, trigger: nil))
    }

    func scheduleBackgroundRefresh() {
        guard settings.isConfigured else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: Contacts

    private func saveContacts() {
        contacts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        LocalStore.save(contacts, name: "contacts.json")
    }

    func addContact(name: String, email: String) {
        contacts.append(Contact(name: name.isEmpty ? email : name, email: email))
        saveContacts()
    }

    func update(_ contact: Contact) {
        if let i = contacts.firstIndex(where: { $0.id == contact.id }) { contacts[i] = contact; saveContacts() }
    }

    func delete(_ contact: Contact) {
        contacts.removeAll { $0.id == contact.id }
        saveContacts()
    }

    /// Copies email addresses from the system contacts; returns the number of new contacts.
    func importSystemContacts() async -> Int? {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return nil }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var known = Set(contacts.map { $0.email.lowercased().trimmingCharacters(in: .whitespaces) })
        var added = 0
        let request = CNContactFetchRequest(keysToFetch: keys)
        try? store.enumerateContacts(with: request) { c, _ in
            let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            for value in c.emailAddresses {
                let email = (value.value as String).trimmingCharacters(in: .whitespaces)
                if !email.isEmpty, known.insert(email.lowercased()).inserted {
                    self.contacts.append(Contact(name: name.isEmpty ? email : name, email: email))
                    added += 1
                }
            }
        }
        saveContacts()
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
        settings.apply(backup)
        contacts = backup.contacts
        saveContacts()
        return true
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
