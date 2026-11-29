import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import MacConnect

private final class EphemeralKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: Data] = [:]

    func saveData(_ data: Data, account: String) throws {
        lock.lock()
        map[account] = data
        lock.unlock()
    }

    func loadData(account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return map[account]
    }

    func deleteItem(account: String) throws {
        lock.lock()
        map.removeValue(forKey: account)
        lock.unlock()
    }
}

final class PairingAndServerTests: XCTestCase {
    private var testLabel = ""

    override func setUp() {
        super.setUp()
        testLabel = "test.\(UUID().uuidString)"
    }

    override func tearDown() {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        super.tearDown()
    }

    private func makeSignedPairingRequest(
        phoneKey: P256.Signing.PrivateKey,
        qr: QRPayload
    ) throws -> PairingRequestPayload {
        let spki = phoneKey.publicKey.derRepresentation
        let deviceId = TLSConfigurationProvider.sha256Hex(spki)
        let msg = Data("\(qr.challenge)|\(qr.macDeviceId)|\(qr.certFingerprint)".utf8)
        let sig = try phoneKey.signature(for: msg).derRepresentation

        return PairingRequestPayload(
            challenge: qr.challenge,
            devicePubKeyBase64: spki.base64EncodedString(),
            clientCertFingerprint: deviceId,
            proofSignatureBase64: sig.base64EncodedString(),
            deviceInfo: DeviceInfoPayload(
                deviceId: deviceId,
                platform: .android,
                deviceName: "Redmi 12 5G",
                manufacturer: "Xiaomi",
                model: "23076RN4BI",
                osVersion: "15",
                apiLevel: 35,
                appVersion: "1.0.0",
                capabilities: DeviceCapabilities(
                    wirelessAdb: true,
                    notificationSync: false,
                    safFiles: false,
                    mediaStorePhotos: false,
                    callNotifications: false,
                    callControlRole: .none,
                    clipboardPush: false
                )
            )
        )
    }

    func testWebSocketFramingAcceptAndRoundTrip() throws {
        let accept = WebSocketFraming.acceptHeaderValue(forClientKey: "dGhlIHNhbXBsZSBub25jZQ==")
        XCTAssertEqual(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

        let payload = Data("{\"hello\":\"macconnect\"}".utf8)
        let encoded = WebSocketFraming.encodeServerFrame(opcode: .text, payload: payload)
        var buffer = encoded
        let frames = try WebSocketFraming.parseFrames(from: &buffer)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].opcode, .text)
        XCTAssertEqual(frames[0].payload, payload)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testPairingExpiryRateLimitApprovalAndRefreshReuseRevocation() async throws {
        let keychain = EphemeralKeychainStore()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel)
        XCTAssertEqual(identity.macDeviceId.count, 64)
        XCTAssertEqual(identity.certFingerprint, identity.macDeviceId)

        let session = DeviceSessionManager(keychain: keychain)
        let pairing = PairingManager(identity: identity, sessionManager: session) { _ in }
        let phoneKey = P256.Signing.PrivateKey()

