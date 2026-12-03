import Foundation

public enum CallState: String, Codable, Equatable, Sendable {
    case ringing
    case active
    case ended
    case missed

    public var displayName: String {
        switch self {
        case .ringing: return "Incoming / Ringing"
        case .active: return "Active Call"
        case .ended: return "Ended"
        case .missed: return "Missed"
        }
    }
}

public enum CallCapabilityLevel: String, Codable, Equatable, Sendable {
    case level1Notifications = "level1_notifications"
    case level2RoleGranted = "level2_role_granted"
}

public enum CallActionType: String, Codable, Equatable, Sendable {
    case answer
    case decline
    case end

    public var displayName: String {
        switch self {
        case .answer: return "Answer"
        case .decline: return "Decline"
        case .end: return "End"
        }
    }
}

/// Call event matching `shared/schemas/call-event.schema.json`.
public struct CallEventPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let callId: String
    public let state: CallState
    public let callerDisplayName: String?
    public let callerNumberMasked: String?
    public let durationSeconds: Int?
    public let capabilityLevel: CallCapabilityLevel
    public let supportedActions: [CallActionType]
    public let audioForwardingSupported: Bool

    public init(
        kind: String = "call_event",
        callId: String,
        state: CallState,
        callerDisplayName: String? = nil,
        callerNumberMasked: String? = nil,
        durationSeconds: Int? = nil,
        capabilityLevel: CallCapabilityLevel = .level1Notifications,
        supportedActions: [CallActionType] = [],
        audioForwardingSupported: Bool = false
    ) {
        self.kind = kind
        self.callId = callId
        self.state = state
        self.callerDisplayName = callerDisplayName
        self.callerNumberMasked = callerNumberMasked
        self.durationSeconds = durationSeconds
        self.capabilityLevel = capabilityLevel
        self.supportedActions = supportedActions
        self.audioForwardingSupported = audioForwardingSupported
    }

    public func validated() -> CallEventPayload? {
        guard kind == "call_event" else { return nil }
        let trimmedId = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, trimmedId.count <= 128 else { return nil }
        guard audioForwardingSupported == false else { return nil }
        if let dur = durationSeconds, dur < 0 { return nil }
        let safeName = callerDisplayName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(128)
            .description
        let safeNumber = callerNumberMasked?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(64)
            .description
        let safeActions = capabilityLevel == .level2RoleGranted ? supportedActions : []
        return CallEventPayload(
            kind: kind,
            callId: trimmedId,
            state: state,
            callerDisplayName: safeName?.isEmpty == true ? nil : safeName,
            callerNumberMasked: safeNumber?.isEmpty == true ? nil : safeNumber,
            durationSeconds: durationSeconds,
            capabilityLevel: capabilityLevel,
            supportedActions: safeActions,
            audioForwardingSupported: false
        )
    }
}

/// Call action request matching `shared/schemas/call-event.schema.json`.
public struct CallActionRequestPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let callId: String
    public let action: CallActionType

    public init(kind: String = "call_action_request", callId: String, action: CallActionType) {
        self.kind = kind
        self.callId = callId
        self.action = action
    }
}
