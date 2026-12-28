import WidgetKit
import SwiftUI

struct InboxEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let isPlaceholder: Bool

    static func preview(date: Date = Date(), isPlaceholder: Bool = false) -> InboxEntry {
        let sampleMessages = [
            WidgetEmailSummary(
                uid: 103,
                folder: "INBOX",
                senderName: "Alex Rivera",
                subject: String(localized: "Weekend hiking plan"),
                date: date.addingTimeInterval(-12 * 60),
                isRead: false,
                hasAttachments: false
            ),
            WidgetEmailSummary(
                uid: 102,
                folder: "INBOX",
                senderName: "Posteo Support",
                subject: String(localized: "Your monthly account summary"),
                date: date.addingTimeInterval(-95 * 60),
                isRead: false,
                hasAttachments: true
            ),
            WidgetEmailSummary(
                uid: 101,
                folder: "INBOX",
                senderName: "Samira Novak",
                subject: String(localized: "Notes from today's meeting"),
                date: date.addingTimeInterval(-4 * 3600),
                isRead: true,
                hasAttachments: false
            ),
            WidgetEmailSummary(
                uid: 100,
                folder: "INBOX",
                senderName: "Library Notice",
                subject: String(localized: "Book reservation ready for pickup"),
                date: date.addingTimeInterval(-26 * 3600),
                isRead: true,
                hasAttachments: false
            ),
        ]
        return InboxEntry(
            date: date,
            snapshot: WidgetSnapshot(
                isConfigured: true,
                accountEmail: "you@example.com",
                unreadCount: 2,
                totalCount: 14,
                messages: sampleMessages,
                updatedAt: date,
                useColorMode: true,
                blackMode: false,
                showPreviews: true
            ),
            isPlaceholder: isPlaceholder
        )
    }
}

struct InboxTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> InboxEntry {
        .preview(isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (InboxEntry) -> Void) {
        if let stored = WidgetStore.load(), stored.isConfigured || !context.isPreview {
            completion(InboxEntry(date: Date(), snapshot: stored, isPlaceholder: false))
        } else if context.isPreview {
            completion(.preview())
        } else {
            completion(InboxEntry(date: Date(), snapshot: .empty(), isPlaceholder: false))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<InboxEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetStore.load() ?? .empty(updatedAt: now)
        let entry = InboxEntry(date: now, snapshot: snapshot, isPlaceholder: false)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 30, to: now)
            ?? now.addingTimeInterval(30 * 60)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

@main
struct LightMailWidgetBundle: WidgetBundle {
    var body: some Widget {
        LightMailInboxWidget()
    }
}

struct LightMailInboxWidget: Widget {
    let kind: String = WidgetStore.widgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: InboxTimelineProvider()) { entry in
            LightMailWidgetView(entry: entry)
        }
        .configurationDisplayName("Light Mail")
        .description("View your unread count and recent inbox emails.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
    }
}

private struct LightMailWidgetView: View {
    private static let postGreen = Color(red: 0x75 / 255, green: 0xB1 / 255, blue: 0x28 / 255)

    let entry: InboxEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    private var snapshot: WidgetSnapshot { entry.snapshot }
    private var accentColor: Color { snapshot.useColorMode ? Self.postGreen : .primary }
    private var badgeForeground: Color {
        snapshot.useColorMode ? .white : (colorScheme == .dark ? .black : .white)
    }

    var body: some View {
        content
            .containerBackground(for: .widget) {
                switch family {
                case .accessoryCircular, .accessoryRectangular, .accessoryInline:
                    Color.clear
                default:
                    if snapshot.blackMode && colorScheme == .dark {
                        Color.black
                    } else {
                        Rectangle().fill(.background)
                    }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .systemSmall:
            smallView
                .widgetURL(WidgetDeepLink.inbox.url)
        case .systemMedium:
            listView(maxRows: 3, showAccountEmail: false, showFooter: false)
                .widgetURL(WidgetDeepLink.inbox.url)
        case .systemLarge, .systemExtraLarge:
            listView(maxRows: 6, showAccountEmail: true, showFooter: true)
                .widgetURL(WidgetDeepLink.inbox.url)
        case .accessoryCircular:
            accessoryCircularView
                .widgetURL(WidgetDeepLink.inbox.url)
        case .accessoryRectangular:
            accessoryRectangularView
                .widgetURL(WidgetDeepLink.inbox.url)
        case .accessoryInline:
            accessoryInlineView
                .widgetURL(WidgetDeepLink.inbox.url)
        @unknown default:
            smallView
                .widgetURL(WidgetDeepLink.inbox.url)
        }
    }

    // MARK: - Home Screen: Small

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: snapshot.unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                Text("Inbox")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if snapshot.isConfigured && snapshot.unreadCount > 0 {
                    unreadBadge(snapshot.unreadCount)
                }
            }

