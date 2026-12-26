import Foundation

/// Minimal line/byte oriented TCP connection with TLS (implicit or STARTTLS).
final class MailConnection {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionStreamTask
    private var buffer = Data()
    private let ioTimeout: TimeInterval = 20
    private let closeLock = NSLock()
    private var isClosed = false

    init(host: String, port: Int, implicitTLS: Bool) {
        task = session.streamTask(withHostName: host, port: port)
        if implicitTLS { task.startSecureConnection() }
        task.resume()
    }

    /// Upgrades the plain connection (after a STARTTLS exchange). The read buffer must be empty.
    func startTLS() {
        buffer.removeAll()
        task.startSecureConnection()
    }

    func close() {
        closeLock.lock()
        let shouldClose = !isClosed
        isClosed = true
        closeLock.unlock()
        guard shouldClose else { return }
        task.cancel()
        session.invalidateAndCancel()
    }

    static func isTimeout(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXError.ETIMEDOUT.rawValue) {
            return true
        }
        return false
    }

    func write(_ string: String) async throws {
        try await write(Data(string.utf8))
    }

    func write(_ data: Data) async throws {
        try await task.write(data, timeout: ioTimeout)
    }

    private func fill(timeout: TimeInterval) async throws {
        let (data, atEOF) = try await task.readData(ofMinLength: 1, maxLength: 1 << 20, timeout: timeout)
        if let data, !data.isEmpty {
            buffer.append(data)
        } else if atEOF {
            throw MailError("Connection closed by server")
        }
    }

    /// Reads one CRLF terminated line (without the terminator).
    func readLine(timeout: TimeInterval = 20) async throws -> Data {
        while true {
            if let range = buffer.range(of: Data([13, 10])) {
                let line = Data(buffer[buffer.startIndex..<range.lowerBound])
                buffer = Data(buffer[range.upperBound...])
                return line
            }
            try await fill(timeout: timeout)
        }
    }

    func readBytes(_ count: Int, timeout: TimeInterval = 20) async throws -> Data {
        while buffer.count < count {
            try await fill(timeout: timeout)
        }
        let out = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return out
    }
}
