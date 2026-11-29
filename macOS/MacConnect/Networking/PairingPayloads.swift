import Foundation

// MARK: - Pairing Payloads (`shared/schemas/pairing.schema.json`)

public struct QRPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let v: String
    public let ip: String
    public let port: UInt16
    public let macDeviceId: String
    public let certFingerprint: String
    public let challenge: String
    public let expiresAtMs: Int64

    public init(
        kind: String = "qr_payload",
        v: String = "1.0",
        ip: String,
        port: UInt16,
        macDeviceId: String,
        certFingerprint: String,
        challenge: String,
        expiresAtMs: Int64
    ) {
        self.kind = kind
        self.v = v
        self.ip = ip
        self.port = port
        self.macDeviceId = macDeviceId
        self.certFingerprint = certFingerprint
        self.challenge = challenge
        self.expiresAtMs = expiresAtMs
    }
}

public struct PairingRequestPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let challenge: String
    public let devicePubKeyBase64: String
    public let clientCertFingerprint: String
    public let proofSignatureBase64: String
    public let deviceInfo: DeviceInfoPayload

    public init(
        kind: String = "pairing_request",
        challenge: String,
        devicePubKeyBase64: String,
        clientCertFingerprint: String,
        proofSignatureBase64: String,
        deviceInfo: DeviceInfoPayload
    ) {
        self.kind = kind
        self.challenge = challenge
        self.devicePubKeyBase64 = devicePubKeyBase64
        self.clientCertFingerprint = clientCertFingerprint
        self.proofSignatureBase64 = proofSignatureBase64
        self.deviceInfo = deviceInfo
    }
}

public struct PairingResponsePayload: Codable, Equatable, Sendable {
    public let kind: String
    public let approved: Bool
    public let macDeviceId: String
    public let macCertFingerprint: String
    public let accessToken: String?
    public let refreshToken: String?
    public let accessTokenExpiresAtMs: Int64?
    public let refreshTokenExpiresAtMs: Int64?
    public let rejectionReason: String?

    public init(
        kind: String = "pairing_response",
        approved: Bool,
        macDeviceId: String,
        macCertFingerprint: String,
        accessToken: String? = nil,
        refreshToken: String? = nil,
        accessTokenExpiresAtMs: Int64? = nil,
        refreshTokenExpiresAtMs: Int64? = nil,
        rejectionReason: String? = nil
    ) {
        self.kind = kind
        self.approved = approved
        self.macDeviceId = macDeviceId
        self.macCertFingerprint = macCertFingerprint
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accessTokenExpiresAtMs = accessTokenExpiresAtMs
        self.refreshTokenExpiresAtMs = refreshTokenExpiresAtMs
        self.rejectionReason = rejectionReason
    }
}

// MARK: - Auth Payloads (`shared/schemas/auth.schema.json`)

public struct AuthChallengePayload: Codable, Equatable, Sendable {
    public let kind: String
    public let nonce: String
    public let serverTimestampMs: Int64
    public let expiresAtMs: Int64

    public init(kind: String = "auth_challenge", nonce: String, serverTimestampMs: Int64, expiresAtMs: Int64) {
        self.kind = kind
        self.nonce = nonce
        self.serverTimestampMs = serverTimestampMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct AuthVerifyPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let nonce: String
    public let clientTimestampMs: Int64
    public let signatureBase64: String
    public let deviceInfo: DeviceInfoPayload

    public init(
        kind: String = "auth_verify",
        nonce: String,
        clientTimestampMs: Int64,
        signatureBase64: String,
        deviceInfo: DeviceInfoPayload
    ) {
        self.kind = kind
        self.nonce = nonce
        self.clientTimestampMs = clientTimestampMs
        self.signatureBase64 = signatureBase64
        self.deviceInfo = deviceInfo
    }
}

public struct AuthAckPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let authenticated: Bool
    public let sessionId: UUID
    public let grantedScopes: [String]

    public init(kind: String = "auth_ack", authenticated: Bool, sessionId: UUID, grantedScopes: [String]) {
        self.kind = kind
        self.authenticated = authenticated
        self.sessionId = sessionId
        self.grantedScopes = grantedScopes
    }
}

public struct AuthRefreshRequestPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let deviceId: String
    public let refreshToken: String
}

public struct AuthRefreshResponsePayload: Codable, Equatable, Sendable {
    public let kind: String
    public let accessToken: String
    public let refreshToken: String
    public let accessTokenExpiresAtMs: Int64
    public let refreshTokenExpiresAtMs: Int64
}

public struct AuthRevokePayload: Codable, Equatable, Sendable {
    public let kind: String
    public let deviceId: String
    public let reason: String
}

// MARK: - Heartbeat Payloads (`shared/schemas/heartbeat.schema.json`)

public struct PingPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let seq: Int
    public let sentAtMs: Int64
}

public struct PongPayload: Codable, Equatable, Sendable {
    public let kind: String
    public let seq: Int
    public let sentAtMs: Int64
    public let receivedAtMs: Int64
    public let rttMs: Int
    public let sessionState: String
}
