import Foundation
import Observation

/// Presentation item stored on macOS for an active Android notification.
public struct SyncedNotificationItem: Identifiable, Equatable, Sendable {
    public let id: String
    public var payload: NotificationPostedPayload
    public var receivedAt: Date
    public var isRead: Bool
    public var isDismissing: Bool
    public var deduplicationDigest: String

    public init(
        payload: NotificationPostedPayload,
        receivedAt: Date = Date(),
        isRead: Bool = false,
        isDismissing: Bool = false
    ) {
        self.id = payload.notificationKey
        self.payload = payload
        self.receivedAt = receivedAt
        self.isRead = isRead
        self.isDismissing = isDismissing
        self.deduplicationDigest = payload.deduplicationDigest
    }

    public var replyActions: [NotificationActionPayload] {
        payload.actions.filter(\.hasRemoteInput)
    }
}

public struct NotificationAppSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let packageName: String
    public let appName: String
    public let activeCount: Int
    public let isMuted: Bool

    public init(packageName: String, appName: String, activeCount: Int, isMuted: Bool) {
        self.id = packageName
        self.packageName = packageName
        self.appName = appName
        self.activeCount = activeCount
        self.isMuted = isMuted
    }
}

/// Manages synced Android notifications, reconnect deduplication, filtering, masking, and removal state.
@MainActor
@Observable
public final class NotificationStore {
    public private(set) var notifications: [SyncedNotificationItem] = []
    public var filterPolicy: NotificationFilterPolicyPayload
    public var searchQuery: String = ""
    public var selectedPackageFilter: String? = nil
    public private(set) var totalReceivedCount: Int = 0
    public private(set) var deduplicatedSkipCount: Int = 0

    private let defaults: UserDefaults
    private var seenDigestsByKey: [String: String] = [:]
    private var observedAppNamesByPackage: [String: String] = [:]

