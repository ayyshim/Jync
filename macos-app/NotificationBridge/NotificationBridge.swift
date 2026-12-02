import Foundation
import UserNotifications
import Combine
import Multiplexer

/// Bridges Android `NotificationListenerService` events with native macOS
/// `UNUserNotificationCenter` banners, supporting inline replies, two-way
/// dismissal, and click-to-open inside Jync's per-app macOS windows.
@MainActor
public final class NotificationBridge: NSObject, ObservableObject {
    public static let replyCategoryID = "JYNC_ANDROID_REPLY"
    public static let defaultCategoryID = "JYNC_ANDROID_DEFAULT"
    public static let replyActionID = "JYNC_INLINE_REPLY"

    @Published public private(set) var activeNotifications: [NotificationPostedEvent] = []
    @Published public var isEnabled: Bool = true
    @Published public private(set) var authorizationGranted: Bool = false

    private let multiplexer: ChannelMultiplexer
    private var replyKeyMap: [String: String] = [:] // notification key -> replyActionKey
    private var packageMap: [String: String] = [:]  // notification key -> Android packageName
    public var onOpenApp: ((String) -> Void)?

    private var supportsSystemNotificationCenter: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        super.init()

        if supportsSystemNotificationCenter {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            registerCategories(on: center)
        }

        multiplexer.register(channel: .notifications) { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.handleIncomingFrame(frame)
            }
        }
    }

    public func requestAuthorization() {
        guard supportsSystemNotificationCenter else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                self?.authorizationGranted = granted
            }
        }
    }

    /// Manually dismisses a notification from macOS UI and informs Android to cancel it.
    public func dismissFromMac(key: String) {
        activeNotifications.removeAll { $0.key == key }
        replyKeyMap.removeValue(forKey: key)
        packageMap.removeValue(forKey: key)

        if supportsSystemNotificationCenter {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
        }
        multiplexer.sendJSON(
            NotificationDismissMessage(key: key),
            channel: .notifications,
            type: NotificationOpcode.dismiss.rawValue
        )
    }

    /// Sends an inline text reply back to Android's `RemoteInput` `PendingIntent`.
    public func sendReply(key: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let replyActionKey = replyKeyMap[key] else { return }

        multiplexer.sendJSON(
            NotificationReplyMessage(key: key, replyActionKey: replyActionKey, text: trimmed),
            channel: .notifications,
            type: NotificationOpcode.reply.rawValue
        )
        activeNotifications.removeAll { $0.key == key }
        if supportsSystemNotificationCenter {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
        }
    }

    // MARK: - Incoming Protocol Dispatch

    public func handleIncomingFrame(_ frame: WireFrame) {
        guard let opcode = NotificationOpcode(rawValue: frame.type) else { return }
        switch opcode {
        case .posted:
            guard let event = multiplexer.decodeJSON(NotificationPostedEvent.self, from: frame) else { return }
            handleNotificationPosted(event)
        case .removed:
            guard let msg = multiplexer.decodeJSON(NotificationDismissMessage.self, from: frame) else { return }
            handleNotificationRemovedOnPhone(key: msg.key)
        case .dismiss, .reply:
            break
        }
    }

    private func handleNotificationPosted(_ event: NotificationPostedEvent) {
        activeNotifications.removeAll { $0.key == event.key }
        activeNotifications.insert(event, at: 0)
        packageMap[event.key] = event.packageName
        if let replyKey = event.replyActionKey {
            replyKeyMap[event.key] = replyKey
        }

        guard isEnabled, supportsSystemNotificationCenter else { return }
        presentSystemBanner(for: event)
    }

    private func handleNotificationRemovedOnPhone(key: String) {
        activeNotifications.removeAll { $0.key == key }
        replyKeyMap.removeValue(forKey: key)
        packageMap.removeValue(forKey: key)

        if supportsSystemNotificationCenter {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
        }
    }

    private func registerCategories(on center: UNUserNotificationCenter) {
        let replyAction = UNTextInputNotificationAction(
            identifier: Self.replyActionID,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply via Android…"
        )
        let replyCategory = UNNotificationCategory(
            identifier: Self.replyCategoryID,
            actions: [replyAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let defaultCategory = UNNotificationCategory(
            identifier: Self.defaultCategoryID,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        center.setNotificationCategories([replyCategory, defaultCategory])
    }

    private func presentSystemBanner(for event: NotificationPostedEvent) {
        let content = UNMutableNotificationContent()
        content.title = event.title.isEmpty ? event.appName : event.title
        content.subtitle = event.appName
        content.body = event.text
        content.sound = .default
        content.categoryIdentifier = (event.replyActionKey != nil) ? Self.replyCategoryID : Self.defaultCategoryID
        content.userInfo = [
            "jync_key": event.key,
            "jync_pkg": event.packageName
        ]

        if let b64 = event.iconPngBase64, let data = Data(base64Encoded: b64) {
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("jync-icon-\(UUID().uuidString).png")
            if (try? data.write(to: tmpURL)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "icon", url: tmpURL) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(identifier: event.key, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

extension NotificationBridge: UNUserNotificationCenterDelegate {
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let key = (userInfo["jync_key"] as? String) ?? response.notification.request.identifier
        let pkg = userInfo["jync_pkg"] as? String
        let actionID = response.actionIdentifier
        let replyText = (response as? UNTextInputNotificationResponse)?.userText

        await MainActor.run {
            if actionID == Self.replyActionID, let replyText {
                self.sendReply(key: key, text: replyText)
            } else if actionID == UNNotificationDismissActionIdentifier {
                self.dismissFromMac(key: key)
            } else if actionID == UNNotificationDefaultActionIdentifier {
                if let pkg {
                    self.onOpenApp?(pkg)
                }
                self.dismissFromMac(key: key)
            }
        }
    }
}
