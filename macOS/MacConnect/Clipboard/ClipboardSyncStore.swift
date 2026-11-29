import Foundation
import Observation

public struct ClipboardHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let direction: String
    public let textUtf8: String
    public let sha256: String
    public let originTrigger: ClipboardOriginTrigger
    public let timestamp: Date
    public var statusText: String
    public var applied: Bool?

    public init(
        id: UUID = UUID(),
        direction: String,
        textUtf8: String,
        sha256: String,
        originTrigger: ClipboardOriginTrigger,
        timestamp: Date = Date(),
        statusText: String,
        applied: Bool? = nil
    ) {
        self.id = id
        self.direction = direction
        self.textUtf8 = textUtf8
        self.sha256 = sha256
        self.originTrigger = originTrigger
        self.timestamp = timestamp
        self.statusText = statusText
        self.applied = applied
    }

    public func displayPreview(masked: Bool) -> String {
        if masked {
            return "\(String(repeating: "•", count: min(max(textUtf8.count, 4), 16))) (\(textUtf8.count) chars)"
        }
        let singleLine = textUtf8.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 96 {
            return singleLine
        }
        return String(singleLine.prefix(93)) + "…"
    }
}

/// Manages opt-in macOS<->Android clipboard sync state, privacy controls, concealed skipping, and anti-loop suppression.
@MainActor
@Observable
public final class ClipboardSyncStore {
    public var isSyncEnabled: Bool {
        didSet {
            defaults.set(isSyncEnabled, forKey: Keys.syncEnabled)
            logger.log(.info, category: "Clipboard", "Mac clipboard sync toggled enabled=\(isSyncEnabled)")
            if !isSyncEnabled {
                clearHistoryAndReset()
            }
        }
    }

    public var autoPushFromMac: Bool {
        didSet {
            defaults.set(autoPushFromMac, forKey: Keys.autoPush)
            if autoPushFromMac {
                lastObservedChangeCount = pasteboard.currentChangeCount
            }
            logger.log(.info, category: "Clipboard", "Mac autoPushFromMac toggled autoPush=\(autoPushFromMac) baselineChangeCount=\(lastObservedChangeCount)")
        }
    }

    public var maskPreviews: Bool {
        didSet { defaults.set(maskPreviews, forKey: Keys.maskPreviews) }
    }

    public private(set) var history: [ClipboardHistoryEntry] = []
    public private(set) var lastStatusMessage: String = "Clipboard sharing is disabled (opt-in required)"
    public private(set) var lastSyncAt: Date?

    private let pasteboard: MacPasteboardBridgeProtocol
    private let defaults: UserDefaults
    private let logger: AppLogger
    private var lastObservedChangeCount: Int
    private var suppressedChangeCount: Int?
    private var lastAppliedRemoteSha256: String?
    private var lastAppliedRemoteAt: Date?
    private var lastPushedSha256: String?

    private static let loopSuppressWindow: TimeInterval = 10.0

    private enum Keys {
        static let syncEnabled = "macconnect.clipboard.syncEnabled.v1"
        static let autoPush = "macconnect.clipboard.autoPush.v1"
        static let maskPreviews = "macconnect.clipboard.maskPreviews.v1"
    }

