import XCTest

final class ImapIdleTests: XCTestCase {
    func testParseCapabilitiesFromUntaggedLine() {
        let caps = ImapClient.parseCapabilities(from: "* CAPABILITY IMAP4rev1 IDLE LITERAL+ MOVE  \r\n")
        XCTAssertTrue(caps.contains("IMAP4REV1"))
        XCTAssertTrue(caps.contains("IDLE"))
        XCTAssertTrue(caps.contains("MOVE"))
    }

    func testParseCapabilitiesFromGreetingAndLoginCode() {
        let greeting = "* OK [CAPABILITY IMAP4rev1 STARTTLS LOGINDISABLED] Dovecot ready."
        XCTAssertEqual(ImapClient.parseCapabilities(from: greeting), ["IMAP4REV1", "STARTTLS", "LOGINDISABLED"])
        XCTAssertTrue(ImapClient.parseCapabilities(from: greeting, allowBracketCode: false).isEmpty)

        let loginOk = "OK [CAPABILITY IMAP4rev1 IDLE CONDSTORE] Logged in"
        XCTAssertTrue(ImapClient.parseCapabilities(from: loginOk).contains("IDLE"))
    }

    func testIdleChangeLineDetection() {
        XCTAssertTrue(ImapClient.isIdleChangeLine("* 42 EXISTS"))
        XCTAssertTrue(ImapClient.isIdleChangeLine("* 42 exists   "))
        XCTAssertTrue(ImapClient.isIdleChangeLine("* 3 EXPUNGE"))
        XCTAssertTrue(ImapClient.isIdleChangeLine("* 1 RECENT"))
        XCTAssertTrue(ImapClient.isIdleChangeLine("* 5 FETCH (FLAGS (\\Seen))"))

        XCTAssertFalse(ImapClient.isIdleChangeLine("* OK Still here"))
        XCTAssertFalse(ImapClient.isIdleChangeLine("* BYE Server shutting down"))
        XCTAssertFalse(ImapClient.isIdleChangeLine("A1 OK Idle terminated"))
        XCTAssertFalse(ImapClient.isIdleChangeLine("+ idling"))
    }

    func testByeLineDetection() {
        XCTAssertTrue(ImapClient.isByeLine("* BYE Logging out"))
        XCTAssertTrue(ImapClient.isByeLine("* bye"))
        XCTAssertFalse(ImapClient.isByeLine("* OK Bye is just text"))
    }

    func testUidNextParsing() {
        XCTAssertEqual(ImapClient.uidNext(in: "* OK [UIDNEXT 1234] Predicted next UID"), 1234)
        XCTAssertEqual(ImapClient.uidNext(in: "* ok [uidnext 7]"), 7)
        XCTAssertNil(ImapClient.uidNext(in: "* OK [UIDVALIDITY 99]"))
        XCTAssertNil(ImapClient.uidNext(in: "* 5 EXISTS"))
    }

    func testUidValidityParsing() {
        XCTAssertEqual(ImapClient.uidValidity(in: "* OK [UIDVALIDITY 99] UIDs valid"), 99)
        XCTAssertEqual(ImapClient.uidValidity(in: "* ok [uidvalidity 1700001234]"), 1700001234)
        XCTAssertNil(ImapClient.uidValidity(in: "* OK [UIDNEXT 1234]"))
        XCTAssertNil(ImapClient.uidValidity(in: "* 5 EXISTS"))
    }

    func testMailboxStateEquality() {
        XCTAssertEqual(MailboxState(exists: 10, uidNext: 42), MailboxState(exists: 10, uidNext: 42))
        XCTAssertNotEqual(MailboxState(exists: 10, uidNext: 42), MailboxState(exists: 10, uidNext: 43))
        XCTAssertNotEqual(MailboxState(exists: 10, uidNext: 42), MailboxState(exists: 11, uidNext: 42))
    }

    func testMailConnectionTimeoutDetection() {
        XCTAssertTrue(MailConnection.isTimeout(URLError(.timedOut)))
        XCTAssertTrue(MailConnection.isTimeout(NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.ETIMEDOUT.rawValue))))
        XCTAssertFalse(MailConnection.isTimeout(URLError(.networkConnectionLost)))
        XCTAssertFalse(MailConnection.isTimeout(MailError("Connection closed by server")))
    }

    func testParseListedFoldersHandlesSubfoldersLiteralsEscapesAndDeduplication() {
        let responses: [ImapResponse] = [
            ImapResponse(segments: ["* LIST (\\HasNoChildren) \"/\" INBOX"]),
            ImapResponse(segments: ["* LIST (\\Noselect \\HasChildren) \"/\" \"[Gmail]\""]),
            ImapResponse(segments: ["* LIST (\\HasNoChildren \\Sent) \"/\" \"[Gmail]/Sent Mail\""]),
            ImapResponse(segments: ["* LIST (\\HasNoChildren) \"\\\\\" \"Work\\\\Invoices\""]),
            ImapResponse(segments: ["* LIST (\\HasNoChildren) \"\\\"\" \"Quoted\\\"Name\""]),
            ImapResponse(segments: ["* LIST () NIL \"INBOX.New Folder\""]),
            ImapResponse(segments: ["* LIST (\\HasNoChildren) \"/\" ", ""], literals: [Data("Rechnungen 2026".utf8)]),
            ImapResponse(segments: ["* LIST (\\Marked) \"/\" INBOX"]),
            ImapResponse(segments: ["* LIST (\\NonExistent) \"/\" Ghost"])
        ]

        let folders = ImapClient.parseListedFolders(from: responses)
        XCTAssertEqual(folders, [
            ImapClient.ListedFolder(name: "INBOX", attributes: ["\\hasnochildren", "\\marked"]),
            ImapClient.ListedFolder(name: "[Gmail]/Sent Mail", attributes: ["\\hasnochildren", "\\sent"]),
            ImapClient.ListedFolder(name: "Work\\Invoices", attributes: ["\\hasnochildren"]),
            ImapClient.ListedFolder(name: "Quoted\"Name", attributes: ["\\hasnochildren"]),
            ImapClient.ListedFolder(name: "INBOX.New Folder", attributes: []),
            ImapClient.ListedFolder(name: "Rechnungen 2026", attributes: ["\\hasnochildren"]),
        ])
    }

    func testParseStatusReadsCountsInsideParentheses() {
        let responses = [
            ImapResponse(segments: ["* STATUS \"Messages 2026\" (MESSAGES 42 UNSEEN 5)"])
        ]
        let status = ImapClient.parseStatus(from: responses)
        XCTAssertEqual(status.messages, 42)
        XCTAssertEqual(status.unseen, 5)
    }
}
