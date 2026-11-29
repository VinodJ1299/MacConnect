import CryptoKit
import Foundation
import Network
import XCTest
@testable import MacConnect

private final class FileTransferTestKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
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

final class FileTransferTests: XCTestCase {
    private var testLabel = ""
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        testLabel = "test.files.\(UUID().uuidString)"
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("MacConnectFilesTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        MacIdentityManager.cleanupKeychainIdentity(identityLabel: testLabel)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testValidatorRejectsTraversalSizeOverflowAndChecksContainment() {
        XCTAssertFalse(FileTransferValidator.isValidFileName("../escape.txt"))
        XCTAssertFalse(FileTransferValidator.isValidFileName("a/b.txt"))
        XCTAssertFalse(FileTransferValidator.isValidFileName("a\\b.txt"))
        XCTAssertFalse(FileTransferValidator.isValidFileName(".."))
        XCTAssertFalse(FileTransferValidator.isValidFileName("."))
        XCTAssertTrue(FileTransferValidator.isValidFileName("IMG_2026 (1).jpg"))

        XCTAssertTrue(FileTransferValidator.isWithinSizeLimit(FileTransferValidator.maxFileSizeBytes))
        XCTAssertFalse(FileTransferValidator.isWithinSizeLimit(FileTransferValidator.maxFileSizeBytes + 1))

        let inside = tempDir.appendingPathComponent("safe.bin")
        let outside = tempDir.appendingPathComponent("../outside.bin")
        XCTAssertTrue(FileTransferValidator.isContained(childURL: inside, insideAuthorizedRoot: tempDir))
        XCTAssertFalse(FileTransferValidator.isContained(childURL: outside, insideAuthorizedRoot: tempDir))

        let renamed = FileTransferValidator.resolveConflictFileName("photo.jpg", existingNames: ["photo.jpg", "photo (1).jpg"])
        XCTAssertEqual(renamed, "photo (2).jpg")
    }

