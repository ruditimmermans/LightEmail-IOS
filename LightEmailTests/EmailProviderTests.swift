import XCTest

final class EmailProviderTests: XCTestCase {
    func testPresetsHaveUniqueIdsAndValidSettings() {
        let ids = EmailProvider.presets.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
        for provider in EmailProvider.presets {
            XCTAssertFalse(provider.name.isEmpty)
            XCTAssertFalse(provider.imapHost.isEmpty)
            XCTAssertFalse(provider.smtpHost.isEmpty)
            XCTAssertTrue((1...65535).contains(provider.imapPort))
            XCTAssertTrue((1...65535).contains(provider.smtpPort))
            XCTAssertFalse(provider.domains.isEmpty)
        }
    }

    func testRequestedProvidersHaveExpectedImapAndSmtpConfiguration() {
        let posteo = EmailProvider.presets.first { $0.id == "posteo" }
        XCTAssertEqual(posteo?.imapHost, "posteo.de")
        XCTAssertEqual(posteo?.imapPort, 993)
        XCTAssertEqual(posteo?.imapSecurity, .sslTls)
        XCTAssertEqual(posteo?.smtpHost, "posteo.de")
        XCTAssertEqual(posteo?.smtpPort, 587)
        XCTAssertEqual(posteo?.smtpSecurity, .startTls)

        let gmail = EmailProvider.presets.first { $0.id == "gmail" }
        XCTAssertEqual(gmail?.imapHost, "imap.gmail.com")
        XCTAssertEqual(gmail?.imapPort, 993)
        XCTAssertEqual(gmail?.imapSecurity, .sslTls)
        XCTAssertEqual(gmail?.smtpHost, "smtp.gmail.com")
        XCTAssertEqual(gmail?.smtpPort, 465)
        XCTAssertEqual(gmail?.smtpSecurity, .sslTls)

        let mailfence = EmailProvider.presets.first { $0.id == "mailfence" }
        XCTAssertEqual(mailfence?.imapHost, "imap.mailfence.com")
        XCTAssertEqual(mailfence?.imapPort, 993)
        XCTAssertEqual(mailfence?.imapSecurity, .sslTls)
        XCTAssertEqual(mailfence?.smtpHost, "smtp.mailfence.com")
        XCTAssertEqual(mailfence?.smtpPort, 465)
        XCTAssertEqual(mailfence?.smtpSecurity, .sslTls)

        let mailCh = EmailProvider.presets.first { $0.id == "mail_ch" }
        XCTAssertEqual(mailCh?.imapHost, "imap.mail.ch")
        XCTAssertEqual(mailCh?.imapPort, 993)
        XCTAssertEqual(mailCh?.imapSecurity, .sslTls)
        XCTAssertEqual(mailCh?.smtpHost, "smtp.mail.ch")
        XCTAssertEqual(mailCh?.smtpPort, 587)
        XCTAssertEqual(mailCh?.smtpSecurity, .startTls)
    }

    func testMatchingByEmailAddress() {
        XCTAssertEqual(EmailProvider.matching(email: "alice@posteo.de")?.id, "posteo")
        XCTAssertEqual(EmailProvider.matching(email: "  Alice@POSTEO.NL ")?.id, "posteo")
        XCTAssertEqual(EmailProvider.matching(email: "bob@gmail.com")?.id, "gmail")
        XCTAssertEqual(EmailProvider.matching(email: "bob@googlemail.com")?.id, "gmail")
        XCTAssertEqual(EmailProvider.matching(email: "carol@mailfence.com")?.id, "mailfence")
        XCTAssertEqual(EmailProvider.matching(email: "dave@mail.ch")?.id, "mail_ch")
        XCTAssertEqual(EmailProvider.matching(email: "eve@icloud.com")?.id, "icloud")
        XCTAssertEqual(EmailProvider.matching(email: "frank@gmx.de")?.id, "gmx_net")
        XCTAssertEqual(EmailProvider.matching(email: "grace@gmx.com")?.id, "gmx_com")

        XCTAssertNil(EmailProvider.matching(email: ""))
        XCTAssertNil(EmailProvider.matching(email: "@posteo.de"))
        XCTAssertNil(EmailProvider.matching(email: "user@example.com"))
    }

    func testMatchingByAccountAndManualOverrides() {
        let posteoAccount = Account(
            email: "alice@posteo.de",
            imapHost: "POSTEO.DE",
            imapPort: 993,
            imapSecurity: .sslTls,
            smtpHost: "posteo.de",
            smtpPort: 587,
            smtpSecurity: .startTls
        )
        XCTAssertEqual(EmailProvider.matching(account: posteoAccount)?.id, "posteo")

        var customSmtpAccount = posteoAccount
        customSmtpAccount.smtpPort = 465
        customSmtpAccount.smtpSecurity = .sslTls
        XCTAssertNil(EmailProvider.matching(account: customSmtpAccount))

        XCTAssertEqual(
            EmailProvider.matching(
                imapHost: "imap.mailfence.com",
                imapPort: "993",
                imapSecurity: .sslTls,
                smtpHost: "smtp.mailfence.com",
                smtpPort: "465",
                smtpSecurity: .sslTls
            )?.id,
            "mailfence"
        )
        XCTAssertNil(
            EmailProvider.matching(
                imapHost: "imap.mailfence.com",
                imapPort: "invalid",
                imapSecurity: .sslTls,
                smtpHost: "smtp.mailfence.com",
                smtpPort: "465",
                smtpSecurity: .sslTls
            )
        )
    }
}
