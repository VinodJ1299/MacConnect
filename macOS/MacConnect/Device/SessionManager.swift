import Foundation

/// Persisted trust metadata for a paired Android device (tokens stored separately in Keychain).
public struct PairedDeviceRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { deviceId }
    public let deviceId: String
    public let displayName: String
    public let model: String
    public let manufacturer: String
    public let osVersion: String
    public let certFingerprint: String
    public let pairedAt: Date
    public var lastSeenAt: Date?

    public init(
        deviceId: String,
        displayName: String,
        model: String,
        manufacturer: String,
        osVersion: String,
        certFingerprint: String,
        pairedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.deviceId = deviceId
        self.displayName = displayName
        self.model = model
        self.manufacturer = manufacturer
        self.osVersion = osVersion
        self.certFingerprint = certFingerprint
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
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
    func revokePairedDevice() throws
    func recordSeenEnvelopeID(_ id: UUID, now: Date) -> Bool
}

/// Manages paired device trust records and replay-protection ID deduplication.
public final class DeviceSessionManager: SessionManagerProtocol, @unchecked Sendable {
    private static let pairedRecordKey = "paired.primary.device"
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

    public func revokePairedDevice() throws {
        try keychain.deleteItem(account: Self.pairedRecordKey)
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
}
