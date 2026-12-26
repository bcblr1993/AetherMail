import AppKit
import Foundation
import UserNotifications

@MainActor
public final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationService()
    private nonisolated static let notificationsEnabledKey = "AetherMail.NotificationsEnabled"
    private nonisolated static let otpCategoryId = "AETHERMAIL_OTP_CATEGORY"
    private nonisolated static let vipCategoryId = "AETHERMAIL_VIP_CATEGORY"
    private nonisolated static let mailCategoryId = "AETHERMAIL_MAIL_CATEGORY"
    private nonisolated static let copyOtpActionId = "COPY_OTP_ACTION"
    private nonisolated static let markReadActionId = "MARK_READ_ACTION"
    private nonisolated static let archiveActionId = "ARCHIVE_ACTION"
    private nonisolated static let snoozeHourActionId = "SNOOZE_1H_ACTION"

    public var onOpenMessage: (@MainActor (String) -> Void)?
    public var onMarkRead: (@MainActor (String) -> Void)?
    public var onArchiveMessage: (@MainActor (String) -> Void)?
    public var onSnoozeOneHour: (@MainActor (String) -> Void)?
    private var notifiedMessageIds: Set<String> = []

    public var notificationsEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.notificationsEnabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.notificationsEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.notificationsEnabledKey)
        }
    }

    private override init() {
        super.init()
    }

    public func configureIfAvailable() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let copyAction = UNNotificationAction(
            identifier: Self.copyOtpActionId,
            title: "一键复制验证码",
            options: []
        )
        let markReadAction = UNNotificationAction(
            identifier: Self.markReadActionId,
            title: "标为已读",
            options: []
        )
        let archiveAction = UNNotificationAction(
            identifier: Self.archiveActionId,
            title: "归档",
            options: []
        )
        let snoozeAction = UNNotificationAction(
            identifier: Self.snoozeHourActionId,
            title: "1 小时后提醒",
            options: []
        )

        let otpCategory = UNNotificationCategory(
            identifier: Self.otpCategoryId,
            actions: [copyAction, markReadAction, archiveAction],
            intentIdentifiers: [],
            options: []
        )
        let vipCategory = UNNotificationCategory(
            identifier: Self.vipCategoryId,
            actions: [markReadAction, archiveAction, snoozeAction],
            intentIdentifiers: [],
            options: []
        )
        let mailCategory = UNNotificationCategory(
            identifier: Self.mailCategoryId,
            actions: [markReadAction, archiveAction, snoozeAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([otpCategory, vipCategory, mailCategory])
    }

    public func requestAuthorization() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    public func authorizationStatus() async -> UNAuthorizationStatus {
        guard Bundle.main.bundleIdentifier != nil else { return .notDetermined }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus
    }

    public func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func updateDockBadge(unreadCount: Int) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        NSApp.dockTile.badgeLabel = unreadCount > 0 ? "\(unreadCount)" : nil
    }

    public func sendTestNotification() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        await requestAuthorization()
        let content = UNMutableNotificationContent()
        content.title = "AetherMail 推送测试"
        content.subtitle = "通知通道工作正常"
        content.body = "支持一键复制验证码、标为已读、归档与稍后提醒。"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "test-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    public func notifyOtpDetected(code: String, serviceName: String?, messageId: String) async {
        guard notificationsEnabled else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        notifiedMessageIds.insert(messageId)
        let content = UNMutableNotificationContent()
        content.title = "验证码：\(code)"
        content.subtitle = serviceName ?? "AetherMail 智能提取"
        content.body = "点击「一键复制验证码」即可快速粘贴使用"
        content.sound = .default
        if #available(macOS 12.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        content.categoryIdentifier = Self.otpCategoryId
        content.userInfo = ["otp_code": code, "message_id": messageId]

        let request = UNNotificationRequest(
            identifier: "otp-\(messageId)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    public func notifyNewMessage(
        from: String,
        subject: String,
        snippet: String,
        accountName: String?,
        messageId: String,
        isVip: Bool = false
    ) async {
        guard notificationsEnabled else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        guard !notifiedMessageIds.contains(messageId) else { return }
        notifiedMessageIds.insert(messageId)
        if notifiedMessageIds.count > 1000 {
            notifiedMessageIds.removeAll()
            notifiedMessageIds.insert(messageId)
        }

        let content = UNMutableNotificationContent()
        let senderLabel = from.isEmpty ? "新邮件" : from
        content.title = isVip ? "★ VIP · \(senderLabel)" : senderLabel
        content.subtitle = accountName.map { "\($0) · \(subject)" } ?? subject
        content.body = snippet.isEmpty ? subject : snippet
        content.sound = .default
        if #available(macOS 12.0, *), isVip {
            content.interruptionLevel = .timeSensitive
        }
        content.categoryIdentifier = isVip ? Self.vipCategoryId : Self.mailCategoryId
        content.userInfo = ["message_id": messageId]

        let request = UNNotificationRequest(
            identifier: "mail-\(messageId)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    public func notifyBatchSummary(count: Int, senders: [String], firstMessageId: String) async {
        guard notificationsEnabled, count > 0 else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        let uniqueSenders = Array(NSOrderedSet(array: senders.filter { !$0.isEmpty }).compactMap { $0 as? String })
        let preview = uniqueSenders.prefix(3).joined(separator: "、")
        let content = UNMutableNotificationContent()
        content.title = "收到 \(count) 封新邮件"
        content.subtitle = preview.isEmpty ? "AetherMail 收件箱" : "来自 \(preview) 等"
        content.body = "点击打开收件箱查看全部新邮件"
        content.sound = .default
        content.userInfo = ["message_id": firstMessageId]

        let request = UNNotificationRequest(
            identifier: "batch-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    // Ensure banners & sounds still appear when AetherMail is active in the foreground.
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge, .list])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let messageId = userInfo["message_id"] as? String
        switch response.actionIdentifier {
        case Self.copyOtpActionId:
            if let code = userInfo["otp_code"] as? String {
                Task { @MainActor in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
            }
        case Self.markReadActionId:
            if let messageId {
                Task { @MainActor in self.onMarkRead?(messageId) }
            }
        case Self.archiveActionId:
            if let messageId {
                Task { @MainActor in self.onArchiveMessage?(messageId) }
            }
        case Self.snoozeHourActionId:
            if let messageId {
                Task { @MainActor in self.onSnoozeOneHour?(messageId) }
            }
        case UNNotificationDefaultActionIdentifier:
            if let messageId {
                Task { @MainActor in
                    NSApp.activate(ignoringOtherApps: true)
                    self.onOpenMessage?(messageId)
                }
            }
        default:
            break
        }
        completionHandler()
    }
}
