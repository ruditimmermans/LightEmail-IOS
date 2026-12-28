import XCTest

final class WidgetTests: XCTestCase {
    func testWidgetDeepLinkRoundTripAndValidation() {
        XCTAssertEqual(WidgetDeepLink(url: WidgetDeepLink.inbox.url), .inbox)
        XCTAssertEqual(WidgetDeepLink(url: WidgetDeepLink.compose.url), .compose)
        XCTAssertEqual(WidgetDeepLink(url: WidgetDeepLink.email(uid: 42).url), .email(uid: 42))

        XCTAssertEqual(WidgetDeepLink(url: URL(string: "lightmail://")!), .inbox)
        XCTAssertEqual(WidgetDeepLink(url: URL(string: "LIGHTMAIL://COMPOSE")!), .compose)
        XCTAssertEqual(WidgetDeepLink(url: URL(string: "lightmail://email/invalid")!), .inbox)
        XCTAssertEqual(WidgetDeepLink(url: URL(string: "lightmail://email/0")!), .inbox)

        XCTAssertNil(WidgetDeepLink(url: URL(string: "mailto:test@example.com")!))
        XCTAssertNil(WidgetDeepLink(url: URL(string: "https://example.com")!))
        XCTAssertNil(WidgetDeepLink(url: URL(string: "lightmail://unknown")!))
    }

    func testWidgetSnapshotPrivacyStripsMessagesWhenPreviewsHidden() {
        let messages = [
            WidgetEmailSummary(
                uid: 10,
                folder: "INBOX",
                senderName: "Alice",
                subject: "Confidential",
                date: Date(timeIntervalSince1970: 1_700_000_000),
                isRead: false,
                hasAttachments: true
            )
        ]

        let hidden = WidgetSnapshot.make(
            isConfigured: true,
            accountEmail: "user@example.com",
            unreadCount: 3,
            totalCount: 12,
            messages: messages,
            useColorMode: true,
            blackMode: true,
            showPreviews: false
        )
        XCTAssertTrue(hidden.isConfigured)
        XCTAssertEqual(hidden.unreadCount, 3)
        XCTAssertEqual(hidden.totalCount, 12)
        XCTAssertTrue(hidden.messages.isEmpty)
        XCTAssertFalse(hidden.showPreviews)

        let unconfigured = WidgetSnapshot.make(
            isConfigured: false,
            accountEmail: "user@example.com",
            unreadCount: 3,
            totalCount: 12,
            messages: messages,
            useColorMode: false,
            blackMode: false,
            showPreviews: true
        )
        XCTAssertFalse(unconfigured.isConfigured)
        XCTAssertEqual(unconfigured.unreadCount, 0)
        XCTAssertTrue(unconfigured.messages.isEmpty)
    }

    func testWidgetSnapshotLimitsMessagesAndContentMatchesIgnoresUpdatedAt() {
        let messages = (1...12).map { i in
            WidgetEmailSummary(
                uid: i,
                folder: "INBOX",
                senderName: "Sender \(i)",
                subject: "Subject \(i)",
                date: Date(timeIntervalSince1970: Double(1_700_000_000 + i * 60)),
                isRead: i % 2 == 0,
                hasAttachments: false
            )
        }

        let first = WidgetSnapshot.make(
            isConfigured: true,
            accountEmail: "user@example.com",
            unreadCount: 6,
            totalCount: 12,
            messages: messages,
            useColorMode: true,
            blackMode: false,
            showPreviews: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let second = WidgetSnapshot.make(
            isConfigured: true,
            accountEmail: "user@example.com",
            unreadCount: 6,
            totalCount: 12,
            messages: messages,
            useColorMode: true,
            blackMode: false,
            showPreviews: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_005_000)
        )

        XCTAssertEqual(first.messages.count, WidgetSnapshot.maxMessages)
        XCTAssertTrue(first.contentMatches(second))

        var changed = second
        changed.unreadCount = 5
        XCTAssertFalse(first.contentMatches(changed))
    }

    func testWidgetStoreSaveLoadAndClear() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LightEmailWidgetTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshot = WidgetSnapshot.make(
            isConfigured: true,
            accountEmail: "rudi@example.com",
            unreadCount: 2,
            totalCount: 9,
            messages: [
                WidgetEmailSummary(
                    uid: 99,
                    folder: "INBOX",
                    senderName: "Bob",
                    subject: "Hello Widget",
                    date: Date(timeIntervalSince1970: 1_700_000_123),
                    isRead: false,
                    hasAttachments: true
                )
            ],
            useColorMode: true,
            blackMode: true,
            showPreviews: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500)
        )

        XCTAssertTrue(WidgetStore.save(snapshot, in: tempDir))
        let loaded = try XCTUnwrap(WidgetStore.load(from: tempDir))
        XCTAssertEqual(loaded, snapshot)

        WidgetStore.clear(in: tempDir)
        XCTAssertNil(WidgetStore.load(from: tempDir))
    }

    func testParseAppGroupsFromMobileProvisionData() {
        let mockCMSPrefix = Data([0x30, 0x82, 0x01, 0x02, 0x00, 0xFF])
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Entitlements</key>
            <dict>
                <key>com.apple.security.application-groups</key>
                <array>
                    <string>group.com.light.lightemail.ABC1234567</string>
                </array>
            </dict>
        </dict>
        </plist>
        """
        let mockCMSSuffix = Data([0x04, 0x10, 0xDE, 0xAD, 0xBE, 0xEF])
        var blob = Data()
        blob.append(mockCMSPrefix)
        blob.append(Data(plistXML.utf8))
        blob.append(mockCMSSuffix)

        XCTAssertEqual(
            WidgetStore.parseAppGroups(fromMobileProvisionData: blob),
            ["group.com.light.lightemail.ABC1234567"]
        )
        XCTAssertTrue(WidgetStore.parseAppGroups(fromMobileProvisionData: Data("not a provision".utf8)).isEmpty)
    }
}
