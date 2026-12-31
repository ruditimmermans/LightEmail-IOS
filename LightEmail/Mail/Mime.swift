import Foundation

// MARK: - Header / text helpers

enum MimeText {
    static func encoding(forCharset charset: String?) -> String.Encoding {
        guard let charset, !charset.isEmpty else { return .utf8 }
        let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if cf == kCFStringEncodingInvalidId { return .utf8 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    static func decode(_ data: Data, charset: String?) -> String {
        if let s = String(data: data, encoding: encoding(forCharset: charset)) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    static func decodeQuotedPrintable(_ data: Data, underscoreIsSpace: Bool = false) -> Data {
        var out = Data()
        let bytes = [UInt8](data)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 61 { // "="
                if i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
                // soft line break
                if i + 1 < bytes.count, bytes[i + 1] == 13 {
                    i += (i + 2 < bytes.count && bytes[i + 2] == 10) ? 3 : 2
                    continue
                }
                if i + 1 < bytes.count, bytes[i + 1] == 10 { i += 2; continue }
                if i + 1 >= bytes.count { i += 1; continue }
            }
            out.append(underscoreIsSpace && b == 95 ? 32 : b)
            i += 1
        }
        return out
    }

    /// Decodes RFC 2047 encoded words ("=?utf-8?B?...?=").
    static func decodeHeader(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = #"=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let ns = value as NSString
        var result = ""
        var last = 0
        var previousWasEncoded = false
        for match in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            let gap = ns.substring(with: NSRange(location: last, length: match.range.location - last))
            if !(previousWasEncoded && gap.trimmingCharacters(in: .whitespaces).isEmpty) {
                result += gap
            }
            let charset = ns.substring(with: match.range(at: 1))
            let enc = ns.substring(with: match.range(at: 2)).lowercased()
            let payload = ns.substring(with: match.range(at: 3))
            var bytes: Data?
            if enc == "b" {
                bytes = Data(base64Encoded: payload + String(repeating: "=", count: (4 - payload.count % 4) % 4))
            } else {
                bytes = decodeQuotedPrintable(Data(payload.utf8), underscoreIsSpace: true)
            }
            result += bytes.map { decode($0, charset: charset) } ?? ns.substring(with: match.range)
            last = match.range.location + match.range.length
            previousWasEncoded = true
        }
        result += ns.substring(from: last)
        return result
    }

    /// Strips CR/LF/NUL characters before embedding text in MIME headers.
    static func sanitizeHeader(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\0", with: "")
    }

    static func encodeHeader(_ value: String) -> String {
        let clean = sanitizeHeader(value)
        if clean.unicodeScalars.allSatisfy({ $0.isASCII }) { return clean }
        return "=?UTF-8?B?" + Data(clean.utf8).base64EncodedString() + "?="
    }

    static let dateFormats = [
        "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z",
        "d MMM yyyy HH:mm Z", "EEE, d MMM yy HH:mm:ss Z", "d MMM yy HH:mm:ss Z",
        "EEE d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yyyy HH:mm:ss z", "d MMM yyyy HH:mm:ss z", "EEE, d MMM yyyy HH:mm z",
    ]

    static func parseDate(_ raw: String?) -> Date? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if let paren = s.firstIndex(of: "(") { s = String(s[..<paren]).trimmingCharacters(in: .whitespaces) }
        let normalized = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in dateFormats {
            f.dateFormat = format
            if let d = f.date(from: normalized) { return d }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: normalized) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: normalized)
    }

    static func rfc2822Date(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return f.string(from: date)
    }

    private static func splitAddressTokens(_ field: String) -> [String] {
        var result: [String] = []
        var depth = 0
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in field {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                current.append(ch)
                continue
            }
            if ch == "\"" { inQuotes.toggle() }
            if ch == "<" && !inQuotes { depth += 1 }
            if ch == ">" && !inQuotes { depth = max(0, depth - 1) }
            if (ch == "," || ch == ";") && depth == 0 && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    /// Splits "Name <a@b.c>, Other <d@e.f>" into plain addresses.
    static func addresses(in field: String) -> [String] {
        splitAddressTokens(field).compactMap { part in
            let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if let lt = p.lastIndex(of: "<"), let gt = p.lastIndex(of: ">"), lt < gt {
                let addr = String(p[p.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
                return addr.contains("@") ? addr : nil
            }
            return p.contains("@") ? p : nil
        }
    }

    /// Splits "Name <a@b.c>, \"Other, Name\" <d@e.f>" into deduplicated name/email pairs.
    static func parsedAddresses(in field: String) -> [ParsedEmailAddress] {
        let quoteTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))
        var seen = Set<String>()
        var result: [ParsedEmailAddress] = []
        for part in splitAddressTokens(field) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let name: String
            let email: String
            if let lt = trimmed.lastIndex(of: "<"), let gt = trimmed.lastIndex(of: ">"), lt < gt {
                email = String(trimmed[trimmed.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
                name = String(trimmed[..<lt]).trimmingCharacters(in: quoteTrim)
            } else if trimmed.contains("@") {
                email = trimmed
                name = ""
            } else {
                continue
            }
            guard !email.isEmpty, email.contains("@") else { continue }
            let key = email.lowercased()
            if seen.insert(key).inserted {
                result.append(ParsedEmailAddress(name: name, email: email))
            }
        }
        return result
    }

    /// Returns the bare address from "Name <a@b.c>".
    static func bareAddress(_ field: String) -> String {
        addresses(in: field).first ?? field
    }

    static func displayName(_ field: String) -> String {
        if let first = parsedAddresses(in: field).first {
            return first.name.isEmpty ? first.email : first.name
        }
        var name = field
        if let lt = field.lastIndex(of: "<") {
            name = String(field[..<lt]).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        }
        return name.isEmpty ? bareAddress(field) : name
    }
}

struct ParsedEmailAddress: Hashable, Identifiable {
    var name: String
    var email: String
    var id: String { email.lowercased() }

    var displayLabel: String {
        name.isEmpty || name.caseInsensitiveCompare(email) == .orderedSame
            ? email
            : "\(name) <\(email)>"
    }
}

// MARK: - Parsed message

struct MimePart {
    var headers: [String: String] = [:]
    var body = Data()
    var children: [MimePart] = []

    var contentType: String {
        (headers["content-type"] ?? "text/plain").split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain"
    }

    func parameter(_ name: String, in header: String) -> String? {
        guard let value = headers[header] else { return nil }
        return MimePart.parameter(name, in: value)
    }

    static func parameter(_ name: String, in value: String) -> String? {
        let target = name.lowercased()
        let segments = splitSemicolonsOutsideQuotes(value).dropFirst()
        var plainValue: String?
        var extendedValue: String?
        var continuations: [(index: Int, encoded: Bool, value: String)] = []

        for seg in segments {
            let pair = seg.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            let rawVal = pair[1]
            let unquoted = unquoteParameterValue(rawVal)

            if key == target {
                if plainValue == nil { plainValue = unquoted }
            } else if key == target + "*" {
                if extendedValue == nil {
                    extendedValue = decodeRfc2231Single(unquoted)
                }
            } else if key.hasPrefix(target + "*") {
                var suffix = String(key.dropFirst(target.count + 1))
                let isEncoded = suffix.hasSuffix("*")
                if isEncoded { suffix.removeLast() }
                if let idx = Int(suffix) {
                    continuations.append((idx, isEncoded, unquoted))
                }
            }
        }

        if let extendedValue { return extendedValue }
        if !continuations.isEmpty {
            continuations.sort { $0.index < $1.index }
            var charset: String?
            var combined = Data()
            for (offset, item) in continuations.enumerated() {
                var chunk = item.value
                if offset == 0 && item.encoded {
                    let parts = chunk.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 {
                        charset = String(parts[0])
                        chunk = String(parts[2])
                    }
                }
                if item.encoded {
                    combined.append(percentDecodedBytes(chunk))
                } else {
                    combined.append(Data(chunk.utf8))
                }
            }
            let decoded = MimeText.decode(combined, charset: charset)
            if !decoded.isEmpty { return decoded }
        }
        return plainValue
    }

    private static func splitSemicolonsOutsideQuotes(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in value {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                current.append(ch)
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == ";" && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func unquoteParameterValue(_ s: String) -> String {
        guard s.count >= 2, s.first == "\"", s.last == "\"" else { return s }
        let inner = s.dropFirst().dropLast()
        var out = ""
        out.reserveCapacity(inner.count)
        var escaped = false
        for ch in inner {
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

    private static func decodeRfc2231Single(_ value: String) -> String {
        let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return value.removingPercentEncoding ?? value
        }
        let charset = String(parts[0])
        let payload = String(parts[2])
        return MimeText.decode(percentDecodedBytes(payload), charset: charset)
    }

    private static func percentDecodedBytes(_ s: String) -> Data {
        var out = Data()
        let bytes = Array(s.utf8)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        while i < bytes.count {
            if bytes[i] == 37, i + 2 < bytes.count,
               let hi = hex(bytes[i + 1]), let lo = hex(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    var decodedBody: Data {
        switch (headers["content-transfer-encoding"] ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            let cleaned = String(decoding: body, as: UTF8.self).filter { !$0.isWhitespace }
            return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) ?? Data()
        case "quoted-printable":
            return MimeText.decodeQuotedPrintable(body)
        default:
            return body
        }
    }

    var decodedText: String {
        MimeText.decode(decodedBody, charset: parameter("charset", in: "content-type"))
    }

    var fileName: String? {
        guard let raw = parameter("filename", in: "content-disposition") ?? parameter("name", in: "content-type") else {
            return nil
        }
        let decoded = MimeText.decodeHeader(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    var isAttachmentDisposition: Bool {
        (headers["content-disposition"] ?? "").lowercased().hasPrefix("attachment")
    }
}

enum MimeParser {
    private static let maxNestingDepth = 32

    static func parse(_ data: Data) -> MimePart {
        parse(data, depth: 0)
    }

    private static func parse(_ data: Data, depth: Int) -> MimePart {
        let (headerData, body) = splitHeaders(data)
        var part = MimePart()
        part.headers = parseHeaders(headerData)
        part.body = body
        guard depth < maxNestingDepth else { return part }
        if part.contentType.hasPrefix("multipart/"),
           let boundary = part.parameter("boundary", in: "content-type"),
           !boundary.isEmpty {
            part.children = splitMultipart(body, boundary: boundary).map { parse($0, depth: depth + 1) }
        } else if part.contentType == "message/rfc822" {
            part.children = [parse(part.decodedBody, depth: depth + 1)]
        }
        return part
    }

    static func splitHeaders(_ data: Data) -> (Data, Data) {
        for sep in [Data("\r\n\r\n".utf8), Data("\n\n".utf8)] {
            if let r = data.range(of: sep) {
                return (Data(data[data.startIndex..<r.lowerBound]), Data(data[r.upperBound...]))
            }
        }
        return (data, Data())
    }

    static func parseHeaders(_ data: Data) -> [String: String] {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var headers: [String: String] = [:]
        var currentKey: String?
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.first == " " || line.first == "\t" {
                if let key = currentKey { headers[key, default: ""] += " " + line.trimmingCharacters(in: .whitespaces) }
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].lowercased()
                currentKey = key
                if headers[key] == nil {
                    headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return headers
    }

    static func splitMultipart(_ rawBody: Data, boundary: String) -> [Data] {
        guard !boundary.isEmpty else { return [] }
        let body = rawBody.startIndex == 0 ? rawBody : Data(rawBody)
        let delimiter = Data("--\(boundary)".utf8)
        var parts: [Data] = []
        var searchStart = body.startIndex
        var partStart: Data.Index?
        var sawClosing = false
        while searchStart < body.endIndex,
              let r = body.range(of: delimiter, in: searchStart..<body.endIndex) {
            let atLineStart = r.lowerBound == body.startIndex
                || body[r.lowerBound - 1] == 10
                || body[r.lowerBound - 1] == 13
            guard atLineStart else {
                searchStart = r.upperBound
                continue
            }
            var after = r.upperBound
            var isClosing = false
            if after + 1 < body.endIndex, body[after] == 45, body[after + 1] == 45 {
                isClosing = true
                after += 2
            }
            var lineCheck = after
            while lineCheck < body.endIndex, body[lineCheck] == 32 || body[lineCheck] == 9 {
                lineCheck += 1
            }
            let validLineEnd = lineCheck == body.endIndex
                || body[lineCheck] == 10
                || body[lineCheck] == 13
            guard validLineEnd else {
                searchStart = r.upperBound
                continue
            }
            if let start = partStart {
                var end = r.lowerBound
                // drop the line break preceding the delimiter
                if end > start, body[end - 1] == 10 { end -= 1 }
                if end > start, body[end - 1] == 13 { end -= 1 }
                parts.append(Data(body[start..<end]))
            }
            if isClosing {
                sawClosing = true
                break
            }
            if lineCheck < body.endIndex, body[lineCheck] == 13 { lineCheck += 1 }
            if lineCheck < body.endIndex, body[lineCheck] == 10 { lineCheck += 1 }
            partStart = lineCheck
            searchStart = lineCheck
        }
        if !sawClosing, let start = partStart, start < body.endIndex {
            parts.append(Data(body[start..<body.endIndex]))
        }
        return parts
    }
}

// MARK: - Content extraction

struct ParsedContent {
    var text = ""
    var html: String?
    var attachments: [AttachmentInfo] = []
}

enum MimeExtractor {
    /// Walks the tree depth-first; attachment part indexes are leaf counters starting at 1.
    static func extract(from data: Data) -> ParsedContent {
        let root = MimeParser.parse(data)
        var content = ParsedContent()
        var counter = 0
        var inlineImages: [String: String] = [:]
        walk(root, &content, &counter, &inlineImages)
        if var html = content.html, !inlineImages.isEmpty {
            // Replace longest Content-IDs first so `cid:img1` does not corrupt `cid:img10`.
            for (cid, uri) in inlineImages.sorted(by: { $0.key.count > $1.key.count }) {
                html = html.replacingOccurrences(of: "cid:\(cid)", with: uri, options: .caseInsensitive)
            }
            content.html = html
        }
        if content.text.isEmpty, let html = content.html { content.text = stripHtml(html) }
        return content
    }

    static func attachmentData(in data: Data, partIndex: String) -> (Data, String)? {
        let root = MimeParser.parse(data)
        var counter = 0
        var found: (Data, String)?
        func visit(_ part: MimePart) {
            if found != nil { return }
            if part.children.isEmpty || part.contentType == "message/rfc822" {
                counter += 1
                if String(counter) == partIndex { found = (part.decodedBody, part.contentType) }
                return
            }
            part.children.forEach(visit)
        }
        visit(root)
        return found
    }

    private static func walk(_ part: MimePart, _ content: inout ParsedContent, _ counter: inout Int,
                             _ inline: inout [String: String]) {
        if part.contentType == "message/rfc822" {
            counter += 1
            content.attachments.append(AttachmentInfo(partIndex: String(counter), fileName: part.fileName ?? "message.eml",
                                                      mimeType: "message/rfc822", size: part.body.count))
            return
        }
        if !part.children.isEmpty {
            for child in part.children { walk(child, &content, &counter, &inline) }
            return
        }
        counter += 1
        let type = part.contentType
        let name = part.fileName
        let isText = type == "text/plain" || type == "text/html"
        if isText && !part.isAttachmentDisposition && name == nil {
            if type == "text/html" {
                content.html = (content.html ?? "") + part.decodedText
            } else {
                content.text += part.decodedText
            }
            return
        }
        if let cid = part.headers["content-id"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")),
           !cid.isEmpty,
           type.hasPrefix("image/"), !part.isAttachmentDisposition {
            inline[cid] = "data:\(type);base64,\(part.decodedBody.base64EncodedString())"
            return
        }
        var fileName = name ?? "attachment-\(counter)"
        if name == nil, type == "text/calendar" { fileName = "invite.ics" }
        content.attachments.append(AttachmentInfo(partIndex: String(counter), fileName: fileName,
                                                  mimeType: type, size: part.decodedBody.count))
    }

    static func stripHtml(_ html: String) -> String {
        var s = html
        for pattern in ["<style[^>]*>.*?</style>", "<script[^>]*>.*?</script>"] {
            s = s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>|</tr>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            s = s.replacingOccurrences(of: k, with: v)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Building outgoing messages

enum MimeBuilder {
    private static func cleanAddress(_ raw: String) -> String {
        MimeText.sanitizeHeader(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func safeParamValue(_ raw: String) -> String {
        MimeText.encodeHeader(raw)
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
    }

    private static func attachmentSection(_ a: OutgoingAttachment, boundary: String, b64: (Data) -> String) -> Data {
        let name = safeParamValue(a.fileName)
        let mime = MimeText.sanitizeHeader(a.mimeType)
        var section = "\r\n--\(boundary)\r\n"
        section += "Content-Type: \(mime); name=\"\(name)\"\r\n"
        section += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
        section += "Content-Transfer-Encoding: base64\r\n\r\n" + b64(a.data)
        return Data(section.utf8)
    }

    static func build(from: String, fromName: String, to: [String], cc: [String], subject: String,
                      body: String, attachments: [OutgoingAttachment],
                      inlineSignature: InlineImage? = nil,
                      quotedMarker: String? = nil) -> Data {
        let cleanFrom = cleanAddress(from)
        let cleanTo = to.map(cleanAddress).filter { !$0.isEmpty }
        let cleanCc = cc.map(cleanAddress).filter { !$0.isEmpty }
        let cleanFromName = MimeText.sanitizeHeader(fromName).trimmingCharacters(in: .whitespacesAndNewlines)
        let fromHeader = cleanFromName.isEmpty ? "<\(cleanFrom)>" : "\(MimeText.encodeHeader(cleanFromName)) <\(cleanFrom)>"
        let domain = cleanFrom.split(separator: "@").last.map(String.init) ?? "localhost"
        var head = "From: \(fromHeader)\r\n"
        head += "To: \(cleanTo.joined(separator: ", "))\r\n"
        if !cleanCc.isEmpty { head += "Cc: \(cleanCc.joined(separator: ", "))\r\n" }
        head += "Subject: \(MimeText.encodeHeader(subject))\r\n"
        head += "Date: \(MimeText.rfc2822Date())\r\n"
        head += "Message-ID: <\(UUID().uuidString)@\(domain)>\r\n"
        head += "MIME-Version: 1.0\r\n"

        func b64(_ data: Data) -> String {
            data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]) + "\r\n"
        }
        let bodyPart = "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" + b64(Data(body.utf8))

        var out = Data()
        if let sig = inlineSignature {
            let altBoundary = "LightEmail-Alt-\(UUID().uuidString)"
            let relBoundary = "LightEmail-Rel-\(UUID().uuidString)"
            let html = buildHtmlBody(plainBody: body, inlineSignature: sig, quotedMarker: quotedMarker)
            let htmlPart = "Content-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" + b64(Data(html.utf8))

            let sigName = safeParamValue(sig.fileName)
            let sigMime = MimeText.sanitizeHeader(sig.mimeType)
            let sigCid = MimeText.sanitizeHeader(sig.contentId)
            var inlinePart = "Content-Type: \(sigMime); name=\"\(sigName)\"\r\n"
            inlinePart += "Content-Disposition: inline; filename=\"\(sigName)\"\r\n"
            inlinePart += "Content-ID: <\(sigCid)>\r\n"
            inlinePart += "Content-Transfer-Encoding: base64\r\n\r\n" + b64(sig.data)

            var relatedPart = "Content-Type: multipart/related; type=\"text/html\"; boundary=\"\(relBoundary)\"\r\n\r\n"
            relatedPart += "--\(relBoundary)\r\n\(htmlPart)\r\n"
            relatedPart += "--\(relBoundary)\r\n\(inlinePart)\r\n"
            relatedPart += "--\(relBoundary)--\r\n"

            var altBody = "--\(altBoundary)\r\n\(bodyPart)\r\n"
            altBody += "--\(altBoundary)\r\n\(relatedPart)\r\n"
            altBody += "--\(altBoundary)--\r\n"

            if attachments.isEmpty {
                head += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
                out.append(Data(head.utf8))
                out.append(Data(altBody.utf8))
                return out
            }

            let mixBoundary = "LightEmail-\(UUID().uuidString)"
            head += "Content-Type: multipart/mixed; boundary=\"\(mixBoundary)\"\r\n\r\n"
            out.append(Data(head.utf8))
            out.append(Data("--\(mixBoundary)\r\nContent-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n\(altBody)".utf8))
            for a in attachments {
                out.append(attachmentSection(a, boundary: mixBoundary, b64: b64))
            }
            out.append(Data("\r\n--\(mixBoundary)--\r\n".utf8))
            return out
        }

        if attachments.isEmpty {
            out.append(Data((head + bodyPart).utf8))
            return out
        }
        let boundary = "LightEmail-\(UUID().uuidString)"
        head += "Content-Type: multipart/mixed; boundary=\"\(boundary)\"\r\n\r\n"
        out.append(Data(head.utf8))
        out.append(Data("--\(boundary)\r\n\(bodyPart)".utf8))
        for a in attachments {
            out.append(attachmentSection(a, boundary: boundary, b64: b64))
        }
        out.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return out
    }

    static func escapeHtml(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func plainTextToHtml(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return escapeHtml(normalized).replacingOccurrences(of: "\n", with: "<br>\n")
    }

    static func buildHtmlBody(plainBody: String, inlineSignature: InlineImage, quotedMarker: String? = nil) -> String {
        let alt = escapeHtml(inlineSignature.altText)
        let widthAttr: String
        let widthStyle: String
        if let w = inlineSignature.displayWidth, w > 0 {
            widthAttr = " width=\"\(w)\""
            widthStyle = "width:\(w)px;max-width:100%;height:auto;display:block;"
        } else {
            widthAttr = ""
            widthStyle = "max-width:100%;height:auto;display:block;"
        }
        let imgBlock = "<div style=\"margin-top:12px;\"><img src=\"cid:\(inlineSignature.contentId)\" alt=\"\(alt)\"\(widthAttr) style=\"\(widthStyle)\"></div>"

        let bodyHtml: String
        if let marker = quotedMarker, !marker.isEmpty, let range = plainBody.range(of: marker) {
            let before = String(plainBody[..<range.lowerBound])
            let after = String(plainBody[range.lowerBound...])
            let trimmedAfter = after.hasPrefix("\n") ? String(after.dropFirst()) : after
            bodyHtml = plainTextToHtml(before) + imgBlock + plainTextToHtml(trimmedAfter)
        } else {
            bodyHtml = plainTextToHtml(plainBody) + imgBlock
        }

        return "<!DOCTYPE html><html><head><meta charset=\"UTF-8\"></head><body style=\"font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:15px;line-height:1.4;\">\(bodyHtml)</body></html>"
    }
}
