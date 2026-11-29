import AppKit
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

/// Central `@MainActor` coordinator managing discovery, TLS 1.3 server, QR pairing, and session state.
/// Never fabricates device connectivity: reflects real Keychain, `NWListener`, and `NWBrowser` state only.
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

    // Phase 5 — Server, QR Pairing & Heartbeat state
    public var serverPort: UInt16?
    public var activeQRPayload: QRPayload?
    public var activeQRImage: NSImage?
    public var activeQRJSONString: String?
    public var qrSecondsRemaining: Int = 0
    public var pendingPairingApproval: PendingPairingApproval?
    public var lastHeartbeatRTTMs: Int?
    public var lastSyncDate: Date?

    // Phase 6 — Notification Synchronization state
    public let notificationStore: NotificationStore
    public var systemNotificationAuthStatus: MacNotificationAuthStatus = .notDetermined
    public var remoteNotificationSyncEnabled: Bool = false

    // Phase 7 — Clipboard Synchronization state
    public let clipboardStore: ClipboardSyncStore
    public var remoteClipboardSyncEnabled: Bool = false

    public let settings: SettingsStore
    private let discoveryService: DiscoveryServiceProtocol
    private let sessionManager: SessionManagerProtocol
    private let webSocketClient: WebSocketClientProtocol
    private let notificationBridge: MacNotificationBridgeProtocol
    private let pasteboardBridge: MacPasteboardBridgeProtocol
    private let logger: AppLogger

    private var identityManager: MacIdentityManager?
    private var pairingManager: PairingManager?
    private var macServer: MacServer?
    private var qrCountdownTask: Task<Void, Never>?
    private var pasteboardMonitorTask: Task<Void, Never>?

    public init(
        settings: SettingsStore? = nil,
        discoveryService: DiscoveryServiceProtocol? = nil,
        sessionManager: SessionManagerProtocol? = nil,
        webSocketClient: WebSocketClientProtocol? = nil,
        notificationBridge: MacNotificationBridgeProtocol? = nil,
        notificationStore: NotificationStore? = nil,
        pasteboardBridge: MacPasteboardBridgeProtocol? = nil,
        clipboardStore: ClipboardSyncStore? = nil,
        logger: AppLogger = .shared
    ) {
        self.settings = settings ?? SettingsStore()
        self.logger = logger
        self.discoveryService = discoveryService ?? BonjourDiscoveryService(logger: logger)
        self.sessionManager = sessionManager ?? DeviceSessionManager(logger: logger)
        self.webSocketClient = webSocketClient ?? TLSWebSocketClient(logger: logger)
        let resolvedBridge = notificationBridge ?? SystemMacNotificationBridge(logger: logger)
        self.notificationBridge = resolvedBridge
        self.notificationStore = notificationStore ?? NotificationStore()
        let resolvedPasteboard = pasteboardBridge ?? SystemMacPasteboardBridge()
        self.pasteboardBridge = resolvedPasteboard
        self.clipboardStore = clipboardStore ?? ClipboardSyncStore(pasteboard: resolvedPasteboard, logger: logger)
        self.systemNotificationAuthStatus = resolvedBridge.authorizationStatus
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

    public func startServerIfNeeded(preferredPort: UInt16 = 51443, identityLabel: String = "default") {
        guard macServer == nil else { return }
        do {
            let identity = try MacIdentityManager(identityLabel: identityLabel, logger: logger)
            let pairing = PairingManager(
                identity: identity,
                sessionManager: sessionManager,
                logger: logger
            ) { [weak self] approval in
                Task { @MainActor [weak self] in
                    self?.pendingPairingApproval = approval
                    self?.refreshLogs()
                }
            }

            let callbacks = MacServer.Callbacks(
                onListenerReady: { [weak self] port in
                    Task { @MainActor [weak self] in
                        self?.serverPort = port
                        self?.refreshLogs()
                    }
                },
                onListenerFailed: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.lastError = error
                        self?.connectionState = .error(error)
                        self?.refreshLogs()
                    }
                },
                onClientStateChanged: { [weak self] state in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if state == .disconnected && self.pairedDevice == nil {
                            self.connectionState = .unpaired
                        } else {
                            self.connectionState = state
                        }
                        if state == .connected {
                            self.lastSyncDate = Date()
                            self.clearQRDisplay()
                            self.syncNotificationFilterPolicy()
                            self.startPasteboardMonitorLoop()
                        } else if state == .disconnected || state == .revoked || state == .unpaired {
                            self.remoteNotificationSyncEnabled = false
                            self.remoteClipboardSyncEnabled = false
                            self.stopPasteboardMonitorLoop()
                        }
                        self.refreshLogs()
                    }
                },
                onDeviceInfoUpdated: { [weak self] info in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.remoteNotificationSyncEnabled = info.capabilities.notificationSync
                        self.remoteClipboardSyncEnabled = info.capabilities.clipboardPush
                        self.logger.log(
                            .info,
                            category: "Clipboard",
                            "Updated peer capability clipboardPush=\(info.capabilities.clipboardPush) notificationSync=\(info.capabilities.notificationSync)"
                        )
                        if let existing = self.pairedDevice {
                            let updated = PairedDeviceRecord(
                                deviceId: existing.deviceId,
                                displayName: info.deviceName,
                                model: info.model,
                                manufacturer: info.manufacturer,
                                osVersion: info.osVersion,
                                certFingerprint: existing.certFingerprint,
                                publicKeyBase64: existing.publicKeyBase64,
                                pairedAt: existing.pairedAt,
                                lastSeenAt: Date()
                            )
                            try? self.sessionManager.savePairedDevice(updated)
                            self.pairedDevice = updated
                        }
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onHeartbeatRTT: { [weak self] rtt in
                    Task { @MainActor [weak self] in
                        self?.lastHeartbeatRTTMs = rtt
                        self?.lastSyncDate = Date()
                    }
                },
                onPeerRevoked: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.pairedDevice = nil
                        self.connectionState = .revoked
                        self.lastHeartbeatRTTMs = nil
                        self.remoteNotificationSyncEnabled = false
                        self.remoteClipboardSyncEnabled = false
                        self.stopPasteboardMonitorLoop()
                        self.notificationStore.clearAll()
                        self.notificationBridge.removeAllDelivered()
                        self.clipboardStore.isSyncEnabled = false
                        self.clipboardStore.autoPushFromMac = false
                        self.clipboardStore.clearHistoryAndReset()
                        self.refreshLogs()
                    }
                },
                onNotificationPosted: { [weak self] payload in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let isNewOrUpdated = self.notificationStore.handlePosted(payload)
                        if isNewOrUpdated {
                            self.notificationBridge.postLocalNotification(payload)
                        }
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onNotificationRemoved: { [weak self] payload in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.notificationStore.handleRemoved(payload)
                        self.notificationBridge.removeDeliveredNotification(notificationKey: payload.notificationKey)
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onClipboardPush: { [weak self] payload in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let ack = self.clipboardStore.handleIncomingPush(payload)
                        let ackSent = self.macServer?.sendProtocolEnvelope(type: .clipboardAck, payload: ack) ?? false
                        self.logger.log(
                            .info,
                            category: "Clipboard",
                            "Sent clipboard.ack sent=\(ackSent) applied=\(ack.applied) reason=\(ack.skippedReason?.rawValue ?? "none") sha=\(ack.contentSha256.prefix(8))"
                        )
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onClipboardAck: { [weak self] ack in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.clipboardStore.handleIncomingAck(ack)
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                }
            )

            let server = MacServer(
                identity: identity,
                pairingManager: pairing,
                sessionManager: sessionManager,
                logger: logger,
                callbacks: callbacks
            )
            try server.start(preferredPort: preferredPort, advertiseBonjour: true)

            self.identityManager = identity
            self.pairingManager = pairing
            self.macServer = server

            if settings.autoDiscoveryEnabled {
                startDiscovery()
            }
        } catch let error as MacConnectError {
            lastError = error
            connectionState = .error(error)
        } catch {
            let wrapped = MacConnectError.connectionFailed(reason: error.localizedDescription)
            lastError = wrapped
            connectionState = .error(wrapped)
        }
        refreshLogs()
    }

    public func generatePairingQR() {
        startServerIfNeeded()
        guard let pairingManager, let port = serverPort ?? macServer?.currentPort() else {
            lastError = .connectionFailed(reason: "TLS pairing server is still starting. Try again in a moment.")
            return
        }

        Task {
            do {
                let payload = try await pairingManager.generateQRPayload(port: port)
                let jsonData = try JSONEncoder().encode(payload)
                let jsonText = String(data: jsonData, encoding: .utf8)
                let image = PairingManager.generateQRImage(from: payload)

                await MainActor.run {
                    self.activeQRPayload = payload
                    self.activeQRImage = image
                    self.activeQRJSONString = jsonText
                    self.qrSecondsRemaining = 120
                    self.startQRCountdown(expiresAtMs: payload.expiresAtMs)
                    self.refreshLogs()
                }
            } catch {
                await MainActor.run {
                    self.lastError = .connectionFailed(reason: error.localizedDescription)
                }
            }
        }
    }

    public func clearQRDisplay() {
        qrCountdownTask?.cancel()
        qrCountdownTask = nil
        activeQRPayload = nil
        activeQRImage = nil
        activeQRJSONString = nil
        qrSecondsRemaining = 0
    }

    public func resolvePendingPairing(approved: Bool) {
        guard let pending = pendingPairingApproval, let pairingManager else { return }
        Task {
            await pairingManager.resolvePendingApproval(approvalId: pending.id, approved: approved)
            await MainActor.run {
                if approved, let record = try? self.sessionManager.loadPairedDevice() {
                    self.pairedDevice = record
                    self.connectionState = .disconnected
                    self.clearQRDisplay()
                }
                self.pendingPairingApproval = nil
                self.refreshLogs()
            }
        }
    }

    public func disconnectSession() {
        macServer?.disconnectClient()
        webSocketClient.disconnect()
        if pairedDevice != nil {
            connectionState = .disconnected
        } else {
            connectionState = .unpaired
        }
        lastHeartbeatRTTMs = nil
        refreshLogs()
    }

    private func startQRCountdown(expiresAtMs: Int64) {
        qrCountdownTask?.cancel()
        qrCountdownTask = Task { [weak self] in
            while !Task.isCancelled {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let remaining = max(0, Int((expiresAtMs - nowMs) / 1000))
                await MainActor.run {
                    self?.qrSecondsRemaining = remaining
                    if remaining == 0 {
                        self?.clearQRDisplay()
                    }
                }
                if remaining == 0 { break }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    public func startDiscovery() {
        lastError = nil
        discoveryState = .browsing
        if pairedDevice != nil && !connectionState.isConnected {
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
        macServer?.disconnectClient()
        webSocketClient.disconnect()
        stopPasteboardMonitorLoop()
        do {
            try sessionManager.revokePairedDevice()
            pairedDevice = nil
            connectionState = .revoked
            lastHeartbeatRTTMs = nil
            remoteNotificationSyncEnabled = false
            remoteClipboardSyncEnabled = false
            notificationStore.clearAll()
            notificationBridge.removeAllDelivered()
            clipboardStore.isSyncEnabled = false
            clipboardStore.autoPushFromMac = false
            clipboardStore.clearHistoryAndReset()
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

    // MARK: - Phase 7 Clipboard Actions

    @discardableResult
    public func pushCurrentMacClipboard() -> Bool {
        let sent = clipboardStore.pushCurrentPasteboard(origin: .manualButton) { payload in
            sendClipboardPush(payload)
        }
        refreshLogs()
        return sent
    }

    @discardableResult
    public func pushCustomClipboardText(_ text: String) -> Bool {
        let sent = clipboardStore.pushText(text, origin: .manualButton) { payload in
            sendClipboardPush(payload)
        }
        refreshLogs()
        return sent
    }

    private func sendClipboardPush(_ payload: ClipboardPushPayload) -> Bool {
        let sent = macServer?.sendProtocolEnvelope(type: .clipboardPush, payload: payload) ?? false
        if sent {
            logger.log(
                .info,
                category: "Clipboard",
                "Sent clipboard.push trigger=\(payload.originTrigger.rawValue) chars=\(payload.textUtf8.count) sha=\(payload.contentSha256.prefix(8))"
            )
        }
        return sent
    }

    private func startPasteboardMonitorLoop() {
        stopPasteboardMonitorLoop()
        clipboardStore.baselinePasteboardObserver()
        pasteboardMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(800))
                guard let self, !Task.isCancelled else { break }
                if self.connectionState.isConnected {
                    self.clipboardStore.pollPasteboardIfChanged { payload in
                        self.sendClipboardPush(payload)
                    }
                }
            }
        }
    }

    private func stopPasteboardMonitorLoop() {
        pasteboardMonitorTask?.cancel()
        pasteboardMonitorTask = nil
    }

    // MARK: - Phase 6 Notification Actions & Policy Sync

    public func refreshSystemNotificationPermission() async {
        systemNotificationAuthStatus = await notificationBridge.refreshAuthorizationStatus()
    }

    public func requestSystemNotificationPermission() async {
        systemNotificationAuthStatus = await notificationBridge.requestAuthorization()
    }

    public func dismissRemoteNotification(_ item: SyncedNotificationItem) {
        notificationStore.markDismissPending(notificationKey: item.id)
        let req = NotificationDismissRequestPayload(notificationKey: item.id)
        let sent = macServer?.sendNotificationEnvelope(type: .notificationDismissRequest, payload: req) ?? false
        if sent {
            notificationStore.handleRemoved(
                NotificationRemovedPayload(
                    notificationKey: item.id,
                    packageName: item.payload.packageName,
                    reason: .macDismissed
                )
            )
            notificationBridge.removeDeliveredNotification(notificationKey: item.id)
            logger.log(.info, category: "Notifications", "Sent dismiss_request pkg=\(item.payload.packageName)")
        } else {
            logger.log(.warning, category: "Notifications", "Cannot dismiss notification while phone disconnected")
        }
        refreshLogs()
    }

    public func sendNotificationReply(
        _ item: SyncedNotificationItem,
        action: NotificationActionPayload,
        replyText: String
    ) {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard action.hasRemoteInput, !trimmed.isEmpty else { return }
        let req = NotificationActionRequestPayload(
            notificationKey: item.id,
            actionId: action.actionId,
            replyText: trimmed
        )
        let sent = macServer?.sendNotificationEnvelope(type: .notificationActionRequest, payload: req) ?? false
        if sent {
            logger.log(.info, category: "Notifications", "Sent action_request pkg=\(item.payload.packageName)")
        } else {
            logger.log(.warning, category: "Notifications", "Cannot send notification action while disconnected")
        }
        refreshLogs()
    }

    public func toggleMutedPackage(_ packageName: String) {
        notificationStore.togglePackage(packageName)
        syncNotificationFilterPolicy()
    }

    public func setMaskSensitiveNotifications(_ enabled: Bool) {
        notificationStore.setMaskSensitiveContent(enabled)
        syncNotificationFilterPolicy()
    }

    public func setNotificationFilterMode(_ mode: NotificationFilterMode) {
        notificationStore.setFilterMode(mode)
        syncNotificationFilterPolicy()
    }

    public func syncNotificationFilterPolicy() {
        let policy = notificationStore.filterPolicy
        let sent = macServer?.sendNotificationEnvelope(type: .notificationFilterPolicy, payload: policy) ?? false
        if sent {
            logger.log(.info, category: "Notifications", "Synced filter_policy mode=\(policy.mode.rawValue) rules=\(policy.packages.count)")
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
                statusText: serverPort != nil
                    ? "TLS Server Port \(serverPort!) • \(isDiscovering ? "Browsing" : "Advertising")"
                    : (isDiscovering ? "Browsing _macconnect._tcp" : "Ready (Idle)"),
                isAvailableNow: true
            ),
            FeatureIndicator(
                id: "pairing",
                title: "TLS 1.3 QR Pairing",
                symbolName: "qrcode",
                statusText: pairedDevice != nil ? "Paired (\(pairedDevice!.model))" : "Ready to Pair",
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
                statusText: connectionState.isConnected
                    ? (remoteNotificationSyncEnabled
                        ? "Live (\(notificationStore.notifications.count) active)"
                        : "Android Access Needed")
                    : "Ready (Phase 6)",
                isAvailableNow: true
            ),
            FeatureIndicator(
                id: "clipboard",
                title: "Clipboard Sync",
                symbolName: "doc.on.clipboard",
                statusText: clipboardStore.isSyncEnabled
                    ? (connectionState.isConnected ? "Opt-In Active" : "Opt-In Ready")
                    : "Disabled (Opt-In)",
                isAvailableNow: true
            ),
            FeatureIndicator(
                id: "files",
                title: "SAF Files & Photos",
                symbolName: "folder",
                statusText: "Phase 8",
                isAvailableNow: false
            ),
            FeatureIndicator(
                id: "calls",
                title: "Call Alerts (L1/L2)",
                symbolName: "phone",
                statusText: "Phase 11 (Audio N/A)",
                isAvailableNow: false
            ),
        ]
    }
}