            if !snapshot.isConfigured {
                Spacer(minLength: 0)
                unconfiguredState(compact: true)
                Spacer(minLength: 0)
            } else if !snapshot.showPreviews {
                Spacer(minLength: 0)
                unreadSummaryHero(showPrivacyNote: true)
                Spacer(minLength: 0)
            } else if snapshot.messages.isEmpty {
                Spacer(minLength: 0)
                emptyInboxState(compact: true)
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(snapshot.messages.prefix(2))) { message in
                        compactSmallRow(message)
                    }
                }
                .privacySensitive()
                Spacer(minLength: 0)
            }
        }
    }

    private func compactSmallRow(_ message: WidgetEmailSummary) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Circle()
                .fill(message.isRead ? Color.clear : accentColor)
                .frame(width: 6, height: 6)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(message.senderName)
                    .font(.caption.weight(message.isRead ? .regular : .bold))
                    .lineLimit(1)
                Text(message.subject)
                    .font(.caption2)
                    .foregroundStyle(message.isRead ? .secondary : .primary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Home Screen: Medium & Large

    private func listView(maxRows: Int, showAccountEmail: Bool, showFooter: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: snapshot.unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill")
                    .font(.headline)
                    .foregroundStyle(accentColor)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Text("Inbox")
                            .font(.headline)
                            .lineLimit(1)
                        if snapshot.isConfigured && snapshot.unreadCount > 0 {
                            unreadBadge(snapshot.unreadCount)
                        }
                    }
                    if showAccountEmail && snapshot.isConfigured && !snapshot.accountEmail.isEmpty {
                        Text(snapshot.accountEmail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if snapshot.isConfigured {
                    Link(destination: WidgetDeepLink.compose.url) {
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(accentColor)
                            .padding(6)
                            .background(Color.secondary.opacity(0.15), in: Circle())
                    }
                    .accessibilityLabel(Text("New Email"))
                }
            }

            if !snapshot.isConfigured {
                Spacer(minLength: 0)
                unconfiguredState(compact: false)
                Spacer(minLength: 0)
            } else if !snapshot.showPreviews {
                Spacer(minLength: 0)
                unreadSummaryHero(showPrivacyNote: true)
                Spacer(minLength: 0)
            } else if snapshot.messages.isEmpty {
                Spacer(minLength: 0)
                emptyInboxState(compact: false)
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: showAccountEmail ? 8 : 6) {
                    ForEach(Array(snapshot.messages.prefix(maxRows))) { message in
                        Link(destination: WidgetDeepLink.email(uid: message.uid).url) {
                            emailRow(message)
                        }
                    }
                }
                .privacySensitive()
                Spacer(minLength: 0)
            }

            if showFooter && snapshot.isConfigured {
                HStack {
                    Text(unreadLabelText(snapshot.unreadCount))
                    Spacer()
                    Text(snapshot.updatedAt, format: Date.FormatStyle().hour().minute())
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func emailRow(_ message: WidgetEmailSummary) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(message.isRead ? Color.clear : accentColor)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(message.senderName)
                        .font(.caption.weight(message.isRead ? .regular : .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if message.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let d = message.date {
                        Text(d, format: Calendar.current.isDateInToday(d)
                             ? Date.FormatStyle().hour().minute()
                             : Date.FormatStyle().day().month())
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(message.subject)
                    .font(.caption)
                    .foregroundStyle(message.isRead ? .secondary : .primary)
                    .fontWeight(message.isRead ? .regular : .medium)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Lock Screen Accessories

    private var accessoryCircularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: snapshot.unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill")
                    .font(.caption)
                Text(snapshot.isConfigured ? formattedBadgeCount(snapshot.unreadCount) : "—")
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: snapshot.unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill")
                    .font(.caption2.weight(.semibold))
                Text(snapshot.isConfigured ? unreadLabelText(snapshot.unreadCount) : String(localized: "Light Mail"))
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
            }
            if !snapshot.isConfigured {
                Text("Open app to set up")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if !snapshot.showPreviews {
                Text("Previews hidden")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let latest = featuredMessage {
                VStack(alignment: .leading, spacing: 0) {
                    Text(latest.senderName)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Text(latest.subject)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .privacySensitive()
            } else {
                Text("All caught up")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessoryInlineView: some View {
        Label {
            if !snapshot.isConfigured {
                Text("Light Mail")
            } else {
                Text(unreadLabelText(snapshot.unreadCount))
            }
        } icon: {
            Image(systemName: snapshot.unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill")
        }
    }

    // MARK: - Shared Helpers

    private var featuredMessage: WidgetEmailSummary? {
        snapshot.messages.first(where: { !$0.isRead }) ?? snapshot.messages.first
    }

    private func unreadBadge(_ count: Int) -> some View {
        Text(formattedBadgeCount(count))
            .font(.caption2.weight(.bold))
            .foregroundStyle(badgeForeground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accentColor, in: Capsule())
    }

    private func unreadSummaryHero(showPrivacyNote: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(snapshot.unreadCount)")
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                .foregroundStyle(snapshot.unreadCount > 0 ? accentColor : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(snapshot.unreadCount == 0 ? String(localized: "All caught up") : unreadLabelText(snapshot.unreadCount))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if showPrivacyNote {
                Label("Previews hidden", systemImage: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func emptyInboxState(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("All caught up")
                .font(compact ? .subheadline.weight(.semibold) : .headline)
            Text("No emails in Inbox")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func unconfiguredState(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Light Mail")
                .font(compact ? .subheadline.weight(.semibold) : .headline)
            Text("Open Light Mail to add your account.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    private func formattedBadgeCount(_ count: Int) -> String {
        count > 99 ? "99+" : "\(max(0, count))"
    }

    private func unreadLabelText(_ count: Int) -> String {
        if count <= 0 {
            return String(localized: "No unread mail")
        } else if count == 1 {
            return String(localized: "1 unread email")
        } else {
            return String(localized: "\(count) unread emails")
        }
    }
}
