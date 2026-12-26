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

final class ImapClient {
    private let conn: MailConnection
    private var tagCounter = 0
    private(set) var selectedExists = 0

    private init(conn: MailConnection) { self.conn = conn }

    /// Opens a session, runs `body`, and always closes the connection.
    static func withSession<T>(account: Account, password: String,
                               _ body: (ImapClient) async throws -> T) async throws -> T {
        let implicit = account.imapSecurity == .sslTls
        let conn = MailConnection(host: account.imapHost, port: account.imapPort, implicitTLS: implicit)
        let client = ImapClient(conn: conn)
        defer { conn.close() }
        _ = try await conn.readLine() // greeting
        if !implicit {
            try await client.run("STARTTLS")
            conn.startTLS()
        }
        try await client.run("LOGIN \(quote(account.email)) \(quote(password))")
        let result = try await body(client)
        _ = try? await client.run("LOGOUT")
        return result
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    func closeNow() { conn.close() }

    // MARK: Command plumbing

    @discardableResult
    func run(_ command: String) async throws -> [ImapResponse] {
        tagCounter += 1
        let tag = "A\(tagCounter)"
        try await conn.write("\(tag) \(command)\r\n")
        var untagged: [ImapResponse] = []
        while true {
            let response = try await readLogicalLine()
            let text = response.text
            if text.hasPrefix(tag + " ") {
                let status = text.dropFirst(tag.count + 1)
                if status.uppercased().hasPrefix("OK") { return untagged }
                throw MailError(String(status))
            }
            if text.hasPrefix("* ") {
                if let exists = Self.existsCount(text) { selectedExists = exists }
                untagged.append(response)
            }
        }
    }

    private static func existsCount(_ text: String) -> Int? {
        let parts = text.split(separator: " ")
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
               let size = Int(line[line.index(after: open)..<line.index(before: line.endIndex)]) {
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
        try await run("\(readOnly ? "EXAMINE" : "SELECT") \(Self.quote(folder))")
    }

    struct ListedFolder { var name: String; var attributes: [String] }

    func listFolders() async throws -> [ListedFolder] {
        let responses = try await run("LIST \"\" \"*\"")
        return responses.compactMap { r in
            let line = r.segments.joined()
            guard line.uppercased().hasPrefix("* LIST"),
                  let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")") else { return nil }
            let attrs = line[line.index(after: open)..<close].split(separator: " ").map { $0.lowercased() }
            if attrs.contains("\\noselect") || attrs.contains("\\nonexistent") { return nil }
            var rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            // skip the delimiter token
            if rest.hasPrefix("\"") {
                rest = String(rest.dropFirst())
                if let end = rest.firstIndex(of: "\"") { rest = String(rest[rest.index(after: end)...]) }
            } else if rest.uppercased().hasPrefix("NIL") { rest = String(rest.dropFirst(3)) }
            rest = rest.trimmingCharacters(in: .whitespaces)
            var name = rest
            if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
                name = String(rest.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            } else if r.segments.count > 1, let lit = r.firstLiteral {
                name = String(decoding: lit, as: UTF8.self)
            }
            return name.isEmpty ? nil : ListedFolder(name: name, attributes: attrs)
        }
    }

    func status(_ folder: String) async throws -> (messages: Int, unseen: Int) {
        let responses = try await run("STATUS \(Self.quote(folder)) (MESSAGES UNSEEN)")
        var messages = 0, unseen = 0
        for r in responses {
            let t = r.text.uppercased()
            if let n = Self.number(after: "MESSAGES", in: t) { messages = n }
            if let n = Self.number(after: "UNSEEN", in: t) { unseen = n }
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

    private static func parseSummary(_ r: ImapResponse) -> HeaderSummary? {
        let head = r.segments.first ?? ""
        guard head.uppercased().contains("FETCH"),
              let uid = value(after: "UID ", in: head + (r.segments.dropFirst().joined())).flatMap(Int.init) else { return nil }
        let flags = Self.flags(in: head + r.segments.dropFirst().joined())
        var headers: [String: String] = [:]
        if let lit = r.firstLiteral { headers = MimeParser.parseHeaders(lit) }
        return HeaderSummary(uid: uid, flags: flags, headers: headers)
    }

    private static func value(after key: String, in text: String) -> String? {
        guard let r = text.range(of: key) else { return nil }
        let rest = text[r.upperBound...]
        let token = rest.prefix(while: { !$0.isWhitespace && $0 != ")" && $0 != "(" })
        return token.isEmpty ? nil : String(token)
    }

    private static func flags(in text: String) -> [String] {
        guard let r = text.range(of: "FLAGS (") else { return [] }
        let rest = text[r.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { return [] }
        return rest[..<close].split(separator: " ").map(String.init)
    }

    func fetchRawMessage(uid: Int) async throws -> Data {
        let responses = try await run("UID FETCH \(uid) (BODY.PEEK[])")
        for r in responses { if let lit = r.firstLiteral { return lit } }
        throw MailError("Message not found")
    }

    func setSeen(uid: Int, seen: Bool) async throws {
        try await run("UID STORE \(uid) \(seen ? "+" : "-")FLAGS.SILENT (\\Seen)")
    }

    func delete(uid: Int) async throws {
        try await run("UID STORE \(uid) +FLAGS.SILENT (\\Deleted)")
        try await run("EXPUNGE")
    }

    func copy(uid: Int, to folder: String) async throws {
        try await run("UID COPY \(uid) \(Self.quote(folder))")
    }

    func expungeAll() async throws {
        if selectedExists > 0 {
            try await run("STORE 1:* +FLAGS.SILENT (\\Deleted)")
            try await run("EXPUNGE")
        }
    }

    func append(message: Data, to folder: String, flags: String = "\\Seen") async throws {
        tagCounter += 1
        let tag = "A\(tagCounter)"
        try await conn.write("\(tag) APPEND \(Self.quote(folder)) (\(flags)) {\(message.count)}\r\n")
        let cont = try await conn.readLine()
        guard String(decoding: cont, as: UTF8.self).hasPrefix("+") else { throw MailError("APPEND refused") }
        try await conn.write(message)
        try await conn.write("\r\n")
        while true {
            let line = try await readLogicalLine().text
            if line.hasPrefix(tag + " ") {
                if line.dropFirst(tag.count + 1).uppercased().hasPrefix("OK") { return }
                throw MailError(line)
            }
        }
    }

    /// Waits in IDLE until the server reports a change. Returns true when something changed,
    /// false on timeout. Cancelling the surrounding task closes the connection.
    func idle(maxSeconds: TimeInterval = 25 * 60) async throws -> Bool {
        tagCounter += 1
        let tag = "A\(tagCounter)"
        try await conn.write("\(tag) IDLE\r\n")
        let cont = try await readLogicalLine().text
        guard cont.hasPrefix("+") else { throw MailError("IDLE not supported") }
        var changed = false
        let deadline = Date().addingTimeInterval(maxSeconds)
        do {
            while Date() < deadline {
                let line = try await readLogicalLine(timeout: max(1, deadline.timeIntervalSinceNow)).text.uppercased()
                if line.hasSuffix("EXISTS") || line.hasSuffix("EXPUNGE") || line.contains(" FETCH ") {
                    changed = true
                    break
                }
            }
        } catch {
            if Task.isCancelled { throw error }
            // timeout: fall through and end IDLE
        }
        try await conn.write("DONE\r\n")
        while true {
            let line = try await readLogicalLine().text
            if line.hasPrefix(tag + " ") { break }
        }
        return changed
    }
}

// MARK: - Folder name helpers

enum ImapFolders {
    static func inbox(in folders: [FolderInfo]) -> String {
        folders.first { $0.name.uppercased() == "INBOX" }?.name ?? "INBOX"
    }

    static func special(_ kind: String, attributes: [String: [String]], names: [String]) -> String? {
        if let hit = attributes.first(where: { $0.value.contains("\\" + kind) })?.key { return hit }
        let keywords: [String]
        switch kind {
        case "trash": keywords = ["trash", "bin", "deleted", "papierkorb", "corbeille", "prullenbak"]
        case "sent": keywords = ["sent", "gesendet", "envoy", "verzonden"]
        default: keywords = ["draft", "entw", "brouillon", "concept"]
        }
        return names.first { n in keywords.contains { n.lowercased().contains($0) } }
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
