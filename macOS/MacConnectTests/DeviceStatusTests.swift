import CryptoKit
import Foundation
import Network
import XCTest
@testable import MacConnect

private final class DeviceStatusTestKeychain: KeychainStoreProtocol, @unchecked Sendable {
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

final class DeviceStatusTests: XCTestCase {
    private var testLabel = ""

    override func setUp() {
        super.setUp()
        testLabel = "test.devstatus.\(UUID().uuidString)"
    }

    override func tearDown() {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        super.tearDown()
    }

    // MARK: - Payload validation

    func testBatteryTelemetryValidationAcceptsValidAndStripsOutOfRangeSensors() {
        let valid = BatteryTelemetryPayload(
            levelPercent: 72,
            isCharging: true,
            chargeSource: .usb,
            batteryHealth: .good,
            temperatureCelsius: 31.2,
            voltageMv: 4100,
            powerSaveMode: false,
            wifiConnected: true,
            wifiRssiDbm: -58,
            wifiLinkSpeedMbps: 300,
            sampledAtMs: 1_750_000_000_000
        )
        let validated = valid.validated()
        XCTAssertNotNil(validated)
        XCTAssertEqual(validated?.levelPercent, 72)
        XCTAssertEqual(validated?.chargeSource, .usb)
        XCTAssertEqual(validated?.temperatureCelsius, 31.2)

        // Out-of-range optional fields are stripped gracefully instead of crashing.
        let weirdSensors = BatteryTelemetryPayload(
            levelPercent: 50,
            isCharging: false,
            chargeSource: .none,
            batteryHealth: .unknown,
            temperatureCelsius: 250.0,
            voltageMv: 99_999,
            powerSaveMode: true,
            wifiConnected: true,
            wifiRssiDbm: 15,
            wifiLinkSpeedMbps: -10,
            sampledAtMs: 1_750_000_000_000
        ).validated()
        XCTAssertNotNil(weirdSensors)
        XCTAssertNil(weirdSensors?.temperatureCelsius)
        XCTAssertNil(weirdSensors?.voltageMv)
        XCTAssertNil(weirdSensors?.wifiRssiDbm)
        XCTAssertNil(weirdSensors?.wifiLinkSpeedMbps)
    }

    func testBatteryTelemetryValidationRejectsInvalidLevelAndTimestamp() {
        let badLevel = BatteryTelemetryPayload(
            levelPercent: 105,
            isCharging: false,
            chargeSource: .none,
            batteryHealth: .good,
            powerSaveMode: false,
            wifiConnected: false,
            sampledAtMs: 1_750_000_000_000
        )
        XCTAssertNil(badLevel.validated())

        let badTimestamp = BatteryTelemetryPayload(
            levelPercent: 50,
            isCharging: false,
            chargeSource: .none,
            batteryHealth: .good,
            powerSaveMode: false,
            wifiConnected: false,
            sampledAtMs: 12345
        )
        XCTAssertNil(badTimestamp.validated())
    }

    func testSystemProfileValidationRejectsEmptyOrNegativeDimensions() {
        let valid = DeviceSystemProfilePayload(
            buildNumber: "AP3A.240905.015",
            securityPatchLevel: "2026-10-01",
            screenWidthPx: 1080,
            screenHeightPx: 2460,
            screenDensityDpi: 440
        ).validated()
        XCTAssertNotNil(valid)

        let emptyBuild = DeviceSystemProfilePayload(
            buildNumber: "   ",
            securityPatchLevel: "2026-10-01",
            screenWidthPx: 1080,
            screenHeightPx: 2460,
            screenDensityDpi: 440
        ).validated()
        XCTAssertNil(emptyBuild)

        let negativeScreen = DeviceSystemProfilePayload(
            buildNumber: "AP3A",
            securityPatchLevel: "2026-10-01",
            screenWidthPx: -1,
            screenHeightPx: 2460,
            screenDensityDpi: 440
        ).validated()
        XCTAssertNil(negativeScreen)
    }

    // MARK: - DeviceStatusStore lifecycle, stale data & disconnect