    func testEngineChunked256KBDownloadChecksumConflictOwnershipAndRevocationCleanup() throws {
        let engine = FileTransferEngine()
        let ownerId = String(repeating: "d", count: 64)
        let otherDeviceId = String(repeating: "e", count: 64)

        // 1. Missing authorized download folder -> 403 ERR_PERMISSION_MISSING
        let sampleData = Data((0..<(FileTransferValidator.chunkSizeBytes + 5_000)).map { UInt8($0 % 251) })
        let sampleSha = SHA256.hash(data: sampleData).map { String(format: "%02x", $0) }.joined()
        let tid1 = UUID()
        let init1 = FileTransferInitPayload(
            transferId: tid1,
            direction: .download,
            targetParentEntryId: "mac_downloads",
            fileName: "multiChunk.bin",
            mimeType: "application/octet-stream",
            totalBytes: Int64(sampleData.count),
            sha256Hex: sampleSha,
            conflictPolicy: .rename
        )
        let noDirResp = engine.handleInitDownloadFromPhone(init1, ownerDeviceId: ownerId)
        XCTAssertEqual(noDirResp.statusCode, 403)

        // Authorize tempDir
        engine.setAuthorizedDownloadDirectory(tempDir)
        let okInit = engine.handleInitDownloadFromPhone(init1, ownerDeviceId: ownerId)
        XCTAssertEqual(okInit.statusCode, 200)

        // Cross-device ownership check must fail with 403
        let stolenChunk = engine.handleIncomingChunk(
            transferId: tid1,
            ownerDeviceId: otherDeviceId,
            contentRangeHeader: "bytes 0-10/267144",
            chunkData: Data(sampleData.prefix(11))
        )
        XCTAssertEqual(stolenChunk.statusCode, 403)

        // Send 2 chunks (256 KB + 5,000 bytes)
        let firstChunk = Data(sampleData.prefix(FileTransferValidator.chunkSizeBytes))
        let secondChunk = Data(sampleData.dropFirst(FileTransferValidator.chunkSizeBytes))
        let r1 = engine.handleIncomingChunk(
            transferId: tid1,
            ownerDeviceId: ownerId,
            contentRangeHeader: "bytes 0-\(firstChunk.count - 1)/\(sampleData.count)",
            chunkData: firstChunk
        )
        XCTAssertEqual(r1.statusCode, 200)
        let r2 = engine.handleIncomingChunk(
            transferId: tid1,
            ownerDeviceId: ownerId,
            contentRangeHeader: "bytes \(firstChunk.count)-\(sampleData.count - 1)/\(sampleData.count)",
            chunkData: secondChunk
        )
        XCTAssertEqual(r2.statusCode, 200)
        let finalizedURL = tempDir.appendingPathComponent("multiChunk.bin")
        XCTAssertEqual(try Data(contentsOf: finalizedURL), sampleData)

        // Conflict policy .fail on existing file -> 409
        let failInit = FileTransferInitPayload(
            transferId: UUID(),
            direction: .download,
            targetParentEntryId: "mac_downloads",
            fileName: "multiChunk.bin",
            mimeType: "application/octet-stream",
            totalBytes: 4,
            sha256Hex: SHA256.hash(data: Data("1234".utf8)).map { String(format: "%02x", $0) }.joined(),
            conflictPolicy: .fail
        )
        XCTAssertEqual(engine.handleInitDownloadFromPhone(failInit, ownerDeviceId: ownerId).statusCode, 409)

        // Corrupted checksum -> 422 ERR_TRANSFER_CHECKSUM + removes .part
        let corruptId = UUID()
        let corruptInit = FileTransferInitPayload(
            transferId: corruptId,
            direction: .download,
            targetParentEntryId: "mac_downloads",
            fileName: "corrupt.bin",
            mimeType: "application/octet-stream",
            totalBytes: 4,
            sha256Hex: String(repeating: "f", count: 64),
            conflictPolicy: .rename
        )
        XCTAssertEqual(engine.handleInitDownloadFromPhone(corruptInit, ownerDeviceId: ownerId).statusCode, 200)
        let corruptResp = engine.handleIncomingChunk(
            transferId: corruptId,
            ownerDeviceId: ownerId,
            contentRangeHeader: "bytes 0-3/4",
            chunkData: Data("ABCD".utf8)
        )
        XCTAssertEqual(corruptResp.statusCode, 422)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(".\(corruptId.uuidString).macconnect.part").path))

        // Pause -> rejects chunk (409); cancel / purge cleans .part
        let cancelId = UUID()
        let cancelInit = FileTransferInitPayload(
            transferId: cancelId,
            direction: .download,
            targetParentEntryId: "mac_downloads",
            fileName: "cancelme.bin",
            mimeType: "application/octet-stream",
            totalBytes: 100,
            sha256Hex: String(repeating: "a", count: 64),
            conflictPolicy: .rename
        )
        XCTAssertEqual(engine.handleInitDownloadFromPhone(cancelInit, ownerDeviceId: ownerId).statusCode, 200)
        engine.applyControl(FileTransferControlPayload(transferId: cancelId, action: .pause), ownerDeviceId: ownerId)
        XCTAssertEqual(engine.handleIncomingChunk(transferId: cancelId, ownerDeviceId: ownerId, contentRangeHeader: "bytes 0-1/100", chunkData: Data("hi".utf8)).statusCode, 409)
        engine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(".\(cancelId.uuidString).macconnect.part").path))
    }

    func testLiveMacServerRejectsUnauthenticatedTransfersAndStreamsBidirectionalChunksOverTLS13() async throws {
        let keychain = FileTransferTestKeychainStore()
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
        let rootsExp = expectation(description: "SAF roots synced")
        final class PortBox: @unchecked Sendable { var port: UInt16 = 0 }
        let portBox = PortBox()

        let engine = FileTransferEngine(logger: logger)
        engine.setAuthorizedDownloadDirectory(tempDir)

        let server = MacServer(
            identity: identity,
            pairingManager: pairing,
            sessionManager: session,
            fileTransferEngine: engine,
            logger: logger,
            callbacks: MacServer.Callbacks(
                onListenerReady: { port in
                    portBox.port = port
                    readyExp.fulfill()
                },
                onListenerFailed: { err in XCTFail("Server error: \(err)") },
                onClientStateChanged: { _ in },
                onDeviceInfoUpdated: { _ in },
                onHeartbeatRTT: { _ in },
                onPeerRevoked: {},
                onFileRootsUpdated: { roots in
                    if roots.count == 1 { rootsExp.fulfill() }
                }
            )
        )
        try server.start(preferredPort: 0, advertiseBonjour: false)
        defer { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)
        let port = portBox.port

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
                safFiles: true,
                mediaStorePhotos: true,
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
        let pairRespRaw = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "POST /v1/pair/request HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.count)\r\nConnection: close\r\n\r\n",
            body: pairBody
        )
        let pairResp = try JSONDecoder().decode(PairingResponsePayload.self, from: pairRespRaw.body)
        let accessToken = try XCTUnwrap(pairResp.accessToken)

        // 1. Unauthenticated /v1/files/transfer/init MUST be 401
        let unauthResp = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "POST /v1/files/transfer/init HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            body: Data("{}".utf8)
        )
        XCTAssertEqual(unauthResp.statusCode, 401)

        // 2. Authenticated catalog roots POST
        let rootsData = try JSONEncoder().encode(FileRootsResponsePayload(roots: [SafRootPayload(rootId: "r1", displayName: "Downloads", treeUriId: "content://tree/1")]))
        let rootsResp = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "POST /v1/files/catalog/roots HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/json\r\nContent-Length: \(rootsData.count)\r\nConnection: close\r\n\r\n",
            body: rootsData
        )
        XCTAssertEqual(rootsResp.statusCode, 200)
        await fulfillment(of: [rootsExp], timeout: 5.0)

        // 3. Authenticated 256 KB+ chunked PUT download over TLS 1.3 MacServer
        let secretPayload = "PRIVATE_PHASE8_LIVE_FILE_CONTENT_9911".data(using: .utf8)! + Data(repeating: 0x42, count: FileTransferValidator.chunkSizeBytes)
        let sha = SHA256.hash(data: secretPayload).map { String(format: "%02x", $0) }.joined()
        let tid = UUID()
        let initBody = try JSONEncoder().encode(FileTransferInitPayload(
            transferId: tid,
            direction: .download,
            targetParentEntryId: "mac_downloads",
            fileName: "live_tls_file.bin",
            mimeType: "application/octet-stream",
            totalBytes: Int64(secretPayload.count),
            sha256Hex: sha,
            conflictPolicy: .rename
        ))
        let initHTTP = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "POST /v1/files/transfer/init HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/json\r\nContent-Length: \(initBody.count)\r\nConnection: close\r\n\r\n",
            body: initBody
        )
        XCTAssertEqual(initHTTP.statusCode, 200)

        let chunk1 = Data(secretPayload.prefix(FileTransferValidator.chunkSizeBytes))
        let chunk2 = Data(secretPayload.dropFirst(FileTransferValidator.chunkSizeBytes))
        let put1 = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "PUT /v1/files/transfer/\(tid.uuidString)/chunk HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/octet-stream\r\nContent-Range: bytes 0-\(chunk1.count - 1)/\(secretPayload.count)\r\nContent-Length: \(chunk1.count)\r\nConnection: close\r\n\r\n",
            body: chunk1
        )
        XCTAssertEqual(put1.statusCode, 200)

        let put2 = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "PUT /v1/files/transfer/\(tid.uuidString)/chunk HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nContent-Type: application/octet-stream\r\nContent-Range: bytes \(chunk1.count)-\(secretPayload.count - 1)/\(secretPayload.count)\r\nContent-Length: \(chunk2.count)\r\nConnection: close\r\n\r\n",
            body: chunk2
        )
        XCTAssertEqual(put2.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("live_tls_file.bin")), secretPayload)

        // 4. Staged Mac -> Android upload served over authenticated Range GET
        let uploadSourceURL = tempDir.appendingPathComponent("outbound_src.txt")
        let uploadBytes = Data("OUTBOUND_MAC_TO_ANDROID_FILE_7788".utf8)
        try uploadBytes.write(to: uploadSourceURL)
        let uploadInit = try engine.stageMacToPhoneUpload(
            ownerDeviceId: deviceId,
            sourceFileURL: uploadSourceURL,
            targetParentEntryId: "r1",
            conflictPolicy: .rename
        )
        let getChunk = try await sendTLSHTTP(
            port: port,
            tls: tlsConfig,
            rawHTTP: "GET /v1/files/transfer/\(uploadInit.transferId.uuidString)/chunk HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(accessToken)\r\nX-MacConnect-Device-Id: \(deviceId)\r\nRange: bytes=0-\(uploadBytes.count - 1)\r\nConnection: close\r\n\r\n",
            body: Data()
        )
        XCTAssertEqual(getChunk.statusCode, 206)
        XCTAssertEqual(getChunk.body, uploadBytes)

        // Verify metadata-only logs never leak secret file payload text
        let logsJoined = logger.recentEntries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(logsJoined.contains("PRIVATE_PHASE8_LIVE_FILE_CONTENT_9911"))
        XCTAssertFalse(logsJoined.contains("OUTBOUND_MAC_TO_ANDROID_FILE_7788"))
    }

    private func sendTLSHTTP(
        port: UInt16,
        tls: TLSConfigurationProvider,
        rawHTTP: String,
        body: Data
    ) async throws -> (statusCode: Int, body: Data) {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls.makeTLSOptions()))
        let queue = DispatchQueue(label: "test.files.http.\(UUID().uuidString)")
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
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data { cont.resume(returning: data) }
                    else if isComplete { cont.resume(returning: Data()) }
                }
            }
            if chunk.isEmpty { break }
            collected.append(chunk)
        }

        let sep = Data("\r\n\r\n".utf8)
        guard let range = collected.range(of: sep) else {
            return (0, collected)
        }
        let headerStr = String(data: collected[..<range.lowerBound], encoding: .utf8) ?? ""
        let statusLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = statusLine.split(separator: " ")
        let code = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        return (code, Data(collected[range.upperBound...]))
    }
}
