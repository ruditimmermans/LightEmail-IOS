import SwiftUI
import UniformTypeIdentifiers
import LocalAuthentication

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct AccountSetupView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    let isFirstRun: Bool

    @State private var email = ""
    @State private var password = ""
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var imapSecurity: SecurityMode = .sslTls
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var smtpSecurity: SecurityMode = .sslTls
    @State private var senderName = ""
    @State private var showPassword = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("IMAP Settings") {
                TextField("Email", text: $email)
                    .keyboardType(.emailAddress).textContentType(.username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                HStack {
                    Group {
                        if showPassword { TextField("Password", text: $password) }
                        else { SecureField("Password", text: $password) }
                    }
                    .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button { showPassword.toggle() } label: { Image(systemName: showPassword ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless)
                }
                TextField("IMAP Server", text: $imapHost)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("IMAP Port", text: $imapPort).keyboardType(.numberPad)
                Picker("IMAP Security", selection: imapSecurityBinding) {
                    ForEach(SecurityMode.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("SMTP Settings") {
                TextField("SMTP Server", text: $smtpHost)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("SMTP Port", text: $smtpPort).keyboardType(.numberPad)
                Picker("SMTP Security", selection: smtpSecurityBinding) {
                    ForEach(SecurityMode.allCases) { Text($0.title).tag($0) }
                }
                TextField("Sender Name", text: $senderName)
            }
            if let error { Section { Text(error).foregroundStyle(.red) } }
            Section {
                Button {
                    save()
                } label: {
                    HStack { Text(isFirstRun ? "Add" : "Save"); if busy { Spacer(); ProgressView() } }
                }
                .disabled(busy || email.isEmpty || password.isEmpty || imapHost.isEmpty || smtpHost.isEmpty)
            }
            Section {
                Text("Credentials are stored in the iOS Keychain and only sent to your own mail server.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .themedBackground()
        .navigationTitle(isFirstRun ? "Add Account" : "Account")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let a = settings.account
            guard !a.email.isEmpty, email.isEmpty else { return }
            email = a.email
            imapHost = a.imapHost
            imapPort = String(a.imapPort)
            imapSecurity = a.imapSecurity
            smtpHost = a.smtpHost
            smtpPort = String(a.smtpPort)
            smtpSecurity = a.smtpSecurity
            senderName = a.senderName
            password = settings.password
        }
    }

    private var imapSecurityBinding: Binding<SecurityMode> {
        Binding(
            get: { imapSecurity },
            set: { mode in
                imapSecurity = mode
                if mode == .sslTls && imapPort == "143" { imapPort = "993" }
                else if mode == .startTls && imapPort == "993" { imapPort = "143" }
            }
        )
    }

    private var smtpSecurityBinding: Binding<SecurityMode> {
        Binding(
            get: { smtpSecurity },
            set: { mode in
                smtpSecurity = mode
                if mode == .sslTls && smtpPort == "587" { smtpPort = "465" }
                else if mode == .startTls && smtpPort == "465" { smtpPort = "587" }
            }
        )
    }

    private func save() {
        error = nil
        guard let validImapPort = Int(imapPort.trimmingCharacters(in: .whitespaces)), (1...65535).contains(validImapPort),
              let validSmtpPort = Int(smtpPort.trimmingCharacters(in: .whitespaces)), (1...65535).contains(validSmtpPort) else {
            error = String(localized: "Enter valid port numbers (1-65535).")
            return
        }
        busy = true
        let account = Account(email: email.trimmingCharacters(in: .whitespaces),
                              imapHost: imapHost.trimmingCharacters(in: .whitespaces),
                              imapPort: validImapPort,
                              imapSecurity: imapSecurity,
                              smtpHost: smtpHost.trimmingCharacters(in: .whitespaces),
                              smtpPort: validSmtpPort,
                              smtpSecurity: smtpSecurity,
                              senderName: senderName.trimmingCharacters(in: .whitespaces))
        Task {
            do {
                try await service.verifyAndSave(account: account, password: password)
                if !isFirstRun { dismiss() }
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var pushManager = PushNotificationManager.shared
    @State private var exportDoc: BackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var message: String?
    @State private var confirmRemove = false

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    AccountSetupView(isFirstRun: false)
                } label: {
                    VStack(alignment: .leading) {
                        Text(settings.account.email)
                        Text(settings.account.imapHost).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Appearance") {
                Picker("Theme Mode", selection: $settings.themeMode) {
                    ForEach(ThemeMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Black Mode", isOn: $settings.blackMode)
                Toggle("Color Mode (Posteo Green)", isOn: $settings.useColorMode)
                VStack(alignment: .leading) {
                    Text("Text Size: \(Int(settings.textSize)) pt")
                    Slider(value: $settings.textSize, in: 12...28, step: 1)
                }
                VStack(alignment: .leading) {
                    Text("Header Text Size: \(Int(settings.headerTextSize)) pt")
                    Slider(value: $settings.headerTextSize, in: 12...30, step: 1)
                }
            }
            Section("Email Signature") {
                TextEditor(text: $settings.signature).frame(minHeight: 90)
            }
            Section("Security") {
                Toggle("Require Face ID / passcode", isOn: Binding(
                    get: { settings.requireLock },
                    set: { enable in
                        if enable { settings.requireLock = true; return }
                        confirmUnlock()
                    }))
                Text("When turned off, the app opens without asking for Face ID or your passcode.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Toggle("New email notifications", isOn: $settings.enableNotifications)
                NotificationSoundRow()
                HStack {
                    Text("Live updates")
                    Spacer()
                    Text(liveUpdateStatusText)
                        .foregroundStyle(.secondary)
                }
                Toggle("Push notifications (APNs)", isOn: Binding(
                    get: { settings.enablePushNotifications },
                    set: { enabled in
                        settings.enablePushNotifications = enabled
                        if enabled {
                            pushManager.registerForRemoteNotificationsIfEnabled(settings: settings)
                        } else {
                            let relayURL = settings.pushRelayURL
                            let authToken = settings.pushRelayAuthToken
                            let email = settings.account.email
                            Task {
                                await pushManager.unregister(
                                    relayURL: relayURL,
                                    authToken: authToken,
                                    accountEmail: email
                                )
                            }
                        }
                    }
                ))
                .disabled(!settings.enableNotifications)
                if settings.enablePushNotifications && settings.enableNotifications {
                    TextField("Push relay URL", text: $settings.pushRelayURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Relay auth token (optional)", text: relayAuthTokenBinding)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Register device") {
                        Task {
                            if pushManager.deviceTokenHex == nil {
                                pushManager.registerForRemoteNotificationsIfEnabled(settings: settings)
                            } else {
                                await pushManager.syncRegistration(settings: settings)
                            }
                        }
                    }
                    if let statusViewText = pushStatusText {
                        Text(statusViewText)
                            .font(.footnote)
                            .foregroundStyle(pushStatusColor)
                    }
                }
                Text("While the app is open, IMAP IDLE detects new mail immediately (or polls every 60 seconds if your server does not support IDLE). Background push notifications require a signed build with APNs enabled and your own push relay; your email password is never sent to the relay.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Backup & Restore") {
                Button("Backup Settings & Accounts") {
                    if let data = service.exportBackup() {
                        exportDoc = BackupDocument(data: data)
                        showExporter = true
                    }
                }
                Button("Restore Settings & Accounts") { showImporter = true }
                Text("The password is never included in a backup; re-enter it after restoring on a new device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("Remove Account", role: .destructive) { confirmRemove = true }
            }
        }
        .themedBackground()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .json,
                      defaultFilename: "LightEmail-backup") { result in
            message = (try? result.get()) != nil ? String(localized: "Backup successful") : String(localized: "Backup failed")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { message = String(localized: "Restore failed"); return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url), service.importBackup(data) {
                message = String(localized: "Restore successful. Please re-enter your password in Account.")
            } else {
                message = String(localized: "Restore failed")
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .confirmationDialog("Remove Account", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Account", role: .destructive) { service.resetAll() }
        } message: {
            Text("This removes your credentials and all locally cached email from this device.")
        }
    }
}

extension SettingsView {
    private var relayAuthTokenBinding: Binding<String> {
        Binding(
            get: { settings.pushRelayAuthToken },
            set: { settings.pushRelayAuthToken = $0 }
        )
    }

    private var liveUpdateStatusText: LocalizedStringKey {
        switch service.idleStatus {
        case .idle: return "Active (IMAP IDLE)"
        case .connecting: return "Connecting…"
        case .polling: return "Polling every 60s"
        case .error: return "Reconnecting"
        case .stopped: return "Disconnected"
        }
    }

    private var pushStatusText: String? {
        switch pushManager.status {
        case .idle: return nil
        case .registering: return String(localized: "Registering…")
        case .registered: return String(localized: "Registered with push relay")
        case .relayNotConfigured: return String(localized: "Enter a valid relay URL")
        case .failed(let reason): return reason
        }
    }

    private var pushStatusColor: Color {
        if case .failed = pushManager.status { return .red }
        if case .relayNotConfigured = pushManager.status { return .orange }
        return .secondary
    }

    /// Turning the lock off requires one successful authentication.
    fileprivate func confirmUnlock() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            settings.requireLock = false
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: String(localized: "Confirm to turn off the app lock")) { success, _ in
            DispatchQueue.main.async { if success { settings.requireLock = false } }
        }
    }
}

struct AddressBookView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @State private var search = ""
    @State private var editing: Contact?
    @State private var adding = false
    @State private var info: String?

    private var filtered: [Contact] {
        service.contacts.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.email.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        List {
            ForEach(filtered) { c in
                Button { editing = c } label: {
                    VStack(alignment: .leading) {
                        Text(c.name).font(.system(size: settings.textSize))
                        Text(c.email).font(.system(size: max(12, settings.textSize - 3))).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
            }
            .onDelete { offsets in
                for c in offsets.map({ filtered[$0] }) { service.delete(c) }
            }
        }
        .themedBackground()
        .searchable(text: $search, prompt: "Search contacts…")
        .navigationTitle("Address Book")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task {
                        if let n = await service.importSystemContacts() {
                            info = n == 0 ? String(localized: "No new email contacts found")
                                          : String(localized: "\(n) contact(s) imported")
                        } else {
                            info = String(localized: "Contacts permission is required to import contacts")
                        }
                    }
                } label: { Image(systemName: "square.and.arrow.down") }
                Button { adding = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $adding) { ContactEditor(contact: nil) }
        .sheet(item: $editing) { ContactEditor(contact: $0) }
        .alert(info ?? "", isPresented: Binding(get: { info != nil }, set: { if !$0 { info = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

struct ContactEditor: View {
    @EnvironmentObject var service: MailService
    @Environment(\.dismiss) private var dismiss
    let contact: Contact?
    @State private var name = ""
    @State private var email = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Email", text: $email)
                    .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .navigationTitle(contact == nil ? "Add Contact" : "Edit Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if var c = contact {
                            c.name = name; c.email = email
                            service.update(c)
                        } else {
                            service.addContact(name: name, email: email)
                        }
                        dismiss()
                    }
                    .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                name = contact?.name ?? ""
                email = contact?.email ?? ""
            }
        }
    }
}

struct AboutView: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Light Mail").font(.largeTitle.bold())
                Text("Lightweight, secure & privacy-focused email").foregroundStyle(.secondary)
                Text("Light Mail provides a clean, distraction-free email experience designed for minimal phones and everyday use.")
                Text("Key Features").font(.headline)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Minimal & Distraction-Free").bold()
                    Text("Focused on clear, fast text-based communication without clutter.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Privacy & Direct Connection").bold()
                    Text("Connects directly to your IMAP/SMTP server. No middleman tracking or storage. No analytics, no advertisements.")
                }
                Text("License & Open Source").font(.headline)
                Text("Distributed under the terms of the GNU General Public License v3.0 (GPLv3).")
                Link("View GPL License Online", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
                Text("Version: \(version)").font(.footnote).foregroundStyle(.secondary)
                Text("Copyright © 2026-2027 By Rudi Timmermans").font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .themedBackground()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct NotificationSoundRow: View {
    var body: some View {
        HStack {
            Text("Notification Sound")
            Spacer()
            Text("Ping")
                .foregroundStyle(.secondary)
            Button("Play") { NotificationSound.play() }
                .buttonStyle(.borderless)
        }
    }
}
