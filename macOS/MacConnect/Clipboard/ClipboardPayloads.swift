import CryptoKit
import Foundation

public enum ClipboardSourcePlatform: String, Codable, Sendable, Equatable {
    case macos
    case android

    public var displayName: String {
        switch self {
        case .macos: return "Mac"
        case .android: return "Android"
        }
    }
}

public enum ClipboardOriginTrigger: String, Codable, Sendable, Equatable {
    case manualButton = "manual_button"
    case quickTile = "quick_tile"
    case pasteboardObserver = "pasteboard_observer"
}

public enum ClipboardSkippedReason: String, Codable, Sendable, Equatable {
    case disabled
    case duplicate
    case concealedExcluded = "concealed_excluded"
    case oversized
}

/// Outgoing / incoming UTF-8 clipboard payload conforming to `shared/schemas/clipboard.schema.json`.
public struct ClipboardPushPayload: Codable, Sendable, Equatable {
    public static let maxTextLength = 65_536

    public let kind: String
    public let contentType: String
    public let textUtf8: String
    public let contentSha256: String
    public let sourcePlatform: ClipboardSourcePlatform
    public let originTrigger: ClipboardOriginTrigger

    public init(
        kind: String = "clipboard_push",
        contentType: String = "text/plain",
        textUtf8: String,
        contentSha256: String? = nil,
        sourcePlatform: ClipboardSourcePlatform = .macos,
        originTrigger: ClipboardOriginTrigger = .manualButton
    ) {
        self.kind = kind
        self.contentType = contentType
        self.textUtf8 = textUtf8
        self.contentSha256 = (contentSha256 ?? Self.sha256Hex(for: textUtf8)).lowercased()
        self.sourcePlatform = sourcePlatform
        self.originTrigger = originTrigger
    }

    public static func sha256Hex(for text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Acknowledgement envelope payload for `clipboard.ack`.
public struct ClipboardAckPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let applied: Bool
    public let contentSha256: String
    public let skippedReason: ClipboardSkippedReason?

    public init(
        kind: String = "clipboard_ack",
        applied: Bool,
        contentSha256: String,
        skippedReason: ClipboardSkippedReason? = nil
    ) {
        self.kind = kind
        self.applied = applied
        self.contentSha256 = contentSha256.lowercased()
        self.skippedReason = skippedReason
    }
}