    private static let policyDefaultsKey = "macconnect.notification.filter_policy.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.policyDefaultsKey),
           let decoded = try? JSONDecoder().decode(NotificationFilterPolicyPayload.self, from: data) {
            self.filterPolicy = decoded
        } else {
            self.filterPolicy = NotificationFilterPolicyPayload()
        }
    }

    /// Processes an incoming `notification.posted` payload.
    /// Returns `true` when the notification is newly added or content-changed (and thus warrants a local alert).
    @discardableResult
    public func handlePosted(_ rawPayload: NotificationPostedPayload, now: Date = Date()) -> Bool {
        observedAppNamesByPackage[rawPayload.packageName] = rawPayload.appName

        guard filterPolicy.allows(packageName: rawPayload.packageName) else {
            return false
        }

        let effectivePayload = applyPolicyMaskIfNeeded(rawPayload)
        let digest = effectivePayload.deduplicationDigest

        if let previousDigest = seenDigestsByKey[effectivePayload.notificationKey], previousDigest == digest {
            deduplicatedSkipCount += 1
            return false
        }

        seenDigestsByKey[effectivePayload.notificationKey] = digest
        totalReceivedCount += 1

        if let index = notifications.firstIndex(where: { $0.id == effectivePayload.notificationKey }) {
            let existingRead = notifications[index].isRead && notifications[index].payload.body == effectivePayload.body
            notifications[index] = SyncedNotificationItem(
                payload: effectivePayload,
                receivedAt: now,
                isRead: existingRead,
                isDismissing: false
            )
        } else {
            notifications.append(SyncedNotificationItem(payload: effectivePayload, receivedAt: now))
        }

        notifications.sort { lhs, rhs in
            if lhs.payload.postTimeMs != rhs.payload.postTimeMs {
                return lhs.payload.postTimeMs > rhs.payload.postTimeMs
            }
            return lhs.id < rhs.id
        }
        return true
    }

    public func handleRemoved(_ payload: NotificationRemovedPayload) {
        seenDigestsByKey.removeValue(forKey: payload.notificationKey)
        notifications.removeAll { $0.id == payload.notificationKey }
    }

    public func markDismissPending(notificationKey: String) {
        if let index = notifications.firstIndex(where: { $0.id == notificationKey }) {
            notifications[index].isDismissing = true
        }
    }

    public func markRead(notificationKey: String) {
        if let index = notifications.firstIndex(where: { $0.id == notificationKey }) {
            notifications[index].isRead = true
        }
    }

    public func markAllRead() {
        for idx in notifications.indices {
            notifications[idx].isRead = true
        }
    }

    public func clearAll() {
        notifications.removeAll()
        seenDigestsByKey.removeAll()
        selectedPackageFilter = nil
    }

    public func setFilterMode(_ mode: NotificationFilterMode) {
        updatePolicy(
            NotificationFilterPolicyPayload(
                mode: mode,
                packages: filterPolicy.packages,
                maskSensitiveContent: filterPolicy.maskSensitiveContent
            )
        )
    }

    public func setMaskSensitiveContent(_ enabled: Bool) {
        updatePolicy(
            NotificationFilterPolicyPayload(
                mode: filterPolicy.mode,
                packages: filterPolicy.packages,
                maskSensitiveContent: enabled
            )
        )
        if enabled {
            notifications = notifications.map { item in
                var updated = item
                updated.payload = applyPolicyMaskIfNeeded(item.payload)
                updated.deduplicationDigest = updated.payload.deduplicationDigest
                seenDigestsByKey[updated.id] = updated.deduplicationDigest
                return updated
            }
        }
    }

    public func togglePackage(_ packageName: String) {
        let normalized = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        var set = Set(filterPolicy.packages)
        if set.contains(normalized) {
            set.remove(normalized)
        } else {
            set.insert(normalized)
        }
        updatePolicy(
            NotificationFilterPolicyPayload(
                mode: filterPolicy.mode,
                packages: set.sorted(),
                maskSensitiveContent: filterPolicy.maskSensitiveContent
            )
        )
    }

    public func isPackageMuted(_ packageName: String) -> Bool {
        !filterPolicy.allows(packageName: packageName)
    }

    public var filteredNotifications: [SyncedNotificationItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return notifications.filter { item in
            if let selectedPackage = selectedPackageFilter, item.payload.packageName != selectedPackage {
                return false
            }
            if query.isEmpty {
                return true
            }
            return item.payload.appName.lowercased().contains(query) ||
                item.payload.packageName.lowercased().contains(query) ||
                item.payload.title.lowercased().contains(query) ||
                item.payload.body.lowercased().contains(query)
        }
    }

    public var unreadCount: Int {
        notifications.filter { !$0.isRead }.count
    }

    public var knownApps: [NotificationAppSummary] {
        var counts: [String: Int] = [:]
        for item in notifications {
            counts[item.payload.packageName, default: 0] += 1
        }
        let allPackages = Set(observedAppNamesByPackage.keys)
            .union(counts.keys)
            .union(filterPolicy.packages)

        return allPackages.sorted().map { pkg in
            NotificationAppSummary(
                packageName: pkg,
                appName: observedAppNamesByPackage[pkg] ?? pkg,
                activeCount: counts[pkg, default: 0],
                isMuted: isPackageMuted(pkg)
            )
        }
    }

    private func updatePolicy(_ newPolicy: NotificationFilterPolicyPayload) {
        filterPolicy = newPolicy
        if let encoded = try? JSONEncoder().encode(newPolicy) {
            defaults.set(encoded, forKey: Self.policyDefaultsKey)
        }
        notifications.removeAll { !newPolicy.allows(packageName: $0.payload.packageName) }
        seenDigestsByKey = Dictionary(
            uniqueKeysWithValues: notifications.map { ($0.id, $0.deduplicationDigest) }
        )
    }

    private func applyPolicyMaskIfNeeded(_ payload: NotificationPostedPayload) -> NotificationPostedPayload {
        guard filterPolicy.maskSensitiveContent && !payload.isSensitiveRedacted else {
            return payload
        }
        return NotificationPostedPayload(
            kind: payload.kind,
            notificationKey: payload.notificationKey,
            packageName: payload.packageName,
            appName: payload.appName,
            postTimeMs: payload.postTimeMs,
            title: payload.appName,
            body: "Notification content hidden by MacConnect privacy filter",
            category: payload.category,
            isSensitiveRedacted: true,
            isOngoing: payload.isOngoing,
            isClearable: payload.isClearable,
            actions: []
        )
    }
}
