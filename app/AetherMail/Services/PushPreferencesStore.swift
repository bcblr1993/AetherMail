import Foundation
import Observation

public enum PushDeliveryPriority: Equatable, Sendable {
    case active
    case timeSensitive
}

public enum PushDecision: Equatable, Sendable {
    case deliver(priority: PushDeliveryPriority, isVip: Bool)
    case suppress(reason: String)
}

/// Manages VIP senders, per-account/per-thread muting, and Quiet Hours (DND) with OTP/VIP breakthrough.
@MainActor
@Observable
public final class PushPreferencesStore {
    private static let vipSendersKey = "AetherMail.Push.VipSenders"
    private static let mutedAccountIdsKey = "AetherMail.Push.MutedAccountIds"
    private static let mutedThreadIdsKey = "AetherMail.Push.MutedThreadIds"
    private static let quietHoursEnabledKey = "AetherMail.Push.QuietHoursEnabled"
    private static let quietStartHourKey = "AetherMail.Push.QuietStartHour"
    private static let quietEndHourKey = "AetherMail.Push.QuietEndHour"
    private static let allowOtpDuringQuietKey = "AetherMail.Push.AllowOtpDuringQuiet"
    private static let allowVipDuringQuietKey = "AetherMail.Push.AllowVipDuringQuiet"
    private static let vipOnlyKey = "AetherMail.Push.VipOnly"
    private static let manualDndKey = "AetherMail.Push.ManualTemporaryDND"

    private let defaults: UserDefaults

