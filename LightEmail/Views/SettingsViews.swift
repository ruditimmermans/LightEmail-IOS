import SwiftUI
import UIKit
import PhotosUI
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

    @State private var selectedProvider: EmailProvider?
    @State private var autoDetectedProvider = false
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
            Section {
                Picker("Email Provider", selection: providerBinding) {
                    Text("Custom").tag(Optional<EmailProvider>.none)
                    ForEach(EmailProvider.presets) { provider in
                        Text(provider.name).tag(Optional(provider))
                    }
                }
            } header: {
                Text("Provider")
            } footer: {
                if let note = selectedProvider?.setupNote {
                    Text(LocalizedStringKey(note))
                } else {
                    Text("Select a provider to fill in IMAP and SMTP settings automatically, or choose Custom to enter your own server details.")
                }
            }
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
            selectedProvider = EmailProvider.matching(account: a)
            autoDetectedProvider = false
        }
        .onChange(of: email) { _, newValue in
            autoDetectProviderIfAppropriate(for: newValue)
        }
        .onChange(of: imapHost) { _, _ in handleServerSettingsChanged() }
        .onChange(of: imapPort) { _, _ in handleServerSettingsChanged() }
        .onChange(of: imapSecurity) { _, _ in handleServerSettingsChanged() }
        .onChange(of: smtpHost) { _, _ in handleServerSettingsChanged() }
        .onChange(of: smtpPort) { _, _ in handleServerSettingsChanged() }
        .onChange(of: smtpSecurity) { _, _ in handleServerSettingsChanged() }
    }

    private var providerBinding: Binding<EmailProvider?> {
        Binding(
            get: { selectedProvider },
            set: { provider in
                if let provider {
                    applyProvider(provider, autoDetected: false)
                } else {
                    selectedProvider = nil
                    autoDetectedProvider = false
                }
            }
        )
    }

    private func applyProvider(_ provider: EmailProvider, autoDetected: Bool) {
        selectedProvider = provider
        autoDetectedProvider = autoDetected
        imapHost = provider.imapHost
        imapPort = String(provider.imapPort)
        imapSecurity = provider.imapSecurity
        smtpHost = provider.smtpHost
        smtpPort = String(provider.smtpPort)
        smtpSecurity = provider.smtpSecurity
    }

    private func autoDetectProviderIfAppropriate(for emailAddress: String) {
        let canAutoFill = (imapHost.trimmingCharacters(in: .whitespaces).isEmpty
                           && smtpHost.trimmingCharacters(in: .whitespaces).isEmpty)
            || autoDetectedProvider
        guard canAutoFill, let matched = EmailProvider.matching(email: emailAddress) else { return }
        if selectedProvider != matched {
            applyProvider(matched, autoDetected: true)
        }
    }

    private func handleServerSettingsChanged() {
        guard let current = selectedProvider else { return }
        if !current.matches(
            imapHost: imapHost,
            imapPort: imapPort,
            imapSecurity: imapSecurity,
            smtpHost: smtpHost,
            smtpPort: smtpPort,
            smtpSecurity: smtpSecurity
        ) {
            selectedProvider = EmailProvider.matching(
                imapHost: imapHost,
                imapPort: imapPort,
                imapSecurity: imapSecurity,
                smtpHost: smtpHost,
                smtpPort: smtpPort,
                smtpSecurity: smtpSecurity
            )
            autoDetectedProvider = false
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
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedImapHost = imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSmtpHost = smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !trimmedImapHost.isEmpty, !trimmedSmtpHost.isEmpty, !password.isEmpty else {
            error = String(localized: "Fill in all required account fields.")
            return
        }
        guard let validImapPort = Int(imapPort.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(validImapPort),
              let validSmtpPort = Int(smtpPort.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(validSmtpPort) else {
            error = String(localized: "Enter valid port numbers (1-65535).")
            return
        }
        busy = true
        let account = Account(email: trimmedEmail,
                              imapHost: trimmedImapHost,
                              imapPort: validImapPort,
                              imapSecurity: imapSecurity,
                              smtpHost: trimmedSmtpHost,
                              smtpPort: validSmtpPort,
                              smtpSecurity: smtpSecurity,
                              senderName: senderName.trimmingCharacters(in: .whitespacesAndNewlines))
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
    @State private var exportDoc: BackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var message: String?
    @State private var confirmRemove = false
    @State private var selectedSignaturePhoto: PhotosPickerItem?
    @State private var loadingSignaturePhoto = false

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
                Toggle("Use photo signature", isOn: $settings.usePhotoSignature)
                if settings.usePhotoSignature {
                    if let preview = settings.signaturePreviewImage {
                        let naturalWidth = CGFloat(settings.signatureImage?.pixelWidth ?? Int(settings.signaturePhotoWidth))
                        let previewWidth = min(CGFloat(settings.signaturePhotoWidth), max(naturalWidth, 40))
                        VStack(alignment: .leading, spacing: 8) {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: previewWidth, maxHeight: 160, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading) {
                                Text("Photo Signature Size: \(Int(settings.signaturePhotoWidth)) px")
                                Slider(value: $settings.signaturePhotoWidth, in: 80...400, step: 10)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    if loadingSignaturePhoto {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading photo…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    PhotosPicker(
                        selection: $selectedSignaturePhoto,
                        matching: .images,
                        preferredItemEncoding: .compatible
                    ) {
                        if settings.signatureImage == nil {
                            Label("Choose Signature Photo", systemImage: "photo")
                        } else {
                            Label("Change Signature Photo", systemImage: "photo")
                        }
                    }
                    if settings.signatureImage != nil {
                        Button("Remove Signature Photo", role: .destructive) {
                            settings.clearSignatureImage()
                        }
                    }
                    Text("Sent as an inline image at the end of your signature. Emails with a photo signature are sent in HTML format with a plain-text fallback.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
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
                Toggle("Show email previews in widget", isOn: $settings.showWidgetPreviews)
                Text("When turned off, Home Screen and Lock Screen widgets only display your unread count.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Toggle("New email notifications", isOn: $settings.enableNotifications)
                Toggle("Keep alive in background", isOn: Binding(
                    get: { settings.backgroundKeepAlive },
                    set: { enabled in
                        settings.backgroundKeepAlive = enabled
                        service.syncBackgroundKeepAlive()
                    }))
                Toggle("Remind if app is closed", isOn: Binding(
                    get: { settings.notifyOnForceClose },
                    set: { enabled in
                        settings.notifyOnForceClose = enabled
                        if enabled {
                            service.requestNotificationPermission()
                        } else {
                            service.clearForceCloseReminderNotification()
                        }
                    }))
                NotificationSoundRow()
                HStack {
                    Text("Live updates")
                    Spacer()
                    Text(liveUpdateStatusText)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Background refresh")
                    Spacer()
                    Text(backgroundRefreshStatusText)
                        .foregroundStyle(backgroundRefreshStatusColor)
                }
                if let last = service.backgroundRefreshLastAttempt,
                   let outcome = service.backgroundRefreshLastOutcome {
                    Text("Last background check: \(last.formatted(date: .abbreviated, time: .shortened)) (\(outcomeText(outcome)))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let submitError = service.backgroundRefreshLastSubmitError,
                   service.backgroundRefreshStatus == .available || !service.backgroundRefreshRegistered {
                    Text(submitError)
                        .font(.footnote).foregroundStyle(.red)
                }
                if service.backgroundRefreshStatus == .denied {
                    Button("Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                Button("Test Notification (Locks screen / 3s)") {
                    service.sendTestNotification()
                }
                Text("When \"Keep alive in background\" is enabled, Light Mail stays connected via IMAP IDLE (or polls every 60 seconds) using a silent audio session so new mail arrives immediately without a push server. This uses slightly more battery and stops if you swipe the app closed in the App Switcher.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("When \"Remind if app is closed\" is enabled, Light Mail posts a reminder notification if you swipe the app closed while it is running so you can tap it to reopen. Because iOS does not allow apps to stay open after being swiped away, delivery is best-effort.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Default Mail App") {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Text("To make Light Mail your default email app, open iOS Settings and select Default Mail App.")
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
        .onAppear { service.refreshBackgroundRefreshStatus() }
        .onChange(of: selectedSignaturePhoto) { _, item in
            guard let item else { return }
            selectedSignaturePhoto = nil
            Task {
                await loadSignaturePhoto(item)
            }
        }
        .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .json,
                      defaultFilename: "LightEmail-backup") { result in
            switch result {
            case .success:
                message = String(localized: "Backup successful")
            case .failure(let error):
                let nsError = error as NSError
                if !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
                    message = String(localized: "Backup failed")
                }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            switch result {
            case .failure(let error):
                let nsError = error as NSError
                if !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
                    message = String(localized: "Restore failed")
                }
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), service.importBackup(data) {
                    message = String(localized: "Restore successful. Please re-enter your password in Account.")
                } else {
                    message = String(localized: "Restore failed")
                }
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
    private var liveUpdateStatusText: LocalizedStringKey {
        switch service.idleStatus {
        case .idle: return "Active (IMAP IDLE)"
        case .connecting: return "Connecting…"
        case .polling: return "Polling every 60s"
        case .waitingForNetwork: return "Waiting for network"
        case .error: return "Reconnecting"
        case .stopped: return "Disconnected"
        }
    }

    private var backgroundRefreshStatusText: LocalizedStringKey {
        guard service.backgroundRefreshRegistered else { return "Not registered" }
        switch service.backgroundRefreshStatus {
        case .available:
            return service.backgroundRefreshLastSubmitError == nil ? "Scheduled" : "Scheduling error"
        case .denied:
            return "Disabled in iOS Settings"
        case .restricted:
            return "Restricted by iOS"
        @unknown default:
            return "Unknown"
        }
    }

    private var backgroundRefreshStatusColor: Color {
        guard service.backgroundRefreshRegistered else { return .red }
        switch service.backgroundRefreshStatus {
        case .available:
            return service.backgroundRefreshLastSubmitError == nil ? .secondary : .red
        case .denied, .restricted:
            return .orange
        @unknown default:
            return .secondary
        }
    }

    private func outcomeText(_ outcome: BackgroundRefreshOutcome) -> String {
        switch outcome {
        case .success: return String(localized: "succeeded")
        case .failed: return String(localized: "failed")
        case .expired: return String(localized: "timed out")
        }
    }

    @MainActor
    fileprivate func loadSignaturePhoto(_ item: PhotosPickerItem) async {
        loadingSignaturePhoto = true
        defer { loadingSignaturePhoto = false }
        guard let rawData = try? await item.loadTransferable(type: Data.self), !rawData.isEmpty else {
            message = String(localized: "Could not load the selected photo.")
            return
        }
        let prepared = await Task.detached(priority: .userInitiated) {
            SignatureImageProcessor.prepare(from: rawData)
        }.value
        if let prepared {
            settings.setSignatureImage(prepared)
        } else {
            message = String(localized: "Could not load the selected photo.")
        }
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
    @State private var importingContact: Contact?
    @State private var adding = false
    @State private var info: String?

    private var filteredLocal: [Contact] {
        service.contacts.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.email.localizedCaseInsensitiveContains(search)
        }
    }

    private var filteredSystem: [Contact] {
        service.systemOnlyContacts.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.email.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        List {
            if !filteredLocal.isEmpty {
                Section("Address Book") {
                    ForEach(filteredLocal) { c in
                        Button { editing = c } label: {
                            VStack(alignment: .leading) {
                                Text(c.name).font(.system(size: settings.textSize))
                                Text(c.email).font(.system(size: max(12, settings.textSize - 3))).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    .onDelete { offsets in
                        let targets = offsets.compactMap { filteredLocal.indices.contains($0) ? filteredLocal[$0] : nil }
                        for c in targets { service.delete(c) }
                    }
                }
            }
            if !filteredSystem.isEmpty {
                Section("iOS Contacts") {
                    ForEach(filteredSystem) { c in
                        Button { importingContact = c } label: {
                            VStack(alignment: .leading) {
                                Text(c.name).font(.system(size: settings.textSize))
                                Text(c.email).font(.system(size: max(12, settings.textSize - 3))).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            if filteredLocal.isEmpty && filteredSystem.isEmpty {
                Text("No contacts found.")
                    .foregroundStyle(.secondary)
            }
            if service.isContactsAccessDenied {
                Section {
                    Text("Contacts access is disabled. Allow access in iOS Settings to retrieve email addresses from the Contacts app.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
            }
        }
        .themedBackground()
        .searchable(text: $search, prompt: "Search contacts…")
        .refreshable {
            _ = await service.loadSystemContacts(requestPermissionIfNeeded: true)
        }
        .task {
            _ = await service.loadSystemContacts(requestPermissionIfNeeded: true)
        }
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
                    .accessibilityLabel("Import from iOS Contacts")
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Contact")
            }
        }
        .sheet(isPresented: $adding) { ContactEditor(contact: nil) }
        .sheet(item: $editing) { ContactEditor(contact: $0) }
        .sheet(item: $importingContact) { ContactEditor(contact: nil, initialName: $0.name, initialEmail: $0.email) }
        .alert(info ?? "", isPresented: Binding(get: { info != nil }, set: { if !$0 { info = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

struct ContactEditor: View {
    @EnvironmentObject var service: MailService
    @Environment(\.dismiss) private var dismiss
    let contact: Contact?
    @State private var name: String
    @State private var email: String

    init(contact: Contact?, initialName: String = "", initialEmail: String = "") {
        self.contact = contact
        _name = State(initialValue: contact?.name ?? initialName)
        _email = State(initialValue: contact?.email ?? initialEmail)
    }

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
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                        if var c = contact {
                            c.name = trimmedName.isEmpty ? trimmedEmail : trimmedName
                            c.email = trimmedEmail
                            service.update(c)
                        } else {
                            service.addContact(name: trimmedName, email: trimmedEmail)
                        }
                        dismiss()
                    }
                    .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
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
                Text("Support Development").font(.headline)
                Text("If you find Light Mail useful, consider supporting its development on Ko-fi.")
                Link(destination: URL(string: "https://ko-fi.com/ruditimmermans")!) {
                    Label("Support on Ko-fi", systemImage: "cup.and.saucer.fill")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(red: 1.0, green: 0x5E / 255, blue: 0x5B / 255), in: RoundedRectangle(cornerRadius: 10))
                }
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
