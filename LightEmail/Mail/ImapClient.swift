import Foundation

/// One IMAP response line. Literals ({n}) are pulled out of the text.
struct ImapResponse {
    var segments: [String] = []
    var literals: [Data] = []
    var text: String { segments.joined(separator: " ") }
    var firstLiteral: Data? { literals.first }
}

struct HeaderSummary {
    var uid: Int
    var flags: [String]
    var headers: [String: String]
}

enum IdleOutcome: Equatable {
    case changed
    case timeout
    case bye
}

struct MailboxState: Equatable {
    var exists: Int
    var uidNext: Int?
}

struct IdleNotSupportedError: LocalizedError {
    var errorDescription: String? { "IDLE not supported" }
}

final class ImapClient {
    private let conn: MailConnection
    private let defaultTimeout: TimeInterval
    private var tagCounter = 0
    private(set) var selectedExists = 0
    private(set) var selectedUidNext: Int?
    private(set) var selectedUidValidity: Int?
    private(set) var capabilities: Set<String> = []

    var mailboxState: MailboxState {
        MailboxState(exists: selectedExists, uidNext: selectedUidNext)
    }

    private init(conn: MailConnection, defaultTimeout: TimeInterval = 30) {
        self.conn = conn
        self.defaultTimeout = defaultTimeout
    }

    /// Opens a session, runs `body`, and always closes the connection.
    /// `onOpen` is called right after the connection is created so callers can cancel during
    /// TLS handshake, LOGIN, or SELECT (not only while inside IDLE).
    static func withSession<T>(account: Account, password: String,
                               ioTimeout: TimeInterval = 20,
                               commandTimeout: TimeInterval = 30,
                               onOpen: ((ImapClient) -> Void)? = nil,
                               _ body: (ImapClient) async throws -> T) async throws -> T {
        let implicit = account.imapSecurity == .sslTls
        let conn = MailConnection(host: account.imapHost, port: account.imapPort, implicitTLS: implicit, ioTimeout: ioTimeout)
        let client = ImapClient(conn: conn, defaultTimeout: commandTimeout)
        defer { conn.close() }
        onOpen?(client)
        try Task.checkCancellation()
        let greeting = try await conn.readLine(timeout: ioTimeout) // greeting
        let greetingText = String(decoding: greeting, as: UTF8.self)
        if Self.isByeLine(greetingText) {
            throw ConnectionDroppedError(greetingText)
        }
        let upperGreeting = greetingText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upperGreeting.hasPrefix("* NO") || upperGreeting.hasPrefix("* BAD") {
            throw MailError(greetingText)
        }
        let isPreauth = upperGreeting.hasPrefix("* PREAUTH")
        client.ingestCapabilities(from: greetingText, allowBracketCode: true)
        if !implicit {
            try await client.run("STARTTLS")
            conn.startTLS()
        }
        if !isPreauth {
            client.resetCapabilities() // discard pre-auth capabilities; re-learn from LOGIN OK or CAPABILITY
            try await client.login(user: account.email, password: password)
        }
        let result = try await body(client)
        if !Task.isCancelled {
            _ = try? await client.run("LOGOUT", timeout: min(5, commandTimeout))
        }
        return result
    }