    public var vipSenders: [String] {
        didSet { defaults.set(vipSenders, forKey: Self.vipSendersKey) }
    }
    public var mutedAccountIds: Set<String> {
        didSet { defaults.set(Array(mutedAccountIds).sorted(), forKey: Self.mutedAccountIdsKey) }
    }
    public var mutedThreadIds: Set<String> {
        didSet { defaults.set(Array(mutedThreadIds).sorted(), forKey: Self.mutedThreadIdsKey) }
    }
    public var quietHoursEnabled: Bool {
        didSet { defaults.set(quietHoursEnabled, forKey: Self.quietHoursEnabledKey) }
    }
    public var quietStartHour: Int {
        didSet { defaults.set(Self.clampHour(quietStartHour), forKey: Self.quietStartHourKey) }
    }
    public var quietEndHour: Int {
        didSet { defaults.set(Self.clampHour(quietEndHour), forKey: Self.quietEndHourKey) }
    }
    public var allowOtpDuringQuietHours: Bool {
        didSet { defaults.set(allowOtpDuringQuietHours, forKey: Self.allowOtpDuringQuietKey) }
    }
    public var allowVipDuringQuietHours: Bool {
        didSet { defaults.set(allowVipDuringQuietHours, forKey: Self.allowVipDuringQuietKey) }
    }
    public var vipOnlyNotifications: Bool {
        didSet { defaults.set(vipOnlyNotifications, forKey: Self.vipOnlyKey) }
    }
    public var manualTemporaryDND: Bool {
        didSet { defaults.set(manualTemporaryDND, forKey: Self.manualDndKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.vipSenders = defaults.stringArray(forKey: Self.vipSendersKey) ?? []
        self.mutedAccountIds = Set(defaults.stringArray(forKey: Self.mutedAccountIdsKey) ?? [])
        self.mutedThreadIds = Set(defaults.stringArray(forKey: Self.mutedThreadIdsKey) ?? [])
        self.quietHoursEnabled = defaults.bool(forKey: Self.quietHoursEnabledKey)
        if defaults.object(forKey: Self.quietStartHourKey) != nil {
            self.quietStartHour = Self.clampHour(defaults.integer(forKey: Self.quietStartHourKey))
        } else {
            self.quietStartHour = 22
        }
        if defaults.object(forKey: Self.quietEndHourKey) != nil {
            self.quietEndHour = Self.clampHour(defaults.integer(forKey: Self.quietEndHourKey))
        } else {
            self.quietEndHour = 8
        }
        if defaults.object(forKey: Self.allowOtpDuringQuietKey) != nil {
            self.allowOtpDuringQuietHours = defaults.bool(forKey: Self.allowOtpDuringQuietKey)
        } else {
            self.allowOtpDuringQuietHours = true
        }
        if defaults.object(forKey: Self.allowVipDuringQuietKey) != nil {
            self.allowVipDuringQuietHours = defaults.bool(forKey: Self.allowVipDuringQuietKey)
        } else {
            self.allowVipDuringQuietHours = true
        }
        self.vipOnlyNotifications = defaults.bool(forKey: Self.vipOnlyKey)
        self.manualTemporaryDND = defaults.bool(forKey: Self.manualDndKey)
    }

    private static func clampHour(_ h: Int) -> Int {
        min(23, max(0, h))
    }

    public static func normalizeVipPattern(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func isVip(email: String) -> Bool {
        let lower = Self.normalizeVipPattern(email)
        guard !lower.isEmpty else { return false }
        for pattern in vipSenders {
            let norm = Self.normalizeVipPattern(pattern)
            guard !norm.isEmpty else { continue }
            if norm.hasPrefix("@") {
                if lower.hasSuffix(norm) { return true }
            } else if lower == norm {
                return true
            }
        }
        return false
    }

    public func addVip(_ raw: String) {
        let norm = Self.normalizeVipPattern(raw)
        guard !norm.isEmpty, !vipSenders.contains(norm) else { return }
        vipSenders.append(norm)
    }

    public func removeVip(_ raw: String) {
        let norm = Self.normalizeVipPattern(raw)
        vipSenders.removeAll { Self.normalizeVipPattern($0) == norm }
    }

    public func toggleVip(_ raw: String) {
        if isVip(email: raw) {
            removeVip(raw)
        } else {
            addVip(raw)
        }
    }

    public func isAccountMuted(_ accountId: String) -> Bool {
        mutedAccountIds.contains(accountId)
    }

    public func setAccountMuted(_ accountId: String, muted: Bool) {
        if muted {
            mutedAccountIds.insert(accountId)
        } else {
            mutedAccountIds.remove(accountId)
        }
    }

    public func isThreadMuted(_ threadId: String?) -> Bool {
        guard let tid = threadId, !tid.isEmpty else { return false }
        return mutedThreadIds.contains(tid)
    }

    public func toggleThreadMuted(_ threadId: String) {
        guard !threadId.isEmpty else { return }
        if mutedThreadIds.contains(threadId) {
            mutedThreadIds.remove(threadId)
        } else {
            mutedThreadIds.insert(threadId)
        }
    }

    public func isInQuietHours(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        if manualTemporaryDND {
            return true
        }
        guard quietHoursEnabled else { return false }
        let hour = calendar.component(.hour, from: date)
        let start = Self.clampHour(quietStartHour)
        let end = Self.clampHour(quietEndHour)
        if start == end {
            return true
        }
        if start < end {
            return hour >= start && hour < end
        } else {
            // Overnight window, e.g., 22:00 -> 08:00
            return hour >= start || hour < end
        }
    }

    public func evaluateNotification(
        accountId: String,
        senderEmail: String,
        threadId: String?,
        isOtp: Bool,
        at date: Date = Date(),
        calendar: Calendar = .current
    ) -> PushDecision {
        let vip = isVip(email: senderEmail)
        if !isOtp && isThreadMuted(threadId) {
            return .suppress(reason: "muted-thread")
        }
        if !isOtp && isAccountMuted(accountId) {
            return .suppress(reason: "muted-account")
        }
        if vipOnlyNotifications && !vip && !isOtp {
            return .suppress(reason: "vip-only")
        }
        if isInQuietHours(at: date, calendar: calendar) {
            if isOtp && allowOtpDuringQuietHours {
                return .deliver(priority: .timeSensitive, isVip: vip)
            }
            if vip && allowVipDuringQuietHours {
                return .deliver(priority: .timeSensitive, isVip: true)
            }
            return .suppress(reason: "quiet-hours")
        }
        if isOtp || vip {
            return .deliver(priority: .timeSensitive, isVip: vip)
        }
        return .deliver(priority: .active, isVip: false)
    }
}
