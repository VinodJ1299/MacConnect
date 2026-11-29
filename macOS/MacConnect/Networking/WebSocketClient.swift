import Foundation
import Network

/// Protocol abstraction for MacConnect's authenticated TLS 1.3 WebSocket transport.
public protocol WebSocketClientProtocol: AnyObject, Sendable {
    func connect(
        host: String,
        port: UInt16,
        expectedPinSHA256Hex: String,
        onStateChange: @escaping @Sendable (ConnectionState) -> Void
    )
    func disconnect()
}

/// TLS 1.3 pinned WebSocket transport built on `Network.framework` (`NWConnection` + `NWProtocolWebSocket`).
/// Never weakens certificate verification: requires an explicit 64-hex SPKI/leaf pin.
public final class TLSWebSocketClient: WebSocketClientProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.macconnect.websocket")
    private let logger: AppLogger
    private let lock = NSLock()
    private var connection: NWConnection?

    public init(logger: AppLogger = .shared) {
        self.logger = logger
    }

    public func connect(
        host: String,
        port: UInt16,
        expectedPinSHA256Hex: String,
        onStateChange: @escaping @Sendable (ConnectionState) -> Void
    ) {
        disconnect()

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onStateChange(.error(.invalidInput("Invalid port \(port)")))
            return
        }

        let tlsConfig = TLSConfigurationProvider(expectedLeafKeySHA256Hex: expectedPinSHA256Hex)
        let tlsOptions = tlsConfig.makeTLSOptions()
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = false

        let parameters = NWParameters(tls: tlsOptions)
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        parameters.prohibitExpensivePaths = false

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .preparing, .setup:
                onStateChange(.connectingTLS)
            case .ready:
                self.logger.log(.info, category: "WebSocket", "TLS WebSocket transport ready; awaiting auth handshake")
                onStateChange(.authenticating)
            case .waiting(let error):
                self.logger.log(.warning, category: "WebSocket", "WebSocket waiting: \(error.localizedDescription)")
                onStateChange(.reconnecting(attempt: 1))
            case .failed(let error):
                self.logger.log(.error, category: "WebSocket", "WebSocket failed: \(error.localizedDescription)")
                onStateChange(.error(.connectionFailed(reason: error.localizedDescription)))
            case .cancelled:
                onStateChange(.disconnected)
            @unknown default:
                break
            }
        }

        lock.lock()
        self.connection = conn
        lock.unlock()

        conn.start(queue: queue)
    }

    public func disconnect() {
        lock.lock()
        let active = connection
        connection = nil
        lock.unlock()

        active?.cancel()
    }
}
