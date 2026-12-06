import AppKit
import Carbon
import Foundation
import Observation
import ServiceManagement

public enum LaunchAtLoginStatus: String, Sendable, Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound

    public var descriptionText: String {
        switch self {
        case .enabled:
            return "已启用"
        case .notRegistered:
            return "未开启"
        case .requiresApproval:
            return "需在系统设置中批准"
        case .notFound:
            return "未找到应用登记项"
        }
    }
}

public protocol LaunchAtLoginBackend: Sendable {
    var currentStatus: LaunchAtLoginStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

public struct SystemLaunchAtLoginBackend: LaunchAtLoginBackend {
    public init() {}

    public var currentStatus: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .notRegistered
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .notRegistered
        }
    }

    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    public func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
@Observable
public final class LaunchAtLoginService {
    public static let launchSilentlyKey = "AetherMail.LaunchSilentlyAtLogin"
    public static let keepRunningInMenuBarKey = "AetherMail.KeepRunningInMenuBarOnClose"

    public var isEnabled: Bool = false
    public var status: LaunchAtLoginStatus = .notRegistered
    public var lastErrorMessage: String?

    public var launchSilentlyAtLogin: Bool {
        didSet { userDefaults.set(launchSilentlyAtLogin, forKey: Self.launchSilentlyKey) }
    }

    public var keepRunningInMenuBarOnClose: Bool {
        didSet { userDefaults.set(keepRunningInMenuBarOnClose, forKey: Self.keepRunningInMenuBarKey) }
    }

    @ObservationIgnored private let backend: any LaunchAtLoginBackend
    @ObservationIgnored private let userDefaults: UserDefaults

    public init(
        backend: any LaunchAtLoginBackend = SystemLaunchAtLoginBackend(),
        userDefaults: UserDefaults = .standard
    ) {
        self.backend = backend
        self.userDefaults = userDefaults

        if userDefaults.object(forKey: Self.launchSilentlyKey) != nil {
            self.launchSilentlyAtLogin = userDefaults.bool(forKey: Self.launchSilentlyKey)
        } else {
            self.launchSilentlyAtLogin = true
        }

        if userDefaults.object(forKey: Self.keepRunningInMenuBarKey) != nil {
            self.keepRunningInMenuBarOnClose = userDefaults.bool(forKey: Self.keepRunningInMenuBarKey)
        } else {
            self.keepRunningInMenuBarOnClose = true
        }

        refreshStatus()
    }

    public func refreshStatus() {
        let next = backend.currentStatus
        status = next
        isEnabled = (next == .enabled)
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        lastErrorMessage = nil
        do {
            if enabled {
                try backend.register()
            } else {
                try backend.unregister()
            }
            refreshStatus()
            if enabled && status == .requiresApproval {
                lastErrorMessage = "已在系统登记开机启动，请前往「系统设置 -> 通用 -> 登录项」点击允许。"
            }
            return true
        } catch {
            refreshStatus()
            let bundlePath = Bundle.main.bundleURL.path
            if !bundlePath.hasPrefix("/Applications/") && !bundlePath.contains(".xctest") {
                lastErrorMessage = "设置开机启动失败：请先将 AetherMail.app 移入「应用程序」文件夹后再开启（\(error.localizedDescription)）。"
            } else {
                lastErrorMessage = "设置开机启动失败：\(error.localizedDescription)。可点击「打开系统登录项设置」手动授权。"
            }
            return false
        }
    }

    public func openSystemSettings() {
        backend.openSystemSettingsLoginItems()
    }

    public static func wasLaunchedAsLoginItem(arguments: [String] = CommandLine.arguments) -> Bool {
        if arguments.contains("--background") {
            return true
        }
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let propData = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return propData.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }
}
