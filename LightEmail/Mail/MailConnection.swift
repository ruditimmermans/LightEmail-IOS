import Foundation

/// Raised when the remote mail server closes or drops the connection unexpectedly.
struct ConnectionDroppedError: LocalizedError, Equatable {
    let message: String
    init(_ message: String = "Connection closed by server") { self.message = message }
    var errorDescription: String? { message }
}

/// Minimal line/byte oriented TCP connection with TLS (implicit or STARTTLS).
final class MailConnection {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionStreamTask
    private var buffer = Data()
    private let ioTimeout: TimeInterval
    private let closeLock = NSLock()
    private var isClosed = false

    init(host: String, port: Int, implicitTLS: Bool, ioTimeout: TimeInterval = 20) {
        self.ioTimeout = ioTimeout
        task = session.streamTask(withHostName: host, port: port)
        if implicitTLS { task.startSecureConnection() }
        task.resume()
    }

    /// Upgrades the plain connection (after a STARTTLS exchange). The read buffer must be empty.
    func startTLS() {
        buffer.removeAll()
        scannedBytes = 0
        task.startSecureConnection()
    }

    deinit {
        close()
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

    static func isCancellation(_ error: Error) -> Bool {
        isCancellation(error, depth: 0)
    }

    private static func isCancellation(_ error: Error, depth: Int) -> Bool {
        guard depth < 4 else { return false }
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXError.ECANCELED.rawValue) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isCancellation(underlying, depth: depth + 1)
        }
        return false
    }

    static func isTimeout(_ error: Error) -> Bool {
        isTimeout(error, depth: 0)
    }

    private static func isTimeout(_ error: Error, depth: Int) -> Bool {
        guard depth < 4 else { return false }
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
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTimeout(underlying, depth: depth + 1)
        }
        return false
    }

    /// Returns true when the server explicitly rejected login credentials.
    static func isAuthenticationError(_ error: Error) -> Bool {
        guard let mailError = error as? MailError else { return false }
        let upper = mailError.message.uppercased()
        return upper.contains("[AUTHENTICATIONFAILED]")
            || upper.contains("[AUTHORIZATIONFAILED]")
            || upper.contains("[INVALIDCREDENTIALS]")
    }

    /// Returns true when the server closed, reset, or dropped the connection (or the read/write timed out).
    static func isConnectionDropped(_ error: Error) -> Bool {
        isConnectionDropped(error, depth: 0)
    }

    private static func isConnectionDropped(_ error: Error, depth: Int) -> Bool {
        guard depth < 4 else { return false }
        if isCancellation(error) { return false }
        if error is ConnectionDroppedError { return true }
        if let mailError = error as? MailError {
            let lower = mailError.message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "connection closed by server"
                || lower == "connection read returned no data"
                || lower == "* bye"
                || lower.hasPrefix("* bye ")
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .networkConnectionLost, .timedOut:
                return true
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut:
                return true
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(POSIXError.ECONNRESET.rawValue),
                 Int(POSIXError.EPIPE.rawValue),
                 Int(POSIXError.ECONNABORTED.rawValue),
                 Int(POSIXError.ENOTCONN.rawValue),
                 Int(POSIXError.ESHUTDOWN.rawValue),
                 Int(POSIXError.ENETRESET.rawValue),
                 Int(POSIXError.ETIMEDOUT.rawValue):
                return true
            default:
                break
            }
        }
        if nsError.domain == NSOSStatusErrorDomain
            || nsError.domain == "kCFErrorDomainCFNetwork"
            || nsError.domain == "kCFStreamErrorDomainSSL" {
            // errSSLClosedGraceful (-9805), errSSLClosedAbort (-9806), errSSLClosedNoNotify (-9816)
            if nsError.code == -9805 || nsError.code == -9806 || nsError.code == -9816 {
                return true
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isConnectionDropped(underlying, depth: depth + 1)
        }
        return false
    }

    /// Returns true for dropped connections as well as short-lived network reachability transitions
    /// (e.g. Wi-Fi <-> cellular handoff or brief DNS/connect hiccups).
    static func isTransientNetworkError(_ error: Error) -> Bool {
        isTransientNetworkError(error, depth: 0)
    }

    private static func isTransientNetworkError(_ error: Error, depth: Int) -> Bool {
        guard depth < 4 else { return false }
        if isCancellation(error) { return false }
        if isConnectionDropped(error) { return true }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .notConnectedToInternet, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return true
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                 NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
                 NSURLErrorCallIsActive, NSURLErrorDataNotAllowed:
                return true
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(POSIXError.ECONNREFUSED.rawValue),
                 Int(POSIXError.EHOSTDOWN.rawValue),
                 Int(POSIXError.EHOSTUNREACH.rawValue),
                 Int(POSIXError.ENETDOWN.rawValue),
                 Int(POSIXError.ENETUNREACH.rawValue):
                return true
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientNetworkError(underlying, depth: depth + 1)
        }
        return false
    }

    /// Retries an async operation with exponential backoff when a retryable connection error occurs.
    static func withRetry<T>(
        maxAttempts: Int = 3,
        baseDelay: TimeInterval = 0.75,
        shouldRetry: (Error) -> Bool = { isConnectionDropped($0) },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        _ operation: () async throws -> T
    ) async throws -> T {
        let attempts = max(1, maxAttempts)
        var delay = max(0, baseDelay)
        var lastError: Error?
        for attempt in 1...attempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                if Task.isCancelled || isCancellation(error) {
                    throw error
                }
                lastError = error
                guard attempt < attempts, shouldRetry(error) else {
                    throw error
                }
                let nanoseconds = UInt64(delay * 1_000_000_000)
                if nanoseconds > 0 {
                    try await sleep(nanoseconds)
                }
                delay *= 2
            }
        }
        throw lastError ?? ConnectionDroppedError()
    }

    /// Lowest upload speed (bytes/second) we budget for when sizing write timeouts for large payloads.
    private static let minimumWriteThroughput: Double = 32 * 1024
    /// Upper bound for a single protocol line (literals are read separately and are not limited by this).
    static let maxLineLength = 32 << 20

    func write(_ string: String, timeout: TimeInterval? = nil) async throws {
        try await write(Data(string.utf8), timeout: timeout)
    }

    /// Writes `data`; the timeout grows with the payload size so large attachments on slow
    /// connections are not cut off by the per-operation I/O timeout.
    func write(_ data: Data, timeout: TimeInterval? = nil) async throws {
        try Task.checkCancellation()
        try await task.write(data, timeout: Self.writeTimeout(for: data.count, base: timeout ?? ioTimeout))
    }

    static func writeTimeout(for byteCount: Int, base: TimeInterval) -> TimeInterval {
        max(base, Double(byteCount) / minimumWriteThroughput)
    }

    private func fill(timeout: TimeInterval) async throws {
        try Task.checkCancellation()
        let (data, atEOF) = try await task.readData(ofMinLength: 1, maxLength: 1 << 20, timeout: timeout)
        if let data, !data.isEmpty {
            buffer.append(data)
        } else if atEOF {
            throw ConnectionDroppedError("Connection closed by server")
        } else {
            throw ConnectionDroppedError("Connection read returned no data")
        }
    }

    /// Number of leading buffer bytes already searched for CRLF without success.
    private var scannedBytes = 0

    /// Reads one CRLF terminated line (without the terminator).
    func readLine(timeout: TimeInterval = 20) async throws -> Data {
        while true {
            try Task.checkCancellation()
            // Resume one byte early so a CR at the end of the previous chunk pairs with an LF in the next.
            let resumeAt = buffer.index(buffer.startIndex, offsetBy: max(0, min(scannedBytes - 1, buffer.count)))
            if let range = buffer.range(of: Data([13, 10]), in: resumeAt..<buffer.endIndex) {
                let line = Data(buffer[buffer.startIndex..<range.lowerBound])
                buffer = Data(buffer[range.upperBound...])
                scannedBytes = 0
                return line
            }
            scannedBytes = buffer.count
            if buffer.count > Self.maxLineLength {
                throw MailError("Server response line too long")
            }
            try await fill(timeout: timeout)
        }
    }

    func readBytes(_ count: Int, timeout: TimeInterval = 20) async throws -> Data {
        guard count >= 0 else {
            throw MailError("Invalid literal size")
        }
        while buffer.count < count {
            try Task.checkCancellation()
            try await fill(timeout: timeout)
        }
        let out = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        scannedBytes = 0
        return out
    }
}
