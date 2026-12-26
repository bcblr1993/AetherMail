import Foundation
import SwiftUI

public enum AppAppearanceMode: String, CaseIterable, Sendable {
    case system
    case light
    case dark

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public enum MailListDensity: String, CaseIterable, Sendable {
    case comfortable
    case compact

    public var title: String {
        switch self {
        case .comfortable: return "舒适"
        case .compact: return "紧凑"
        }
    }
}

/// Persists compose signature, appearance, list density, and reading comfort preferences in UserDefaults.
public final class ReadingAndComposePreferences: @unchecked Sendable {
    public static let shared = ReadingAndComposePreferences()

    private static let signatureEnabledKey = "AetherMail.SignatureEnabled"
    private static let signatureTextKey = "AetherMail.SignatureText"
    private static let readingZoomKey = "AetherMail.ReadingZoomScale"
    private static let appearanceModeKey = "AetherMail.AppearanceMode"
    private static let listDensityKey = "AetherMail.MailListDensity"

    public static let minZoom: Double = 0.85
    public static let maxZoom: Double = 1.40
    public static let defaultSnippets: [(title: String, body: String)] = [
        ("已收到，谢谢", "您好，邮件已收到，非常感谢！"),
        ("稍后详细回复", "您好，已查收，我确认细节后尽快给您详细回复。"),
        ("附件请查收", "您好，相关资料已放在附件中，请查收，如有任何问题随时联系。"),
        ("确认无误", "您好，内容已核对确认无误，可以按计划推进。")
    ]

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isSignatureEnabled: Bool {
        get { defaults.bool(forKey: Self.signatureEnabledKey) }
        set { defaults.set(newValue, forKey: Self.signatureEnabledKey) }
    }

    public var signatureText: String {
        get { defaults.string(forKey: Self.signatureTextKey) ?? "" }
        set { defaults.set(newValue, forKey: Self.signatureTextKey) }
    }

    public var readingZoomScale: Double {
        get {
            let stored = defaults.double(forKey: Self.readingZoomKey)
            guard stored > 0 else { return 1.0 }
            return Self.clampZoom(stored)
        }
        set {
            defaults.set(Self.clampZoom(newValue), forKey: Self.readingZoomKey)
        }
    }

    public var appearanceMode: AppAppearanceMode {
        get {
            defaults.string(forKey: Self.appearanceModeKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.appearanceModeKey)
        }
    }

    public var listDensity: MailListDensity {
        get {
            defaults.string(forKey: Self.listDensityKey).flatMap(MailListDensity.init(rawValue:)) ?? .comfortable
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.listDensityKey)
        }
    }

    public static func clampZoom(_ value: Double) -> Double {
        min(maxZoom, max(minZoom, (value * 20.0).rounded() / 20.0))
    }

    public func formattedSignatureSuffix() -> String? {
        guard isSignatureEnabled else { return nil }
        let trimmed = signatureText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "\n\n--\n\(trimmed)"
    }
}
