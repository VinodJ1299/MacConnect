import Foundation
import Observation
import SwiftUI

/// Feature availability summary shown honestly on the Dashboard.
public struct FeatureIndicator: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let symbolName: String
    public let statusText: String
    public let isAvailableNow: Bool

    public init(id: String, title: String, symbolName: String, statusText: String, isAvailableNow: Bool) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.statusText = statusText
        self.isAvailableNow = isAvailableNow
    }
}

/// Central `@MainActor` coordinator managing discovery, session state, and navigation.
/// Never fabricates device connectivity: reflects real Keychain & `NWBrowser` state only.
@MainActor
@Observable
public final class AppCoordinator {
    public var selectedSection: NavigationSection = .dashboard
    public var connectionState: ConnectionState = .unpaired
    public var discoveryState: DiscoveryState = .idle
    public var discoveredEndpoints: [DiscoveredEndpoint] = []
    public var pairedDevice: PairedDeviceRecord?
    public var lastError: MacConnectError?
    public var recentLogs: [LogEntry] = []

    public let settings: SettingsStore
    private let discoveryService: DiscoveryServiceProtocol
    private let sessionManager: SessionManagerProtocol
    private let webSocketClient: WebSocketClientProtocol
    private let logger: AppLogger

    public init(
        settings: SettingsStore? = nil,
        discoveryService: DiscoveryServiceProtocol? = nil,
        sessionManager: SessionManagerProtocol? = nil,
        webSocketClient: WebSocketClientProtocol? = nil,
        logger: AppLogger = .shared
    ) {
        self.settings = settings ?? SettingsStore()
        self.logger = logger
        self.discoveryService = discoveryService ?? BonjourDiscoveryService(logger: logger)
        self.sessionManager = sessionManager ?? DeviceSessionManager(logger: logger)
        self.webSocketClient = webSocketClient ?? TLSWebSocketClient(logger: logger)
        loadInitialState()
    }

    public func loadInitialState() {
        do {
            let record = try sessionManager.loadPairedDevice()
            self.pairedDevice = record
            self.connectionState = record == nil ? .unpaired : .disconnected
        } catch let error as MacConnectError {
            self.pairedDevice = nil
            self.connectionState = .error(error)
            self.lastError = error
        } catch {
            let wrapped = MacConnectError.connectionFailed(reason: error.localizedDescription)
            self.pairedDevice = nil
            self.connectionState = .error(wrapped)
            self.lastError = wrapped
        }
        refreshLogs()
    }

    public func startDiscovery() {
        lastError = nil
        discoveryState = .browsing
        if pairedDevice != nil {
            connectionState = .discovering
        }
        logger.log(.info, category: "Coordinator", "Starting Bonjour discovery for _macconnect._tcp")

        discoveryService.startBrowsing(
            onResults: { [weak self] endpoints in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.discoveredEndpoints = endpoints
                    self.refreshLogs()
                }
            },
            onStateChange: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.discoveryState = state
                    switch state {
                    case .localNetworkPermissionPending:
                        self.lastError = .localNetworkDenied
                    case .failed(let reason):
                        self.lastError = .discoveryFailed(reason: reason)
                    default:
                        break
                    }
                    self.refreshLogs()
                }
            }
        )
        refreshLogs()
    }

    public func stopDiscovery() {
        discoveryService.stopBrowsing()
        discoveryState = .idle
        discoveredEndpoints = []
        if pairedDevice == nil {
            connectionState = .unpaired
        } else if !connectionState.isConnected {
            connectionState = .disconnected
        }
        logger.log(.info, category: "Coordinator", "Stopped Bonjour discovery")
        refreshLogs()
    }

    public func revokePairedDevice() {
        webSocketClient.disconnect()
        do {
            try sessionManager.revokePairedDevice()
            pairedDevice = nil
            connectionState = .revoked
            lastError = nil
        } catch let error as MacConnectError {
            lastError = error
            connectionState = .error(error)
        } catch {
            let wrapped = MacConnectError.keychainFailure(status: -1, operation: "delete")
            lastError = wrapped
            connectionState = .error(wrapped)
        }
        refreshLogs()
    }

    public func clearError() {
        lastError = nil
        if pairedDevice == nil {
            connectionState = .unpaired
        } else if case .error = connectionState {
            connectionState = .disconnected
        }
    }

    public func refreshLogs() {
        recentLogs = logger.recentEntries().reversed()
    }

    public var isDiscovering: Bool {
        if case .browsing = discoveryState { return true }
        return false
    }

    public var menuBarSymbolName: String {
        switch connectionState {
        case .connected: return "iphone.radiowaves.left.and.right"
        case .discovering, .connectingTLS, .authenticating, .reconnecting: return "antenna.radiowaves.left.and.right"
        case .error: return "exclamationmark.triangle"
        case .unpaired, .disconnected, .revoked: return "iphone.slash"
        }
    }

    public var featureIndicators: [FeatureIndicator] {
        [
            FeatureIndicator(
                id: "discovery",
                title: "Bonjour Wi-Fi Discovery",
                symbolName: "wifi",
                statusText: isDiscovering ? "Browsing _macconnect._tcp" : "Ready (Idle)",
                isAvailableNow: true
            ),
            FeatureIndicator(
                id: "mirroring",
                title: "scrcpy & ADB Tooling",
                symbolName: "iphone.and.arrow.forward",
                statusText: (settings.adbExists && settings.scrcpyExists)
                    ? "Tools Detected (Phase 9)"
                    : "Configure Tool Paths",
                isAvailableNow: settings.adbExists && settings.scrcpyExists
            ),
            FeatureIndicator(
                id: "notifications",
                title: "Notification Sync",
                symbolName: "bell.badge",
                statusText: "Requires Paired Phone (Phase 6)",
                isAvailableNow: false
            ),
            FeatureIndicator(
                id: "files",
                title: "SAF Files & Photos",
                symbolName: "folder",
                statusText: "Requires Paired Phone (Phase 8)",
                isAvailableNow: false
            ),
            FeatureIndicator(
                id: "calls",
                title: "Call Alerts (L1/L2)",
                symbolName: "phone",
                statusText: "Alerts in Phase 11 (Audio N/A)",
                isAvailableNow: false
            ),
            FeatureIndicator(
                id: "clipboard",
                title: "Clipboard Sync",
                symbolName: "doc.on.clipboard",
                statusText: "Opt-in Sync in Phase 12",
                isAvailableNow: false
            ),
        ]
    }
}
