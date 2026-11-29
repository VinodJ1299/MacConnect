import Foundation

/// All 19 message types defined in `shared/protocol/protocol-spec-v1.md` and `envelope.schema.json`.
public enum MessageType: String, Codable, Sendable, CaseIterable {
    case authChallenge = "auth.challenge"
    case authVerify = "auth.verify"
    case authAck = "auth.ack"
    case systemPing = "system.ping"
    case systemPong = "system.pong"
    case systemError = "system.error"
    case deviceInfo = "device.info"
    case telemetryBattery = "telemetry.battery"
    case notificationPosted = "notification.posted"
    case notificationRemoved = "notification.removed"
    case notificationDismissRequest = "notification.dismiss_request"
    case notificationActionRequest = "notification.action_request"
    case notificationFilterPolicy = "notification.filter_policy"
    case fileTransferProgress = "file.transfer_progress"
    case fileTransferControl = "file.transfer_control"
    case clipboardPush = "clipboard.push"
    case clipboardAck = "clipboard.ack"
    case callEvent = "call.event"
    case callActionRequest = "call.action_request"
}

/// Versioned MacConnect protocol envelope (`version == "1.0"`).
public struct ProtocolEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    public static var supportedVersion: String { "1.0" }

    public let id: UUID
    public let type: MessageType
    public let timestamp: Int64
    public let correlationId: UUID?
    public let deviceId: String
    public let version: String
    public let payload: Payload

    public init(
        id: UUID = UUID(),
        type: MessageType,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        correlationId: UUID? = nil,
        deviceId: String,
        version: String = Self.supportedVersion,
        payload: Payload
    ) {
        self.id = id
        self.type = type
        self.timestamp = timestamp
        self.correlationId = correlationId
        self.deviceId = deviceId
        self.version = version
        self.payload = payload
    }

    public func validateBasics() throws {
        guard version == Self.supportedVersion else {
            throw MacConnectError.unsupportedProtocolVersion(version)
        }
        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        guard deviceId.count == 64, deviceId.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            throw MacConnectError.protocolError(
                code: .invalidEnvelope,
                message: "deviceId must be a 64-character lowercase hex SHA-256 fingerprint",
                retryable: false
            )
        }
    }
}

public enum DevicePlatform: String, Codable, Sendable {
    case android
    case macos
}

public enum CallControlRole: String, Codable, Sendable {
    case none
    case dialer
    case callScreening = "call_screening"
}

public struct DeviceCapabilities: Codable, Equatable, Sendable {
    public let wirelessAdb: Bool
    public let notificationSync: Bool
    public let safFiles: Bool
    public let mediaStorePhotos: Bool
    public let callNotifications: Bool
    public let callControlRole: CallControlRole
    public let clipboardPush: Bool

    public init(
        wirelessAdb: Bool,
        notificationSync: Bool,
        safFiles: Bool,
        mediaStorePhotos: Bool,
        callNotifications: Bool,
        callControlRole: CallControlRole,
        clipboardPush: Bool
    ) {
        self.wirelessAdb = wirelessAdb
        self.notificationSync = notificationSync
        self.safFiles = safFiles
        self.mediaStorePhotos = mediaStorePhotos
        self.callNotifications = callNotifications
        self.callControlRole = callControlRole
        self.clipboardPush = clipboardPush
    }
}

public struct DeviceInfoPayload: Codable, Equatable, Sendable {
    public let deviceId: String
    public let platform: DevicePlatform
    public let deviceName: String
    public let manufacturer: String
    public let model: String
    public let osVersion: String
    public let apiLevel: Int?
    public let appVersion: String
    public let capabilities: DeviceCapabilities

    public init(
        deviceId: String,
        platform: DevicePlatform,
        deviceName: String,
        manufacturer: String,
        model: String,
        osVersion: String,
        apiLevel: Int? = nil,
        appVersion: String,
        capabilities: DeviceCapabilities
    ) {
        self.deviceId = deviceId
        self.platform = platform
        self.deviceName = deviceName
        self.manufacturer = manufacturer
        self.model = model
        self.osVersion = osVersion
        self.apiLevel = apiLevel
        self.appVersion = appVersion
        self.capabilities = capabilities
    }
}

public struct ErrorPayload: Codable, Equatable, Sendable {
    public let code: MacConnectErrorCode
    public let category: String
    public let message: String
    public let retryable: Bool
    public let retryAfterMs: Int?
    public let details: [String: String]?
}
