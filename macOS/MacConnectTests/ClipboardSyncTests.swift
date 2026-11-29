import CryptoKit
import Foundation
import Network
import XCTest
@testable import MacConnect

private final class ClipboardTestKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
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

final class ClipboardSyncTests: XCTestCase {
    private var testLabel = ""
    private var defaultsSuiteName = ""
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        testLabel = "test.clip.\(UUID().uuidString)"
        defaultsSuiteName = "com.macconnect.cliptests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        testDefaults.removePersistentDomain(forName: defaultsSuiteName)
        testDefaults = nil
        super.tearDown()
    }

    func testSchemaPayloadsRoundTripEncoding() throws {
        let push = ClipboardPushPayload(
            textUtf8: "Clipboard Sample UTF-8",
            sourcePlatform: .macos,
            originTrigger: .manualButton
        )
        let pushEnv = ProtocolEnvelope(
            type: .clipboardPush,
            timestamp: 1_760_000_000_000,
            deviceId: String(repeating: "c", count: 64),
            payload: push
        )
        let pushData = try JSONEncoder().encode(pushEnv)
        let decodedPush = try JSONDecoder().decode(ProtocolEnvelope<ClipboardPushPayload>.self, from: pushData)
        XCTAssertEqual(decodedPush.type, .clipboardPush)
        XCTAssertEqual(decodedPush.payload, push)
        XCTAssertEqual(decodedPush.payload.contentType, "text/plain")
        XCTAssertEqual(decodedPush.payload.contentSha256.count, 64)

        let ack = ClipboardAckPayload(
            applied: false,
            contentSha256: push.contentSha256,
            skippedReason: .concealedExcluded
        )
        let ackData = try JSONEncoder().encode(ack)
        let decodedAck = try JSONDecoder().decode(ClipboardAckPayload.self, from: ackData)
        XCTAssertEqual(decodedAck.skippedReason, .concealedExcluded)
        XCTAssertFalse(decodedAck.applied)
    }

    @MainActor
    func testOptInConcealedExclusionAndEchoLoopPrevention() {
        let pasteboard = InMemoryMacPasteboardBridge(initialText: "SecretVaultPassword")
        let store = ClipboardSyncStore(pasteboard: pasteboard, defaults: testDefaults)
        var sentPayloads: [ClipboardPushPayload] = []

        // Default is disabled (opt-in required)
        XCTAssertFalse(store.isSyncEnabled)
        XCTAssertFalse(store.pushCurrentPasteboard { sentPayloads.append($0); return true })
        XCTAssertTrue(sentPayloads.isEmpty)

        // Enable sync + concealed pasteboard item must be skipped
        store.isSyncEnabled = true
        store.autoPushFromMac = true
        pasteboard.setSimulatedUserCopy("1password-secret", concealed: true)
        store.pollPasteboardIfChanged { sentPayloads.append($0); return true }
        XCTAssertTrue(sentPayloads.isEmpty)
        XCTAssertTrue(store.lastStatusMessage.contains("concealed"))

        // Incoming Android clipboard applies to pasteboard cleanly and updates changeCount
        let fromPhone = ClipboardPushPayload(
            textUtf8: "SyncedFromAndroid",
            sourcePlatform: .android,
            originTrigger: .manualButton
        )
        let t0 = Date(timeIntervalSince1970: 1000)
        let ack = store.handleIncomingPush(fromPhone, now: t0)
        XCTAssertTrue(ack.applied)
        XCTAssertEqual(pasteboard.textValue, "SyncedFromAndroid")

        // Polling pasteboard right after writing incoming clipboard must NOT echo back to Android
        store.pollPasteboardIfChanged(now: t0.addingTimeInterval(1)) { sentPayloads.append($0); return true }
        XCTAssertTrue(sentPayloads.isEmpty)

        // Duplicate incoming delivery returns skippedReason = .duplicate
        let dupAck = store.handleIncomingPush(fromPhone, now: t0.addingTimeInterval(2))
        XCTAssertFalse(dupAck.applied)
        XCTAssertEqual(dupAck.skippedReason, .duplicate)

        // Real new user copy on Mac sends once, then disabling wipes history
        pasteboard.setSimulatedUserCopy("NewMacCopy123", concealed: false)
        store.pollPasteboardIfChanged(now: t0.addingTimeInterval(3)) { sentPayloads.append($0); return true }
        XCTAssertEqual(sentPayloads.count, 1)
        XCTAssertEqual(sentPayloads.first?.originTrigger, .pasteboardObserver)

        store.isSyncEnabled = false
        XCTAssertTrue(store.history.isEmpty)
    }

    @MainActor
    func testOversizedDisabledAndPreviewMaskingBehavior() {
        let pasteboard = InMemoryMacPasteboardBridge()
        let store = ClipboardSyncStore(pasteboard: pasteboard, defaults: testDefaults)

        // Disabled -> incoming returns .disabled
        let validIncoming = ClipboardPushPayload(textUtf8: "PingText", sourcePlatform: .android, originTrigger: .manualButton)
        let disAck = store.handleIncomingPush(validIncoming)
        XCTAssertFalse(disAck.applied)
        XCTAssertEqual(disAck.skippedReason, .disabled)

        store.isSyncEnabled = true
        let oversized = ClipboardPushPayload(
            textUtf8: String(repeating: "x", count: ClipboardPushPayload.maxTextLength + 1),
            sourcePlatform: .android,
            originTrigger: .manualButton
        )
        let overAck = store.handleIncomingPush(oversized)
        XCTAssertFalse(overAck.applied)
        XCTAssertEqual(overAck.skippedReason, .oversized)

        // Valid push masked in preview
        _ = store.handleIncomingPush(validIncoming)
        XCTAssertEqual(store.history.count, 1)
        let maskedPreview = store.history[0].displayPreview(masked: true)
        XCTAssertFalse(maskedPreview.contains("PingText"))
        XCTAssertTrue(maskedPreview.contains("••••"))
    }

    func testLiveMacServerRejectsUnauthenticatedClipboardAndRoutesAuthenticatedSyncWithoutLoggingSecret() async throws {
        let keychain = ClipboardTestKeychainStore()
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
        let clipPushExp = expectation(description: "clipboard.push received")
        let clipAckExp = expectation(description: "clipboard.ack received")

        final class Capture: @unchecked Sendable {
            let lock = NSLock()
            var port: UInt16 = 0
            var pushed: [ClipboardPushPayload] = []
            var acks: [ClipboardAckPayload] = []
        }
        let capture = Capture()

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
                onClipboardPush: { payload in
                    capture.lock.lock()
                    capture.pushed.append(payload)
                    capture.lock.unlock()
                    clipPushExp.fulfill()
                },
                onClipboardAck: { ack in
                    capture.lock.lock()
                    capture.acks.append(ack)
                    capture.lock.unlock()
                    clipAckExp.fulfill()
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
                clipboardPush: true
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

        // 1. Pre-auth clipboard.push MUST fail with WebSocket close code 4001
        let unauthConn = try await openTLSWSS(port: port, tls: tlsConfig, token: accessToken, deviceId: deviceId)
        defer { unauthConn.cancel() }
        var unauthBuf = try await receiveHTTPHeaderAndRemainder(on: unauthConn)
        _ = try await receiveNextFrame(on: unauthConn, buffer: &unauthBuf)

        let secretPreAuth = "UNAUTH_CLIP_SECRET_8899"
        let unauthEnv = ProtocolEnvelope(
            type: .clipboardPush,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: ClipboardPushPayload(textUtf8: secretPreAuth, sourcePlatform: .android, originTrigger: .manualButton)
        )
        unauthConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(unauthEnv)), completion: .contentProcessed { _ in })
        let closeFrame = try await receiveNextFrame(on: unauthConn, buffer: &unauthBuf)
        XCTAssertEqual(closeFrame.opcode, .close)
        let closeCode = (UInt16(closeFrame.payload[0]) << 8) | UInt16(closeFrame.payload[1])
        XCTAssertEqual(closeCode, 4001)
        XCTAssertTrue(capture.pushed.isEmpty)

        // 2. Authenticated WSS: phone -> mac clipboard.push -> mac -> phone clipboard.push -> phone -> mac clipboard.ack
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
        let authAckEnv = try JSONDecoder().decode(ProtocolEnvelope<AuthAckPayload>.self, from: ackFrame.payload)
        XCTAssertTrue(authAckEnv.payload.grantedScopes.contains("clipboard"))
        await fulfillment(of: [connectedExp], timeout: 5.0)

        let secretPhoneText = "LIVE_PHONE_CLIP_SECRET_4455"
        let phonePush = ClipboardPushPayload(textUtf8: secretPhoneText, sourcePlatform: .android, originTrigger: .manualButton)
        let phonePushEnv = ProtocolEnvelope(
            type: .clipboardPush,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: phonePush
        )
        authConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(phonePushEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [clipPushExp], timeout: 5.0)
        XCTAssertEqual(capture.pushed.first?.textUtf8, secretPhoneText)

        let secretMacText = "LIVE_MAC_CLIP_SECRET_6677"
        let macPush = ClipboardPushPayload(textUtf8: secretMacText, sourcePlatform: .macos, originTrigger: .manualButton)
        XCTAssertTrue(server.sendProtocolEnvelope(type: .clipboardPush, payload: macPush))
        let downstreamFrame = try await receiveNextFrame(on: authConn, buffer: &authBuf)
        let decodedDownstream = try JSONDecoder().decode(ProtocolEnvelope<ClipboardPushPayload>.self, from: downstreamFrame.payload)
        XCTAssertEqual(decodedDownstream.type, .clipboardPush)
        XCTAssertEqual(decodedDownstream.payload.textUtf8, secretMacText)

        let phoneAckEnv = ProtocolEnvelope(
            type: .clipboardAck,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: ClipboardAckPayload(applied: true, contentSha256: macPush.contentSha256)
        )
        authConn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(phoneAckEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [clipAckExp], timeout: 5.0)
        XCTAssertEqual(capture.acks.first?.applied, true)

        let joinedLogs = logger.recentEntries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(joinedLogs.contains(secretPreAuth))
        XCTAssertFalse(joinedLogs.contains(secretPhoneText))
        XCTAssertFalse(joinedLogs.contains(secretMacText))
    }

    func testDynamicDeviceInfoCapabilityNegotiationAndAckStatusTracking() async throws {
        let keychain = ClipboardTestKeychainStore()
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

        let readyExp = expectation(description: "Server ready for capability test")
        let capFalseExp = expectation(description: "Initial clipboardPush=false capability received")
        let capTrueExp = expectation(description: "Updated clipboardPush=true capability received")

        final class CapCapture: @unchecked Sendable {
            let lock = NSLock()
            var port: UInt16 = 0
            var caps: [Bool] = []
        }
        let capture = CapCapture()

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
                onClientStateChanged: { _ in },
                onDeviceInfoUpdated: { info in
                    capture.lock.lock()
                    capture.caps.append(info.capabilities.clipboardPush)
                    capture.lock.unlock()
                    if info.capabilities.clipboardPush {
                        capTrueExp.fulfill()
                    } else {
                        capFalseExp.fulfill()
                    }
                },
                onHeartbeatRTT: { _ in },
                onPeerRevoked: {}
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
        let initialDeviceInfo = DeviceInfoPayload(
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
        let pairReq = PairingRequestPayload(
            challenge: qr.challenge,
            devicePubKeyBase64: spki.base64EncodedString(),
            clientCertFingerprint: deviceId,
            proofSignatureBase64: pairSig,
            deviceInfo: initialDeviceInfo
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

        let conn = try await openTLSWSS(port: port, tls: tlsConfig, token: accessToken, deviceId: deviceId)
        defer { conn.cancel() }
        var buf = try await receiveHTTPHeaderAndRemainder(on: conn)
        let challengeFrame = try await receiveNextFrame(on: conn, buffer: &buf)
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
                deviceInfo: initialDeviceInfo
            )
        )
        conn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(verifyEnv)), completion: .contentProcessed { _ in })
        _ = try await receiveNextFrame(on: conn, buffer: &buf)
        await fulfillment(of: [capFalseExp], timeout: 5.0)

        // Android enables Clipboard Sharing live and sends device.info update
        let updatedDeviceInfo = DeviceInfoPayload(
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
                clipboardPush: true
            )
        )
        let infoEnv = ProtocolEnvelope(
            type: .deviceInfo,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: deviceId,
            payload: updatedDeviceInfo
        )
        conn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(infoEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [capTrueExp], timeout: 5.0)
        XCTAssertEqual(capture.caps, [false, true])

        // Verify ACK status updates on ClipboardSyncStore
        await MainActor.run {
            let ackSuite = "com.macconnect.acktests.\(UUID().uuidString)"
            let ackDefaults = UserDefaults(suiteName: ackSuite)!
            defer { ackDefaults.removePersistentDomain(forName: ackSuite) }

            let store = ClipboardSyncStore(pasteboard: InMemoryMacPasteboardBridge(), defaults: ackDefaults, logger: logger)
            store.isSyncEnabled = true
            let sampleSecret = "ACK_STATUS_SECRET_321"
            var sentPayload: ClipboardPushPayload?
            XCTAssertTrue(store.pushText(sampleSecret) { sentPayload = $0; return true })
            let sha = sentPayload!.contentSha256
            store.handleIncomingAck(ClipboardAckPayload(applied: true, contentSha256: sha))
            XCTAssertEqual(store.history.first?.statusText, "Applied on Android")
            XCTAssertEqual(store.history.first?.applied, true)

            store.handleIncomingAck(ClipboardAckPayload(applied: false, contentSha256: sha, skippedReason: .disabled))
            XCTAssertEqual(store.history.first?.statusText, "Skipped by Android (disabled)")
            XCTAssertEqual(store.history.first?.applied, false)
            XCTAssertFalse(logger.recentEntries().map(\.message).joined(separator: "\n").contains(sampleSecret))
        }
    }

    // MARK: - Helpers

    private func openTLSWSS(port: UInt16, tls: TLSConfigurationProvider, token: String, deviceId: String) async throws -> NWConnection {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        let queue = DispatchQueue(label: "test.clip.wss.\(UUID().uuidString)")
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
        let queue = DispatchQueue(label: "test.clip.http.\(UUID().uuidString)")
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
