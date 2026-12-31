import SwiftUI
import QuickLook

enum Route: Hashable {
    case email(EmailMessage)
    case compose(ComposeDraft)
    case addressBook
    case settings
    case about
}

struct ComposeDraft: Hashable {
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    var title: String = "New Email"
    var quotedMarker: String? = nil
}

struct HomeView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @State private var path: [Route] = []
    @State private var showMenu = false

    var body: some View {
        NavigationStack(path: $path) {
            EmailListView(openMenu: { showMenu = true })
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .email(let m): EmailDetailView(email: m, path: $path)
                    case .compose(let d): ComposeView(draft: d, path: $path)
                    case .addressBook: AddressBookView()
                    case .settings: SettingsView()
                    case .about: AboutView()
                    }
                }
        }
        .sheet(isPresented: $showMenu) {
            MenuView { route in
                showMenu = false
                if let route { path.append(route) }
            }
            .presentationDetents([.medium, .large])
        }
        .onAppear {
            consumePendingMailto()
            consumePendingWidgetAction()
        }
        .onChange(of: service.pendingMailto) { _, _ in consumePendingMailto() }
        .onChange(of: service.pendingWidgetAction) { _, _ in consumePendingWidgetAction() }
        .task {
            await service.refreshEmails(showLoading: service.emails.isEmpty, showErrors: service.emails.isEmpty)
            await service.refreshFolders(showErrors: service.folders.isEmpty)
        }
    }

    private func consumePendingMailto() {
        guard let mailto = service.pendingMailto else { return }
        service.pendingMailto = nil
        showMenu = false
        let sig = signatureBlock(settings.signature)
        let body = mailto.body.isEmpty ? sig : mailto.body + sig
        let draft = ComposeDraft(
            to: mailto.to,
            cc: mailto.cc,
            bcc: mailto.bcc,
            subject: mailto.subject,
            body: body
        )
        path.append(.compose(draft))
    }

    private func consumePendingWidgetAction() {
        guard let action = service.pendingWidgetAction else { return }
        service.pendingWidgetAction = nil
        showMenu = false
        switch action {
        case .inbox:
            path.removeAll()
            let inbox = ImapFolders.inbox(in: service.folders)
            if service.currentFolder != inbox {
                service.selectFolder(inbox)
            }
        case .compose:
            let draft = ComposeDraft(body: signatureBlock(settings.signature))
            path.append(.compose(draft))
        case .email(let uid):
            let inbox = ImapFolders.inbox(in: service.folders)
            if service.currentFolder != inbox {
                service.selectFolder(inbox)
            }
            path.removeAll()
            if let message = service.inboxEmail(uid: uid) {
                path.append(.email(message))
            }
        }
    }
}

