import CryptoKit
import Foundation

/// Persisted trust metadata for a paired Android device (sensitive tokens stored in separate Keychain entry).
public struct PairedDeviceRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { deviceId }
    public let deviceId: String
    public let displayName: String
    public let model: String
    public let manufacturer: String
    public let osVersion: String
    public let certFingerprint: String
    public let publicKeyBase64: String?
    public let pairedAt: Date
    public var lastSeenAt: Date?

    public init(
        deviceId: String,
        displayName: String,
        model: String,
        manufacturer: String,
        osVersion: String,
        certFingerprint: String,
        publicKeyBase64: String? = nil,
        pairedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.deviceId = deviceId
        self.displayName = displayName
        self.model = model
        self.manufacturer = manufacturer
        self.osVersion = osVersion
        self.certFingerprint = certFingerprint
        self.publicKeyBase64 = publicKeyBase64
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Hashed token state stored in Keychain for single-use refresh rotation & revocation.
public struct IssuedTokenRecord: Codable, Equatable, Sendable {
    public let deviceId: String
    public let accessTokenSha256: String
    public let accessTokenExpiresAtMs: Int64
    public let refreshTokenSha256: String
    public let refreshTokenExpiresAtMs: Int64
    public var previousRefreshTokenSha256: String?

    public init(
        deviceId: String,
        accessTokenSha256: String,
        accessTokenExpiresAtMs: Int64,
        refreshTokenSha256: String,
        refreshTokenExpiresAtMs: Int64,
        previousRefreshTokenSha256: String? = nil
    ) {
        self.deviceId = deviceId
        self.accessTokenSha256 = accessTokenSha256
        self.accessTokenExpiresAtMs = accessTokenExpiresAtMs
        self.refreshTokenSha256 = refreshTokenSha256
        self.refreshTokenExpiresAtMs = refreshTokenExpiresAtMs
        self.previousRefreshTokenSha256 = previousRefreshTokenSha256
    }
}

/// Deterministic connection lifecycle state machine per Phase 2 protocol spec.
public enum ConnectionState: Equatable, Sendable {
    case unpaired
    case disconnected
    case discovering
    case connectingTLS
    case authenticating
    case connected
    case reconnecting(attempt: Int)
    case revoked
    case error(MacConnectError)

    public var label: String {
        switch self {
        case .unpaired: return "No Phone Paired"
        case .disconnected: return "Disconnected"
        case .discovering: return "Discovering on Wi-Fi…"
        case .connectingTLS: return "Establishing TLS 1.3…"
        case .authenticating: return "Authenticating…"
        case .connected: return "Connected"
        case let .reconnecting(attempt): return "Reconnecting (Attempt \(attempt))…"
        case .revoked: return "Device Revoked"
        case .error: return "Connection Error"
        }
    }

    public var isConnected: Bool {
        self == .connected
    }
}

public protocol SessionManagerProtocol: AnyObject, Sendable {
    func loadPairedDevice() throws -> PairedDeviceRecord?
    func savePairedDevice(_ record: PairedDeviceRecord) throws
    func loadIssuedTokens() throws -> IssuedTokenRecord?
    func saveIssuedTokens(_ record: IssuedTokenRecord) throws
    func validateAccessToken(_ token: String, deviceId: String, nowMs: Int64) throws -> Bool
    func revokePairedDevice() throws
    func recordSeenEnvelopeID(_ id: UUID, now: Date) -> Bool
}

/// Manages paired device trust records, hashed token validation/rotation, and replay deduplication.
public final class DeviceSessionManager: SessionManagerProtocol, @unchecked Sendable {
    private static let pairedRecordKey = "paired.primary.device"
    private static let tokenRecordKey = "paired.primary.tokens"

    private let keychain: KeychainStoreProtocol
    private let logger: AppLogger
    private let lock = NSLock()
    private var seenEnvelopeIDs: [UUID: Date] = [:]
    private let replayWindowSeconds: TimeInterval

    public init(
        keychain: KeychainStoreProtocol = KeychainStore(),
        logger: AppLogger = .shared,
        replayWindowSeconds: TimeInterval = 300
    ) {
        self.keychain = keychain
        self.logger = logger
        self.replayWindowSeconds = replayWindowSeconds
    }

    public func loadPairedDevice() throws -> PairedDeviceRecord? {
        try keychain.loadCodable(PairedDeviceRecord.self, account: Self.pairedRecordKey)
    }

    public func savePairedDevice(_ record: PairedDeviceRecord) throws {
        try keychain.saveCodable(record, account: Self.pairedRecordKey)
        logger.log(.info, category: "Session", "Saved paired device prefix=\(record.deviceId.prefix(8))")
    }

    public func loadIssuedTokens() throws -> IssuedTokenRecord? {
        try keychain.loadCodable(IssuedTokenRecord.self, account: Self.tokenRecordKey)
    }

    public func saveIssuedTokens(_ record: IssuedTokenRecord) throws {
        try keychain.saveCodable(record, account: Self.tokenRecordKey)
    }

    public func validateAccessToken(
        _ token: String,
        deviceId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> Bool {
        guard let stored = try loadIssuedTokens(),
              stored.deviceId == deviceId,
              nowMs <= stored.accessTokenExpiresAtMs else {
            return false
        }
        let candidateHash = Self.hashToken(token)
        return Self.constantTimeEqual(candidateHash, stored.accessTokenSha256)
    }

    public func revokePairedDevice() throws {
        try keychain.deleteItem(account: Self.pairedRecordKey)
        try keychain.deleteItem(account: Self.tokenRecordKey)
        lock.lock()
        seenEnvelopeIDs.removeAll()
        lock.unlock()
        logger.log(.info, category: "Session", "Revoked paired device credentials")
    }

    /// Returns `true` if `id` is fresh (not yet seen within the 5-minute replay window), `false` if replayed.
    public func recordSeenEnvelopeID(_ id: UUID, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let cutoff = now.addingTimeInterval(-replayWindowSeconds)
        seenEnvelopeIDs = seenEnvelopeIDs.filter { $0.value >= cutoff }

        if seenEnvelopeIDs[id] != nil {
            return false
        }
        seenEnvelopeIDs[id] = now
        return true
    }

    public static func hashToken(_ token: String) -> String {
        TLSConfigurationProvider.sha256Hex(Data(token.utf8))
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
