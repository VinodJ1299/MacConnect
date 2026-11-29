import Foundation

/// Standardized Phase 2 protocol error codes matching `shared/schemas/error.schema.json`.
public enum MacConnectErrorCode: String, Codable, Sendable, CaseIterable {
    case invalidEnvelope = "ERR_INVALID_ENVELOPE"
    case unsupportedVersion = "ERR_UNSUPPORTED_VERSION"
    case unauthorized = "ERR_UNAUTHORIZED"
    case challengeExpired = "ERR_CHALLENGE_EXPIRED"
    case rateLimited = "ERR_RATE_LIMITED"
    case pairingRejected = "ERR_PAIRING_REJECTED"
    case permissionMissing = "ERR_PERMISSION_MISSING"
    case capabilityUnsupported = "ERR_CAPABILITY_UNSUPPORTED"
    case transferConflict = "ERR_TRANSFER_CONFLICT"
    case transferChecksum = "ERR_TRANSFER_CHECKSUM"
    case notFound = "ERR_NOT_FOUND"
    case `internal` = "ERR_INTERNAL"
}

/// Typed application error hierarchy for networking, security, and local runtime failures.
public enum MacConnectError: LocalizedError, Equatable, Sendable {
    case protocolError(code: MacConnectErrorCode, message: String, retryable: Bool)
    case unsupportedProtocolVersion(String)
    case tlsPinningFailed(reason: String)
    case localNetworkDenied
    case keychainFailure(status: Int32, operation: String)
    case discoveryFailed(reason: String)
    case connectionFailed(reason: String)
    case notPaired
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case let .protocolError(code, message, _):
            return "[\(code.rawValue)] \(message)"
        case let .unsupportedProtocolVersion(version):
            return "Unsupported MacConnect protocol version: \(version)"
        case let .tlsPinningFailed(reason):
            return "TLS certificate verification failed: \(reason)"
        case .localNetworkDenied:
            return "Local network access is unavailable or denied. Allow Local Network access for MacConnect in System Settings."
        case let .keychainFailure(status, operation):
            return "Keychain \(operation) failed (OSStatus \(status))."
        case let .discoveryFailed(reason):
            return "Bonjour discovery failed: \(reason)"
        case let .connectionFailed(reason):
            return "Connection failed: \(reason)"
        case .notPaired:
            return "No paired Android device is configured."
        case let .invalidInput(reason):
            return "Invalid input: \(reason)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case let .protocolError(_, _, retryable):
            return retryable
        case .discoveryFailed, .connectionFailed:
            return true
        case .unsupportedProtocolVersion, .tlsPinningFailed, .localNetworkDenied,
             .keychainFailure, .notPaired, .invalidInput:
            return false
        }
    }
}
