import SwiftUI
import WebKit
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
            let scheme = forceLight ? "light" : "light dark"
            let surface = forceLight ? "background:#fff;color:#000;padding:8px;" : ""
            let zoom = String(format: "%.3f", textSize / 16)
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
                    if let h = value as? CGFloat {
                        DispatchQueue.main.async { self.parent.height = max(h, 50) }
                    }
                }
            }

            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                if action.navigationType == .linkActivated, let url = action.request.url {
                    UIApplication.shared.open(url)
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
    @EnvironmentObject var service: MailService
    @EnvironmentObject var settings: AppSettings
    @State var draft: ComposeDraft
    @Binding var path: [Route]
    @State private var attachments: [OutgoingAttachment] = []
    @State private var showCc = false
    @State private var sending = false
    @State private var showImporter = false
    @State private var showContacts = false
    @State private var confirmDiscard = false
    private let original: ComposeDraft

    init(draft: ComposeDraft, path: Binding<[Route]>) {
        _draft = State(initialValue: draft)
        _path = path
        original = draft
    }

    private var isDirty: Bool { draft != original || !attachments.isEmpty }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("To").foregroundStyle(.secondary)
                    TextField("", text: $draft.to)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button { showContacts = true } label: { Image(systemName: "person.crop.circle.badge.plus") }
                        .buttonStyle(.borderless)
                }
                if showCc || !draft.cc.isEmpty || !draft.bcc.isEmpty {
                    HStack {
                        Text("Cc").foregroundStyle(.secondary)
                        TextField("", text: $draft.cc).keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    HStack {
                        Text("Bcc").foregroundStyle(.secondary)
                        TextField("", text: $draft.bcc).keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } else {
                    Button("Add Cc/Bcc") { showCc = true }
                }
                HStack {
                    Text("Subject").foregroundStyle(.secondary)
                    TextField("", text: $draft.subject)
                }
            }
            Section {
                TextEditor(text: $draft.body)
                    .font(.system(size: settings.textSize))
                    .frame(minHeight: 260)
            }
            Section("Attachments") {
                ForEach(attachments.indices, id: \.self) { i in
                    HStack {
                        Image(systemName: "paperclip")
                        Text(attachments[i].fileName)
                        Spacer()
                        Button(role: .destructive) { attachments.remove(at: i) } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button { showImporter = true } label: { Label("Attach File", systemImage: "plus") }
            }
        }
        .themedBackground()
        .navigationTitle(LocalizedStringKey(original.title))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if isDirty { confirmDiscard = true } else { path.removeLast() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if sending { ProgressView() } else {
                    Button("Send") { send() }.disabled(draft.to.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .confirmationDialog("Discard draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { path.removeLast() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("You have unsaved message content. Are you sure you want to discard it?")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    attachments.append(OutgoingAttachment(fileName: url.lastPathComponent, mimeType: mime, data: data))
                }
            }
        }
        .sheet(isPresented: $showContacts) {
            ContactPicker { contact in
                draft.to = draft.to.trimmingCharacters(in: .whitespaces).isEmpty
                    ? contact.email : draft.to + ", " + contact.email
                showContacts = false
            }
        }
    }

    private func send() {
        sending = true
        Task {
            let ok = await service.send(to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject,
                                        body: draft.body, attachments: attachments)
            sending = false
            if ok { path.removeLast() }
        }
    }
}

struct ContactPicker: View {
    @EnvironmentObject var service: MailService
    let pick: (Contact) -> Void
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List(service.contacts.filter {
                search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.email.localizedCaseInsensitiveContains(search)
            }) { c in
                Button { pick(c) } label: {
                    VStack(alignment: .leading) { Text(c.name); Text(c.email).font(.caption).foregroundStyle(.secondary) }
                }
                .foregroundStyle(.primary)
            }
            .searchable(text: $search, prompt: "Search contacts…")
            .navigationTitle("Select Contact")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
