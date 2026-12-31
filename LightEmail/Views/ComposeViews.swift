import SwiftUI
import UIKit
import WebKit
import PhotosUI
import UniformTypeIdentifiers

/// Renders HTML email with scripts disabled and all remote loads blocked (privacy friendly).
struct HTMLView: View {
    let html: String
    let textSize: Double
    @Environment(\.colorScheme) private var colorScheme
    @State private var height: CGFloat = 200

    /// Emails that set their own colors (e.g. black text) are unreadable on a dark surface, so they get a light one.
    private var forceLight: Bool {
        colorScheme == .dark
            && html.range(of: "color\\s*:|bgcolor|background", options: [.regularExpression, .caseInsensitive]) != nil
    }

    var body: some View {
        WebContent(html: html, textSize: textSize, forceLight: forceLight, height: $height)
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: forceLight ? 8 : 0))
    }

    private struct WebContent: UIViewRepresentable {
        let html: String
        let textSize: Double
        let forceLight: Bool
        @Binding var height: CGFloat

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = context.coordinator
            view.scrollView.isScrollEnabled = false
            view.isOpaque = false
            view.backgroundColor = .clear
            return view
        }

        func updateUIView(_ view: WKWebView, context: Context) {
            context.coordinator.parent = self
            let scheme = forceLight ? "light" : "light dark"
            let surface = forceLight ? "background:#fff;color:#000;padding:8px;" : ""
            let zoom = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), textSize / 16)
            let doc = """
            <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
            <style>:root{color-scheme:\(scheme)} body{font:-apple-system-body;font-size:16px;zoom:\(zoom);word-wrap:break-word;margin:0;\(surface)} img{max-width:100%;height:auto}</style>
            </head><body>\(html)</body></html>
            """
            if context.coordinator.loaded != doc {
                context.coordinator.loaded = doc
                view.loadHTMLString(doc, baseURL: nil)
            }
        }

        final class Coordinator: NSObject, WKNavigationDelegate {
            var parent: WebContent
            var loaded = ""
            init(_ parent: WebContent) { self.parent = parent }

            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                webView.evaluateJavaScript("document.documentElement.scrollHeight") { value, _ in
                    if let h = (value as? NSNumber).map({ CGFloat($0.doubleValue) }) ?? (value as? CGFloat) {
                        DispatchQueue.main.async { self.parent.height = max(h, 50) }
                    }
                }
            }

            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                if action.navigationType == .linkActivated, let url = action.request.url {
                    let scheme = url.scheme?.lowercased()
                    if scheme == "mailto" {
                        Task { @MainActor in
                            MailService.shared.handleIncomingURL(url)
                        }
                    } else if scheme == "http" || scheme == "https" || scheme == "tel" {
                        UIApplication.shared.open(url)
                    }
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
            }
        }
    }
}

// MARK: - Compose

struct ComposeView: View {
    private enum RecipientField: String, Identifiable, Hashable {
        case to, cc, bcc
        var id: String { rawValue }
    }

    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @State var draft: ComposeDraft
    @Binding var path: [Route]
    @State private var attachments: [OutgoingAttachment] = []
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var loadingPhotoCount = 0
    @State private var includePhotoSignature = true
    @State private var showCc = false
    @State private var sending = false
    @State private var showImporter = false
    @State private var pickingContactsFor: RecipientField?
    @State private var confirmDiscard = false
    @FocusState private var focusedRecipientField: RecipientField?
    private let original: ComposeDraft

    init(draft: ComposeDraft, path: Binding<[Route]>) {
        _draft = State(initialValue: draft)
        _path = path
        original = draft
    }

    private var isDirty: Bool { draft != original || !attachments.isEmpty }

    private var activeRecipientText: String {
        switch focusedRecipientField {
        case .to: return draft.to
        case .cc: return draft.cc
        case .bcc: return draft.bcc
        case nil: return ""
        }
    }

    private var activeRecipientQuery: String {
        let text = activeRecipientText
        let lastSep = text.lastIndex(where: { $0 == "," || $0 == ";" })
        let token = lastSep.map { text[text.index(after: $0)...] } ?? text[...]
        return token.trimmingCharacters(in: .whitespaces)
    }

