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

    // Phase 8 — Files & Photo Transfer state
    public let fileTransferStore: FileTransferStore
    public let fileTransferEngine: FileTransferEngine
    public var remoteSafFilesEnabled: Bool = false
    public var remoteMediaPhotosEnabled: Bool = false

    // Phase 9 — Screen Mirroring state
    public let screenMirrorStore: ScreenMirrorStore

    // Phase 10 — Device Status, Battery & System Information
    public let deviceStatusStore: DeviceStatusStore

    // Phase 11 — Call Notifications & Integration
    public let callStore: CallStore
    public var remoteCallNotificationsEnabled: Bool = false

    public let settings: SettingsStore
    private let discoveryService: DiscoveryServiceProtocol
    private let sessionManager: SessionManagerProtocol
    private let webSocketClient: WebSocketClientProtocol
    private let notificationBridge: MacNotificationBridgeProtocol
    private let pasteboardBridge: MacPasteboardBridgeProtocol
    private let fileConsentBridge: MacFileConsentBridgeProtocol
    private let logger: AppLogger

    private var identityManager: MacIdentityManager?
    private var pairingManager: PairingManager?
    private var macServer: MacServer?
    private var qrCountdownTask: Task<Void, Never>?
    private var pasteboardMonitorTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []

    public init(
        settings: SettingsStore? = nil,
        discoveryService: DiscoveryServiceProtocol? = nil,
        sessionManager: SessionManagerProtocol? = nil,
        webSocketClient: WebSocketClientProtocol? = nil,
        notificationBridge: MacNotificationBridgeProtocol? = nil,
        notificationStore: NotificationStore? = nil,
        pasteboardBridge: MacPasteboardBridgeProtocol? = nil,
        clipboardStore: ClipboardSyncStore? = nil,
        fileConsentBridge: MacFileConsentBridgeProtocol? = nil,
        fileTransferStore: FileTransferStore? = nil,
        screenMirrorStore: ScreenMirrorStore? = nil,
        deviceStatusStore: DeviceStatusStore? = nil,
        callStore: CallStore? = nil,
        logger: AppLogger = .shared
    ) {
        let resolvedSettings = settings ?? SettingsStore()
        self.settings = resolvedSettings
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
        self.fileConsentBridge = fileConsentBridge ?? SystemMacFileConsentBridge()
        let resolvedFileStore = fileTransferStore ?? FileTransferStore()
        self.fileTransferStore = resolvedFileStore
        let engine = FileTransferEngine(logger: logger) { snapshots in
            Task { @MainActor in
                resolvedFileStore.updateTransfers(snapshots)
            }
        }
        engine.setAuthorizedDownloadDirectory(resolvedFileStore.authorizedDownloadDirectory)
        self.fileTransferEngine = engine
        self.screenMirrorStore = screenMirrorStore ?? ScreenMirrorStore(
            adbPath: resolvedSettings.adbExecutablePath,
            scrcpyPath: resolvedSettings.scrcpyExecutablePath,
            logger: logger
        )
        self.deviceStatusStore = deviceStatusStore ?? DeviceStatusStore()
        self.callStore = callStore ?? CallStore()
        self.systemNotificationAuthStatus = resolvedBridge.authorizationStatus
        loadInitialState()
        registerSleepWakeObservers()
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
                        self.deviceStatusStore.handleConnectionState(self.connectionState)
                        if state == .connected {
                            self.lastSyncDate = Date()
                            self.clearQRDisplay()
                            self.syncNotificationFilterPolicy()
                            self.startPasteboardMonitorLoop()
                        } else if state == .disconnected || state == .revoked || state == .unpaired {
                            self.remoteNotificationSyncEnabled = false
                            self.remoteClipboardSyncEnabled = false
                            self.remoteSafFilesEnabled = false
                            self.remoteMediaPhotosEnabled = false
                            self.remoteCallNotificationsEnabled = false
                            self.callStore.handleTransportDisconnected()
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
                        self.remoteSafFilesEnabled = info.capabilities.safFiles
                        self.remoteMediaPhotosEnabled = info.capabilities.mediaStorePhotos
                        self.remoteCallNotificationsEnabled = info.capabilities.callNotifications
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
                        self.deviceStatusStore.handleDeviceInfo(info)
                        self.refreshLogs()
                    }
                },
                onHeartbeatRTT: { [weak self] rtt in
                    Task { @MainActor [weak self] in
                        let now = Date()
                        self?.lastHeartbeatRTTMs = rtt
                        self?.lastSyncDate = now
                        self?.deviceStatusStore.recordSync(at: now)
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
                        self.remoteSafFilesEnabled = false
                        self.remoteMediaPhotosEnabled = false
                        self.stopPasteboardMonitorLoop()
                        self.notificationStore.clearAll()
                        self.notificationBridge.removeAllDelivered()
                        self.clipboardStore.isSyncEnabled = false
                        self.clipboardStore.autoPushFromMac = false
                        self.clipboardStore.clearHistoryAndReset()
                        self.fileTransferEngine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: true)
                        self.fileTransferStore.clearAllOnRevocation(clearAuthorizedDirectory: true)
                        self.deviceStatusStore.clearAll()
                        self.callStore.clearAll()
                        self.remoteCallNotificationsEnabled = false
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
                },
                onFileRootsUpdated: { [weak self] roots in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.fileTransferStore.updateSafRoots(roots)
                        self.remoteSafFilesEnabled = !roots.isEmpty
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onFileTransferProgress: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                },
                onFileTransferControl: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshLogs()
                    }
                },
                onBatteryTelemetry: { [weak self] telemetry in
                    Task { @MainActor [weak self] in
                        self?.deviceStatusStore.handleBatteryTelemetry(telemetry)
                        self?.lastSyncDate = Date()
                    }
                },
                onDeviceSystemProfile: { [weak self] profile in
                    Task { @MainActor [weak self] in
                        self?.deviceStatusStore.handleSystemProfile(profile)
                        self?.lastSyncDate = Date()
                    }
                },
                onCallEvent: { [weak self] callEvent in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.callStore.handleCallEvent(callEvent)
                        self.lastSyncDate = Date()
                        self.refreshLogs()
                    }
                }
            )

            let server = MacServer(
                identity: identity,
                pairingManager: pairing,
                sessionManager: sessionManager,
                fileTransferEngine: fileTransferEngine,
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
            remoteSafFilesEnabled = false
            remoteMediaPhotosEnabled = false
            notificationStore.clearAll()
            notificationBridge.removeAllDelivered()
            clipboardStore.isSyncEnabled = false
            clipboardStore.autoPushFromMac = false
            clipboardStore.clearHistoryAndReset()
            fileTransferEngine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: true)
            fileTransferStore.clearAllOnRevocation(clearAuthorizedDirectory: true)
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

    // MARK: - Phase 8 Files & Photo Transfer Actions

    public func authorizeDownloadDirectory() {
        guard let url = fileConsentBridge.chooseDownloadDirectory() else { return }
        fileTransferStore.setAuthorizedDownloadDirectory(url)
        fileTransferEngine.setAuthorizedDownloadDirectory(url)
        logger.log(.info, category: "Files", "User authorized Mac download destination folder")
        refreshLogs()
    }

    public func browseSafDirectory(rootId: String, parentEntryId: String?, folderName: String?) async {
        guard let deviceId = pairedDevice?.deviceId, connectionState.isConnected else { return }
        fileTransferStore.setLoadingDirectory(true)
        fileTransferStore.setStatusNotice(nil)
        let cmd = RelayCommandPayload(
            kind: "list_directory",
            rootId: rootId,
            parentEntryId: parentEntryId
        )
        do {
            let outcome = try await fileTransferEngine.executeRelayCommand(cmd, forDeviceId: deviceId)
            if outcome.isError {
                fileTransferStore.setLoadingDirectory(false)
                fileTransferStore.setStatusNotice("Unable to list phone folder")
                return
            }
            let list = try JSONDecoder().decode(FileListResponsePayload.self, from: outcome.data)
            let rootTitle = fileTransferStore.safRoots.first(where: { $0.rootId == rootId })?.displayName ?? "Folder"
            fileTransferStore.applyDirectoryListing(list, rootName: rootTitle, folderName: folderName)
        } catch {
            fileTransferStore.setLoadingDirectory(false)
            fileTransferStore.setStatusNotice("Directory browse failed: \(error.localizedDescription)")
        }
        refreshLogs()
    }

    public func loadPhotos(reset: Bool) async {
        guard let deviceId = pairedDevice?.deviceId, connectionState.isConnected else { return }
        fileTransferStore.setLoadingPhotos(true)
        fileTransferStore.setStatusNotice(nil)
        let cmd = RelayCommandPayload(
            kind: "list_photos",
            cursor: reset ? nil : fileTransferStore.nextPhotoCursor,
            limit: 48,
            mediaType: fileTransferStore.selectedMediaTypeFilter?.rawValue
        )
        do {
            let outcome = try await fileTransferEngine.executeRelayCommand(cmd, forDeviceId: deviceId)
            if outcome.isError {
                fileTransferStore.setLoadingPhotos(false)
                fileTransferStore.setStatusNotice("Gallery permission missing on Android phone")
                return
            }
            let list = try JSONDecoder().decode(PhotoListResponsePayload.self, from: outcome.data)
            fileTransferStore.applyPhotoList(list, reset: reset)
        } catch {
            fileTransferStore.setLoadingPhotos(false)
            fileTransferStore.setStatusNotice("Photo gallery load failed: \(error.localizedDescription)")
        }
        refreshLogs()
    }

    public func ensureThumbnailLoaded(for mediaId: String) async {
        guard let deviceId = pairedDevice?.deviceId,
              connectionState.isConnected,
              fileTransferStore.shouldStartThumbnailFetch(for: mediaId) else {
            return
        }
        defer { fileTransferStore.finishThumbnailFetch(for: mediaId) }

        let cmd = RelayCommandPayload(kind: "fetch_thumbnail", mediaId: mediaId, size: 384)
        if let outcome = try? await fileTransferEngine.executeRelayCommand(cmd, forDeviceId: deviceId, timeoutSeconds: 12),
           !outcome.isError,
           !outcome.data.isEmpty {
            fileTransferStore.storeThumbnailData(outcome.data, for: mediaId)
        }
    }

    public func downloadSafEntry(_ entry: FileEntryPayload) async {
        guard !entry.isDirectory,
              let deviceId = pairedDevice?.deviceId,
              connectionState.isConnected else {
            return
        }
        guard fileTransferStore.authorizedDownloadDirectory != nil else {
            fileTransferStore.setStatusNotice("Authorize a Mac download folder before downloading.")
            return
        }
        let transferId = UUID().uuidString
        let cmd = RelayCommandPayload(
            kind: "download_source",
            transferId: transferId,
            sourceKind: "saf",
            sourceId: entry.entryId,
            conflictPolicy: fileTransferStore.conflictPolicy.rawValue
        )
        fileTransferEngine.enqueueCommand(cmd, forDeviceId: deviceId)
        fileTransferStore.setStatusNotice("Queued download: \(entry.name)")
        logger.log(.info, category: "Files", "Requested SAF download id=\(transferId.prefix(8)) bytes=\(entry.sizeBytes)")
        refreshLogs()
    }

    public func downloadPhotos(_ items: [PhotoItemPayload]) async {
        guard let deviceId = pairedDevice?.deviceId,
              connectionState.isConnected,
              !items.isEmpty,
              items.count <= FileTransferValidator.maxBatchPhotoCount else {
            return
        }
        guard fileTransferStore.authorizedDownloadDirectory != nil else {
            fileTransferStore.setStatusNotice("Authorize a Mac download folder before downloading photos.")
            return
        }
        for item in items {
            let transferId = UUID().uuidString
            let cmd = RelayCommandPayload(
                kind: "download_source",
                transferId: transferId,
                sourceKind: "photo",
                sourceId: item.mediaId,
                conflictPolicy: fileTransferStore.conflictPolicy.rawValue
            )
            fileTransferEngine.enqueueCommand(cmd, forDeviceId: deviceId)
        }
        fileTransferStore.setStatusNotice("Queued \(items.count) photo/video download(s)")
        logger.log(.info, category: "Files", "Requested batch photo download count=\(items.count)")
        refreshLogs()
    }

    public func uploadFilesToAndroid(targetParentEntryId: String) {
        guard let deviceId = pairedDevice?.deviceId, connectionState.isConnected else { return }
        let selectedURLs = fileConsentBridge.pickFilesToUpload()
        guard !selectedURLs.isEmpty else { return }

        var stagedCount = 0
        for fileURL in selectedURLs {
            do {
                let initPayload = try fileTransferEngine.stageMacToPhoneUpload(
                    ownerDeviceId: deviceId,
                    sourceFileURL: fileURL,
                    targetParentEntryId: targetParentEntryId,
                    conflictPolicy: fileTransferStore.conflictPolicy
                )
                let cmd = RelayCommandPayload(kind: "upload_target", initPayload: initPayload)
                fileTransferEngine.enqueueCommand(cmd, forDeviceId: deviceId)
                stagedCount += 1
            } catch {
                fileTransferStore.setStatusNotice("Skipped \(fileURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if stagedCount > 0 {
            fileTransferStore.setStatusNotice("Queued \(stagedCount) upload(s) to Android folder")
        }
        refreshLogs()
    }

    public func controlTransfer(_ transferId: UUID, action: FileTransferAction) {
        let deviceId = pairedDevice?.deviceId
        let ctrl = FileTransferControlPayload(transferId: transferId, action: action)
        fileTransferEngine.applyControl(ctrl, ownerDeviceId: deviceId)
        _ = macServer?.sendProtocolEnvelope(type: .fileTransferControl, payload: ctrl)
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
                    ? (screenMirrorStore.sessionState == .running
                        ? "Mirroring Active"
                        : "Ready (\(screenMirrorStore.devices.count) ADB)")
                    : "Configure Tool Paths",
                isAvailableNow: settings.adbExists && settings.scrcpyExists
            ),
            FeatureIndicator(
                id: "device",
                title: "Device & Battery",
                symbolName: "battery.100",
                statusText: connectionState.isConnected
                    ? (deviceStatusStore.battery.map { "\($0.levelPercent)% • \($0.isCharging ? "Charging" : "Battery")" } ?? "Connected")
                    : "Ready (Phase 10)",
                isAvailableNow: true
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
                statusText: connectionState.isConnected
                    ? "Active (\(fileTransferStore.safRoots.count) SAF roots)"
                    : "Ready (Phase 8)",
                isAvailableNow: true
            ),
            FeatureIndicator(
                id: "calls",
                title: "Call Alerts (L1/L2)",
                symbolName: "phone",
                statusText: connectionState.isConnected
                    ? (remoteCallNotificationsEnabled ? "Level 1 Alerts Active" : "Android Access Needed")
                    : "Ready (Phase 11)",
                isAvailableNow: true
            ),
        ]
    }

    public func sendCallAction(callId: String, action: CallActionType) {
        guard connectionState.isConnected, callStore.canPerformAction(action, for: callId) else {
            logger.log(.warning, category: "Calls", "Blocked unsupported call action=\(action.rawValue) id=\(callId.prefix(8))")
            return
        }
        let req = CallActionRequestPayload(callId: callId, action: action)
        _ = macServer?.sendProtocolEnvelope(type: .callActionRequest, payload: req)
        logger.log(.info, category: "Calls", "Sent call.action_request action=\(action.rawValue) id=\(callId.prefix(8))")
    }

    /// Cleanly terminates background tasks, Bonjour discovery, scrcpy mirroring, and TLS server.
    public func shutdown() {
        qrCountdownTask?.cancel()
        qrCountdownTask = nil
        stopPasteboardMonitorLoop()
        discoveryService.stopBrowsing()
        screenMirrorStore.stopMirroring()
        fileTransferEngine.purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: false)
        macServer?.stop()
        macServer = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        logger.log(.info, category: "Lifecycle", "AppCoordinator shutdown complete")
    }

    private func registerSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleepObs = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopPasteboardMonitorLoop()
                self?.logger.log(.info, category: "Lifecycle", "System will sleep; paused background loops")
            }
        }
        let wakeObs = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.connectionState.isConnected {
                    self.startPasteboardMonitorLoop()
                } else if self.settings.autoDiscoveryEnabled {
                    self.startDiscovery()
                }
                self.logger.log(.info, category: "Lifecycle", "System did wake; restored background state")
            }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }
}
