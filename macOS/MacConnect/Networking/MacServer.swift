import CryptoKit
import Foundation
import Network

/// Parsed HTTP/1.1 request received over a TLS 1.3 `NWConnection`.
struct HTTPRequest {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
}

/// TLS 1.3 HTTPS + WebSocket server advertising `_macconnect._tcp.` via Bonjour (`NWListener`).
public final class MacServer: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public let onListenerReady: @Sendable (UInt16) -> Void
        public let onListenerFailed: @Sendable (MacConnectError) -> Void
        public let onClientStateChanged: @Sendable (ConnectionState) -> Void
        public let onDeviceInfoUpdated: @Sendable (DeviceInfoPayload) -> Void
        public let onHeartbeatRTT: @Sendable (Int) -> Void
        public let onPeerRevoked: @Sendable () -> Void
        public let onNotificationPosted: @Sendable (NotificationPostedPayload) -> Void
        public let onNotificationRemoved: @Sendable (NotificationRemovedPayload) -> Void
        public let onClipboardPush: @Sendable (ClipboardPushPayload) -> Void
        public let onClipboardAck: @Sendable (ClipboardAckPayload) -> Void
        public let onFileRootsUpdated: @Sendable ([SafRootPayload]) -> Void
        public let onFileTransferProgress: @Sendable (FileTransferProgressPayload) -> Void
        public let onFileTransferControl: @Sendable (FileTransferControlPayload) -> Void
        public let onBatteryTelemetry: @Sendable (BatteryTelemetryPayload) -> Void
        public let onDeviceSystemProfile: @Sendable (DeviceSystemProfilePayload) -> Void
        public let onCallEvent: @Sendable (CallEventPayload) -> Void

        public init(
            onListenerReady: @escaping @Sendable (UInt16) -> Void,
            onListenerFailed: @escaping @Sendable (MacConnectError) -> Void,
            onClientStateChanged: @escaping @Sendable (ConnectionState) -> Void,
            onDeviceInfoUpdated: @escaping @Sendable (DeviceInfoPayload) -> Void,
            onHeartbeatRTT: @escaping @Sendable (Int) -> Void,
            onPeerRevoked: @escaping @Sendable () -> Void,
            onNotificationPosted: @escaping @Sendable (NotificationPostedPayload) -> Void = { _ in },
            onNotificationRemoved: @escaping @Sendable (NotificationRemovedPayload) -> Void = { _ in },
            onClipboardPush: @escaping @Sendable (ClipboardPushPayload) -> Void = { _ in },
            onClipboardAck: @escaping @Sendable (ClipboardAckPayload) -> Void = { _ in },
            onFileRootsUpdated: @escaping @Sendable ([SafRootPayload]) -> Void = { _ in },
            onFileTransferProgress: @escaping @Sendable (FileTransferProgressPayload) -> Void = { _ in },
            onFileTransferControl: @escaping @Sendable (FileTransferControlPayload) -> Void = { _ in },
            onBatteryTelemetry: @escaping @Sendable (BatteryTelemetryPayload) -> Void = { _ in },
            onDeviceSystemProfile: @escaping @Sendable (DeviceSystemProfilePayload) -> Void = { _ in },
            onCallEvent: @escaping @Sendable (CallEventPayload) -> Void = { _ in }
        ) {
            self.onListenerReady = onListenerReady
            self.onListenerFailed = onListenerFailed
            self.onClientStateChanged = onClientStateChanged
            self.onDeviceInfoUpdated = onDeviceInfoUpdated
            self.onHeartbeatRTT = onHeartbeatRTT
            self.onPeerRevoked = onPeerRevoked
            self.onNotificationPosted = onNotificationPosted
            self.onNotificationRemoved = onNotificationRemoved
            self.onClipboardPush = onClipboardPush
            self.onClipboardAck = onClipboardAck
            self.onFileRootsUpdated = onFileRootsUpdated
            self.onFileTransferProgress = onFileTransferProgress
            self.onFileTransferControl = onFileTransferControl
            self.onBatteryTelemetry = onBatteryTelemetry
            self.onDeviceSystemProfile = onDeviceSystemProfile
            self.onCallEvent = onCallEvent
        }
    }

    private let identity: MacIdentityManager
    private let pairingManager: PairingManager
    private let sessionManager: SessionManagerProtocol
    public let fileTransferEngine: FileTransferEngine
    private let logger: AppLogger
    private let callbacks: Callbacks

    private let queue = DispatchQueue(label: "com.macconnect.server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var activeWebSocketConnection: NWConnection?
    private var activePort: UInt16?

    public init(
        identity: MacIdentityManager,
        pairingManager: PairingManager,
        sessionManager: SessionManagerProtocol,
        fileTransferEngine: FileTransferEngine? = nil,
        logger: AppLogger = .shared,
        callbacks: Callbacks
    ) {
        self.identity = identity
        self.pairingManager = pairingManager
        self.sessionManager = sessionManager
        self.fileTransferEngine = fileTransferEngine ?? FileTransferEngine(logger: logger)
        self.logger = logger
        self.callbacks = callbacks
    }

    public func currentPort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return activePort
    }

    public func start(preferredPort: UInt16 = 0, advertiseBonjour: Bool = true) throws {
        stop()

        let tlsOptions = TLSConfigurationProvider.makeServerTLSOptions(identity: identity.secIdentity)
        let parameters = NWParameters(tls: tlsOptions)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false

        let newListener: NWListener
        if preferredPort > 0, let port = NWEndpoint.Port(rawValue: preferredPort) {
            newListener = try NWListener(using: parameters, on: port)
        } else {
            newListener = try NWListener(using: parameters)
        }

        if advertiseBonjour {
            let macName = Host.current().localizedName ?? "Mac"
            var txt = NetService.data(fromTXTRecord: [
                "v": Data("1.0".utf8),
                "id": Data(identity.macDeviceId.prefix(16).utf8),
                "name": Data(macName.prefix(48).utf8),
                "cap": Data("ws,https".utf8),
            ])
            newListener.service = NWListener.Service(
                name: macName,
                type: BonjourDiscoveryService.companionServiceType,
                domain: "local.",
                txtRecord: txt
            )
            _ = txt
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = newListener.port?.rawValue {
                    self.lock.lock()
                    self.activePort = port
                    self.lock.unlock()
                    self.logger.log(.info, category: "Server", "TLS 1.3 MacServer listening on port \(port)")
                    self.callbacks.onListenerReady(port)
                }
            case .failed(let err):
                self.logger.log(.error, category: "Server", "MacServer failed: \(err.localizedDescription)")
                self.callbacks.onListenerFailed(.connectionFailed(reason: err.localizedDescription))
            case .waiting(let err):
                if case .posix(let code) = err, code == .EPERM {
                    self.callbacks.onListenerFailed(.localNetworkDenied)
                }
            case .cancelled:
                self.lock.lock()
                self.activePort = nil
                self.lock.unlock()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingConnection(connection)
        }

        lock.lock()
        self.listener = newListener
        lock.unlock()

        newListener.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let activeListener = listener
        let activeWS = activeWebSocketConnection
        listener = nil
        activeWebSocketConnection = nil
        activePort = nil
        lock.unlock()

        activeWS?.cancel()
        activeListener?.cancel()
    }

    public func disconnectClient() {
        lock.lock()
        let ws = activeWebSocketConnection
        activeWebSocketConnection = nil
        lock.unlock()

        if let ws {
            let closeFrame = WebSocketFraming.encodeCloseFrame(code: 1000, reason: "Disconnected")
            ws.send(content: closeFrame, completion: .contentProcessed { _ in
                ws.cancel()
            })
        }
    }

    // MARK: - Connection & HTTP/1.1 Handling

    private func handleIncomingConnection(_ connection: NWConnection) {
        let sourceIP = Self.extractIP(from: connection.endpoint)
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.logger.log(.debug, category: "Server", "Client connection closed/failed: \(error.localizedDescription)")
            }
        }
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data(), sourceIP: sourceIP)
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data, sourceIP: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.logger.log(.debug, category: "Server", "HTTP receive error: \(error.localizedDescription)")
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            let maxAllowedBytes = Self.isChunkUploadBuffer(accumulated) ? 524_288 : 262_144
            if accumulated.count > maxAllowedBytes {
                self.sendHTTPJSON(
                    on: connection,
                    statusCode: 400,
                    statusText: "Bad Request",
                    body: ErrorPayload(code: .invalidEnvelope, category: "protocol", message: "Request too large.", retryable: false, retryAfterMs: nil, details: nil)
                )
                return
            }

            if let parsed = Self.parseHTTPRequest(from: accumulated) {
                Task {
                    await self.routeHTTPRequest(parsed, on: connection, sourceIP: sourceIP)
                }
            } else if isComplete {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, buffer: accumulated, sourceIP: sourceIP)
            }
        }
    }

    private func routeHTTPRequest(_ req: HTTPRequest, on connection: NWConnection, sourceIP: String) async {
        // Pre-auth surface: ONLY POST /v1/pair/request and POST /v1/auth/refresh
        if req.method == "POST", req.path == "/v1/pair/request" {
            guard let pairingReq = try? JSONDecoder().decode(PairingRequestPayload.self, from: req.body) else {
                sendHTTPJSON(
                    on: connection,
                    statusCode: 400,
                    statusText: "Bad Request",
                    body: ErrorPayload(code: .invalidEnvelope, category: "protocol", message: "Malformed pairing request.", retryable: false, retryAfterMs: nil, details: nil)
                )
                return
            }
            let result = await pairingManager.handlePairingRequest(pairingReq, sourceIP: sourceIP)
            if let err = result.error {
                sendHTTPJSON(on: connection, statusCode: result.statusCode, statusText: Self.httpStatusText(result.statusCode), body: err)
            } else if let resp = result.response {
                sendHTTPJSON(on: connection, statusCode: result.statusCode, statusText: Self.httpStatusText(result.statusCode), body: resp)
            }
            return
        }

        if req.method == "POST", req.path == "/v1/auth/refresh" {
            guard let refreshReq = try? JSONDecoder().decode(AuthRefreshRequestPayload.self, from: req.body) else {
                sendHTTPJSON(
                    on: connection,
                    statusCode: 400,
                    statusText: "Bad Request",
                    body: ErrorPayload(code: .invalidEnvelope, category: "protocol", message: "Malformed refresh request.", retryable: false, retryAfterMs: nil, details: nil)
                )
                return
            }
            let result = await pairingManager.handleTokenRefresh(refreshReq)
            if let err = result.error {
                if result.statusCode == 401, err.message.contains("revoked") {
                    callbacks.onPeerRevoked()
                }
                sendHTTPJSON(on: connection, statusCode: result.statusCode, statusText: Self.httpStatusText(result.statusCode), body: err)
            } else if let resp = result.response {
                sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: resp)
            }
            return
        }

        // Authenticated endpoints require valid Bearer token + X-MacConnect-Device-Id
        guard let deviceId = req.headers["x-macconnect-device-id"]?.lowercased(),
              let bearer = Self.extractBearerToken(from: req.headers["authorization"]),
              (try? sessionManager.validateAccessToken(bearer, deviceId: deviceId, nowMs: Int64(Date().timeIntervalSince1970 * 1000))) == true else {
            sendHTTPJSON(
                on: connection,
                statusCode: 401,
                statusText: "Unauthorized",
                body: ErrorPayload(code: .unauthorized, category: "auth", message: "Valid bearer token required.", retryable: false, retryAfterMs: nil, details: nil)
            )
            return
        }

        if req.method == "POST", req.path == "/v1/auth/revoke" {
            try? sessionManager.revokePairedDevice()
            fileTransferEngine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: true)
            callbacks.onPeerRevoked()
            sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: ["revoked": true])
            disconnectClient()
            return
        }

        if req.method == "GET", req.path == "/v1/device/info" {
            let macName = Host.current().localizedName ?? "Mac"
            let macInfo = DeviceInfoPayload(
                deviceId: identity.macDeviceId,
                platform: .macos,
                deviceName: macName,
                manufacturer: "Apple",
                model: "Mac",
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                apiLevel: nil,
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
            sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: macInfo)
            return
        }

        if req.method == "POST", req.path == "/v1/device/system-profile" {
            guard let rawProfile = try? JSONDecoder().decode(DeviceSystemProfilePayload.self, from: req.body),
                  let validated = rawProfile.validated() else {
                sendHTTPJSON(
                    on: connection,
                    statusCode: 400,
                    statusText: "Bad Request",
                    body: ErrorPayload(code: .invalidEnvelope, category: "telemetry", message: "Invalid system profile", retryable: false, retryAfterMs: nil, details: nil)
                )
                return
            }
            callbacks.onDeviceSystemProfile(validated)
            sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: ["accepted": true])
            return
        }

        if req.method == "GET", req.path == "/v1/ws",
           req.headers["upgrade"]?.lowercased() == "websocket",
           let wsKey = req.headers["sec-websocket-key"] {
            upgradeToWebSocket(on: connection, wsKey: wsKey, expectedDeviceId: deviceId)
            return
        }

        // Phase 8 — Authenticated SAF / MediaStore Relay & Chunked Transfer Endpoints
        if req.method == "POST", req.path == "/v1/files/catalog/roots" {
            guard let rootsPayload = try? JSONDecoder().decode(FileRootsResponsePayload.self, from: req.body) else {
                sendHTTPJSON(on: connection, statusCode: 400, statusText: "Bad Request", body: ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Invalid roots payload", retryable: false, retryAfterMs: nil, details: nil))
                return
            }
            callbacks.onFileRootsUpdated(rootsPayload.roots)
            sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: ["accepted": rootsPayload.roots.count])
            return
        }

        if req.method == "GET", req.path == "/v1/transfers/commands/next" {
            let waitMs = Int(req.queryItems["waitMs"] ?? "12000") ?? 12_000
            let commands = await fileTransferEngine.awaitNextCommands(forDeviceId: deviceId, waitMs: waitMs)
            if commands.isEmpty {
                sendHTTPData(on: connection, statusCode: 204, statusText: "No Content", contentType: "application/json", data: Data())
            } else {
                sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: commands)
            }
            return
        }

        if req.method == "POST", req.path.hasPrefix("/v1/transfers/commands/"), req.path.hasSuffix("/response") {
            let requestId = Self.extractPathSegment(req.path, prefix: "/v1/transfers/commands/", suffix: "/response")
            let isError = req.headers["x-macconnect-command-error"]?.lowercased() == "true"
            let contentType = req.headers["content-type"] ?? "application/json"
            let accepted = !requestId.isEmpty && fileTransferEngine.completeCommandResponse(
                requestId: requestId,
                fromDeviceId: deviceId,
                contentType: contentType,
                data: req.body,
                isError: isError
            )
            if accepted {
                sendHTTPJSON(on: connection, statusCode: 200, statusText: "OK", body: ["accepted": true])
            } else {
                sendHTTPJSON(on: connection, statusCode: 404, statusText: "Not Found", body: ErrorPayload(code: .notFound, category: "transfer", message: "Unknown or mismatched command requestId", retryable: false, retryAfterMs: nil, details: nil))
            }
            return
        }

        if req.method == "POST", req.path == "/v1/files/transfer/init" {
            guard let initPayload = try? JSONDecoder().decode(FileTransferInitPayload.self, from: req.body) else {
                sendHTTPJSON(on: connection, statusCode: 400, statusText: "Bad Request", body: ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Malformed file_transfer_init", retryable: false, retryAfterMs: nil, details: nil))
                return
            }
            let resp = fileTransferEngine.handleInitDownloadFromPhone(initPayload, ownerDeviceId: deviceId)
            sendHTTPData(on: connection, statusCode: resp.statusCode, statusText: Self.httpStatusText(resp.statusCode), contentType: "application/json", data: resp.data)
            return
        }

        if req.method == "PUT", req.path.hasPrefix("/v1/files/transfer/"), req.path.hasSuffix("/chunk") {
            let idStr = Self.extractPathSegment(req.path, prefix: "/v1/files/transfer/", suffix: "/chunk")
            guard let transferId = UUID(uuidString: idStr) else {
                sendHTTPJSON(on: connection, statusCode: 400, statusText: "Bad Request", body: ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Invalid transferId", retryable: false, retryAfterMs: nil, details: nil))
                return
            }
            let resp = fileTransferEngine.handleIncomingChunk(
                transferId: transferId,
                ownerDeviceId: deviceId,
                contentRangeHeader: req.headers["content-range"],
                chunkData: req.body
            )
            sendHTTPData(on: connection, statusCode: resp.statusCode, statusText: Self.httpStatusText(resp.statusCode), contentType: "application/json", data: resp.data)
            return
        }

        if req.method == "GET", req.path.hasPrefix("/v1/files/transfer/"), req.path.hasSuffix("/chunk") {
            let idStr = Self.extractPathSegment(req.path, prefix: "/v1/files/transfer/", suffix: "/chunk")
            guard let transferId = UUID(uuidString: idStr) else {
                sendHTTPJSON(on: connection, statusCode: 400, statusText: "Bad Request", body: ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Invalid transferId", retryable: false, retryAfterMs: nil, details: nil))
                return
            }
            let res = fileTransferEngine.readUploadChunk(
                transferId: transferId,
                ownerDeviceId: deviceId,
                rangeHeader: req.headers["range"]
            )
            if let data = res.data {
                var extra: [String: String] = [:]
                if let cr = res.contentRange { extra["Content-Range"] = cr }
                sendHTTPData(on: connection, statusCode: res.statusCode, statusText: Self.httpStatusText(res.statusCode), contentType: "application/octet-stream", extraHeaders: extra, data: data)
            } else if let err = res.error {
                sendHTTPJSON(on: connection, statusCode: res.statusCode, statusText: Self.httpStatusText(res.statusCode), body: err)
            }
            return
        }

        sendHTTPJSON(
            on: connection,
            statusCode: 404,
            statusText: "Not Found",
            body: ErrorPayload(code: .notFound, category: "protocol", message: "Unknown endpoint \(req.path)", retryable: false, retryAfterMs: nil, details: nil)
        )
    }

    // MARK: - WebSocket Upgrade & Authenticated Session

    private func upgradeToWebSocket(on connection: NWConnection, wsKey: String, expectedDeviceId: String) {
        let accept = WebSocketFraming.acceptHeaderValue(forClientKey: wsKey)
        let handshake = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        connection.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.logger.log(.error, category: "WebSocket", "101 handshake send failed: \(error.localizedDescription)")
                connection.cancel()
                return
            }

            let nonce = PairingManager.randomBase64URL(byteCount: 24)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let challenge = AuthChallengePayload(
                nonce: nonce,
                serverTimestampMs: nowMs,
                expiresAtMs: nowMs + 5_000
            )
            let env = ProtocolEnvelope(
                type: .authChallenge,
                timestamp: nowMs,
                deviceId: self.identity.macDeviceId,
                payload: challenge
            )
            guard let frameData = Self.encodeEnvelopeFrame(env) else {
                connection.cancel()
                return
            }

            self.callbacks.onClientStateChanged(.authenticating)
            connection.send(content: frameData, completion: .contentProcessed { err in
                if err != nil {
                    connection.cancel()
                    return
                }
                self.startWebSocketReadLoop(
                    on: connection,
                    expectedDeviceId: expectedDeviceId,
                    expectedNonce: nonce,
                    nonceExpiresAtMs: nowMs + 5_000
                )
            })
        })
    }

    private final class WebSocketReadState: @unchecked Sendable {
        var isAuthenticated = false
        var buffer = Data()
    }

    private func startWebSocketReadLoop(
        on connection: NWConnection,
        expectedDeviceId: String,
        expectedNonce: String,
        nonceExpiresAtMs: Int64
    ) {
        let state = WebSocketReadState()

        // Enforce 5-second auth timeout
        queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let currentActive = self.activeWebSocketConnection
            self.lock.unlock()
            if currentActive !== connection && !state.isAuthenticated {
                connection.send(content: WebSocketFraming.encodeCloseFrame(code: 4001, reason: "Auth timeout"), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }

        func readNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if error != nil || (isComplete && (data == nil || data?.isEmpty == true)) {
                    self.handleSocketClosed(connection)
                    return
                }
                if let data {
                    state.buffer.append(data)
                }

                do {
                    let frames = try WebSocketFraming.parseFrames(from: &state.buffer)
                    for frame in frames {
                        switch frame.opcode {
                        case .close:
                            self.handleSocketClosed(connection)
                            return
                        case .ping:
                            let pong = WebSocketFraming.encodeServerFrame(opcode: .pong, payload: frame.payload)
                            connection.send(content: pong, completion: .contentProcessed { _ in })
                        case .pong:
                            break
                        case .text:
                            let keepOpen = self.handleWebSocketText(
                                frame.payload,
                                on: connection,
                                expectedDeviceId: expectedDeviceId,
                                expectedNonce: expectedNonce,
                                nonceExpiresAtMs: nonceExpiresAtMs,
                                isAuthenticated: &state.isAuthenticated
                            )
                            if !keepOpen {
                                return
                            }
                        default:
                            break
                        }
                    }
                    readNext()
                } catch {
                    self.logger.log(.warning, category: "WebSocket", "Frame parse failure: \(error.localizedDescription)")
                    self.handleSocketClosed(connection)
                }
            }
        }

        readNext()
    }

    private func handleWebSocketText(
        _ data: Data,
        on connection: NWConnection,
        expectedDeviceId: String,
        expectedNonce: String,
        nonceExpiresAtMs: Int64,
        isAuthenticated: inout Bool
    ) -> Bool {
        // Peek envelope header
        struct EnvelopeHeader: Decodable {
            let id: UUID
            let type: MessageType
            let timestamp: Int64
            let correlationId: UUID?
            let deviceId: String
            let version: String
        }

        guard let header = try? JSONDecoder().decode(EnvelopeHeader.self, from: data),
              header.version == "1.0",
              header.deviceId.lowercased() == expectedDeviceId else {
            logger.log(.warning, category: "WebSocket", "Rejected WS envelope code=4002 bytes=\(data.count)")
            sendClose(on: connection, code: 4002, reason: "Invalid envelope or version")
            return false
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard abs(nowMs - header.timestamp) <= 300_000,
              sessionManager.recordSeenEnvelopeID(header.id, now: Date()) else {
            logger.log(.warning, category: "WebSocket", "Rejected WS replay/clock-skew type=\(header.type.rawValue)")
            sendClose(on: connection, code: 4001, reason: "Replay or clock skew violation")
            return false
        }

        if !isAuthenticated {
            guard header.type == .authVerify,
                  nowMs <= nonceExpiresAtMs,
                  let verifyEnv = try? JSONDecoder().decode(ProtocolEnvelope<AuthVerifyPayload>.self, from: data),
                  verifyEnv.payload.nonce == expectedNonce,
                  verifySignature(verifyEnv.payload, deviceId: expectedDeviceId) else {
                logger.log(.warning, category: "WebSocket", "Rejected pre-auth WS frame type=\(header.type.rawValue) code=4001")
                sendClose(on: connection, code: 4001, reason: "Authentication failed")
                return false
            }

            isAuthenticated = true
            lock.lock()
            let previous = activeWebSocketConnection
            activeWebSocketConnection = connection
            lock.unlock()
            previous?.cancel()

            let ack = AuthAckPayload(
                authenticated: true,
                sessionId: UUID(),
                grantedScopes: ["telemetry", "notifications", "clipboard", "files"]
            )
            let ackEnv = ProtocolEnvelope(
                type: .authAck,
                timestamp: nowMs,
                correlationId: header.id,
                deviceId: identity.macDeviceId,
                payload: ack
            )
            if let frame = Self.encodeEnvelopeFrame(ackEnv) {
                connection.send(content: frame, completion: .contentProcessed { _ in })
            }
            logger.log(.info, category: "WebSocket", "Authenticated WSS session for prefix=\(expectedDeviceId.prefix(8))")
            callbacks.onDeviceInfoUpdated(verifyEnv.payload.deviceInfo)
            callbacks.onClientStateChanged(.connected)
            return true
        }

        switch header.type {
        case .systemPing:
            if let pingEnv = try? JSONDecoder().decode(ProtocolEnvelope<PingPayload>.self, from: data) {
                let rtt = max(0, Int(nowMs - pingEnv.payload.sentAtMs))
                let pong = PongPayload(
                    kind: "pong",
                    seq: pingEnv.payload.seq,
                    sentAtMs: pingEnv.payload.sentAtMs,
                    receivedAtMs: nowMs,
                    rttMs: rtt,
                    sessionState: "connected"
                )
                let pongEnv = ProtocolEnvelope(
                    type: .systemPong,
                    timestamp: nowMs,
                    correlationId: header.id,
                    deviceId: identity.macDeviceId,
                    payload: pong
                )
                if let frame = Self.encodeEnvelopeFrame(pongEnv) {
                    connection.send(content: frame, completion: .contentProcessed { _ in })
                }
                callbacks.onHeartbeatRTT(rtt)
            }
        case .deviceInfo:
            if let infoEnv = try? JSONDecoder().decode(ProtocolEnvelope<DeviceInfoPayload>.self, from: data) {
                callbacks.onDeviceInfoUpdated(infoEnv.payload)
            }
        case .telemetryBattery:
            if let battEnv = try? JSONDecoder().decode(ProtocolEnvelope<BatteryTelemetryPayload>.self, from: data),
               let validated = battEnv.payload.validated() {
                logger.log(
                    .debug,
                    category: "Telemetry",
                    "Received telemetry.battery level=\(validated.levelPercent)% charging=\(validated.isCharging)"
                )
                callbacks.onBatteryTelemetry(validated)
            }
        case .callEvent:
            if let callEnv = try? JSONDecoder().decode(ProtocolEnvelope<CallEventPayload>.self, from: data),
               let validated = callEnv.payload.validated() {
                logger.log(
                    .info,
                    category: "Calls",
                    "Received call.event state=\(validated.state.rawValue) id=\(validated.callId.prefix(8)) level=\(validated.capabilityLevel.rawValue)"
                )
                callbacks.onCallEvent(validated)
            }
        case .notificationPosted:
            if let noteEnv = try? JSONDecoder().decode(ProtocolEnvelope<NotificationPostedPayload>.self, from: data) {
                logger.log(
                    .info,
                    category: "Notifications",
                    "Received notification.posted pkg=\(noteEnv.payload.packageName) redacted=\(noteEnv.payload.isSensitiveRedacted) actions=\(noteEnv.payload.actions.count)"
                )
                callbacks.onNotificationPosted(noteEnv.payload)
            }
        case .notificationRemoved:
            if let remEnv = try? JSONDecoder().decode(ProtocolEnvelope<NotificationRemovedPayload>.self, from: data) {
                logger.log(
                    .info,
                    category: "Notifications",
                    "Received notification.removed pkg=\(remEnv.payload.packageName) reason=\(remEnv.payload.reason.rawValue)"
                )
                callbacks.onNotificationRemoved(remEnv.payload)
            }
        case .clipboardPush:
            if let clipEnv = try? JSONDecoder().decode(ProtocolEnvelope<ClipboardPushPayload>.self, from: data) {
                logger.log(
                    .info,
                    category: "Clipboard",
                    "Received clipboard.push src=\(clipEnv.payload.sourcePlatform.rawValue) trigger=\(clipEnv.payload.originTrigger.rawValue) chars=\(clipEnv.payload.textUtf8.count) sha=\(clipEnv.payload.contentSha256.prefix(8))"
                )
                callbacks.onClipboardPush(clipEnv.payload)
            } else {
                logger.log(.warning, category: "Clipboard", "Failed to decode clipboard.push payload bytes=\(data.count)")
            }
        case .clipboardAck:
            if let ackEnv = try? JSONDecoder().decode(ProtocolEnvelope<ClipboardAckPayload>.self, from: data) {
                logger.log(
                    .info,
                    category: "Clipboard",
                    "Received clipboard.ack applied=\(ackEnv.payload.applied) reason=\(ackEnv.payload.skippedReason?.rawValue ?? "none") sha=\(ackEnv.payload.contentSha256.prefix(8))"
                )
                callbacks.onClipboardAck(ackEnv.payload)
            } else {
                logger.log(.warning, category: "Clipboard", "Failed to decode clipboard.ack payload bytes=\(data.count)")
            }
        case .fileTransferProgress:
            if let progEnv = try? JSONDecoder().decode(ProtocolEnvelope<FileTransferProgressPayload>.self, from: data) {
                fileTransferEngine.updateFromPhoneProgress(progEnv.payload, ownerDeviceId: expectedDeviceId)
                callbacks.onFileTransferProgress(progEnv.payload)
            } else {
                logger.log(.warning, category: "Files", "Failed to decode file.transfer_progress payload")
            }
        case .fileTransferControl:
            if let ctrlEnv = try? JSONDecoder().decode(ProtocolEnvelope<FileTransferControlPayload>.self, from: data) {
                fileTransferEngine.applyControl(ctrlEnv.payload, ownerDeviceId: expectedDeviceId)
                callbacks.onFileTransferControl(ctrlEnv.payload)
            } else {
                logger.log(.warning, category: "Files", "Failed to decode file.transfer_control payload")
            }
        default:
            break
        }
        return true
    }

    /// Sends an authenticated protocol envelope over the active WebSocket connection.
    @discardableResult
    public func sendProtocolEnvelope<P: Codable & Sendable>(type: MessageType, payload: P) -> Bool {
        sendNotificationEnvelope(type: type, payload: payload)
    }

    /// Sends an authenticated protocol envelope over the active WebSocket connection.
    @discardableResult
    public func sendNotificationEnvelope<P: Codable & Sendable>(type: MessageType, payload: P) -> Bool {
        lock.lock()
        let connection = activeWebSocketConnection
        lock.unlock()

        guard let connection else {
            logger.log(.warning, category: "WebSocket", "Cannot send type=\(type.rawValue): no active authenticated WebSocket")
            return false
        }

        let envelope = ProtocolEnvelope(
            type: type,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: identity.macDeviceId,
            payload: payload
        )
        guard let frame = Self.encodeEnvelopeFrame(envelope) else {
            logger.log(.warning, category: "WebSocket", "Failed to encode frame type=\(type.rawValue)")
            return false
        }
        connection.send(content: frame, completion: .contentProcessed { _ in })
        return true
    }

    private func verifySignature(_ verify: AuthVerifyPayload, deviceId: String) -> Bool {
        guard let record = try? sessionManager.loadPairedDevice(),
              record.deviceId == deviceId,
              let pubKeyB64 = record.publicKeyBase64,
              let pubKeyData = Data(base64Encoded: pubKeyB64),
              let sigData = Data(base64Encoded: verify.signatureBase64),
              let pubKey = try? P256.Signing.PublicKey(derRepresentation: pubKeyData),
              let ecdsaSig = try? P256.Signing.ECDSASignature(derRepresentation: sigData) else {
            return false
        }
        let msg = Data("\(verify.nonce)|\(deviceId)|\(verify.clientTimestampMs)".utf8)
        return pubKey.isValidSignature(ecdsaSig, for: msg)
    }

    private func sendClose(on connection: NWConnection, code: UInt16, reason: String) {
        let frame = WebSocketFraming.encodeCloseFrame(code: code, reason: reason)
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            self?.handleSocketClosed(connection)
        })
    }

    private func handleSocketClosed(_ connection: NWConnection) {
        lock.lock()
        let wasActive = activeWebSocketConnection === connection
        if wasActive {
            activeWebSocketConnection = nil
        }
        lock.unlock()
        connection.cancel()
        if wasActive {
            callbacks.onClientStateChanged(.disconnected)
        }
    }

    private func sendHTTPJSON<T: Encodable>(on connection: NWConnection, statusCode: Int, statusText: String, body: T) {
        let jsonData = (try? JSONEncoder().encode(body)) ?? Data("{}".utf8)
        sendHTTPData(on: connection, statusCode: statusCode, statusText: statusText, contentType: "application/json", data: jsonData)
    }

    private func sendHTTPData(
        on connection: NWConnection,
        statusCode: Int,
        statusText: String,
        contentType: String,
        extraHeaders: [String: String] = [:],
        data: Data
    ) {
        var header = "HTTP/1.1 \(statusCode) \(statusText)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(data.count)\r\n" +
            "Connection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var full = Data(header.utf8)
        full.append(data)
        connection.send(content: full, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func encodeEnvelopeFrame<P: Codable & Sendable>(_ envelope: ProtocolEnvelope<P>) -> Data? {
        guard let data = try? JSONEncoder().encode(envelope) else { return nil }
        return WebSocketFraming.encodeServerFrame(opcode: .text, payload: data)
    }

    private static func parseHTTPRequest(from data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: separator) else { return nil }

        let headerData = data[..<range.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                headers[key] = value
            }
        }

        let bodyStart = range.upperBound
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard data.count >= bodyStart + contentLength else { return nil }

        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        let rawTarget = String(parts[1])
        let comps = URLComponents(string: rawTarget)
        let pathOnly = comps?.path ?? String(rawTarget.split(separator: "?").first ?? parts[1])
        var queryItems: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            if let val = item.value {
                queryItems[item.name] = val
            }
        }
        return HTTPRequest(method: String(parts[0]), path: pathOnly, queryItems: queryItems, headers: headers, body: body)
    }

    private static func isChunkUploadBuffer(_ data: Data) -> Bool {
        let prefixCount = min(data.count, 160)
        guard let head = String(data: data.prefix(prefixCount), encoding: .utf8) else { return false }
        return head.hasPrefix("PUT /v1/files/transfer/") || head.hasPrefix("POST /v1/transfers/commands/")
    }

    private static func extractPathSegment(_ path: String, prefix: String, suffix: String) -> String {
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return "" }
        let start = path.index(path.startIndex, offsetBy: prefix.count)
        let end = path.index(path.endIndex, offsetBy: -suffix.count)
        guard start < end else { return "" }
        return String(path[start..<end])
    }

    private static func extractBearerToken(from header: String?) -> String? {
        guard let header, header.lowercased().hasPrefix("bearer ") else { return nil }
        return String(header.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractIP(from endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint {
            return "\(host)"
        }
        return "unknown"
    }

    private static func httpStatusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 416: return "Range Not Satisfiable"
        case 422: return "Unprocessable Entity"
        case 429: return "Too Many Requests"
        default: return "Internal Server Error"
        }
    }
}