    @MainActor
    func testStoreTracksConnectedDurationStaleTelemetryAndDisconnect() {
        let store = DeviceStatusStore()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        XCTAssertEqual(store.formattedConnectionDuration(now: t0), "—")
        XCTAssertFalse(store.isTelemetryStale(now: t0))

        store.handleConnectionState(.connected, now: t0)
        // Connected without telemetry yet -> stale until first sample arrives.
        XCTAssertTrue(store.isTelemetryStale(now: t0))
        XCTAssertEqual(store.formattedConnectionDuration(now: t0.addingTimeInterval(65)), "1m 05s")

        let sample1 = BatteryTelemetryPayload(
            levelPercent: 60,
            isCharging: true,
            chargeSource: .ac,
            batteryHealth: .good,
            temperatureCelsius: 30.0,
            voltageMv: 4050,
            powerSaveMode: false,
            wifiConnected: true,
            wifiRssiDbm: -52,
            wifiLinkSpeedMbps: nil,
            sampledAtMs: 1_750_000_100_000
        )
        store.handleBatteryTelemetry(sample1, receivedAt: t0.addingTimeInterval(5))
        XCTAssertEqual(store.battery?.levelPercent, 60)
        XCTAssertFalse(store.isTelemetryStale(now: t0.addingTimeInterval(30)))
        XCTAssertTrue(store.isTelemetryStale(now: t0.addingTimeInterval(120)))

        // Out-of-order older sample must be ignored.
        let older = BatteryTelemetryPayload(
            levelPercent: 40,
            isCharging: false,
            chargeSource: .none,
            batteryHealth: .good,
            powerSaveMode: false,
            wifiConnected: false,
            sampledAtMs: 1_750_000_050_000
        )
        store.handleBatteryTelemetry(older, receivedAt: t0.addingTimeInterval(10))
        XCTAssertEqual(store.battery?.levelPercent, 60)

        // Disconnecting clears duration and stops reporting stale.
        store.handleConnectionState(.disconnected, now: t0.addingTimeInterval(150))
        XCTAssertEqual(store.formattedConnectionDuration(now: t0.addingTimeInterval(160)), "—")
        XCTAssertFalse(store.isTelemetryStale(now: t0.addingTimeInterval(160)))

        // Revocation clears all cached device/battery state.
        store.clearAll()
        XCTAssertNil(store.battery)
        XCTAssertNil(store.deviceInfo)
        XCTAssertNil(store.systemProfile)
        XCTAssertEqual(store.connectionState, .revoked)
    }

    // MARK: - Live MacServer authenticated telemetry & unauthenticated rejection

    func testLiveMacServerReceivesAuthenticatedTelemetryAndRejectsUnauthenticatedSystemProfile() async throws {
        let keychain = DeviceStatusTestKeychain()
        let identity = try MacIdentityManager(keychain: keychain, identityLabel: testLabel, logger: AppLogger.shared)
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
        let systemProfileExp = expectation(description: "System profile received")
        let batteryExp = expectation(description: "Battery telemetry received")

        final class Capture: @unchecked Sendable {
            let lock = NSLock()
            var port: UInt16 = 0
        }
        let capture = Capture()

        let server = MacServer(
            identity: identity,
            pairingManager: pairing,
            sessionManager: session,
            logger: logger,
            callbacks: MacServer.Callbacks(
                onListenerReady: { port in
                    capture.lock.withLock { capture.port = port }
                    readyExp.fulfill()
                },
                onListenerFailed: { err in XCTFail("Server failed: \(err)") },
                onClientStateChanged: { _ in },
                onDeviceInfoUpdated: { _ in },
                onHeartbeatRTT: { _ in },
                onPeerRevoked: {},
                onBatteryTelemetry: { payload in
                    if payload.levelPercent == 91 && payload.chargeSource == .wireless {
                        batteryExp.fulfill()
                    }
                },
                onDeviceSystemProfile: { profile in
                    if profile.buildNumber == "AP3A.TEST" && profile.screenWidthPx == 1080 {
                        systemProfileExp.fulfill()
                    }
                }
            )
        )
        try server.start(preferredPort: 0, advertiseBonjour: false)
        defer { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)
        let port = capture.lock.withLock { capture.port }
        let tls = TLSConfigurationProvider(expectedLeafKeySHA256Hex: identity.certFingerprint)

        // 1. Unauthenticated POST /v1/device/system-profile must return 401.
        let profileBody = try JSONEncoder().encode(DeviceSystemProfilePayload(
            buildNumber: "AP3A.TEST",
            securityPatchLevel: "2026-10-01",
            screenWidthPx: 1080,
            screenHeightPx: 2460,
            screenDensityDpi: 440
        ))
        let unauthRaw = try await sendTLSHTTPWithStatus(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/device/system-profile HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(profileBody.count)\r\nConnection: close\r\n\r\n",
            body: profileBody
        )
        XCTAssertTrue(unauthRaw.statusLine.contains("401"))

        // 2. Pair a device over TLS 1.3.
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
            deviceInfo: deviceInfo
        )
        let pairBody = try JSONEncoder().encode(pairReq)
        let pairResp = try await sendTLSHTTPWithStatus(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/pair/request HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.count)\r\nConnection: close\r\n\r\n",
            body: pairBody
        )
        XCTAssertTrue(pairResp.statusLine.contains("200"))
        let decodedPair = try JSONDecoder().decode(PairingResponsePayload.self, from: pairResp.body)
        let token = try XCTUnwrap(decodedPair.accessToken)

