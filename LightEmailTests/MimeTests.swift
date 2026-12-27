import XCTest

final class MimeTests: XCTestCase {
    /// Same structure as a real Outlook mail: multipart/related > multipart/alternative (QP text and html) + inline cid image.
    private func sample() -> Data {
        let lines = [
            "From: A <a@example.com>",
            "Subject: =?us-ascii?Q?Hello?=",
            "Content-Type: multipart/related;",
            "\tboundary=\"_005_X_\";",
            "\ttype=\"multipart/alternative\"",
            "MIME-Version: 1.0",
            "",
            "--_005_X_",
            "Content-Type: multipart/alternative;",
            "\tboundary=\"_000_X_\"",
            "",
            "--_000_X_",
            "Content-Type: text/plain; charset=\"us-ascii\"",
            "Content-Transfer-Encoding: quoted-printable",
            "",
            "Hey Rudi,",
            "We are closed on=",
            " Monday.",
            "--_000_X_",
            "Content-Type: text/html; charset=\"us-ascii\"",
            "Content-Transfer-Encoding: quoted-printable",
            "",
            "<html><body><div style=3D\"color: rgb(0, 0, 0);\">Hey Rudi,</div><img src=3D\"cid:img1\"></body></html>",
            "--_000_X_--",
            "",
            "--_005_X_",
            "Content-Type: image/png; name=\"image.png\"",
            "Content-Disposition: inline; filename=\"image.png\"; size=4;",
            "\tcreation-date=\"Fri, 30 Oct 2026 15:10:57 GMT\"",
            "Content-ID: <img1>",
            "Content-Transfer-Encoding: base64",
            "",
            "AAECAw==",
            "--_005_X_--",
            ""
        ]
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    func testNestedRelatedAlternativeBody() {
        let parsed = MimeExtractor.extract(from: sample())
        XCTAssertTrue(parsed.text.contains("Hey Rudi,"))
        XCTAssertTrue(parsed.text.contains("We are closed on Monday."))
        XCTAssertNotNil(parsed.html)
        XCTAssertTrue(parsed.html?.contains("Hey Rudi,") ?? false)
        XCTAssertTrue(parsed.html?.contains("data:image/png;base64,AAECAw==") ?? false)
        XCTAssertTrue(parsed.attachments.isEmpty)
    }

    func testQuotedPrintableSoftBreakAndHex() {
        let decoded = MimeText.decodeQuotedPrintable(Data("a=3Db=\r\nc".utf8))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "a=bc")
    }

    func testParsedAddressesExtractsNamesEmailsAndDeduplicates() {
        let header = "\"Doe, John\" <john@example.com>, Jane Smith <jane@example.com>, plain@example.com, <noreply@example.com>, JOHN@example.com, Unknown"
        let parsed = MimeText.parsedAddresses(in: header)
        XCTAssertEqual(parsed, [
            ParsedEmailAddress(name: "Doe, John", email: "john@example.com"),
            ParsedEmailAddress(name: "Jane Smith", email: "jane@example.com"),
            ParsedEmailAddress(name: "", email: "plain@example.com"),
            ParsedEmailAddress(name: "", email: "noreply@example.com"),
        ])
    }

    func testMailtoDraftParsesRecipientsAndQueryFields() {
        let url = URL(string: "mailto:alice@example.com,bob@example.com?cc=carol@example.com&BCC=dave@example.com&Subject=Hello%20World&body=Line%201%0ALine%202&to=alice@example.com")!
        let draft = MailtoDraft(url: url)
        XCTAssertEqual(draft, MailtoDraft(
            to: "alice@example.com, bob@example.com",
            cc: "carol@example.com",
            bcc: "dave@example.com",
            subject: "Hello World",
            body: "Line 1\nLine 2"
        ))
        XCTAssertEqual(MailtoDraft(url: URL(string: "mailto:")!), MailtoDraft())
        XCTAssertNil(MailtoDraft(url: URL(string: "https://example.com")!))
    }
}
