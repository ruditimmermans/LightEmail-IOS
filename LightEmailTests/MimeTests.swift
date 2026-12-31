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

    func testMimeBuilderWithInlinePhotoSignatureNoAttachments() {
        let sig = InlineImage(
            contentId: "sig1@lightemail",
            fileName: "signature.png",
            mimeType: "image/png",
            data: Data([1, 2, 3, 4]),
            displayWidth: 200
        )
        let raw = MimeBuilder.build(
            from: "rudi@example.com",
            fromName: "Rudi",
            to: ["alice@example.com"],
            cc: [],
            subject: "Photo Signature",
            body: "Hello <Alice> & Bob!\n\n-- \nRudi",
            attachments: [],
            inlineSignature: sig
        )
        let root = MimeParser.parse(raw)
        XCTAssertEqual(root.contentType, "multipart/alternative")

        let parsed = MimeExtractor.extract(from: raw)
        XCTAssertEqual(parsed.text, "Hello <Alice> & Bob!\n\n-- \nRudi")
        XCTAssertNotNil(parsed.html)
        XCTAssertTrue(parsed.html?.contains("Hello &lt;Alice&gt; &amp; Bob!") ?? false)
        XCTAssertTrue(parsed.html?.contains("data:image/png;base64,AQIDBA==") ?? false)
        XCTAssertTrue(parsed.html?.contains("width=\"200\"") ?? false)
        XCTAssertFalse(parsed.html?.contains("cid:sig1@lightemail") ?? true)
        XCTAssertTrue(parsed.attachments.isEmpty)
    }

    func testMimeBuilderWithInlinePhotoSignatureAndAttachments() {
        let sig = InlineImage(
            contentId: "sig2@lightemail",
            fileName: "signature.jpg",
            mimeType: "image/jpeg",
            data: Data([0xFF, 0xD8, 0xFF, 0xE0]),
            displayWidth: 160
        )
        let attachment = OutgoingAttachment(
            fileName: "report.pdf",
            mimeType: "application/pdf",
            data: Data("PDFDATA".utf8)
        )
        let raw = MimeBuilder.build(
            from: "rudi@example.com",
            fromName: "Rudi",
            to: ["alice@example.com"],
            cc: [],
            subject: "With Attachment",
            body: "See attached.",
            attachments: [attachment],
            inlineSignature: sig
        )
        let root = MimeParser.parse(raw)
        XCTAssertEqual(root.contentType, "multipart/mixed")

        let parsed = MimeExtractor.extract(from: raw)
        XCTAssertEqual(parsed.text, "See attached.")
        XCTAssertTrue(parsed.html?.contains("data:image/jpeg;base64,/9j/4A==") ?? false)
        XCTAssertEqual(parsed.attachments.count, 1)
        XCTAssertEqual(parsed.attachments.first?.fileName, "report.pdf")
        XCTAssertEqual(parsed.attachments.first?.mimeType, "application/pdf")
        if let partIndex = parsed.attachments.first?.partIndex {
            let extracted = MimeExtractor.attachmentData(in: raw, partIndex: partIndex)
            XCTAssertEqual(extracted?.0, Data("PDFDATA".utf8))
            XCTAssertEqual(extracted?.1, "application/pdf")
        }
    }

    func testMimeBuilderPlacesPhotoSignatureBeforeQuotedReply() throws {
        let sig = InlineImage(
            contentId: "sig3@lightemail",
            fileName: "signature.png",
            mimeType: "image/png",
            data: Data([5, 6, 7, 8]),
            displayWidth: 180
        )
        let marker = "\n\nOn Dec 28, Alice wrote:\n"
        let body = "Sounds good!\n\n-- \nRudi\(marker)> Hello"
        let raw = MimeBuilder.build(
            from: "rudi@example.com",
            fromName: "Rudi",
            to: ["alice@example.com"],
            cc: [],
            subject: "Re: Hello",
            body: body,
            attachments: [],
            inlineSignature: sig,
            quotedMarker: marker
        )
        let parsed = MimeExtractor.extract(from: raw)
        let html = try XCTUnwrap(parsed.html)
        let sigRange = try XCTUnwrap(html.range(of: "data:image/png;base64,BQYHCA=="))
        let nameRange = try XCTUnwrap(html.range(of: "Rudi"))
        let quoteRange = try XCTUnwrap(html.range(of: "On Dec 28, Alice wrote:"))
        XCTAssertLessThan(nameRange.upperBound, sigRange.lowerBound)
        XCTAssertLessThan(sigRange.upperBound, quoteRange.lowerBound)
    }

    func testMimeBuilderWithoutInlinePhotoSignatureRemainsPlainText() {
        let raw = MimeBuilder.build(
            from: "rudi@example.com",
            fromName: "Rudi",
            to: ["alice@example.com"],
            cc: [],
            subject: "Plain",
            body: "Just text",
            attachments: []
        )
        let root = MimeParser.parse(raw)
        XCTAssertEqual(root.contentType, "text/plain")
        let parsed = MimeExtractor.extract(from: raw)
        XCTAssertEqual(parsed.text, "Just text")
        XCTAssertNil(parsed.html)
        XCTAssertTrue(parsed.attachments.isEmpty)
    }

    func testQuotedSemicolonAndRfc2231Parameters() {
        let headerWithSemicolon = #"attachment; filename="report;2026.pdf"; size=12"#
        XCTAssertEqual(MimePart.parameter("filename", in: headerWithSemicolon), "report;2026.pdf")

        let rfc2231SplitUtf8 = #"attachment; filename="fallback.txt"; filename*0*=utf-8''%C3; filename*1*=%A4b.txt"#
        XCTAssertEqual(MimePart.parameter("filename", in: rfc2231SplitUtf8), "äb.txt")

        let rfc2231Single = #"attachment; filename="fallback.pdf"; filename*=UTF-8''R%C3%BCckmeldung.pdf"#
        XCTAssertEqual(MimePart.parameter("filename", in: rfc2231Single), "Rückmeldung.pdf")
    }

    func testMultipartPrefixOverlapMidlineAndTruncatedClosingBoundary() {
        let raw = [
            "Content-Type: multipart/mixed; boundary=\"abc\"",
            "",
            "--abc",
            "Content-Type: multipart/alternative; boundary=\"abcdef\"",
            "",
            "--abcdef",
            "Content-Type: text/plain",
            "",
            "Inline --abc text in middle of line",
            "--abcdef--",
            "--abc",
            "Content-Type: text/plain; filename=\"\"",
            "",
            "Second part without closing boundary"
        ].joined(separator: "\r\n")

        let parsed = MimeExtractor.extract(from: Data(raw.utf8))
        XCTAssertTrue(parsed.text.contains("Inline --abc text in middle of line"))
        XCTAssertTrue(parsed.text.contains("Second part without closing boundary"))
        XCTAssertTrue(parsed.attachments.isEmpty)
    }

    func testDeeplyNestedMimeDoesNotOverflowStack() {
        var data = Data("Content-Type: text/plain\r\n\r\nLeaf".utf8)
        for i in 0..<50 {
            let b = "b\(i)"
            let wrapped = "Content-Type: multipart/mixed; boundary=\"\(b)\"\r\n\r\n--\(b)\r\n"
            let tail = "\r\n--\(b)--\r\n"
            data = Data(wrapped.utf8) + data + Data(tail.utf8)
        }
        let part = MimeParser.parse(data)
        XCTAssertEqual(part.contentType, "multipart/mixed")
    }

    func testInlineCidReplacementAvoidsPrefixCollisionAndCaseMismatch() {
        let lines = [
            "Content-Type: multipart/related; boundary=\"rel\"",
            "",
            "--rel",
            "Content-Type: text/html",
            "",
            "<img src=\"CID:img1\"><img src=\"cid:img10\">",
            "--rel",
            "Content-Type: image/png",
            "Content-ID: <img1>",
            "Content-Transfer-Encoding: base64",
            "",
            "AQ==",
            "--rel",
            "Content-Type: image/png",
            "Content-ID: <img10>",
            "Content-Transfer-Encoding: base64",
            "",
            "Ag==",
            "--rel--"
        ]
        let parsed = MimeExtractor.extract(from: Data(lines.joined(separator: "\r\n").utf8))
        XCTAssertEqual(
            parsed.html,
            "<img src=\"data:image/png;base64,AQ==\"><img src=\"data:image/png;base64,Ag==\">"
        )
    }

    func testParseDateHandlesDoubleSpacesNamedZonesAndIso8601() {
        XCTAssertNotNil(MimeText.parseDate("Tue,  3 Nov 2026 10:00:00 +0100"))
        XCTAssertNotNil(MimeText.parseDate("Fri, 30 Oct 2026 15:10:57 GMT"))
        XCTAssertNotNil(MimeText.parseDate("2026-10-30T15:10:57Z"))
    }

    func testAddressesHandleEscapedQuotesAndHeaderSanitization() {
        let header = #""O\"Connor, Bob" <bob@example.com>, Alice <alice@example.com>"#
        let parsed = MimeText.parsedAddresses(in: header)
        XCTAssertEqual(parsed.map(\.email), ["bob@example.com", "alice@example.com"])

        let raw = MimeBuilder.build(
            from: "rudi@example.com\r\nBcc: evil@example.com",
            fromName: "Rudi\nAdmin",
            to: ["alice@example.com\r\nX-Injected: 1"],
            cc: [],
            subject: "Hello\r\nBcc: evil@example.com",
            body: "Body",
            attachments: [OutgoingAttachment(fileName: "doc\r\n.txt", mimeType: "text/plain", data: Data("hi".utf8))]
        )
        let headerSection = String(decoding: MimeParser.splitHeaders(raw).0, as: UTF8.self)
        let parsedHeaders = MimeParser.parseHeaders(MimeParser.splitHeaders(raw).0)
        XCTAssertNil(parsedHeaders["bcc"])
        XCTAssertNil(parsedHeaders["x-injected"])
        XCTAssertFalse(headerSection.contains("\r\nBcc:"))
        XCTAssertFalse(headerSection.contains("\nBcc:"))
        XCTAssertFalse(headerSection.contains("\r\nX-Injected:"))
    }
}