    private var recipientSuggestions: [Contact] {
        let query = activeRecipientQuery
        guard !query.isEmpty else { return [] }
        let existing = Set(MimeText.addresses(in: activeRecipientText).map { $0.lowercased() })
        return Array(
            service.allContacts.filter { contact in
                let emailLower = contact.email.lowercased()
                guard !existing.contains(emailLower) else { return false }
                return contact.name.localizedCaseInsensitiveContains(query)
                    || contact.email.localizedCaseInsensitiveContains(query)
            }.prefix(5)
        )
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("To").foregroundStyle(.secondary)
                    TextField("", text: $draft.to)
                        .focused($focusedRecipientField, equals: .to)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button { pickingContactsFor = .to } label: { Image(systemName: "person.crop.circle.badge.plus") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Select Contact")
                }
                if showCc || !draft.cc.isEmpty || !draft.bcc.isEmpty {
                    HStack {
                        Text("Cc").foregroundStyle(.secondary)
                        TextField("", text: $draft.cc)
                            .focused($focusedRecipientField, equals: .cc)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button { pickingContactsFor = .cc } label: { Image(systemName: "person.crop.circle.badge.plus") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Select Contact")
                    }
                    HStack {
                        Text("Bcc").foregroundStyle(.secondary)
                        TextField("", text: $draft.bcc)
                            .focused($focusedRecipientField, equals: .bcc)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button { pickingContactsFor = .bcc } label: { Image(systemName: "person.crop.circle.badge.plus") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Select Contact")
                    }
                } else {
                    Button("Add Cc/Bcc") { showCc = true }
                }
                HStack {
                    Text("Subject").foregroundStyle(.secondary)
                    TextField("", text: $draft.subject)
                }
            }
            if !recipientSuggestions.isEmpty {
                Section("Suggestions") {
                    ForEach(recipientSuggestions) { contact in
                        Button {
                            applySuggestion(contact)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(contact.name)
                                Text(contact.email).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            Section {
                TextEditor(text: $draft.body)
                    .font(.system(size: settings.textSize))
                    .frame(minHeight: 260)
            }
            if settings.activeSignatureImage != nil {
                Section("Photo Signature") {
                    Toggle(isOn: $includePhotoSignature) {
                        HStack(spacing: 12) {
                            if let preview = settings.signaturePreviewImage {
                                Image(uiImage: preview)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: 96, maxHeight: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            Text("Include photo signature")
                        }
                    }
                }
            }
            Section("Attachments") {
                ForEach(attachments) { att in
                    HStack {
                        Image(systemName: att.mimeType.hasPrefix("image/") ? "photo" : "paperclip")
                        VStack(alignment: .leading) {
                            Text(att.fileName)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(att.data.count), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) { attachments.removeAll { $0.id == att.id } } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                if loadingPhotoCount > 0 {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading photos…")
                            .foregroundStyle(.secondary)
                    }
                }
                PhotosPicker(
                    selection: $selectedPhotos,
                    matching: .images,
                    preferredItemEncoding: .compatible
                ) {
                    Label("Attach Photos", systemImage: "photo.on.rectangle.angled")
                }
                Button { showImporter = true } label: { Label("Attach File", systemImage: "paperclip") }
            }
        }
        .themedBackground()
        .task {
            _ = await service.loadSystemContacts(requestPermissionIfNeeded: false)
        }
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPhotos = []
            Task {
                await loadPickedPhotos(picked)
            }
        }
        .navigationTitle(LocalizedStringKey(original.title))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if isDirty { confirmDiscard = true } else { popCompose() } }
                    .disabled(sending)
            }
            ToolbarItem(placement: .confirmationAction) {
                if sending { ProgressView() } else {
                    Button("Send") { send() }
                        .disabled(loadingPhotoCount > 0 || draft.to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .confirmationDialog("Discard draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { popCompose() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("You have unsaved message content. Are you sure you want to discard it?")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .failure(let error):
                let nsError = error as NSError
                if !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
                    service.errorMessage = error.localizedDescription
                }
            case .success(let urls):
                Task {
                    await loadPickedFiles(urls)
                }
            }
        }
        .sheet(item: $pickingContactsFor) { field in
            ContactPicker { contact in
                appendEmail(contact.email, to: field)
                pickingContactsFor = nil
            }
        }
    }

    private func popCompose() {
        if case .compose = path.last {
            path.removeLast()
        } else if !path.isEmpty {
            path.removeLast()
        }
    }

    private func loadPickedFiles(_ urls: [URL]) async {
        loadingPhotoCount += 1
        defer { loadingPhotoCount -= 1 }
        for url in urls {
            let loaded: Result<OutgoingAttachment, Error> = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    return .success(OutgoingAttachment(fileName: url.lastPathComponent, mimeType: mime, data: data))
                } catch {
                    return .failure(error)
                }
            }.value
            switch loaded {
            case .success(let att):
                attachments.append(att)
            case .failure(let error):
                service.errorMessage = error.localizedDescription
            }
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        loadingPhotoCount += 1
        defer { loadingPhotoCount -= 1 }
        for item in items {
            guard let rawData = try? await item.loadTransferable(type: Data.self), !rawData.isEmpty else {
                continue
            }
            let contentTypes = item.supportedContentTypes
            let (data, mimeType, ext) = await Task.detached(priority: .userInitiated) {
                Self.preparePhotoAttachment(data: rawData, contentTypes: contentTypes)
            }.value
            let fileName = Self.nextPhotoFileName(extension: ext, existing: Set(attachments.map(\.fileName)))
            attachments.append(OutgoingAttachment(fileName: fileName, mimeType: mimeType, data: data))
        }
    }

    private static func preparePhotoAttachment(data: Data, contentTypes: [UTType]) -> (Data, String, String) {
        let header = [UInt8](data.prefix(12))
        if header.count >= 3, header[0] == 0xFF, header[1] == 0xD8, header[2] == 0xFF {
            return (data, "image/jpeg", "jpg")
        }
        if header.count >= 4, header[0] == 0x89, header[1] == 0x50, header[2] == 0x4E, header[3] == 0x47 {
            return (data, "image/png", "png")
        }
        if header.count >= 4, header[0] == 0x47, header[1] == 0x49, header[2] == 0x46, header[3] == 0x38 {
            return (data, "image/gif", "gif")
        }
        if header.count >= 12,
           header[0] == 0x52, header[1] == 0x49, header[2] == 0x46, header[3] == 0x46,
           header[8] == 0x57, header[9] == 0x45, header[10] == 0x42, header[11] == 0x50 {
            return (data, "image/webp", "webp")
        }
        if let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) {
            return (jpeg, "image/jpeg", "jpg")
        }
        let type = contentTypes.first(where: { $0.conforms(to: .image) }) ?? contentTypes.first
        return (data, type?.preferredMIMEType ?? "image/jpeg", type?.preferredFilenameExtension ?? "jpg")
    }

    private static func nextPhotoFileName(extension ext: String, existing: Set<String>) -> String {
        var index = 1
        while existing.contains(where: { $0.hasPrefix("photo-\(index).") }) {
            index += 1
        }
        return "photo-\(index).\(ext)"
    }

    private func appendEmail(_ email: String, to field: RecipientField) {
        let current: String
        switch field {
        case .to: current = draft.to
        case .cc: current = draft.cc
        case .bcc: current = draft.bcc
        }
        let existing = Set(MimeText.addresses(in: current).map { $0.lowercased() })
        guard !existing.contains(email.lowercased()) else { return }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = trimmed.isEmpty ? email : trimmed + ", " + email
        switch field {
        case .to: draft.to = updated
        case .cc: draft.cc = updated
        case .bcc: draft.bcc = updated
        }
    }

    private func applySuggestion(_ contact: Contact) {
        guard let field = focusedRecipientField else { return }
        let updated = replacingLastToken(in: activeRecipientText, with: contact.email)
        switch field {
        case .to: draft.to = updated
        case .cc: draft.cc = updated
        case .bcc: draft.bcc = updated
        }
    }

    private func replacingLastToken(in text: String, with email: String) -> String {
        if let lastSep = text.lastIndex(where: { $0 == "," || $0 == ";" }) {
            let prefix = text[...lastSep].trimmingCharacters(in: .whitespaces)
            return prefix + " " + email
        }
        return email
    }

    private func send() {
        guard !sending else { return }
        sending = true
        let inlineSignature = includePhotoSignature ? settings.inlineSignatureImage() : nil
        Task {
            let ok = await service.send(to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject,
                                        body: draft.body, attachments: attachments,
                                        inlineSignature: inlineSignature,
                                        quotedMarker: draft.quotedMarker)
            sending = false
            if ok { popCompose() }
        }
    }
}

struct ContactPicker: View {
    @EnvironmentObject var service: MailService
    @Environment(\.dismiss) private var dismiss
    let pick: (Contact) -> Void
    @State private var search = ""

    private var filtered: [Contact] {
        service.allContacts.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.email.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { c in
                    Button { pick(c) } label: {
                        VStack(alignment: .leading) { Text(c.name); Text(c.email).font(.caption).foregroundStyle(.secondary) }
                    }
                    .foregroundStyle(.primary)
                }
                if filtered.isEmpty {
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
            .searchable(text: $search, prompt: "Search contacts…")
            .task {
                _ = await service.loadSystemContacts(requestPermissionIfNeeded: true)
            }
            .navigationTitle("Select Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