struct MenuView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    let choose: (Route?) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(service.folders) { folder in
                        Button {
                            service.selectFolder(folder.name)
                            choose(nil)
                        } label: {
                            HStack {
                                Text(folder.displayName)
                                    .fontWeight(folder.name == service.currentFolder ? .bold : .regular)
                                Spacer()
                                if folder.unreadCount > 0 { Text("\(folder.unreadCount)").foregroundStyle(.secondary) }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    HStack {
                        Text("Folders")
                        if service.isRefreshingFolders {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                Section {
                    Button { choose(.addressBook) } label: { Label("Address Book", systemImage: "person.2") }
                    Button { choose(.settings) } label: { Label("Settings", systemImage: "gearshape") }
                    Button { choose(.about) } label: { Label("About", systemImage: "info.circle") }
                }
                .foregroundStyle(.primary)
            }
            .themedBackground()
            .refreshable { await service.refreshFolders(showErrors: true) }
            .task { await service.refreshFolders(showErrors: false) }
            .navigationTitle("Light Mail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { choose(nil) } }
        }
    }
}

struct EmailListView: View {
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    let openMenu: () -> Void
    @State private var search = ""
    @State private var unreadOnly = false
    @State private var movingEmail: EmailMessage?
    @State private var confirmEmptyTrash = false

    private var visible: [EmailMessage] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return service.emails.filter { m in
            (!unreadOnly || !m.isRead) &&
            (query.isEmpty || m.subject.localizedCaseInsensitiveContains(query) ||
             m.sender.localizedCaseInsensitiveContains(query) || m.text.localizedCaseInsensitiveContains(query))
        }
    }

    private var title: String {
        service.folders.first { $0.name == service.currentFolder }?.displayName ?? "Inbox"
    }

    var body: some View {
        List {
            if visible.isEmpty && !service.isLoading {
                Text("No emails. Add an account or refresh.")
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
            ForEach(visible) { email in
                NavigationLink(value: Route.email(email)) {
                    EmailRow(email: email)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { Task { await service.delete(email) } } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    Button { movingEmail = email } label: { Label("Move to Folder", systemImage: "folder") }
                        .tint(.blue)
                }
                .swipeActions(edge: .leading) {
                    Button { service.setRead(email, !email.isRead) } label: {
                        Label(email.isRead ? "Mark Unread" : "Mark Read",
                              systemImage: email.isRead ? "envelope.badge" : "envelope.open")
                    }
                }
            }
        }
        .listStyle(.plain)
        .themedBackground()
        .searchable(text: $search, prompt: "Search emails…")
        .refreshable {
            await service.refreshFolders()
            await service.refreshEmails(showLoading: false)
        }
        .overlay { if service.isLoading && service.emails.isEmpty { ProgressView() } }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: openMenu) { Image(systemName: "line.3.horizontal") }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Toggle("Unread", isOn: $unreadOnly)
                    Button {
                        Task {
                            await service.refreshFolders()
                            await service.refreshEmails()
                        }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    if service.isCurrentFolderTrash() {
                        Button(role: .destructive) { confirmEmptyTrash = true } label: {
                            Label("Empty Trash", systemImage: "trash.slash")
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                NavigationLink(value: Route.compose(ComposeDraft(body: signatureBlock(settings.signature)))) {
                    Image(systemName: "square.and.pencil")
                }
            }
        }
        .confirmationDialog("Empty Trash", isPresented: $confirmEmptyTrash, titleVisibility: .visible) {
            Button("Empty Trash", role: .destructive) { Task { await service.emptyTrash() } }
        } message: {
            Text("Permanently delete all emails in Trash?")
        }
        .confirmationDialog("Select Folder", isPresented: Binding(get: { movingEmail != nil },
                                                                   set: { if !$0 { movingEmail = nil } }),
                            titleVisibility: .visible) {
            ForEach(service.folders.filter { $0.name != service.currentFolder }) { folder in
                Button(folder.displayName) {
                    if let e = movingEmail { Task { await service.move(e, to: folder.name) } }
                    movingEmail = nil
                }
            }
        }
    }
}

func signatureBlock(_ signature: String) -> String {
    signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "\n\n-- \n\(signature)"
}

struct EmailRow: View {
    @EnvironmentObject var settings: AppSettings
    let email: EmailMessage

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(email.isRead ? Color.clear : settings.accent)
                .frame(width: 8, height: 8).padding(.top, 8)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(MimeText.displayName(email.sender))
                        .font(.system(size: settings.headerTextSize, weight: email.isRead ? .regular : .bold))
                        .lineLimit(1)
                    Spacer()
                    if email.hasAttachments { Image(systemName: "paperclip").font(.caption) }
                    if let d = email.date {
                        Text(d, format: Calendar.current.isDateInToday(d)
                             ? Date.FormatStyle().hour().minute()
                             : Date.FormatStyle().day().month())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(email.subject)
                    .font(.system(size: settings.textSize, weight: email.isRead ? .regular : .semibold))
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Detail

struct EmailDetailView: View {
    private struct ContactEditorRequest: Identifiable {
        let id = UUID()
        let existing: Contact?
        let name: String
        let email: String
    }

    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @State var email: EmailMessage
    @Binding var path: [Route]
    @State private var previewURL: URL?
    @State private var downloading: String?
    @State private var confirmDelete = false
    @State private var showMove = false
    @State private var showPickContactToAdd = false
    @State private var contactEditorRequest: ContactEditorRequest?
    @State private var loadFailed = false
    @State private var isModifying = false

    private var senderAddress: ParsedEmailAddress? {
        MimeText.parsedAddresses(in: email.sender).first
    }

    private var emailContacts: [ParsedEmailAddress] {
        let me = settings.account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fields = [email.sender, email.replyTo ?? "", email.to ?? "", email.cc ?? ""]
        var seen = Set<String>()
        var results: [ParsedEmailAddress] = []
        for field in fields {
            for parsed in MimeText.parsedAddresses(in: field) {
                let key = parsed.email.lowercased()
                if key != me && seen.insert(key).inserted {
                    results.append(parsed)
                }
            }
        }
        if results.isEmpty, let sender = senderAddress {
            results.append(sender)
        }
        return results
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(email.subject).font(.system(size: settings.headerTextSize + 2, weight: .bold))
                header
                Divider()
                if !email.contentLoaded {
                    if loadFailed {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(email.text)
                                .font(.system(size: settings.textSize))
                                .foregroundStyle(.secondary)
                            Button("Retry") {
                                Task { await loadEmailContent() }
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } else if let html = email.html {
                    HTMLView(html: html, textSize: settings.textSize)
                        .frame(minHeight: 400)
                } else {
                    Text(email.text).font(.system(size: settings.textSize)).textSelection(.enabled)
                }
                if !email.attachments.isEmpty { attachmentSection }
            }
            .padding()
        }
        .themedBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button { reply(all: false) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    Button { reply(all: true) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                    Button { forward() } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                } label: { Image(systemName: "arrowshape.turn.up.left") }
                Menu {
                    if !emailContacts.isEmpty {
                        Button {
                            if emailContacts.count == 1, let single = emailContacts.first {
                                openContactEditor(for: single)
                            } else {
                                showPickContactToAdd = true
                            }
                        } label: {
                            Label("Add to Address Book", systemImage: "person.crop.circle.badge.plus")
                        }
                    }
                    Button { service.setRead(email, false); email.isRead = false } label: {
                        Label("Mark Unread", systemImage: "envelope.badge")
                    }
                    Button { showMove = true } label: { Label("Move to Folder", systemImage: "folder") }
                        .disabled(isModifying)
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        .disabled(isModifying)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .confirmationDialog("Delete", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task {
                    isModifying = true
                    let ok = await service.delete(email)
                    isModifying = false
                    if ok { popIfCurrentEmail() }
                }
            }
        }
        .confirmationDialog("Select Folder", isPresented: $showMove, titleVisibility: .visible) {
            ForEach(service.folders.filter { $0.name != email.folder }) { f in
                Button(f.displayName) {
                    Task {
                        isModifying = true
                        let ok = await service.move(email, to: f.name)
                        isModifying = false
                        if ok { popIfCurrentEmail() }
                    }
                }
            }
        }
        .confirmationDialog("Add to Address Book", isPresented: $showPickContactToAdd, titleVisibility: .visible) {
            ForEach(emailContacts) { candidate in
                Button(candidate.displayLabel) {
                    openContactEditor(for: candidate)
                }
            }
        }
        .sheet(item: $contactEditorRequest) { req in
            ContactEditor(contact: req.existing, initialName: req.name, initialEmail: req.email)
        }
        .quickLookPreview($previewURL)
        .task { await loadEmailContent() }
    }

    private func loadEmailContent() async {
        loadFailed = false
        let result = await service.loadContentWithStatus(email)
        email = result.message
        loadFailed = !result.succeeded && !result.message.contentLoaded
    }

    private func popIfCurrentEmail() {
        if case .email(let current) = path.last, current.id == email.id {
            path.removeLast()
        }
    }

    private func openContactEditor(for candidate: ParsedEmailAddress) {
        if let existing = service.localContact(forEmail: candidate.email) {
            contactEditorRequest = ContactEditorRequest(existing: existing, name: existing.name, email: existing.email)
        } else {
            let fallbackName = candidate.name.isEmpty
                ? (service.systemContact(forEmail: candidate.email)?.name ?? "")
                : candidate.name
            contactEditorRequest = ContactEditorRequest(existing: nil, name: fallbackName, email: candidate.email)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("From: \(email.sender)")
                Spacer(minLength: 4)
                if let sender = senderAddress {
                    let isSaved = service.localContact(forEmail: sender.email) != nil
                    Button {
                        openContactEditor(for: sender)
                    } label: {
                        Image(systemName: isSaved ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.plus")
                            .foregroundStyle(settings.accent)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(isSaved ? "Edit Contact" : "Add to Address Book"))
                }
            }
            if let to = email.to { Text("To: \(to)") }
            if let cc = email.cc { Text("Cc: \(cc)") }
            if let d = email.date { Text("Date: \(d.formatted(date: .abbreviated, time: .shortened))") }
        }
        .font(.system(size: max(12, settings.textSize - 2)))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    }

    private var attachmentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            ForEach(email.attachments) { att in
                Button {
                    Task {
                        downloading = att.id
                        previewURL = await service.downloadAttachment(att, of: email)
                        downloading = nil
                    }
                } label: {
                    HStack {
                        Image(systemName: icon(for: att))
                        VStack(alignment: .leading) {
                            Text(att.mimeType == "text/calendar" ? String(localized: "Calendar Invitation") : att.fileName)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(att.size), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloading == att.id { ProgressView() }
                    }
                }
                .disabled(downloading != nil)
                .foregroundStyle(.primary)
            }
        }
    }

    private func icon(for a: AttachmentInfo) -> String {
        if a.mimeType == "text/calendar" { return "calendar.badge.plus" }
        if a.mimeType.hasPrefix("image/") { return "photo" }
        if a.mimeType == "application/pdf" { return "doc.richtext" }
        return "doc"
    }

    private func quoted() -> (marker: String, block: String) {
        let marker: String
        if let date = email.date {
            let when = date.formatted(date: .abbreviated, time: .shortened)
            marker = "\n\nOn \(when), \(email.sender) wrote:\n"
        } else {
            marker = "\n\n\(email.sender) wrote:\n"
        }
        let normalized = email.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let body = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        return (marker, marker + body)
    }

    private func reply(all: Bool) {
        var draft = ComposeDraft(title: "Reply")
        draft.to = email.replyTo ?? email.sender
        if all {
            let me = settings.account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var seen = Set(MimeText.addresses(in: draft.to).map { $0.lowercased() })
            if !me.isEmpty { seen.insert(me) }
            let others = (MimeText.addresses(in: email.to ?? "") + MimeText.addresses(in: email.cc ?? ""))
                .filter { seen.insert($0.lowercased()).inserted }
            draft.cc = others.joined(separator: ", ")
        }
        draft.subject = email.subject.lowercased().hasPrefix("re:") ? email.subject : "Re: \(email.subject)"
        let q = quoted()
        draft.body = signatureBlock(settings.signature) + q.block
        draft.quotedMarker = q.marker
        path.append(.compose(draft))
    }

    private func forward() {
        var draft = ComposeDraft(title: "Forwarding email")
        draft.subject = email.subject.lowercased().hasPrefix("fwd:") ? email.subject : "Fwd: \(email.subject)"
        let forwardMarker = "\n\n---------- Forwarded message ----------\n"
        draft.body = signatureBlock(settings.signature) + "\(forwardMarker)From: \(email.sender)\nSubject: \(email.subject)\n\n\(email.text)"
        draft.quotedMarker = forwardMarker
        path.append(.compose(draft))
    }
}