    /// Opens a session and automatically re-establishes a fresh connection when the server drops
    /// the connection or a transient network hiccup occurs.
    static func withReconnectingSession<T>(
        account: Account,
        password: String,
        ioTimeout: TimeInterval = 20,
        commandTimeout: TimeInterval = 30,
        maxAttempts: Int = 3,
        retryDelay: TimeInterval = 0.75,
        shouldRetry: (Error) -> Bool = { MailConnection.isTransientNetworkError($0) },
        onOpen: ((ImapClient) -> Void)? = nil,
        _ body: (ImapClient) async throws -> T
    ) async throws -> T {
        try await MailConnection.withRetry(
            maxAttempts: maxAttempts,
            baseDelay: retryDelay,
            shouldRetry: shouldRetry
        ) {
            try await withSession(
                account: account,
                password: password,
                ioTimeout: ioTimeout,
                commandTimeout: commandTimeout,
                onOpen: onOpen,
                body
            )
        }
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// True when `s` can be sent as an IMAP quoted string (7-bit text without CR, LF or NUL).
    static func canQuote(_ s: String) -> Bool {
        s.utf8.allSatisfy { $0 > 0 && $0 < 0x80 && $0 != 10 && $0 != 13 }
    }

    func closeNow() { conn.close() }

    // MARK: Command plumbing

    enum CommandPart {
        case text(String)
        /// Sent as a synchronizing literal (`{n}` + continuation), so it may contain any bytes.
        case literal(Data)
    }

    private func nextTag() -> String {
        tagCounter += 1
        return "A\(tagCounter)"
    }

    @discardableResult
    func run(_ command: String, timeout: TimeInterval? = nil) async throws -> [ImapResponse] {
        try await run(parts: [.text(command)], timeout: timeout)
    }

    /// Sends a command made of text and literal parts and waits for its tagged completion.
    /// `onBeforeLiteral` is called right before literal bytes are written (after the server accepted them).
    @discardableResult
    func run(parts: [CommandPart], timeout: TimeInterval? = nil,
             onBeforeLiteral: () -> Void = {}) async throws -> [ImapResponse] {
        let effectiveTimeout = timeout ?? defaultTimeout
        var isLogout = false
        if parts.count == 1, case .text(let only) = parts[0] {
            isLogout = only.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "LOGOUT"
        }
        let tag = nextTag()
        var pending = "\(tag) "
        var untagged: [ImapResponse] = []
        for part in parts {
            switch part {
            case .text(let text):
                pending += text
            case .literal(let data):
                pending += "{\(data.count)}\r\n"
                try await conn.write(pending, timeout: effectiveTimeout)
                pending = ""
                untagged += try await awaitContinuation(tag: tag, timeout: effectiveTimeout)
                onBeforeLiteral()
                try await conn.write(data, timeout: effectiveTimeout)
            }
        }
        try await conn.write(pending + "\r\n", timeout: effectiveTimeout)
        untagged += try await readUntilTagged(tag, isLogout: isLogout, timeout: effectiveTimeout)
        return untagged
    }

    /// Waits for a `+` continuation request, collecting any untagged responses sent before it.
    private func awaitContinuation(tag: String, timeout: TimeInterval) async throws -> [ImapResponse] {
        var untagged: [ImapResponse] = []
        while true {
            let response = try await readLogicalLine(timeout: timeout)
            let text = response.text
            if text.hasPrefix("+") { return untagged }
            if Self.isByeLine(text) { throw ConnectionDroppedError(text) }
            if text.hasPrefix(tag + " ") {
                throw MailError(String(text.dropFirst(tag.count + 1)))
            }
            if text.hasPrefix("* ") {
                ingestUntagged(text)
                untagged.append(response)
            }
        }
    }

    private func readUntilTagged(_ tag: String, isLogout: Bool, timeout: TimeInterval) async throws -> [ImapResponse] {
        var untagged: [ImapResponse] = []
        while true {
            let response = try await readLogicalLine(timeout: timeout)
            let text = response.text
            if text.hasPrefix(tag + " ") {
                let status = String(text.dropFirst(tag.count + 1))
                ingestCapabilities(from: status, allowBracketCode: true)
                if status.uppercased().hasPrefix("OK") { return untagged }
                throw MailError(status)
            }
            if !isLogout, Self.isByeLine(text) {
                throw ConnectionDroppedError(text)
            }
            if text.hasPrefix("* ") {
                ingestUntagged(text)
                untagged.append(response)
            }
        }
    }

    /// Tracks mailbox state and capabilities announced in untagged responses.
    private func ingestUntagged(_ text: String) {
        if let exists = Self.existsCount(text) { selectedExists = exists }
        if let next = Self.uidNext(in: text) { selectedUidNext = next }
        if let validity = Self.uidValidity(in: text) { selectedUidValidity = validity }
        ingestCapabilities(from: text, allowBracketCode: false)
    }

    /// Logs in, sending the credentials as literals when they can't be expressed as quoted strings
    /// (e.g. passwords with umlauts or other non-ASCII characters).
    func login(user: String, password: String) async throws {
        if Self.canQuote(user) && Self.canQuote(password) {
            try await run("LOGIN \(Self.quote(user)) \(Self.quote(password))")
        } else {
            try await run(parts: [.text("LOGIN "), .literal(Data(user.utf8)), .text(" "), .literal(Data(password.utf8))])
        }
    }

    func resetCapabilities() {
        capabilities.removeAll()
    }

    private func ingestCapabilities(from line: String, allowBracketCode: Bool) {
        let parsed = Self.parseCapabilities(from: line, allowBracketCode: allowBracketCode)
        if !parsed.isEmpty { capabilities.formUnion(parsed) }
    }

    /// Queries server capabilities if they were not already learned from the greeting or LOGIN response.
    func ensureCapabilities() async throws {
        if capabilities.isEmpty {
            _ = try await run("CAPABILITY")
        }
    }

    func supportsIdle() async throws -> Bool {
        try await ensureCapabilities()
        return capabilities.contains("IDLE")
    }

    /// True when the server supports the atomic UID MOVE command (RFC 6851).
    func supportsMove() async throws -> Bool {
        try await ensureCapabilities()
        return capabilities.contains("MOVE")
    }

    static func parseCapabilities(from line: String, allowBracketCode: Bool = true) -> Set<String> {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper.hasPrefix("* CAPABILITY ") {
            let rest = upper.dropFirst("* CAPABILITY ".count)
            return Set(rest.split(whereSeparator: \.isWhitespace).map(String.init))
        }
        if allowBracketCode,
           let open = upper.range(of: "[CAPABILITY "),
           let close = upper[open.upperBound...].firstIndex(of: "]") {
            let rest = upper[open.upperBound..<close]
            return Set(rest.split(whereSeparator: \.isWhitespace).map(String.init))
        }
        return []
    }

    static func parseCapabilities(from responses: [ImapResponse]) -> Set<String> {
        var result: Set<String> = []
        for r in responses {
            result.formUnion(parseCapabilities(from: r.text, allowBracketCode: true))
        }
        return result
    }

    static func isIdleChangeLine(_ line: String) -> Bool {
        let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3, parts[0] == "*" else { return false }
        let kind = parts[2]
        return kind == "EXISTS" || kind == "EXPUNGE" || kind == "RECENT" || kind == "FETCH"
    }

    static func isByeLine(_ line: String) -> Bool {
        let upper = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return upper == "* BYE" || upper.hasPrefix("* BYE ")
    }

    static func uidNext(in line: String) -> Int? {
        let upper = line.uppercased()
        guard let open = upper.range(of: "[UIDNEXT ") else { return nil }
        let digits = upper[open.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    static func uidValidity(in line: String) -> Int? {
        let upper = line.uppercased()
        guard let open = upper.range(of: "[UIDVALIDITY ") else { return nil }
        let digits = upper[open.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    private static func existsCount(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        if parts.count >= 3, parts[0] == "*", parts[2].uppercased() == "EXISTS" { return Int(parts[1]) }
        return nil
    }

    /// Reads a line and any literals it announces.
    func readLogicalLine(timeout: TimeInterval = 30) async throws -> ImapResponse {
        var response = ImapResponse()
        while true {
            let raw = try await conn.readLine(timeout: timeout)
            var line = String(decoding: raw, as: UTF8.self)
            if let open = line.lastIndex(of: "{"), line.hasSuffix("}"),
               let size = Int(line[line.index(after: open)..<line.index(before: line.endIndex)]),
               size >= 0 {
                line = String(line[..<open])
                response.segments.append(line)
                response.literals.append(try await conn.readBytes(size, timeout: timeout))
                continue
            }
            response.segments.append(line)
            return response
        }
    }

    // MARK: Mailbox operations

    func select(_ folder: String, readOnly: Bool = false) async throws {
        selectedExists = 0
        selectedUidNext = nil
        selectedUidValidity = nil
        try await run("\(readOnly ? "EXAMINE" : "SELECT") \(Self.quote(folder))")
    }

    func noop() async throws {
        try await run("NOOP", timeout: 15)
    }

    struct ListedFolder: Equatable { var name: String; var attributes: [String] }

    func listFolders() async throws -> [ListedFolder] {
        let responses = try await run("LIST \"\" \"*\"")
        return Self.parseListedFolders(from: responses)
    }

    static func parseListedFolders(from responses: [ImapResponse]) -> [ListedFolder] {
        var result: [ListedFolder] = []
        var indexByName: [String: Int] = [:]
        for r in responses {
            guard let folder = parseListedFolder(r) else { continue }
            if let existingIndex = indexByName[folder.name] {
                var merged = result[existingIndex].attributes
                for attr in folder.attributes where !merged.contains(attr) {
                    merged.append(attr)
                }
                result[existingIndex].attributes = merged
            } else {
                indexByName[folder.name] = result.count
                result.append(folder)
            }
        }
        return result
    }

    static func parseListedFolder(_ r: ImapResponse) -> ListedFolder? {
        let line = r.segments.joined()
        guard line.uppercased().hasPrefix("* LIST"),
              let open = line.firstIndex(of: "("),
              let close = line[open...].firstIndex(of: ")") else { return nil }
        let attrs = line[line.index(after: open)..<close]
            .split(whereSeparator: \.isWhitespace)
            .map { $0.lowercased() }
        if attrs.contains("\\noselect") || attrs.contains("\\nonexistent") { return nil }
        var rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines)
        // Skip the hierarchy delimiter token (quoted-char or NIL).
        if rest.hasPrefix("\"") {
            var i = rest.index(after: rest.startIndex)
            var escaped = false
            while i < rest.endIndex {
                let ch = rest[i]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    rest = String(rest[rest.index(after: i)...])
                    break
                }
                i = rest.index(after: i)
            }
        } else if rest.uppercased().hasPrefix("NIL"),
                  rest.count == 3 || rest[rest.index(rest.startIndex, offsetBy: 3)].isWhitespace {
            rest = String(rest.dropFirst(3))
        }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if rest.isEmpty, let lit = r.firstLiteral {
            name = String(decoding: lit, as: UTF8.self)
        } else if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
            name = unescapeQuoted(String(rest.dropFirst().dropLast()))
        } else {
            name = rest
        }
        return name.isEmpty ? nil : ListedFolder(name: name, attributes: attrs)
    }

    private static func unescapeQuoted(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var escaped = false
        for ch in s {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped { out.append("\\") }
        return out
    }

    func status(_ folder: String) async throws -> (messages: Int, unseen: Int) {
        let responses = try await run("STATUS \(Self.quote(folder)) (MESSAGES UNSEEN)")
        return Self.parseStatus(from: responses)
    }

    static func parseStatus(from responses: [ImapResponse]) -> (messages: Int, unseen: Int) {
        var messages = 0, unseen = 0
        for r in responses {
            let t = r.text.uppercased()
            guard t.hasPrefix("* STATUS ") else { continue }
            let scope: String
            if let open = t.lastIndex(of: "("), let close = t[open...].firstIndex(of: ")") {
                scope = String(t[t.index(after: open)..<close])
            } else {
                scope = t
            }
            if let n = Self.number(after: "MESSAGES", in: scope) { messages = n }
            if let n = Self.number(after: "UNSEEN", in: scope) { unseen = n }
        }
        return (messages, unseen)
    }

    private static func number(after key: String, in text: String) -> Int? {
        guard let r = text.range(of: key + " ") else { return nil }
        let digits = text[r.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    private static let headerFields = "FROM SUBJECT DATE TO CC REPLY-TO CONTENT-TYPE"

    /// Fetches summaries for the newest `limit` messages (folder must be selected).
    func fetchLatestSummaries(limit: Int) async throws -> [HeaderSummary] {
        guard selectedExists > 0 else { return [] }
        let start = max(1, selectedExists - limit + 1)
        let responses = try await run(
            "FETCH \(start):* (UID FLAGS BODY.PEEK[HEADER.FIELDS (\(Self.headerFields))])")
        return responses.compactMap(Self.parseSummary)
    }

    func fetchSummaries(uids: [Int]) async throws -> [HeaderSummary] {
        guard !uids.isEmpty else { return [] }
        let set = uids.map(String.init).joined(separator: ",")
        let responses = try await run(
            "UID FETCH \(set) (UID FLAGS BODY.PEEK[HEADER.FIELDS (\(Self.headerFields))])")
        return responses.compactMap(Self.parseSummary)
    }

    func fetchFlags(from uid: Int) async throws -> [Int: Bool] {
        let responses = try await run("UID FETCH \(uid):* (UID FLAGS)")
        var map: [Int: Bool] = [:]
        for r in responses {
            let text = r.segments.joined()
            guard let uid = Self.value(after: "UID ", in: text).flatMap(Int.init) else { continue }
            map[uid] = Self.flags(in: text).contains { $0.lowercased() == "\\seen" }
        }
        return map
    }

    static func parseSummary(_ r: ImapResponse) -> HeaderSummary? {
        let joined = r.segments.joined()
        guard (r.segments.first ?? "").uppercased().contains("FETCH"),
              let uid = value(after: "UID ", in: joined).flatMap(Int.init) else { return nil }
        let flags = Self.flags(in: joined)
        var headers: [String: String] = [:]
        if let lit = r.firstLiteral { headers = MimeParser.parseHeaders(lit) }
        return HeaderSummary(uid: uid, flags: flags, headers: headers)
    }

    private static func value(after key: String, in text: String) -> String? {
        var searchStart = text.startIndex
        while let r = text.range(of: key, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let validBoundary: Bool
            if r.lowerBound == text.startIndex {
                validBoundary = true
            } else {
                let prev = text[text.index(before: r.lowerBound)]
                validBoundary = prev.isWhitespace || prev == "("
            }
            if validBoundary {
                let rest = text[r.upperBound...]
                let token = rest.prefix(while: { !$0.isWhitespace && $0 != ")" && $0 != "(" })
                if !token.isEmpty { return String(token) }
            }
            searchStart = r.upperBound
        }
        return nil
    }

    private static func flags(in text: String) -> [String] {
        guard let r = text.range(of: "FLAGS (", options: .caseInsensitive) else { return [] }
        let rest = text[r.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { return [] }
        return rest[..<close].split(separator: " ").map(String.init)
    }

    func fetchRawMessage(uid: Int) async throws -> Data {
        let responses = try await run("UID FETCH \(uid) (BODY.PEEK[])")
        var fallback: Data?
        for r in responses {
            guard let lit = r.firstLiteral else { continue }
            if Self.value(after: "UID ", in: r.segments.joined()).flatMap(Int.init) == uid {
                return lit
            }
            if fallback == nil { fallback = lit }
        }
        if let fallback { return fallback }
        throw MailError("Message not found")
    }

    func setSeen(uid: Int, seen: Bool) async throws {
        try await run("UID STORE \(uid) \(seen ? "+" : "-")FLAGS.SILENT (\\Seen)")
    }

    /// Permanently removes one message from the selected folder. When the server supports UIDPLUS
    /// only this UID is expunged, so messages flagged \Deleted by other clients are left alone.
    func delete(uid: Int) async throws {
        try await run("UID STORE \(uid) +FLAGS.SILENT (\\Deleted)")
        try await ensureCapabilities()
        if capabilities.contains("UIDPLUS") {
            try await run("UID EXPUNGE \(uid)")
        } else {
            try await run("EXPUNGE")
        }
    }

    func copy(uid: Int, to folder: String) async throws {
        try await run("UID COPY \(uid) \(Self.quote(folder))")
    }

    /// Atomically moves a message (requires the MOVE capability; see `supportsMove()`).
    /// Re-running it for a UID that was already moved is a harmless no-op on the server.
    func move(uid: Int, to folder: String) async throws {
        try await run("UID MOVE \(uid) \(Self.quote(folder))")
    }

    func expungeAll() async throws {
        if selectedExists > 0 {
            try await run("STORE 1:* +FLAGS.SILENT (\\Deleted)")
            try await run("EXPUNGE")
        }
    }

    func append(message: Data, to folder: String, flags: String = "\\Seen",
                onBeforeBodyWrite: () -> Void = {}) async throws {
        try await run(parts: [.text("APPEND \(Self.quote(folder)) (\(flags)) "), .literal(message)],
                      timeout: max(defaultTimeout, 60),
                      onBeforeLiteral: onBeforeBodyWrite)
    }

    /// Waits in IDLE until the server reports a change, times out (so the caller can refresh IDLE
    /// before NATs drop the socket), or disconnects with BYE.
    /// Cancelling the surrounding task closes the connection.
    func idle(maxSeconds: TimeInterval = 9 * 60) async throws -> IdleOutcome {
        let tag = nextTag()
        try await conn.write("\(tag) IDLE\r\n", timeout: 15)
        while true {
            let cont = try await readLogicalLine(timeout: 15).text
            let trimmed = cont.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isByeLine(trimmed) { return .bye }
            if trimmed.hasPrefix("+") { break }
            if trimmed.hasPrefix(tag + " ") || !trimmed.hasPrefix("* ") { throw IdleNotSupportedError() }
            if let exists = Self.existsCount(trimmed) { selectedExists = exists }
            if let next = Self.uidNext(in: trimmed) { selectedUidNext = next }
        }
        var outcome: IdleOutcome = .timeout
        let deadline = Date().addingTimeInterval(maxSeconds)
        do {
            while Date() < deadline {
                try Task.checkCancellation()
                let remaining = max(1, deadline.timeIntervalSinceNow)
                let line = try await readLogicalLine(timeout: remaining).text
                if Self.isByeLine(line) { return .bye }
                if let exists = Self.existsCount(line) { selectedExists = exists }
                if let next = Self.uidNext(in: line) { selectedUidNext = next }
                if Self.isIdleChangeLine(line) {
                    outcome = .changed
                    break
                }
            }
        } catch {
            if Task.isCancelled || !MailConnection.isTimeout(error) {
                throw error
            }
            // Read timeout: fall through and end IDLE cleanly with DONE.
            outcome = .timeout
        }
        try await conn.write("DONE\r\n", timeout: 15)
        while true {
            let line = try await readLogicalLine(timeout: 15).text
            if Self.isByeLine(line) { return .bye }
            if let exists = Self.existsCount(line) { selectedExists = exists }
            if let next = Self.uidNext(in: line) { selectedUidNext = next }
            if Self.isIdleChangeLine(line) { outcome = .changed }
            if line.hasPrefix(tag + " ") { break }
        }
        return outcome
    }
}

// MARK: - Folder name helpers

enum ImapFolders {
    static func inbox(in folders: [FolderInfo]) -> String {
        folders.first { $0.name.uppercased() == "INBOX" }?.name ?? "INBOX"
    }

    static func special(_ kind: String, attributes: [String: [String]], names: [String]) -> String? {
        let targetAttr = "\\" + kind.lowercased()
        for name in names where attributes[name]?.contains(targetAttr) == true {
            return name
        }
        if let hit = attributes.keys.sorted().first(where: { attributes[$0]?.contains(targetAttr) == true }) {
            return hit
        }
        let keywords: [String]
        switch kind {
        case "trash": keywords = ["trash", "bin", "deleted", "papierkorb", "gelöscht", "corbeille", "prullenbak", "verwijderd"]
        case "sent": keywords = ["sent", "gesendet", "envoy", "verzonden"]
        default: keywords = ["draft", "entw", "brouillon", "concept"]
        }
        return names.first { n in
            let decoded = decode(n).lowercased()
            let raw = n.lowercased()
            return keywords.contains { decoded.contains($0) || raw.contains($0) }
        }
    }

    /// Decodes IMAP modified UTF-7 for display.
    static func decode(_ name: String) -> String {
        guard name.contains("&") else { return name }
        var result = ""
        let chars = Array(name)
        var i = 0
        while i < chars.count {
            if chars[i] == "&" {
                guard let end = chars[(i + 1)...].firstIndex(of: "-") else { result.append(contentsOf: chars[i...]); break }
                let encoded = String(chars[(i + 1)..<end])
                if encoded.isEmpty { result.append("&") } else {
                    var b64 = encoded.replacingOccurrences(of: ",", with: "/")
                    b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
                    if let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf16BigEndian) {
                        result += s
                    } else { result += "&" + encoded + "-" }
                }
                i = end + 1
            } else {
                result.append(chars[i]); i += 1
            }
        }
        return result
    }
}
