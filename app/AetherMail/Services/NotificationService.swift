import AppKit
import Foundation
import UserNotifications

@MainActor
public final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationService()
    private nonisolated static let otpCategoryId = "AETHERMAIL_OTP_CATEGORY"
    private nonisolated static let copyOtpActionId = "COPY_OTP_ACTION"

    private override init() {
        super.init()
    }

    public func configureIfAvailable() {
        // Guard against test hosts or unsigned CLI runs without a bundle identifier
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let copyAction = UNNotificationAction(
            identifier: Self.copyOtpActionId,
            title: "一键复制验证码",
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Self.otpCategoryId,
            actions: [copyAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    public func requestAuthorization() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    public func notifyOtpDetected(code: String, serviceName: String?, messageId: String) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "验证码：\(code)"
        content.subtitle = serviceName ?? "AetherMail 智能提取"
        content.body = "点击「一键复制验证码」即可快速粘贴使用"
        content.sound = .default
        content.categoryIdentifier = Self.otpCategoryId
        content.userInfo = ["otp_code": code, "message_id": messageId]

        let request = UNNotificationRequest(
            identifier: "otp-\(messageId)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == Self.copyOtpActionId,
           let code = response.notification.request.content.userInfo["otp_code"] as? String {
            Task { @MainActor in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
        }
        completionHandler()
    }
}
