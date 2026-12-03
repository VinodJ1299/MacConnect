import Foundation
import Observation

/// `@MainActor @Observable` store holding live Android device status, battery telemetry,
/// static system specifications, and connection/sync timing for Phase 10.
@MainActor
@Observable
public final class DeviceStatusStore {
    public private(set) var battery: BatteryTelemetryPayload?
    public private(set) var deviceInfo: DeviceInfoPayload?
    public private(set) var systemProfile: DeviceSystemProfilePayload?
    public private(set) var connectionState: ConnectionState = .unpaired
    public private(set) var connectedSince: Date?
    public private(set) var lastSyncDate: Date?
    public private(set) var lastTelemetryReceivedAt: Date?

    public init() {}

    public func handleBatteryTelemetry(_ payload: BatteryTelemetryPayload, receivedAt: Date = Date()) {
        guard let validated = payload.validated() else { return }
        // Ignore older out-of-order samples when a newer sample is already stored.
        if let existing = battery, validated.sampledAtMs < existing.sampledAtMs {
            return
        }
        battery = validated
        lastTelemetryReceivedAt = receivedAt
        lastSyncDate = receivedAt
    }

    public func handleDeviceInfo(_ info: DeviceInfoPayload, receivedAt: Date = Date()) {
        deviceInfo = info
        lastSyncDate = receivedAt
    }

    public func handleSystemProfile(_ profile: DeviceSystemProfilePayload, receivedAt: Date = Date()) {
        guard let validated = profile.validated() else { return }
        systemProfile = validated
        lastSyncDate = receivedAt
    }

    public func handleConnectionState(_ state: ConnectionState, now: Date = Date()) {
        connectionState = state
        switch state {
        case .connected:
            if connectedSince == nil {
                connectedSince = now
            }
            lastSyncDate = now
        case .disconnected, .unpaired, .revoked, .error:
            connectedSince = nil
        case .discovering, .connectingTLS, .authenticating, .reconnecting:
            connectedSince = nil
        }
    }

    public func recordSync(at date: Date = Date()) {
        lastSyncDate = date
    }

    public func clearAll() {
        battery = nil
        deviceInfo = nil
        systemProfile = nil
        connectedSince = nil
        lastSyncDate = nil
        lastTelemetryReceivedAt = nil
        connectionState = .revoked
    }

    /// Returns `true` when connected but no telemetry has arrived within `thresholdSeconds`.
    public func isTelemetryStale(now: Date = Date(), thresholdSeconds: TimeInterval = 90) -> Bool {
        guard connectionState == .connected else { return false }
        guard let received = lastTelemetryReceivedAt else { return true }
        return now.timeIntervalSince(received) > thresholdSeconds
    }

    /// Formats the active session duration, or `"—"` when disconnected.
    public func formattedConnectionDuration(now: Date = Date()) -> String {
        guard connectionState == .connected, let start = connectedSince else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 {
            return String(format: "%dh %02dm %02ds", hours, minutes, secs)
        } else if minutes > 0 {
            return String(format: "%dm %02ds", minutes, secs)
        } else {
            return "\(secs)s"
        }
    }
}