    public init(
        pasteboard: MacPasteboardBridgeProtocol,
        defaults: UserDefaults = .standard,
        logger: AppLogger = .shared
    ) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.logger = logger
        self.isSyncEnabled = defaults.bool(forKey: Keys.syncEnabled)
        self.autoPushFromMac = defaults.bool(forKey: Keys.autoPush)
        if defaults.object(forKey: Keys.maskPreviews) == nil {
            self.maskPreviews = true
        } else {
            self.maskPreviews = defaults.bool(forKey: Keys.maskPreviews)
        }
        self.lastObservedChangeCount = pasteboard.currentChangeCount
        if isSyncEnabled {
            lastStatusMessage = "Ready for opt-in clipboard sync"
        }
        logger.log(.info, category: "Clipboard", "ClipboardSyncStore initialized enabled=\(isSyncEnabled) autoPush=\(autoPushFromMac) changeCount=\(lastObservedChangeCount)")
    }

    public func baselinePasteboardObserver() {
        lastObservedChangeCount = pasteboard.currentChangeCount
        logger.log(.info, category: "Clipboard", "Pasteboard observer baselined changeCount=\(lastObservedChangeCount)")
    }

    public func pollPasteboardIfChanged(
        now: Date = Date(),
        sendPush: (ClipboardPushPayload) -> Bool
    ) {
        guard isSyncEnabled, autoPushFromMac else { return }
        let currentCount = pasteboard.currentChangeCount
        guard currentCount != lastObservedChangeCount else { return }
        lastObservedChangeCount = currentCount

        if let suppressedChangeCount, suppressedChangeCount == currentCount {
            self.suppressedChangeCount = nil
            logger.log(.info, category: "Clipboard", "Anti-loop suppression src=macos trigger=pasteboard_observer reason=local_pasteboard_write changeCount=\(currentCount)")
            return
        }

        logger.log(.info, category: "Clipboard", "Detected NSPasteboard changeCount=\(currentCount)")
        _ = pushCurrentPasteboard(origin: .pasteboardObserver, now: now, sendPush: sendPush)
    }

    @discardableResult
    public func pushCurrentPasteboard(
        origin: ClipboardOriginTrigger = .manualButton,
        now: Date = Date(),
        sendPush: (ClipboardPushPayload) -> Bool
    ) -> Bool {
        guard isSyncEnabled else {
            lastStatusMessage = "Enable Clipboard Sync before sending"
            logger.log(.info, category: "Clipboard", "Mac push rejected src=macos trigger=\(origin.rawValue) reason=disabled")
            return false
        }

        let snapshot = pasteboard.readCurrentSnapshot()
        lastObservedChangeCount = snapshot.changeCount

        if snapshot.isConcealed {
            lastStatusMessage = "Skipped concealed/password-manager clipboard item"
            logger.log(.info, category: "Clipboard", "Mac push rejected src=macos trigger=\(origin.rawValue) reason=concealed_excluded")
            return false
        }
        guard let text = snapshot.text, !text.isEmpty else {
            lastStatusMessage = "Mac clipboard has no plain UTF-8 text"
            logger.log(.info, category: "Clipboard", "Mac push skipped src=macos trigger=\(origin.rawValue) reason=empty_or_non_text")
            return false
        }
        return pushText(text, origin: origin, now: now, sendPush: sendPush)
    }

    @discardableResult
    public func pushText(
        _ text: String,
        origin: ClipboardOriginTrigger = .manualButton,
        now: Date = Date(),
        sendPush: (ClipboardPushPayload) -> Bool
    ) -> Bool {
        guard isSyncEnabled else {
            lastStatusMessage = "Enable Clipboard Sync before sending"
            logger.log(.info, category: "Clipboard", "Mac push rejected trigger=\(origin.rawValue) reason=disabled")
            return false
        }
        guard !text.isEmpty else {
            lastStatusMessage = "Clipboard text cannot be empty"
            return false
        }
        let utf8Bytes = Data(text.utf8).count
        if text.count > ClipboardPushPayload.maxTextLength || utf8Bytes > ClipboardPushPayload.maxTextLength {
            lastStatusMessage = "Clipboard exceeds 64 KB limit (\(utf8Bytes) bytes)"
            logger.log(.warning, category: "Clipboard", "Mac push rejected trigger=\(origin.rawValue) reason=oversized bytes=\(utf8Bytes)")
            return false
        }

        let sha = ClipboardPushPayload.sha256Hex(for: text)

        if let remoteSha = lastAppliedRemoteSha256,
           remoteSha == sha,
           let appliedAt = lastAppliedRemoteAt,
           now.timeIntervalSince(appliedAt) < Self.loopSuppressWindow {
            lastStatusMessage = "Suppressed echo of clipboard received from Android"
            logger.log(.info, category: "Clipboard", "Anti-loop suppression src=macos trigger=\(origin.rawValue) reason=recent_android_clip sha=\(sha.prefix(8))")
            return false
        }

        if origin == .pasteboardObserver && lastPushedSha256 == sha {
            lastStatusMessage = "Duplicate clipboard ignored"
            logger.log(.info, category: "Clipboard", "Anti-loop suppression src=macos trigger=pasteboard_observer reason=duplicate_sha sha=\(sha.prefix(8))")
            return false
        }

        let payload = ClipboardPushPayload(
            textUtf8: text,
            contentSha256: sha,
            sourcePlatform: .macos,
            originTrigger: origin
        )
        guard sendPush(payload) else {
            lastStatusMessage = "Phone is disconnected (clipboard not sent)"
            logger.log(.warning, category: "Clipboard", "Mac send failed type=clipboard.push bytes=\(utf8Bytes) sha=\(sha.prefix(8)) reason=not_connected_or_unauthenticated")
            return false
        }

        lastPushedSha256 = sha
        lastSyncAt = now
        lastStatusMessage = "Sent \(text.count) chars to Android • Awaiting ack"
        logger.log(.info, category: "Clipboard", "Mac sent type=clipboard.push src=macos trigger=\(origin.rawValue) chars=\(text.count) bytes=\(utf8Bytes) sha=\(sha.prefix(8))")
        prependHistory(
            ClipboardHistoryEntry(
                direction: "Mac -> Android",
                textUtf8: text,
                sha256: sha,
                originTrigger: origin,
                timestamp: now,
                statusText: "Sent • Awaiting ack"
            )
        )
        return true
    }

    public func handleIncomingPush(
        _ payload: ClipboardPushPayload,
        now: Date = Date()
    ) -> ClipboardAckPayload {
        let utf8Bytes = Data(payload.textUtf8.utf8).count
        guard isSyncEnabled else {
            lastStatusMessage = "Ignored Android clipboard (sync disabled on Mac)"
            logger.log(.info, category: "Clipboard", "Mac rejected incoming clipboard.push src=\(payload.sourcePlatform.rawValue) bytes=\(utf8Bytes) reason=disabled")
            return ClipboardAckPayload(
                applied: false,
                contentSha256: payload.contentSha256,
                skippedReason: .disabled
            )
        }

        guard !payload.textUtf8.isEmpty,
              payload.textUtf8.count <= ClipboardPushPayload.maxTextLength,
              utf8Bytes <= ClipboardPushPayload.maxTextLength else {
            lastStatusMessage = "Rejected oversized clipboard from Android"
            logger.log(.warning, category: "Clipboard", "Mac rejected incoming clipboard.push bytes=\(utf8Bytes) reason=oversized")
            return ClipboardAckPayload(
                applied: false,
                contentSha256: payload.contentSha256,
                skippedReason: .oversized
            )
        }

        let actualSha = ClipboardPushPayload.sha256Hex(for: payload.textUtf8)
        guard actualSha == payload.contentSha256.lowercased() else {
            lastStatusMessage = "Rejected clipboard push (SHA-256 mismatch)"
            logger.log(.warning, category: "Clipboard", "Mac rejected incoming clipboard.push reason=sha_mismatch")
            return ClipboardAckPayload(
                applied: false,
                contentSha256: payload.contentSha256,
                skippedReason: .concealedExcluded
            )
        }

        if let prevRemote = lastAppliedRemoteSha256,
           prevRemote == actualSha,
           let appliedAt = lastAppliedRemoteAt,
           now.timeIntervalSince(appliedAt) < Self.loopSuppressWindow {
            lastStatusMessage = "Skipped duplicate Android clipboard"
            logger.log(.info, category: "Clipboard", "Anti-loop suppression src=macos reason=duplicate_remote_push sha=\(actualSha.prefix(8))")
            return ClipboardAckPayload(
                applied: false,
                contentSha256: actualSha,
                skippedReason: .duplicate
            )
        }

        let writtenChangeCount = pasteboard.writeText(payload.textUtf8)
        lastObservedChangeCount = writtenChangeCount
        suppressedChangeCount = writtenChangeCount
        lastAppliedRemoteSha256 = actualSha
        lastAppliedRemoteAt = now
        lastSyncAt = now
        lastStatusMessage = "Applied \(payload.textUtf8.count) chars from Android"
        logger.log(.info, category: "Clipboard", "Mac applied incoming clipboard.push src=\(payload.sourcePlatform.rawValue) chars=\(payload.textUtf8.count) bytes=\(utf8Bytes) changeCount=\(writtenChangeCount) sha=\(actualSha.prefix(8))")

        prependHistory(
            ClipboardHistoryEntry(
                direction: "Android -> Mac",
                textUtf8: payload.textUtf8,
                sha256: actualSha,
                originTrigger: payload.originTrigger,
                timestamp: now,
                statusText: "Applied to Mac clipboard",
                applied: true
            )
        )
        return ClipboardAckPayload(applied: true, contentSha256: actualSha, skippedReason: nil)
    }

    public func handleIncomingAck(_ ack: ClipboardAckPayload, now: Date = Date()) {
        lastSyncAt = now
        let text: String
        if ack.applied {
            text = "Applied on Android"
        } else {
            text = "Skipped by Android (\(ack.skippedReason?.rawValue ?? "unknown"))"
        }
        lastStatusMessage = text
        logger.log(.info, category: "Clipboard", "Mac processed clipboard.ack applied=\(ack.applied) reason=\(ack.skippedReason?.rawValue ?? "none") sha=\(ack.contentSha256.prefix(8))")
        if let idx = history.firstIndex(where: { $0.sha256 == ack.contentSha256.lowercased() && $0.direction == "Mac -> Android" }) {
            history[idx].statusText = text
            history[idx].applied = ack.applied
        }
    }

    public func clearHistoryAndReset() {
        history.removeAll()
        lastAppliedRemoteSha256 = nil
        lastAppliedRemoteAt = nil
        lastPushedSha256 = nil
        suppressedChangeCount = nil
        lastStatusMessage = isSyncEnabled
            ? "Clipboard history cleared"
            : "Clipboard sharing is disabled (opt-in required)"
    }

    private func prependHistory(_ entry: ClipboardHistoryEntry) {
        history.insert(entry, at: 0)
        if history.count > 25 {
            history.removeLast(history.count - 25)
        }
    }
}
