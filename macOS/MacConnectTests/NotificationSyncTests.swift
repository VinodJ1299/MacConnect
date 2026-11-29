import CryptoKit
import Foundation
import Network
import XCTest
@testable import MacConnect

private final class NotificationTestKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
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

final class NotificationSyncTests: XCTestCase {
    private var testLabel = ""
    private var defaultsSuiteName = ""
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        testLabel = "test.notes.\(UUID().uuidString)"
        defaultsSuiteName = "com.macconnect.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        testDefaults.removePersistentDomain(forName: defaultsSuiteName)
        testDefaults = nil
        super.tearDown()
    }

    func testSchemaPayloadsRoundTripEncoding() throws {
        let action = NotificationActionPayload(
            actionId: "reply-0",
            title: "Reply",
            hasRemoteInput: true,
            remoteInputLabel: "Message"
        )
        let posted = NotificationPostedPayload(
            notificationKey: "0|com.whatsapp|1|null|100",
            packageName: "com.whatsapp",
            appName: "WhatsApp",
            postTimeMs: 1_760_000_000_000,
            title: "Alice",
            body: "See you at 5",
            category: "msg",
            isSensitiveRedacted: false,
            isOngoing: false,
            isClearable: true,
            actions: [action]
        )
        let envelope = ProtocolEnvelope(
            type: .notificationPosted,
            timestamp: 1_760_000_000_001,
            deviceId: String(repeating: "a", count: 64),
            payload: posted
        )
        let data = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(ProtocolEnvelope<NotificationPostedPayload>.self, from: data)
        XCTAssertEqual(decoded.type, .notificationPosted)
        XCTAssertEqual(decoded.payload, posted)

        let removed = NotificationRemovedPayload(
            notificationKey: posted.notificationKey,
            packageName: posted.packageName,
            reason: .macDismissed
        )
        let remData = try JSONEncoder().encode(removed)
        let decodedRem = try JSONDecoder().decode(NotificationRemovedPayload.self, from: remData)
        XCTAssertEqual(decodedRem.reason, .macDismissed)
        XCTAssertEqual(decodedRem.kind, "notification_removed")

        let policy = NotificationFilterPolicyPayload(
            mode: .allowOnly,
            packages: ["com.whatsapp"],
            maskSensitiveContent: true
        )
        let policyData = try JSONEncoder().encode(policy)
        let decodedPolicy = try JSONDecoder().decode(NotificationFilterPolicyPayload.self, from: policyData)
        XCTAssertEqual(decodedPolicy.mode, .allowOnly)
        XCTAssertTrue(decodedPolicy.maskSensitiveContent)
        XCTAssertEqual(decodedPolicy.packages, ["com.whatsapp"])
    }

    @MainActor
    func testNotificationStoreDeduplicatesReconnectSnapshotsAndAppliesUpdates() {
        let store = NotificationStore(defaults: testDefaults)
        let note = NotificationPostedPayload(
            notificationKey: "k1",
            packageName: "com.example.chat",
            appName: "Chat",
            postTimeMs: 1_000,
            title: "Bob",
            body: "Hello",
            isSensitiveRedacted: false,
            isOngoing: false,
            isClearable: true,
            actions: []
        )

        XCTAssertTrue(store.handlePosted(note))
        XCTAssertFalse(store.handlePosted(note)) // Reconnect duplicate suppressed
        XCTAssertEqual(store.notifications.count, 1)
        XCTAssertEqual(store.deduplicatedSkipCount, 1)

        // Updated body with same key must update in place and trigger alert
        let updated = NotificationPostedPayload(
            notificationKey: "k1",
            packageName: "com.example.chat",
            appName: "Chat",
            postTimeMs: 2_000,
            title: "Bob",
            body: "Second line",
            isSensitiveRedacted: false,
            isOngoing: false,
            isClearable: true,
            actions: []
        )
        XCTAssertTrue(store.handlePosted(updated))
        XCTAssertEqual(store.notifications.count, 1)
        XCTAssertEqual(store.notifications.first?.payload.body, "Second line")
    }

    @MainActor
    func testNotificationStoreFilteringMaskingAndRemoval() {
        let store = NotificationStore(defaults: testDefaults)
        let sms = NotificationPostedPayload(
            notificationKey: "k-sms",
            packageName: "com.google.android.apps.messaging",
            appName: "Messages",
            postTimeMs: 2_000,
            title: "Bank OTP",
            body: "Secret OTP content",
            isSensitiveRedacted: false,
            isOngoing: false,
            isClearable: true,
            actions: [NotificationActionPayload(actionId: "r0", title: "Reply", hasRemoteInput: true)]
        )
        let game = NotificationPostedPayload(
            notificationKey: "k-game",
            packageName: "com.noisy.game",
            appName: "Noisy Game",
            postTimeMs: 1_000,
            title: "Daily Reward",
            body: "Come back!",
            isSensitiveRedacted: false,
            isOngoing: false,
            isClearable: true
        )

        XCTAssertTrue(store.handlePosted(sms))
        XCTAssertTrue(store.handlePosted(game))
        XCTAssertEqual(store.notifications.count, 2)

        // Search filter
        store.searchQuery = "Bank"
        XCTAssertEqual(store.filteredNotifications.map(\.id), ["k-sms"])
        store.searchQuery = ""

        // Mute game package
        store.togglePackage("com.noisy.game")
        XCTAssertEqual(store.notifications.map(\.id), ["k-sms"])
        XCTAssertFalse(store.handlePosted(game))

        // Mask sensitive content locally
        store.setMaskSensitiveContent(true)
        XCTAssertTrue(store.notifications[0].payload.isSensitiveRedacted)
        XCTAssertEqual(store.notifications[0].payload.body, "Notification content hidden by MacConnect privacy filter")
        XCTAssertTrue(store.notifications[0].replyActions.isEmpty)

        // Removal clears item
        store.handleRemoved(
            NotificationRemovedPayload(
                notificationKey: "k-sms",
                packageName: "com.google.android.apps.messaging",
                reason: .userDismissed
            )
        )
        XCTAssertTrue(store.notifications.isEmpty)
    }

    func testLiveMacServerRejectsUnauthenticatedNotificationAndRoutesAuthenticatedSync() async throws {
        let keychain = NotificationTestKeychainStore()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel)
        let session = DeviceSessionManager(keychain: keychain)
        let logger = AppLogger.shared

        actor Approver {
            weak var manager: PairingManager?
            func set(_ m: PairingManager) { manager = m }
            func approve(_ id: UUID) async { await manager?.resolvePendingApproval(approvalId: id, approved: true) }
        }
        let approver = Approver()
        let pairing = PairingManager(identity: identity, sessionManager: session, logger: logger) { pending in
            guard let pending else { return }
            Task { await approver.approve(pending.id) }
        }
        await approver.set(pairing)

        let readyExp = expectation(description: "Server ready")
        let connectedExp = expectation(description: "Client authenticated")
        let postedExp = expectation(description: "notification.posted received")
        let removedExp = expectation(description: "notification.removed received")

        final class SyncCapture: @unchecked Sendable {
            let lock = NSLock()
            var port: UInt16 = 0
            var posted: [NotificationPostedPayload] = []
            var removed: [NotificationRemovedPayload] = []
        }
        let capture = SyncCapture()

        let server = MacServer(
            identity: identity,
            pairingManager: pairing,
            sessionManager: session,
            logger: logger,
            callbacks: MacServer.Callbacks(
                onListenerReady: { port in
                    capture.lock.lock()
                    capture.port = port
                    capture.lock.unlock()
                    readyExp.fulfill()
                },
                onListenerFailed: { err in XCTFail("Listener error: \(err)") },
                onClientStateChanged: { state in
                    if state == .connected { connectedExp.fulfill() }
                },
                onDeviceInfoUpdated: { _ in },
                onHeartbeatRTT: { _ in },
                onPeerRevoked: {},
                onNotificationPosted: { payload in
                    capture.lock.lock()
                    capture.posted.append(payload)
                    capture.lock.unlock()
                    postedExp.fulfill()
                },
                onNotificationRemoved: { payload in
                    capture.lock.lock()
                    capture.removed.append(payload)
                    capture.lock.unlock()
                    removedExp.fulfill()
                }
            )
        )
        try server.start(preferredPort: 0, advertiseBonjour: false)
        defer { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)
        let port = capture.port

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let qr = try await pairing.generateQRPayload(port: port, ipOverride: "127.0.0.1", nowMs: nowMs)
        let phoneKey = P256.Signing.PrivateKey()
        let spki = phoneKey.publicKey.derRepresentation
        let deviceId = TLSConfigurationProvider.sha256Hex(spki)
        let pairMsg = Data("\(qr.challenge)|\(qr.macDeviceId)|\(qr.certFingerprint)".utf8)
        let pairSig = try phoneKey.signature(for: pairMsg).derRepresentation.base64EncodedString()
        let deviceInfo = DeviceInfoPayload(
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
                notificationSync: true,
                safFiles: false,
                mediaStorePhotos: false,
                callNotifications: false,
                callControlRole: .none,
                clipboardPush: false
            )
        )
        let pairReq = PairingRequestPayload(
            challenge: qr.challenge,
            devicePubKeyBase64: spki.base64EncodedString(),
            clientCertFingerprint: deviceId,
            proofSignatureBase64: pairSig,
            deviceInfo: deviceInfo
        )
        let pairBody = try JSONEncoder().encode(pairReq)
        let tlsConfig = TLSConfigurationProvider(expectedLeafKeySHA256Hex: identity.certFingerprint)
        let pairRespData = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "POST /v1/pair/request HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.count)\r\nConnection: close\r\n\r\n",
            body: pairBody
        )
        let pairResp = try JSONDecoder().decode(PairingResponsePayload.self, from: pairRespData)
        let accessToken = try XCTUnwrap(pairResp.accessToken)

        // 1. Pre-auth notification.posted MUST be rejected with WebSocket close code 4001 and never forwarded
        let unauthConn = try await openTLSWSS(port: port, tls: tlsConfig, token: accessToken, deviceId: deviceId)
        defer { unauthConn.cancel() }
        var unauthBuf = try await receiveHTTPHeaderAndRemainder(on: unauthConn)
        _ = try await receiveNextFrame(on: unauthConn, buffer: &unauthBuf) // auth.challenge ignored

        let secretTitle = "PRIVATE_UNAUTH_TITLE_9988"
        let secretBody = "PRIVATE_UNAUTH_BODY_7766"
        let unauthNote = ProtocolEnvelope(
            type: .notificationPosted,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: NotificationPostedPayload(
                notificationKey: "unauth-k1",
                packageName: "com.example.secret",
                appName: "Secret",
                postTimeMs: nowMs,
                title: secretTitle,
                body: secretBody,
                isSensitiveRedacted: false,
                isOngoing: false,
                isClearable: true
            )
        )
        unauthConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(unauthNote)), completion: .contentProcessed { _ in })
        let closeFrame = try await receiveNextFrame(on: unauthConn, buffer: &unauthBuf)
        XCTAssertEqual(closeFrame.opcode, .close)
        let closeCode = (UInt16(closeFrame.payload[0]) << 8) | UInt16(closeFrame.payload[1])
        XCTAssertEqual(closeCode, 4001)
        XCTAssertTrue(capture.posted.isEmpty)

        // 2. Authenticated WSS session: auth.verify -> notification.posted -> Mac dismiss_request -> notification.removed
        let authConn = try await openTLSWSS(port: port, tls: tlsConfig, token: accessToken, deviceId: deviceId)
        defer { authConn.cancel() }
        var authBuf = try await receiveHTTPHeaderAndRemainder(on: authConn)
        let challengeFrame = try await receiveNextFrame(on: authConn, buffer: &authBuf)
        let challengeEnv = try JSONDecoder().decode(ProtocolEnvelope<AuthChallengePayload>.self, from: challengeFrame.payload)

        let tsVerify = Int64(Date().timeIntervalSince1970 * 1000)
        let authMsg = Data("\(challengeEnv.payload.nonce)|\(deviceId)|\(tsVerify)".utf8)
        let authSig = try phoneKey.signature(for: authMsg).derRepresentation.base64EncodedString()
        let verifyEnv = ProtocolEnvelope(
            type: .authVerify,
            timestamp: tsVerify,
            correlationId: challengeEnv.id,
            deviceId: deviceId,
            payload: AuthVerifyPayload(
                nonce: challengeEnv.payload.nonce,
                clientTimestampMs: tsVerify,
                signatureBase64: authSig,
                deviceInfo: deviceInfo
            )
        )
        authConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(verifyEnv)), completion: .contentProcessed { _ in })
        let ackFrame = try await receiveNextFrame(on: authConn, buffer: &authBuf)
        let ackEnv = try JSONDecoder().decode(ProtocolEnvelope<AuthAckPayload>.self, from: ackFrame.payload)
        XCTAssertTrue(ackEnv.payload.authenticated)
        XCTAssertTrue(ackEnv.payload.grantedScopes.contains("notifications"))
        await fulfillment(of: [connectedExp], timeout: 5.0)

        let liveTitle = "SUPER_SECRET_TITLE_ALPHA"
        let liveBody = "SUPER_SECRET_BODY_OMEGA"
        let postedEnv = ProtocolEnvelope(
            type: .notificationPosted,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: NotificationPostedPayload(
                notificationKey: "live-note-1",
                packageName: "com.example.msg",
                appName: "Messenger",
                postTimeMs: tsVerify,
                title: liveTitle,
                body: liveBody,
                isSensitiveRedacted: false,
                isOngoing: false,
                isClearable: true,
                actions: [NotificationActionPayload(actionId: "reply-0", title: "Reply", hasRemoteInput: true, remoteInputLabel: "Type")]
            )
        )
        authConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(postedEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [postedExp], timeout: 5.0)
        XCTAssertEqual(capture.posted.first?.notificationKey, "live-note-1")
        XCTAssertEqual(capture.posted.first?.actions.first?.hasRemoteInput, true)

        // Mac -> Phone dismiss request
        let sentDismiss = server.sendNotificationEnvelope(
            type: .notificationDismissRequest,
            payload: NotificationDismissRequestPayload(notificationKey: "live-note-1")
        )
        XCTAssertTrue(sentDismiss)
        let dismissFrame = try await receiveNextFrame(on: authConn, buffer: &authBuf)
        let decodedDismiss = try JSONDecoder().decode(ProtocolEnvelope<NotificationDismissRequestPayload>.self, from: dismissFrame.payload)
        XCTAssertEqual(decodedDismiss.type, .notificationDismissRequest)
        XCTAssertEqual(decodedDismiss.payload.notificationKey, "live-note-1")

        // Phone -> Mac notification.removed confirmation
        let remEnv = ProtocolEnvelope(
            type: .notificationRemoved,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: NotificationRemovedPayload(
                notificationKey: "live-note-1",
                packageName: "com.example.msg",
                reason: .macDismissed
            )
        )
        authConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(remEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [removedExp], timeout: 5.0)
        XCTAssertEqual(capture.removed.first?.reason, .macDismissed)

        // Ensure logs NEVER contain sensitive notification title/body
        let joinedLogs = logger.recentEntries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(joinedLogs.contains(liveTitle))
        XCTAssertFalse(joinedLogs.contains(liveBody))
        XCTAssertFalse(joinedLogs.contains(secretTitle))
        XCTAssertFalse(joinedLogs.contains(secretBody))
    }

    // MARK: - Helpers

    private func openTLSWSS(port: UInt16, tls: TLSConfigurationProvider, token: String, deviceId: String) async throws -> NWConnection {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        let queue = DispatchQueue(label: "test.note.wss.\(UUID().uuidString)")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: cont.resume()
                case .failed(let err): cont.resume(throwing: err)
                default: break
                }
            }
            conn.start(queue: queue)
        }
        let upgrade = "GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(token)\r\nX-MacConnect-Device-Id: \(deviceId)\r\n\r\n"
        conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in })
        return conn
    }

    private func sendTLSHTTP(port: UInt16, tls: TLSConfigurationProvider, rawHTTP: String, body: Data) async throws -> Data {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        let queue = DispatchQueue(label: "test.note.http.\(UUID().uuidString)")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: cont.resume()
                case .failed(let err): cont.resume(throwing: err)
                default: break
                }
            }
            conn.start(queue: queue)
        }
        defer { conn.cancel() }
        var full = Data(rawHTTP.utf8)
        full.append(body)
        conn.send(content: full, completion: .contentProcessed { _ in })

        var collected = Data()
        while true {
            let chunk = try await receiveChunk(on: conn)
            if chunk.isEmpty { break }
            collected.append(chunk)
        }
        if let sep = collected.range(of: Data("\r\n\r\n".utf8)) {
            return Data(collected[sep.upperBound...])
        }
        return collected
    }

    private func receiveNextFrame(on conn: NWConnection, buffer: inout Data) async throws -> WebSocketFrame {
        while true {
            let parsed = try WebSocketFraming.parseFrames(from: &buffer)
            if let first = parsed.first {
                return first
            }
            let chunk = try await receiveChunk(on: conn)
            guard !chunk.isEmpty else {
                throw MacConnectError.connectionFailed(reason: "Unexpected EOF waiting for WebSocket frame")
            }
            buffer.append(chunk)
        }
    }

    private func receiveHTTPHeaderAndRemainder(on conn: NWConnection) async throws -> Data {
        var data = Data()
        let sep = Data("\r\n\r\n".utf8)
        while data.range(of: sep) == nil {
            data.append(try await receiveChunk(on: conn))
        }
        let range = data.range(of: sep)!
        return Data(data[range.upperBound...])
    }

    private func receiveChunk(on conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(returning: Data())
                }
            }
        }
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
}
