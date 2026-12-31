import Foundation

final class SmtpClient {
    private let conn: MailConnection

    private init(conn: MailConnection) { self.conn = conn }

    /// Connects using the account's configured SSL/TLS or STARTTLS security mode.
    /// Automatically re-establishes the connection if the server drops it before message data is written.
    static func send(account: Account, password: String, recipients: [String], message: Data) async throws {
        var messageDataWritten = false
        try await MailConnection.withRetry(
            maxAttempts: 3,
            baseDelay: 0.75,
            shouldRetry: { error in
                !messageDataWritten && MailConnection.isTransientNetworkError(error)
            }
        ) {
            try await sendOnce(
                account: account,
                password: password,
                recipients: recipients,
                message: message,
                onBeforeDataWrite: { messageDataWritten = true }
            )
        }
    }

    private static func sendOnce(
        account: Account,
        password: String,
        recipients: [String],
        message: Data,
        onBeforeDataWrite: () -> Void
    ) async throws {
        let implicit = account.smtpSecurity == .sslTls
        let conn = MailConnection(host: account.smtpHost, port: account.smtpPort, implicitTLS: implicit)
        let client = SmtpClient(conn: conn)
        defer { conn.close() }

        try await client.expect(220)
        var caps = try await client.ehlo()
        if !implicit {
            try await client.command("STARTTLS", expect: 220)
            conn.startTLS()
            caps = try await client.ehlo()
        }
        try await client.authenticate(user: account.email, password: password, capabilities: caps)
        let sender = try sanitizeEnvelopeAddress(account.email)
        try await client.command("MAIL FROM:<\(sender)>", expect: 250)
        var seenRecipients = Set<String>()
        for rawRecipient in recipients {
            let clean = try sanitizeEnvelopeAddress(rawRecipient)
            guard seenRecipients.insert(clean.lowercased()).inserted else { continue }
            try await client.command("RCPT TO:<\(clean)>", expect: 250, 251)
        }
        try await client.command("DATA", expect: 354)
        onBeforeDataWrite()
        try await conn.write(dotStuffed(message))
        try await conn.write("\r\n.\r\n")
        // Servers may scan the message (spam/virus checks) before acknowledging it.
        try await client.expect(250, timeout: 120)
        _ = try? await client.command("QUIT", expect: 221)
    }

    static func sanitizeEnvelopeAddress(_ address: String) throws -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.contains("@"),
              !trimmed.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" || $0 == "<" || $0 == ">" }) else {
            throw MailError("Invalid email address")
        }
        return trimmed
    }

    static func dotStuffed(_ message: Data) -> Data {
        var out = Data()
        out.reserveCapacity(message.count + message.count / 512 + 16)
        var atLineStart = true
        for byte in message {
            if atLineStart && byte == 46 { out.append(46) }
            out.append(byte)
            atLineStart = byte == 10
        }
        return out
    }

    @discardableResult
    private func expect(_ codes: Int..., timeout: TimeInterval = 30) async throws -> [String] {
        try await readReply(codes, timeout: timeout)
    }

    @discardableResult
    private func command(_ text: String, expect codes: Int..., timeout: TimeInterval = 30) async throws -> [String] {
        try await conn.write(text + "\r\n")
        return try await readReply(codes, timeout: timeout)
    }

    /// Reads a (possibly multi-line) SMTP reply and checks its final status code.
    private func readReply(_ codes: [Int], timeout: TimeInterval) async throws -> [String] {
        var lines: [String] = []
        while true {
            let line = String(decoding: try await conn.readLine(timeout: timeout), as: UTF8.self)
            lines.append(line)
            guard line.count >= 3, let code = Int(line.prefix(3)) else { continue }
            let isLast = line.count == 3 || line[line.index(line.startIndex, offsetBy: 3)] != "-"
            if isLast {
                if codes.contains(code) { return lines }
                if code == 421 { throw ConnectionDroppedError(line) }
                throw MailError(line)
            }
        }
    }

    private func ehlo() async throws -> [String] {
        try await command("EHLO lightemail.local", expect: 250)
    }

    static func parseAuthMechanisms(from ehloLines: [String]) -> Set<String> {
        var mechs = Set<String>()
        for line in ehloLines where line.count > 4 {
            let body = line.dropFirst(4).trimmingCharacters(in: .whitespaces).uppercased()
            let parts = body.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first else { continue }
            if first == "AUTH" {
                for mech in parts.dropFirst() {
                    mechs.insert(String(mech))
                }
            } else if first.hasPrefix("AUTH=") {
                let firstMech = String(first.dropFirst("AUTH=".count))
                if !firstMech.isEmpty { mechs.insert(firstMech) }
                for mech in parts.dropFirst() {
                    mechs.insert(String(mech))
                }
            }
        }
        return mechs
    }

    private func authenticate(user: String, password: String, capabilities: [String]) async throws {
        let mechanisms = Self.parseAuthMechanisms(from: capabilities)
        if !mechanisms.isEmpty && !mechanisms.contains("PLAIN") && mechanisms.contains("LOGIN") {
            try await authenticateLogin(user: user, password: password)
            return
        }
        let plain = Data("\0\(user)\0\(password)".utf8).base64EncodedString()
        do {
            try await command("AUTH PLAIN \(plain)", expect: 235)
        } catch {
            if MailConnection.isConnectionDropped(error) || MailConnection.isCancellation(error) {
                throw error
            }
            // Fall back to AUTH LOGIN for servers that do not accept PLAIN.
            try await authenticateLogin(user: user, password: password)
        }
    }

    private func authenticateLogin(user: String, password: String) async throws {
        try await command("AUTH LOGIN", expect: 334)
        try await command(Data(user.utf8).base64EncodedString(), expect: 334)
        try await command(Data(password.utf8).base64EncodedString(), expect: 235)
    }
}
