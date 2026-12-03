import CryptoKit
import Foundation
import Network
import XCTest
@testable import MacConnect

private final class IntegrationKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: Data] = [:]

    func saveData(_ data: Data, account: String) throws {
        lock.withLock { map[account] = data }
    }

    func loadData(account: String) throws -> Data? {
        lock.withLock { map[account] }
    }

    func deleteItem(account: String) throws {
        lock.withLock { map.removeValue(forKey: account) }
    }
}

/// Phase 13: End-to-end integration tests covering all 12 core scenarios against a live TLS 1.3 MacServer.
final class EndToEndIntegrationTests: XCTestCase {
    private var testLabel = ""

    override func setUp() {
        super.setUp()
        testLabel = "test.e2e.\(UUID().uuidString)"
    }

    override func tearDown() {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        super.tearDown()
    }

    func testFullCrossPlatformEndToEndLifecycle() async throws {
        let keychain = IntegrationKeychainStore()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel, logger: AppLogger.shared)
        let sessionManager = DeviceSessionManager(keychain: keychain)
        let logger = AppLogger.shared

        let downloadDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacConnectE2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloadDir) }

        let notifStore = await MainActor.run { NotificationStore() }
        let clipStore = await MainActor.run {
            let s = ClipboardSyncStore(pasteboard: InMemoryMacPasteboardBridge(), logger: logger)
            s.isSyncEnabled = true
            return s
        }
        let devStore = await MainActor.run { DeviceStatusStore() }
        let callStore = await MainActor.run { CallStore() }
        let fileEngine = FileTransferEngine(logger: logger)
        fileEngine.setAuthorizedDownloadDirectory(downloadDir)

        actor Approver {
            weak var manager: PairingManager?
            func set(_ m: PairingManager) { manager = m }
            func approve(_ id: UUID) async { await manager?.resolvePendingApproval(approvalId: id, approved: true) }
        }
        let approver = Approver()
        let pairing = PairingManager(identity: identity, sessionManager: sessionManager, logger: logger) { pending in
            guard let pending else { return }
            Task { await approver.approve(pending.id) }
        }
        await approver.set(pairing)

        let readyExp = expectation(description: "Server ready")
        let notifExp = expectation(description: "Notification delivered")
        let clipExp = expectation(description: "Clipboard delivered")
        let battExp = expectation(description: "Telemetry delivered")
        let callExp = expectation(description: "Call delivered")

        final class PortBox: @unchecked Sendable { var port: UInt16 = 0 }
        let portBox = PortBox()

        let server = MacServer(
            identity: identity,
            pairingManager: pairing,
            sessionManager: sessionManager,
            fileTransferEngine: fileEngine,
            logger: logger,
            callbacks: MacServer.Callbacks(
                onListenerReady: { port in
                    portBox.port = port
                    readyExp.fulfill()
                },
                onListenerFailed: { err in XCTFail("Server error: \(err)") },
                onClientStateChanged: { state in
                    Task { @MainActor in devStore.handleConnectionState(state) }
                },
                onDeviceInfoUpdated: { info in
                    Task { @MainActor in devStore.handleDeviceInfo(info) }
                },
                onHeartbeatRTT: { _ in },
                onPeerRevoked: {
                    Task { @MainActor in
                        notifStore.clearAll()
                        clipStore.clearHistoryAndReset()
                        devStore.clearAll()
                        callStore.clearAll()
                        fileEngine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: true)
                    }
                },
                onNotificationPosted: { payload in
                    Task { @MainActor in
                        if notifStore.handlePosted(payload) { notifExp.fulfill() }
                    }
                },
                onClipboardPush: { payload in
                    Task { @MainActor in
                        let ack = clipStore.handleIncomingPush(payload)
                        if ack.applied { clipExp.fulfill() }
                    }
                },
                onBatteryTelemetry: { payload in
                    Task { @MainActor in
                        devStore.handleBatteryTelemetry(payload)
                        battExp.fulfill()
                    }
                },
                onDeviceSystemProfile: { profile in
                    Task { @MainActor in devStore.handleSystemProfile(profile) }
                },
                onCallEvent: { call in
                    Task { @MainActor in
                        if callStore.handleCallEvent(call) { callExp.fulfill() }
                    }
                }
            )
        )
        try server.start(preferredPort: 0, advertiseBonjour: false)
        defer { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)

        let port = portBox.port
        let tls = TLSConfigurationProvider(expectedLeafKeySHA256Hex: identity.certFingerprint)

        // 1. First-time pairing
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let qr = try await pairing.generateQRPayload(port: port, ipOverride: "127.0.0.1", nowMs: nowMs)
        let phoneKey = P256.Signing.PrivateKey()
        let spki = phoneKey.publicKey.derRepresentation
        let deviceId = TLSConfigurationProvider.sha256Hex(spki)
        let pairSig = try phoneKey.signature(for: Data("\(qr.challenge)|\(qr.macDeviceId)|\(qr.certFingerprint)".utf8))
            .derRepresentation.base64EncodedString()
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
                safFiles: true,
                mediaStorePhotos: true,
                callNotifications: true,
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
        let pairResp = try await sendTLSHTTP(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/pair/request HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.count)\r\nConnection: close\r\n\r\n",
            body: pairBody
        )
        XCTAssertTrue(pairResp.statusLine.contains("200"))
        let accessToken = try XCTUnwrap(try JSONDecoder().decode(PairingResponsePayload.self, from: pairResp.body).accessToken)

        // 2. Application restart persistence check (reload paired device from Keychain)
        let reloadedSession = DeviceSessionManager(keychain: keychain)
        XCTAssertEqual(try reloadedSession.loadPairedDevice()?.deviceId, deviceId)

        // 3. Connect authenticated TLS 1.3 WebSocket
        let conn1 = try await openAuthenticatedWSS(
            port: port,
            tls: tls,
            token: accessToken,
            deviceId: deviceId,
            phoneKey: phoneKey,
            deviceInfo: deviceInfo
        )

        // 4. Notification delivery
        let noteEnv = ProtocolEnvelope(
            type: .notificationPosted,
            deviceId: deviceId,
            payload: NotificationPostedPayload(
                notificationKey: "e2e-note-1",
                packageName: "com.example.chat",
                appName: "Chat",
                postTimeMs: nowMs,
                title: "Hello",
                body: "E2E message",
                category: nil,
                isSensitiveRedacted: false,
                isOngoing: false,
                isClearable: true,
                actions: []
            )
        )
        try await sendWSFrame(conn1, payload: try JSONEncoder().encode(noteEnv))
        await fulfillment(of: [notifExp], timeout: 3.0)
        let notifCount = await MainActor.run { notifStore.notifications.count }
        XCTAssertEqual(notifCount, 1)

        // 5. Clipboard transfer
        let clipEnv = ProtocolEnvelope(
            type: .clipboardPush,
            deviceId: deviceId,
            payload: ClipboardPushPayload(textUtf8: "E2E Clipboard Text", sourcePlatform: .android, originTrigger: .manualButton)
        )
        try await sendWSFrame(conn1, payload: try JSONEncoder().encode(clipEnv))
        await fulfillment(of: [clipExp], timeout: 3.0)

        // 6. Telemetry delivery
        let battEnv = ProtocolEnvelope(
            type: .telemetryBattery,
            deviceId: deviceId,
            payload: BatteryTelemetryPayload(
                levelPercent: 85,
                isCharging: false,
                chargeSource: .none,
                batteryHealth: .good,
                powerSaveMode: false,
                wifiConnected: true,
                sampledAtMs: 1_750_000_000_000
            )
        )
        try await sendWSFrame(conn1, payload: try JSONEncoder().encode(battEnv))
        await fulfillment(of: [battExp], timeout: 3.0)
        let battLevel = await MainActor.run { devStore.battery?.levelPercent }
        XCTAssertEqual(battLevel, 85)

        // 7. Call event delivery (Level 1 alert)
        let callEnv = ProtocolEnvelope(
            type: .callEvent,
            deviceId: deviceId,
            payload: CallEventPayload(callId: "e2e-call-1", state: .ringing, callerNumberMasked: "***-***-9999")
        )
        try await sendWSFrame(conn1, payload: try JSONEncoder().encode(callEnv))
        await fulfillment(of: [callExp], timeout: 3.0)
        let canAnswer = await MainActor.run { callStore.canPerformAction(.answer, for: "e2e-call-1") }
        XCTAssertFalse(canAnswer)

        // 8. File transfer (Phone -> Mac chunked upload + SHA-256 verification)
        let fileData = Data("MacConnect E2E File Payload 123456".utf8)
        let shaHex = SHA256.hash(data: fileData).map { String(format: "%02x", $0) }.joined()
        let transferId = UUID()
        let initReq = FileTransferInitPayload(
            transferId: transferId,
            direction: .download,
            targetParentEntryId: "mac-downloads",
            fileName: "e2e.txt",
            mimeType: "text/plain",
            totalBytes: Int64(fileData.count),
            sha256Hex: shaHex,
            conflictPolicy: .overwrite
        )
        let initBody = try JSONEncoder().encode(initReq)
        let initResp = try await sendTLSHTTP(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/files/transfer/init HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/json\r\nContent-Length: \(initBody.count)\r\nConnection: close\r\n\r\n",
            body: initBody
        )
        XCTAssertTrue(initResp.statusLine.contains("200"))

        let chunkResp = try await sendTLSHTTP(
            port: port,
            tls: tls,
            rawHTTP: "PUT /v1/files/transfer/\(transferId.uuidString)/chunk HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Range: bytes 0-\(fileData.count - 1)/\(fileData.count)\r\nContent-Length: \(fileData.count)\r\nConnection: close\r\n\r\n",
            body: fileData
        )
        XCTAssertTrue(chunkResp.statusLine.contains("200"))
        XCTAssertEqual(try Data(contentsOf: downloadDir.appendingPathComponent("e2e.txt")), fileData)

        // 9. Network interruption & reconnection recovery
        conn1.cancel()
        let conn2 = try await openAuthenticatedWSS(
            port: port,
            tls: tls,
            token: accessToken,
            deviceId: deviceId,
            phoneKey: phoneKey,
            deviceInfo: deviceInfo
        )
        defer { conn2.cancel() }

        // 10. Screen-mirroring process manager clean lifecycle
        let procMgr = ScrcpyProcessManager(scrcpyPath: "/usr/bin/true", adbPath: "/usr/bin/true")
        let procDone = expectation(description: "Process lifecycle finishes")
        procMgr.onStateChange = { state in
            if state == .stopped(exitCode: 0) { procDone.fulfill() }
        }
        procMgr.start(config: ScrcpyProcessManager.ScrcpySessionConfig(deviceSerial: "dummy"))
        await fulfillment(of: [procDone], timeout: 3.0)

        // 11. Device revocation blocks future requests
        let revokeResp = try await sendTLSHTTP(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/auth/revoke HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            body: Data()
        )
        XCTAssertTrue(revokeResp.statusLine.contains("200"))
        let postRevoke = try await sendTLSHTTP(
            port: port,
            tls: tls,
            rawHTTP: "GET /v1/device/info HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nConnection: close\r\n\r\n",
            body: Data()
        )
        XCTAssertTrue(postRevoke.statusLine.contains("401"))
    }

    // MARK: - Helpers

    private func openAuthenticatedWSS(
        port: UInt16,
        tls: TLSConfigurationProvider,
        token: String,
        deviceId: String,
        phoneKey: P256.Signing.PrivateKey,
        deviceInfo: DeviceInfoPayload
    ) async throws -> NWConnection {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        try await waitReady(conn)
        let upgrade = "GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(token)\r\nX-MacConnect-Device-Id: \(deviceId)\r\n\r\n"
        try await sendAll(conn, data: Data(upgrade.utf8))
        var buf = try await receiveHTTPHeaderAndRemainder(on: conn)
        let chFrame = try await receiveNextFrame(on: conn, buffer: &buf)
        let chEnv = try JSONDecoder().decode(ProtocolEnvelope<AuthChallengePayload>.self, from: chFrame.payload)
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let sig = try phoneKey.signature(for: Data("\(chEnv.payload.nonce)|\(deviceId)|\(ts)".utf8))
            .derRepresentation.base64EncodedString()
        let verifyEnv = ProtocolEnvelope(
            type: .authVerify,
            timestamp: ts,
            correlationId: chEnv.id,
            deviceId: deviceId,
            payload: AuthVerifyPayload(nonce: chEnv.payload.nonce, clientTimestampMs: ts, signatureBase64: sig, deviceInfo: deviceInfo)
        )
        try await sendWSFrame(conn, payload: try JSONEncoder().encode(verifyEnv))
        _ = try await receiveNextFrame(on: conn, buffer: &buf) // auth.ack
        return conn
    }

    private func sendWSFrame(_ conn: NWConnection, payload: Data) async throws {
        var frame = Data([0x81])
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len) | 0x80)
        } else {
            frame.append(126 | 0x80)
            var be = UInt16(len).bigEndian
            withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        }
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        frame.append(contentsOf: mask)
        for (i, byte) in payload.enumerated() { frame.append(byte ^ mask[i % 4]) }
        try await sendAll(conn, data: frame)
    }

    private func sendTLSHTTP(port: UInt16, tls: TLSConfigurationProvider, rawHTTP: String, body: Data) async throws -> (statusLine: String, body: Data) {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        try await waitReady(conn)
        defer { conn.cancel() }
        var full = Data(rawHTTP.utf8)
        full.append(body)
        try await sendAll(conn, data: full)
        var acc = Data()
        while true {
            let chunk = try await receiveChunk(conn)
            if chunk.isEmpty { break }
            acc.append(chunk)
        }
        guard let sep = acc.range(of: Data("\r\n\r\n".utf8)) else { return ("", acc) }
        let hdr = String(data: acc[..<sep.lowerBound], encoding: .utf8) ?? ""
        return (hdr.components(separatedBy: "\r\n").first ?? "", Data(acc[sep.upperBound...]))
    }

    private func waitReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            conn.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; cont.resume()
                case .failed(let err): once.done = true; cont.resume(throwing: err)
                case .cancelled: once.done = true; cont.resume(throwing: CancellationError())
                default: break
                }
            }
            conn.start(queue: DispatchQueue(label: "test.e2e.tls"))
        }
    }

    private func sendAll(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private func receiveChunk(_ conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, err in
                if let err { cont.resume(throwing: err); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(returning: Data()) }
            }
        }
    }

    private func receiveHTTPHeaderAndRemainder(on conn: NWConnection) async throws -> Data {
        var acc = Data()
        while acc.range(of: Data("\r\n\r\n".utf8)) == nil {
            let chunk = try await receiveChunk(conn)
            if chunk.isEmpty { break }
            acc.append(chunk)
        }
        guard let sep = acc.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
        return Data(acc[sep.upperBound...])
    }

    private func receiveNextFrame(on conn: NWConnection, buffer: inout Data) async throws -> WebSocketFrame {
        while true {
            if let frame = try WebSocketFraming.parseFrames(from: &buffer).first { return frame }
            let chunk = try await receiveChunk(conn)
            if chunk.isEmpty { throw NSError(domain: "EndToEndIntegrationTests", code: 1) }
            buffer.append(chunk)
        }
    }
}