        // 3. Authenticated POST /v1/device/system-profile succeeds (200).
        let authResp = try await sendTLSHTTPWithStatus(
            port: port,
            tls: tls,
            rawHTTP: "POST /v1/device/system-profile HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/json\r\nContent-Length: \(profileBody.count)\r\nConnection: close\r\n\r\n",
            body: profileBody
        )
        XCTAssertTrue(authResp.statusLine.contains("200"))
        await fulfillment(of: [systemProfileExp], timeout: 3.0)

        // 4. Connect WSS, authenticate, and send telemetry.battery.
        let conn = try await openTLSWSS(port: port, tls: tls, token: token, deviceId: deviceId)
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
                deviceInfo: deviceInfo
            )
        )
        conn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(verifyEnv)), completion: .contentProcessed { _ in })
        _ = try await receiveNextFrame(on: conn, buffer: &buf) // auth.ack

        let battEnv = ProtocolEnvelope(
            type: .telemetryBattery,
            timestamp: tsVerify,
            deviceId: deviceId,
            payload: BatteryTelemetryPayload(
                levelPercent: 91,
                isCharging: true,
                chargeSource: .wireless,
                batteryHealth: .good,
                temperatureCelsius: 33.4,
                voltageMv: 4200,
                powerSaveMode: false,
                wifiConnected: true,
                wifiRssiDbm: -48,
                wifiLinkSpeedMbps: 600,
                sampledAtMs: 1_750_000_200_000
            )
        )
        conn.send(content: Self.encodeMaskedClientFrame(try JSONEncoder().encode(battEnv)), completion: .contentProcessed { _ in })
        await fulfillment(of: [batteryExp], timeout: 3.0)
    }

    // MARK: - Local TLS + WS Test Helpers

    private func sendTLSHTTPWithStatus(
        port: UInt16,
        tls: TLSConfigurationProvider,
        rawHTTP: String,
        body: Data
    ) async throws -> (statusLine: String, body: Data) {
        let params = NWParameters(tls: tls.makeTLSOptions())
        let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!, using: params)
        try await waitReady(conn)
        defer { conn.cancel() }
        var payload = Data(rawHTTP.utf8)
        payload.append(body)
        try await sendAll(conn, data: payload)
        let responseData = try await receiveUntilEOF(conn)
        guard let sep = responseData.range(of: Data("\r\n\r\n".utf8)) else {
            throw NSError(domain: "DeviceStatusTests", code: 1)
        }
        let headerText = String(data: responseData[..<sep.lowerBound], encoding: .utf8) ?? ""
        let statusLine = headerText.components(separatedBy: "\r\n").first ?? ""
        return (statusLine, Data(responseData[sep.upperBound...]))
    }

    private func openTLSWSS(port: UInt16, tls: TLSConfigurationProvider, token: String, deviceId: String) async throws -> NWConnection {
        let params = NWParameters(tls: tls.makeTLSOptions())
        let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!, using: params)
        try await waitReady(conn)
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let req = "GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(token)\r\nX-MacConnect-Device-Id: \(deviceId)\r\n\r\n"
        try await sendAll(conn, data: Data(req.utf8))
        return conn
    }

    private func waitReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            conn.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    cont.resume()
                case .failed(let err):
                    once.done = true
                    cont.resume(throwing: err)
                case .cancelled:
                    once.done = true
                    cont.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            conn.start(queue: DispatchQueue(label: "test.devstatus.tls"))
        }
    }

    private func sendAll(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private func receiveUntilEOF(_ conn: NWConnection) async throws -> Data {
        var acc = Data()
        while true {
            let chunk = try await receiveChunk(conn)
            if chunk.isEmpty { break }
            acc.append(chunk)
        }
        return acc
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
            if chunk.isEmpty { throw NSError(domain: "DeviceStatusTests", code: 2) }
            buffer.append(chunk)
        }
    }

    private static func encodeMaskedClientFrame(_ payload: Data) -> Data {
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
        for (i, byte) in payload.enumerated() {
            frame.append(byte ^ mask[i % 4])
        }
        return frame
    }
}
