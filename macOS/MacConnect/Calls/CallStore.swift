import Foundation
import Observation

/// Represents an incoming, active, ended, or missed call tracked by MacConnect Phase 11.
public struct CallRecord: Identifiable, Equatable, Sendable {
    public var id: String { callId }
    public let callId: String
    public var state: CallState
    public var callerDisplayName: String?
    public var callerNumberMasked: String?
    public var durationSeconds: Int?
    public var capabilityLevel: CallCapabilityLevel
    public var supportedActions: [CallActionType]
    public let startedAt: Date
    public var updatedAt: Date
    public var isAlertDismissed: Bool

    public var displayCallerTitle: String {
        if let name = callerDisplayName, !name.isEmpty { return name }
        if let num = callerNumberMasked, !num.isEmpty { return num }
        return "Private / Hidden Caller"
    }
}

/// `@MainActor @Observable` store for Phase 11 Call Notifications & Integration.
/// Enforces duplicate `(callId, state)` suppression and role-gated call actions.
@MainActor
@Observable
public final class CallStore {
    public static let maxHistoryCount = 100

    public private(set) var calls: [CallRecord] = []
    private var lastSeenStateByCallId: [String: CallState] = [:]

    public init() {}

    /// Processes a validated `CallEventPayload`. Returns `true` if the event was new or updated state.
    @discardableResult
    public func handleCallEvent(_ rawPayload: CallEventPayload, receivedAt: Date = Date()) -> Bool {
        guard let payload = rawPayload.validated() else { return false }
        if lastSeenStateByCallId[payload.callId] == payload.state {
            return false
        }
        lastSeenStateByCallId[payload.callId] = payload.state

        if let idx = calls.firstIndex(where: { $0.callId == payload.callId }) {
            var existing = calls[idx]
            existing.state = payload.state
            existing.callerDisplayName = payload.callerDisplayName ?? existing.callerDisplayName
            existing.callerNumberMasked = payload.callerNumberMasked ?? existing.callerNumberMasked
            existing.durationSeconds = payload.durationSeconds ?? existing.durationSeconds
            existing.capabilityLevel = payload.capabilityLevel
            existing.supportedActions = payload.supportedActions
            existing.updatedAt = receivedAt
            if payload.state == .ringing {
                existing.isAlertDismissed = false
            }
            calls[idx] = existing
        } else {
            let record = CallRecord(
                callId: payload.callId,
                state: payload.state,
                callerDisplayName: payload.callerDisplayName,
                callerNumberMasked: payload.callerNumberMasked,
                durationSeconds: payload.durationSeconds,
                capabilityLevel: payload.capabilityLevel,
                supportedActions: payload.supportedActions,
                startedAt: receivedAt,
                updatedAt: receivedAt,
                isAlertDismissed: false
            )
            calls.insert(record, at: 0)
            if calls.count > Self.maxHistoryCount {
                calls.removeLast(calls.count - Self.maxHistoryCount)
            }
        }
        return true
    }

    /// Calls currently ringing or active whose Mac alert banner has not been dismissed.
    public var activeAlerts: [CallRecord] {
        calls.filter { ($0.state == .ringing || $0.state == .active) && !$0.isAlertDismissed }
    }

    public func dismissAlert(callId: String) {
        guard let idx = calls.firstIndex(where: { $0.callId == callId }) else { return }
        calls[idx].isAlertDismissed = true
    }

    /// Returns `true` only if the paired Android app genuinely holds `ROLE_DIALER` / `level2_role_granted`
    /// and declared `action` in `supportedActions`.
    public func canPerformAction(_ action: CallActionType, for callId: String) -> Bool {
        guard let record = calls.first(where: { $0.callId == callId }) else { return false }
        return record.capabilityLevel == .level2RoleGranted && record.supportedActions.contains(action)
    }

    /// Marks in-flight ringing/active calls as ended safely if the WebSocket disconnects unexpectedly.
    public func handleTransportDisconnected(at date: Date = Date()) {
        for idx in calls.indices {
            if calls[idx].state == .ringing || calls[idx].state == .active {
                calls[idx].state = .ended
                calls[idx].updatedAt = date
                lastSeenStateByCallId[calls[idx].callId] = .ended
            }
        }
    }

    public func clearAll() {
        calls.removeAll()
        lastSeenStateByCallId.removeAll()
    }
}
