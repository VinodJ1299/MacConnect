import Foundation

/// Action metadata attached to an Android notification (mirrors `shared/schemas/notification.schema.json`).
public struct NotificationActionPayload: Codable, Sendable, Equatable, Identifiable {
    public let actionId: String
    public let title: String
    public let hasRemoteInput: Bool
    public let remoteInputLabel: String?

    public var id: String { actionId }

    public init(
        actionId: String,
        title: String,
        hasRemoteInput: Bool,
        remoteInputLabel: String? = nil
    ) {
        self.actionId = actionId
        self.title = title
        self.hasRemoteInput = hasRemoteInput
        self.remoteInputLabel = remoteInputLabel
    }
}

/// Incoming Android `notification.posted` payload matching `shared/schemas/notification.schema.json`.
public struct NotificationPostedPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let notificationKey: String
    public let packageName: String
    public let appName: String
    public let postTimeMs: Int64
    public let title: String
    public let body: String
    public let category: String?
    public let isSensitiveRedacted: Bool
    public let isOngoing: Bool
    public let isClearable: Bool
    public let actions: [NotificationActionPayload]

    public init(
        kind: String = "notification_posted",
        notificationKey: String,
        packageName: String,
        appName: String,
        postTimeMs: Int64,
        title: String,
        body: String,
        category: String? = nil,
        isSensitiveRedacted: Bool,
        isOngoing: Bool,
        isClearable: Bool,
        actions: [NotificationActionPayload] = []
    ) {
        self.kind = kind
        self.notificationKey = notificationKey
        self.packageName = packageName
        self.appName = appName
        self.postTimeMs = postTimeMs
        self.title = title
        self.body = body
        self.category = category
        self.isSensitiveRedacted = isSensitiveRedacted
        self.isOngoing = isOngoing
        self.isClearable = isClearable
        self.actions = actions
    }

    /// Stable digest used to suppress duplicate alerts when Android reconnects and snapshots active notifications.
    public var deduplicationDigest: String {
        "\(notificationKey)|\(postTimeMs)|\(title)|\(body)|\(isSensitiveRedacted)|\(isOngoing)|\(actions.count)"
    }
}

public enum NotificationRemovalReason: String, Codable, Sendable, Equatable {
    case userDismissed = "user_dismissed"
    case appCanceled = "app_canceled"
    case macDismissed = "mac_dismissed"
    case other = "other"
}

/// Incoming Android `notification.removed` payload.
public struct NotificationRemovedPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let notificationKey: String
    public let packageName: String
    public let reason: NotificationRemovalReason

    public init(
        kind: String = "notification_removed",
        notificationKey: String,
        packageName: String,
        reason: NotificationRemovalReason
    ) {
        self.kind = kind
        self.notificationKey = notificationKey
        self.packageName = packageName
        self.reason = reason
    }
}

/// Outgoing macOS -> Android `notification.dismiss_request` payload.
public struct NotificationDismissRequestPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let notificationKey: String

    public init(
        kind: String = "notification_dismiss_request",
        notificationKey: String
    ) {
        self.kind = kind
        self.notificationKey = notificationKey
    }
}

/// Outgoing macOS -> Android `notification.action_request` payload (requires `hasRemoteInput` on target action).
public struct NotificationActionRequestPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let notificationKey: String
    public let actionId: String
    public let replyText: String?

    public init(
        kind: String = "notification_action_request",
        notificationKey: String,
        actionId: String,
        replyText: String? = nil
    ) {
        self.kind = kind
        self.notificationKey = notificationKey
        self.actionId = actionId
        self.replyText = replyText
    }
}

public enum NotificationFilterMode: String, Codable, Sendable, CaseIterable, Equatable {
    case allowAllExcept = "allow_all_except"
    case allowOnly = "allow_only"

    public var displayTitle: String {
        switch self {
        case .allowAllExcept: return "Allow all except muted"
        case .allowOnly: return "Allow only selected apps"
        }
    }
}

/// Synchronized filtering & sensitive-content masking policy exchanged over `notification.filter_policy`.
public struct NotificationFilterPolicyPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let mode: NotificationFilterMode
    public let packages: [String]
    public let maskSensitiveContent: Bool

    public init(
        kind: String = "notification_filter_policy",
        mode: NotificationFilterMode = .allowAllExcept,
        packages: [String] = [],
        maskSensitiveContent: Bool = false
    ) {
        self.kind = kind
        self.mode = mode
        self.packages = packages
        self.maskSensitiveContent = maskSensitiveContent
    }

    public func allows(packageName: String) -> Bool {
        let normalized = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .allowAllExcept:
            return !packages.contains(normalized)
        case .allowOnly:
            return packages.contains(normalized)
        }
    }
}
