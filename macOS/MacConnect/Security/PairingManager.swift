import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Darwin
import Foundation
import Security

/// Pending interactive pairing confirmation surfaced to the macOS UI.
public struct PendingPairingApproval: Identifiable, Sendable {
    public let id: UUID
    public let sourceIP: String
    public let deviceInfo: DeviceInfoPayload
    public let deviceIdPrefix: String

    public init(id: UUID = UUID(), sourceIP: String, deviceInfo: DeviceInfoPayload) {
        self.id = id
        self.sourceIP = sourceIP
        self.deviceInfo = deviceInfo
        self.deviceIdPrefix = String(deviceInfo.deviceId.prefix(8))
    }
}

/// Manages QR challenge generation, per-IP rate limiting, ECDSA proof verification,
/// interactive Mac user confirmation, and token issuance/rotation.
public actor PairingManager {
    public static let challengeTTLMs: Int64 = 120_000
    public static let accessTokenTTLMs: Int64 = 24 * 60 * 60 * 1000
    public static let refreshTokenTTLMs: Int64 = 30 * 24 * 60 * 60 * 1000

    private let identity: MacIdentityManager
    private let sessionManager: SessionManagerProtocol
    private let logger: AppLogger

    private var activeChallenge: (token: String, expiresAtMs: Int64, badAttempts: Int)?
    private var rateLimiter: [String: [Int64]] = [:]
    private var lockedOutUntilMs: [String: Int64] = [:]

    private var pendingApprovalContinuation: CheckedContinuation<Bool, Never>?
    private var pendingApprovalId: UUID?
    private let approvalCallback: @Sendable (PendingPairingApproval?) -> Void

    public init(
        identity: MacIdentityManager,
        sessionManager: SessionManagerProtocol,
        logger: AppLogger = .shared,
        onPendingApprovalChanged: @escaping @Sendable (PendingPairingApproval?) -> Void
    ) {
        self.identity = identity
        self.sessionManager = sessionManager
        self.logger = logger
        self.approvalCallback = onPendingApprovalChanged
    }

    public func generateQRPayload(
        port: UInt16,
        ipOverride: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> QRPayload {
        let ip = ipOverride ?? Self.detectActiveWifiIPv4() ?? "127.0.0.1"
        let challenge = Self.randomBase64URL(byteCount: 16)
        let expiresAtMs = nowMs + Self.challengeTTLMs
        activeChallenge = (token: challenge, expiresAtMs: expiresAtMs, badAttempts: 0)

        logger.log(.info, category: "Pairing", "Generated ephemeral QR challenge (120s TTL) for \(ip):\(port)")
        return QRPayload(
            ip: ip,
            port: port,
            macDeviceId: identity.macDeviceId,
            certFingerprint: identity.certFingerprint,
            challenge: challenge,
            expiresAtMs: expiresAtMs
        )
    }

    public func handlePairingRequest(
        _ request: PairingRequestPayload,
        sourceIP: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async -> (statusCode: Int, response: PairingResponsePayload?, error: ErrorPayload?) {
        // 1. Per-IP sliding-window rate limiting (5 attempts / 60s, 5m lockout)
        if let retryAfter = checkRateLimit(sourceIP: sourceIP, nowMs: nowMs) {
            logger.log(.warning, category: "Security", "Pairing rate-limited for ip=\(sourceIP)")
            return (
                429,
                nil,
                ErrorPayload(
                    code: .rateLimited,
                    category: "auth",
                    message: "Too many pairing attempts. Retry later.",
                    retryable: true,
                    retryAfterMs: retryAfter,
                    details: nil
                )
            )
        }

        // 2. Validate active single-use QR challenge
        guard var current = activeChallenge else {
            return (
                403,
                nil,
                ErrorPayload(
                    code: .challengeExpired,
                    category: "auth",
                    message: "No active pairing QR challenge. Generate a new QR code on your Mac.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        guard nowMs <= current.expiresAtMs else {
            activeChallenge = nil
            return (
                403,
                nil,
                ErrorPayload(
                    code: .challengeExpired,
                    category: "auth",
                    message: "Pairing QR challenge expired.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        guard DeviceSessionManager.constantTimeEqual(request.challenge, current.token) else {
            current.badAttempts += 1
            if current.badAttempts >= 3 {
                activeChallenge = nil
            } else {
                activeChallenge = current
            }
            return (
                403,
                nil,
                ErrorPayload(
                    code: .challengeExpired,
                    category: "auth",
                    message: "Invalid pairing challenge.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        // Single-use: consume challenge immediately upon match
        activeChallenge = nil

        // 3. Verify peer public key fingerprint == deviceId and verify ECDSA proof signature
        guard let pubKeyData = Data(base64Encoded: request.devicePubKeyBase64),
              let sigData = Data(base64Encoded: request.proofSignatureBase64),
              let pubKey = try? P256.Signing.PublicKey(derRepresentation: pubKeyData) else {
            return (
                400,
                nil,
                ErrorPayload(
                    code: .invalidEnvelope,
                    category: "protocol",
                    message: "Malformed ECDSA public key or signature.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        let computedDeviceId = TLSConfigurationProvider.sha256Hex(pubKey.derRepresentation)
        guard DeviceSessionManager.constantTimeEqual(computedDeviceId, request.deviceInfo.deviceId.lowercased()) else {
            return (
                401,
                nil,
                ErrorPayload(
                    code: .unauthorized,
                    category: "auth",
                    message: "deviceId does not match device public key.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        let signedMessage = Data("\(request.challenge)|\(identity.macDeviceId)|\(identity.certFingerprint)".utf8)
        let signatureValid: Bool = {
            if let ecdsaSig = try? P256.Signing.ECDSASignature(derRepresentation: sigData) {
                return pubKey.isValidSignature(ecdsaSig, for: signedMessage)
            }
            return false
        }()
        guard signatureValid else {
            logger.log(.warning, category: "Security", "Pairing proof signature verification failed")
            return (
                401,
                nil,
                ErrorPayload(
                    code: .unauthorized,
                    category: "auth",
                    message: "Invalid pairing proof signature.",
                    retryable: false,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }

        // 4. Require explicit interactive confirmation on Mac UI
        let approved = await requestInteractiveApproval(sourceIP: sourceIP, deviceInfo: request.deviceInfo)
        guard approved else {
            logger.log(.info, category: "Pairing", "User declined pairing for prefix=\(request.deviceInfo.deviceId.prefix(8))")
            return (
                403,
                PairingResponsePayload(
                    approved: false,
                    macDeviceId: identity.macDeviceId,
                    macCertFingerprint: identity.certFingerprint,
                    rejectionReason: "Declined by Mac user."
                ),
                nil
            )
        }

        // 5. Issue tokens and persist trust in Mac Keychain
        let accessToken = Self.randomBase64URL(byteCount: 32)
        let refreshToken = Self.randomBase64URL(byteCount: 32)
        let accessExp = nowMs + Self.accessTokenTTLMs
        let refreshExp = nowMs + Self.refreshTokenTTLMs

        do {
            let record = PairedDeviceRecord(
                deviceId: computedDeviceId,
                displayName: request.deviceInfo.deviceName,
                model: request.deviceInfo.model,
                manufacturer: request.deviceInfo.manufacturer,
                osVersion: request.deviceInfo.osVersion,
                certFingerprint: request.clientCertFingerprint.lowercased(),
                publicKeyBase64: request.devicePubKeyBase64,
                pairedAt: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0),
                lastSeenAt: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
            )
            let tokenRecord = IssuedTokenRecord(
                deviceId: computedDeviceId,
                accessTokenSha256: DeviceSessionManager.hashToken(accessToken),
                accessTokenExpiresAtMs: accessExp,
                refreshTokenSha256: DeviceSessionManager.hashToken(refreshToken),
                refreshTokenExpiresAtMs: refreshExp
            )
            try sessionManager.savePairedDevice(record)
            try sessionManager.saveIssuedTokens(tokenRecord)
            logger.log(.info, category: "Pairing", "Paired device prefix=\(computedDeviceId.prefix(8))")

            return (
                200,
                PairingResponsePayload(
                    approved: true,
                    macDeviceId: identity.macDeviceId,
                    macCertFingerprint: identity.certFingerprint,
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    accessTokenExpiresAtMs: accessExp,
                    refreshTokenExpiresAtMs: refreshExp
                ),
                nil
            )
        } catch {
            return (
                500,
                nil,
                ErrorPayload(
                    code: .internal,
                    category: "system",
                    message: "Failed to persist pairing credentials.",
                    retryable: true,
                    retryAfterMs: nil,
                    details: nil
                )
            )
        }
    }

    public func resolvePendingApproval(approvalId: UUID, approved: Bool) {
        guard pendingApprovalId == approvalId, let cont = pendingApprovalContinuation else { return }
        pendingApprovalId = nil
        pendingApprovalContinuation = nil
        approvalCallback(nil)
        cont.resume(returning: approved)
    }

    public func handleTokenRefresh(
        _ req: AuthRefreshRequestPayload,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> (statusCode: Int, response: AuthRefreshResponsePayload?, error: ErrorPayload?) {
        do {
            guard var stored = try sessionManager.loadIssuedTokens(),
                  stored.deviceId == req.deviceId.lowercased() else {
                return (
                    401,
                    nil,
                    ErrorPayload(code: .unauthorized, category: "auth", message: "Unknown device.", retryable: false, retryAfterMs: nil, details: nil)
                )
            }

            let candidateHash = DeviceSessionManager.hashToken(req.refreshToken)

            // Detect refresh-token reuse -> immediate revocation
            if let prev = stored.previousRefreshTokenSha256,
               DeviceSessionManager.constantTimeEqual(candidateHash, prev) {
                try sessionManager.revokePairedDevice()
                logger.log(.error, category: "Security", "Refresh token reuse detected; revoked trust")
                return (
                    401,
                    nil,
                    ErrorPayload(code: .unauthorized, category: "auth", message: "Refresh token reuse detected; device revoked.", retryable: false, retryAfterMs: nil, details: nil)
                )
            }

            guard nowMs <= stored.refreshTokenExpiresAtMs,
                  DeviceSessionManager.constantTimeEqual(candidateHash, stored.refreshTokenSha256) else {
                return (
                    401,
                    nil,
                    ErrorPayload(code: .unauthorized, category: "auth", message: "Invalid or expired refresh token.", retryable: false, retryAfterMs: nil, details: nil)
                )
            }

            let newAccess = Self.randomBase64URL(byteCount: 32)
            let newRefresh = Self.randomBase64URL(byteCount: 32)
            let newAccessExp = nowMs + Self.accessTokenTTLMs
            let newRefreshExp = nowMs + Self.refreshTokenTTLMs

            stored = IssuedTokenRecord(
                deviceId: stored.deviceId,
                accessTokenSha256: DeviceSessionManager.hashToken(newAccess),
                accessTokenExpiresAtMs: newAccessExp,
                refreshTokenSha256: DeviceSessionManager.hashToken(newRefresh),
                refreshTokenExpiresAtMs: newRefreshExp,
                previousRefreshTokenSha256: stored.refreshTokenSha256
            )
            try sessionManager.saveIssuedTokens(stored)

            return (
                200,
                AuthRefreshResponsePayload(
                    kind: "auth_refresh_response",
                    accessToken: newAccess,
                    refreshToken: newRefresh,
                    accessTokenExpiresAtMs: newAccessExp,
                    refreshTokenExpiresAtMs: newRefreshExp
                ),
                nil
            )
        } catch {
            return (
                500,
                nil,
                ErrorPayload(code: .internal, category: "system", message: "Token refresh failed.", retryable: true, retryAfterMs: nil, details: nil)
            )
        }
    }

    // MARK: - Private Helpers

    private func requestInteractiveApproval(sourceIP: String, deviceInfo: DeviceInfoPayload) async -> Bool {
        if let existing = pendingApprovalContinuation {
            pendingApprovalContinuation = nil
            pendingApprovalId = nil
            existing.resume(returning: false)
        }

        let approval = PendingPairingApproval(sourceIP: sourceIP, deviceInfo: deviceInfo)
        pendingApprovalId = approval.id

        return await withCheckedContinuation { continuation in
            self.pendingApprovalContinuation = continuation
            self.approvalCallback(approval)

            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                await self?.resolvePendingApproval(approvalId: approval.id, approved: false)
            }
        }
    }

    private func checkRateLimit(sourceIP: String, nowMs: Int64) -> Int? {
        if let until = lockedOutUntilMs[sourceIP] {
            if nowMs < until {
                return Int(until - nowMs)
            }
            lockedOutUntilMs.removeValue(forKey: sourceIP)
        }

        let windowStart = nowMs - 60_000
        var hits = (rateLimiter[sourceIP] ?? []).filter { $0 >= windowStart }
        hits.append(nowMs)
        rateLimiter[sourceIP] = hits

        if hits.count > 5 {
            let lockMs: Int64 = 300_000
            lockedOutUntilMs[sourceIP] = nowMs + lockMs
            return Int(lockMs)
        }
        return nil
    }

    public static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func detectActiveWifiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallbackIP: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    let ifName = String(cString: current.pointee.ifa_name)
                    if ifName == "en0" {
                        return ip
                    }
                    if fallbackIP == nil {
                        fallbackIP = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallbackIP
    }

    public static func generateQRImage(from payload: QRPayload) -> NSImage? {
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