        // 1. Expired QR challenge fails with 403 ERR_CHALLENGE_EXPIRED
        let t0: Int64 = 1_795_938_221_000
        let qrExpired = try await pairing.generateQRPayload(port: 51443, ipOverride: "127.0.0.1", nowMs: t0)
        let reqExpired = try makeSignedPairingRequest(phoneKey: phoneKey, qr: qrExpired)
        let expiredRes = await pairing.handlePairingRequest(reqExpired, sourceIP: "10.0.0.2", nowMs: t0 + 120_001)
        XCTAssertEqual(expiredRes.statusCode, 403)
        XCTAssertEqual(expiredRes.error?.code, .challengeExpired)
    }

    func testPairingApprovalAndRefreshReuseRevocation() async throws {
        let keychain = EphemeralKeychainStore()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel)
        let session = DeviceSessionManager(keychain: keychain)

        actor Box {
            weak var manager: PairingManager?
            func set(_ m: PairingManager) { manager = m }
            func approve(_ id: UUID) async { await manager?.resolvePendingApproval(approvalId: id, approved: true) }
        }
        let box = Box()
        let pairing = PairingManager(identity: identity, sessionManager: session) { pending in
            guard let pending else { return }
            Task { await box.approve(pending.id) }
        }
        await box.set(pairing)

        let t0: Int64 = 1_795_938_221_000
        let qr = try await pairing.generateQRPayload(port: 51443, ipOverride: "127.0.0.1", nowMs: t0)
        let phoneKey = P256.Signing.PrivateKey()
        let req = try makeSignedPairingRequest(phoneKey: phoneKey, qr: qr)

        let res = await pairing.handlePairingRequest(req, sourceIP: "10.0.0.4", nowMs: t0 + 100)
        XCTAssertEqual(res.statusCode, 200)
        XCTAssertEqual(res.response?.approved, true)
        let access1 = try XCTUnwrap(res.response?.accessToken)
        let refresh1 = try XCTUnwrap(res.response?.refreshToken)
        let phoneDeviceId = req.deviceInfo.deviceId

        XCTAssertTrue(try session.validateAccessToken(access1, deviceId: phoneDeviceId, nowMs: t0 + 1000))

        // Rotate refresh token
        let refreshRes = await pairing.handleTokenRefresh(
            AuthRefreshRequestPayload(kind: "auth_refresh_request", deviceId: phoneDeviceId, refreshToken: refresh1),
            nowMs: t0 + 2000
        )
        XCTAssertEqual(refreshRes.statusCode, 200)
        XCTAssertNotEqual(refreshRes.response?.refreshToken, refresh1)

        // Reuse of old refresh1 must revoke device!
        let reuseRes = await pairing.handleTokenRefresh(
            AuthRefreshRequestPayload(kind: "auth_refresh_request", deviceId: phoneDeviceId, refreshToken: refresh1),
            nowMs: t0 + 3000
        )
        XCTAssertEqual(reuseRes.statusCode, 401)
        XCTAssertNil(try session.loadPairedDevice())

        // Rate limit test (> 5 attempts in 60s -> 429)
        for idx in 1...6 {
            let rateRes = await pairing.handlePairingRequest(req, sourceIP: "10.0.0.99", nowMs: t0 + Int64(idx * 100))
            if idx <= 5 {
                XCTAssertEqual(rateRes.statusCode, 403)
            } else {
                XCTAssertEqual(rateRes.statusCode, 429)
                XCTAssertEqual(rateRes.error?.code, .rateLimited)
            }
        }
    }

    func testLiveTLS13LoopbackPairingPinningAndWebSocketAuth() async throws {
        let keychain = EphemeralKeychainStore()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel)
        let session = DeviceSessionManager(keychain: keychain)

        actor Box {
            weak var manager: PairingManager?
            func set(_ m: PairingManager) { manager = m }
            func approve(_ id: UUID) async { await manager?.resolvePendingApproval(approvalId: id, approved: true) }
        }
        let box = Box()
        let pairing = PairingManager(identity: identity, sessionManager: session) { pending in
            guard let pending else { return }
            Task { await box.approve(pending.id) }
        }
        await box.set(pairing)

        let connectedExp = expectation(description: "WSS authenticated & connected")
        let pongExp = expectation(description: "Heartbeat RTT received")
        let readyExp = expectation(description: "Server listener ready")
        final class PortBox: @unchecked Sendable { var value: UInt16 = 0 }
        let portBox = PortBox()

        let server = MacServer(
            identity: identity,
            pairingManager: pairing,
            sessionManager: session,
            callbacks: MacServer.Callbacks(
                onListenerReady: { port in
                    portBox.value = port
                    readyExp.fulfill()
                },
                onListenerFailed: { err in XCTFail("Server failed: \(err)") },
                onClientStateChanged: { state in
                    if state == .connected { connectedExp.fulfill() }
                },
                onDeviceInfoUpdated: { _ in },
                onHeartbeatRTT: { _ in pongExp.fulfill() },
                onPeerRevoked: {}
            )
        )
        try server.start(preferredPort: 0, advertiseBonjour: false)
        defer { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)
        let boundPort = portBox.value
        XCTAssertGreaterThan(boundPort, 0)

        // 1. Wrong pin must fail TLS handshake
        let wrongPinConfig = TLSConfigurationProvider(expectedLeafKeySHA256Hex: String(repeating: "0", count: 64))
        let badConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: boundPort)!, using: NWParameters(tls: wrongPinConfig.makeTLSOptions()))
        let badFailed = expectation(description: "Wrong pin rejected")
        badConn.stateUpdateHandler = { state in
            if case .failed = state { badFailed.fulfill() }
            if case .waiting = state { badFailed.fulfill() }
        }
        badConn.start(queue: DispatchQueue(label: "test.badpin"))
        await fulfillment(of: [badFailed], timeout: 5.0)
        badConn.cancel()

        // 2. Valid pin + POST /v1/pair/request over TLS 1.3
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let qr = try await pairing.generateQRPayload(port: boundPort, ipOverride: "127.0.0.1", nowMs: nowMs)
        let phoneKey = P256.Signing.PrivateKey()
        let pairReq = try makeSignedPairingRequest(phoneKey: phoneKey, qr: qr)
        let pairBody = try JSONEncoder().encode(pairReq)

        let goodTLS = TLSConfigurationProvider(expectedLeafKeySHA256Hex: identity.certFingerprint)
        let httpRespData = try await sendTLSHTTP(
            host: "127.0.0.1",
            port: boundPort,
            tls: goodTLS,
            rawHTTP: "POST /v1/pair/request HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.count)\r\nConnection: close\r\n\r\n"
        ) { pairBody }

        let pairResp = try JSONDecoder().decode(PairingResponsePayload.self, from: httpRespData)
        XCTAssertTrue(pairResp.approved)
        let accessToken = try XCTUnwrap(pairResp.accessToken)

        // 3. Upgrade to WSS /v1/ws, complete auth.challenge -> auth.verify -> auth.ack, and ping -> pong
        let wsConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: boundPort)!, using: NWParameters(tls: goodTLS.makeTLSOptions()))
        let wsQueue = DispatchQueue(label: "test.wss")
        let wsReady = expectation(description: "WSS TCP+TLS ready")
        wsConn.stateUpdateHandler = { state in
            if case .ready = state { wsReady.fulfill() }
        }
        wsConn.start(queue: wsQueue)
        await fulfillment(of: [wsReady], timeout: 5.0)
        defer { wsConn.cancel() }

        let upgrade = "GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(pairReq.deviceInfo.deviceId)\r\n\r\n"
        wsConn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in })

        // Read HTTP 101 + auth.challenge frame
        var wsBuf = try await receiveHTTPHeaderAndRemainder(on: wsConn)
        var frames: [WebSocketFrame] = []
        while frames.isEmpty {
            let chunk = try await receiveChunk(on: wsConn)
            wsBuf.append(chunk)
            frames = try WebSocketFraming.parseFrames(from: &wsBuf)
        }
        let challengeEnv = try JSONDecoder().decode(ProtocolEnvelope<AuthChallengePayload>.self, from: frames[0].payload)
        XCTAssertEqual(challengeEnv.type, .authChallenge)

        let tsNow = Int64(Date().timeIntervalSince1970 * 1000)
        let authMsg = Data("\(challengeEnv.payload.nonce)|\(pairReq.deviceInfo.deviceId)|\(tsNow)".utf8)
        let authSig = try phoneKey.signature(for: authMsg).derRepresentation.base64EncodedString()
        let verifyEnv = ProtocolEnvelope(
            type: .authVerify,
            timestamp: tsNow,
            correlationId: challengeEnv.id,
            deviceId: pairReq.deviceInfo.deviceId,
            payload: AuthVerifyPayload(
                nonce: challengeEnv.payload.nonce,
                clientTimestampMs: tsNow,
                signatureBase64: authSig,
                deviceInfo: pairReq.deviceInfo
            )
        )
        wsConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(verifyEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [connectedExp], timeout: 5.0)

        // Send system.ping -> expect system.pong callback
        let pingEnv = ProtocolEnvelope(
            type: .systemPing,
            timestamp: tsNow,
            deviceId: pairReq.deviceInfo.deviceId,
            payload: PingPayload(kind: "ping", seq: 1, sentAtMs: tsNow)
        )
        wsConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(pingEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [pongExp], timeout: 5.0)
    }

    private static func encodeMaskedClientFrame(_ payload: Data) -> Data {
        var frame = Data([0x81])
        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        }
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        frame.append(contentsOf: mask)
        for (idx, b) in payload.enumerated() {
            frame.append(b ^ mask[idx % 4])
        }
        return frame
    }

    private func sendTLSHTTP(
        host: String,
        port: UInt16,
        tls: TLSConfigurationProvider,
        rawHTTP: String,
        bodyProvider: () -> Data
    ) async throws -> Data {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        let q = DispatchQueue(label: "test.http.\(UUID().uuidString)")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: cont.resume()
                case .failed(let e): cont.resume(throwing: e)
                default: break
                }
            }
            conn.start(queue: q)
        }
        defer { conn.cancel() }

        var payload = Data(rawHTTP.utf8)
        payload.append(bodyProvider())
        conn.send(content: payload, completion: .contentProcessed { _ in })

        var all = Data()
        while true {
            let chunk: Data? = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, err in
                    if let err { cont.resume(throwing: err); return }
                    if let data, !data.isEmpty { cont.resume(returning: data); return }
                    if isComplete { cont.resume(returning: nil); return }
                    cont.resume(returning: Data())
                }
            }
            guard let chunk else { break }
            all.append(chunk)
        }
        let sep = Data("\r\n\r\n".utf8)
        guard let r = all.range(of: sep) else {
            throw NSError(domain: "TestHTTP", code: 1)
        }
        return Data(all[r.upperBound...])
    }

    private func receiveHTTPHeaderAndRemainder(on conn: NWConnection) async throws -> Data {
        var buf = Data()
        let sep = Data("\r\n\r\n".utf8)
        while buf.range(of: sep) == nil {
            buf.append(try await receiveChunk(on: conn))
        }
        let r = buf.range(of: sep)!
        return Data(buf[r.upperBound...])
    }

    private func receiveChunk(on conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, err in
                if let err { cont.resume(throwing: err); return }
                cont.resume(returning: data ?? Data())
            }
        }
    }
}
