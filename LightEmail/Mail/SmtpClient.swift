import Foundation

final class SmtpClient {
    private let conn: MailConnection

    private init(conn: MailConnection) { self.conn = conn }

    /// Connects using the account's configured SSL/TLS or STARTTLS security mode.
    static func send(account: Account, password: String, recipients: [String], message: Data) async throws {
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
        try await client.command("MAIL FROM:<\(account.email)>", expect: 250)
        for r in recipients { try await client.command("RCPT TO:<\(r)>", expect: 250, 251) }
        try await client.command("DATA", expect: 354)
        try await conn.write(dotStuffed(message))
        try await conn.write("\r\n.\r\n")
        try await client.expect(250)
        _ = try? await client.command("QUIT", expect: 221)
    }

    private static func dotStuffed(_ message: Data) -> Data {
        var out = Data()
        var atLineStart = true
        for byte in message {
            if atLineStart && byte == 46 { out.append(46) }
            out.append(byte)
            atLineStart = byte == 10
        }
        return out
    }

    @discardableResult
    private func expect(_ codes: Int...) async throws -> [String] {
        var lines: [String] = []
        while true {
            let line = String(decoding: try await conn.readLine(), as: UTF8.self)
            lines.append(line)
            guard line.count >= 3, let code = Int(line.prefix(3)) else { continue }
            let isLast = line.count == 3 || line[line.index(line.startIndex, offsetBy: 3)] != "-"
            if isLast {
                if codes.contains(code) { return lines }
                throw MailError(line)
            }
        }
    }

    @discardableResult
    private func command(_ text: String, expect codes: Int...) async throws -> [String] {
        try await conn.write(text + "\r\n")
        while true {
            let line = String(decoding: try await conn.readLine(), as: UTF8.self)
            guard line.count >= 3, let code = Int(line.prefix(3)) else { continue }
            let isLast = line.count == 3 || line[line.index(line.startIndex, offsetBy: 3)] != "-"
            if isLast {
                if codes.contains(code) { return [line] }
                throw MailError(line)
            }
        }
    }

    private func ehlo() async throws -> [String] {
        try await command("EHLO lightemail.local", expect: 250)
        return []
    }

    private func authenticate(user: String, password: String, capabilities: [String]) async throws {
        let plain = Data("\0\(user)\0\(password)".utf8).base64EncodedString()
        do {
            try await command("AUTH PLAIN \(plain)", expect: 235)
        } catch {
            // Fall back to AUTH LOGIN for servers that do not accept PLAIN.
            try await command("AUTH LOGIN", expect: 334)
            try await command(Data(user.utf8).base64EncodedString(), expect: 334)
            try await command(Data(password.utf8).base64EncodedString(), expect: 235)
        }
    }
}
