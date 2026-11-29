import Foundation
import UserNotifications

public enum MacNotificationAuthStatus: String, Sendable, Equatable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case unavailable

    public var label: String {
        switch self {
        case .notDetermined: return "Mac Alerts: Not Requested"
        case .denied: return "Mac Alerts: Denied in System Settings"
        case .authorized: return "Mac Alerts: Enabled"
        case .provisional: return "Mac Alerts: Provisional"
        case .unavailable: return "Mac Alerts: Test / Unbundled Mode"
        }
    }
}

@MainActor
public protocol MacNotificationBridgeProtocol: AnyObject {
    var authorizationStatus: MacNotificationAuthStatus { get }
    func refreshAuthorizationStatus() async -> MacNotificationAuthStatus
    func requestAuthorization() async -> MacNotificationAuthStatus
    func postLocalNotification(_ payload: NotificationPostedPayload)
    func removeDeliveredNotification(notificationKey: String)
    func removeAllDelivered()
}

/// No-op bridge used automatically in XCTest hosts where `UNUserNotificationCenter` is unavailable.
@MainActor
public final class NoOpMacNotificationBridge: MacNotificationBridgeProtocol {
    public private(set) var authorizationStatus: MacNotificationAuthStatus = .unavailable
    public private(set) var postedPayloads: [NotificationPostedPayload] = []
    public private(set) var removedKeys: [String] = []

    public init() {}

    public func refreshAuthorizationStatus() async -> MacNotificationAuthStatus {
        authorizationStatus
    }

    public func requestAuthorization() async -> MacNotificationAuthStatus {
        authorizationStatus
    }

    public func postLocalNotification(_ payload: NotificationPostedPayload) {
        postedPayloads.append(payload)
    }

    public func removeDeliveredNotification(notificationKey: String) {
        removedKeys.append(notificationKey)
    }

    public func removeAllDelivered() {
        postedPayloads.removeAll()
    }
}

/// Real `UNUserNotificationCenter` wrapper for MacConnect.app (never constructs `UNUserNotificationCenter` in test hosts).
@MainActor
public final class SystemMacNotificationBridge: NSObject, MacNotificationBridgeProtocol {
    public private(set) var authorizationStatus: MacNotificationAuthStatus = .notDetermined

    private let center: UNUserNotificationCenter?
    private let logger: AppLogger

    public init(logger: AppLogger = .shared) {
        self.logger = logger
        let isXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if !isXCTest, Bundle.main.bundleIdentifier != nil {
            self.center = UNUserNotificationCenter.current()
        } else {
            self.center = nil
            self.authorizationStatus = .unavailable
        }
        super.init()
    }

    public func refreshAuthorizationStatus() async -> MacNotificationAuthStatus {
        guard let center else {
            authorizationStatus = .unavailable
            return .unavailable
        }
        let settings = await center.notificationSettings()
        let mapped = Self.mapStatus(settings.authorizationStatus)
        authorizationStatus = mapped
        return mapped
    }

    public func requestAuthorization() async -> MacNotificationAuthStatus {
        guard let center else {
            authorizationStatus = .unavailable
            return .unavailable
        }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            logger.log(.warning, category: "Notifications", "UNUserNotificationCenter auth request failed")
        }
        return await refreshAuthorizationStatus()
    }

    public func postLocalNotification(_ payload: NotificationPostedPayload) {
        guard let center, authorizationStatus == .authorized || authorizationStatus == .provisional else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = payload.appName
        content.subtitle = payload.title
        content.body = payload.isSensitiveRedacted ? "Sensitive notification content hidden" : payload.body
        content.sound = .default
        content.threadIdentifier = payload.packageName

        let request = UNNotificationRequest(
            identifier: Self.sanitizedIdentifier(for: payload.notificationKey),
            content: content,
            trigger: nil
        )
        center.add(request) { _ in }
    }

    public func removeDeliveredNotification(notificationKey: String) {
        guard let center else { return }
        let identifier = Self.sanitizedIdentifier(for: notificationKey)
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    public func removeAllDelivered() {
        center?.removeAllDeliveredNotifications()
        center?.removeAllPendingNotificationRequests()
    }

    public static func sanitizedIdentifier(for notificationKey: String) -> String {
        let data = Data(notificationKey.utf8)
        return "macconnect.note.\(data.base64EncodedString())"
    }

    private static func mapStatus(_ raw: UNAuthorizationStatus) -> MacNotificationAuthStatus {
        switch raw {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized: return .authorized
        case .provisional: return .provisional
        @unknown default: return .notDetermined
        }
    }
}
