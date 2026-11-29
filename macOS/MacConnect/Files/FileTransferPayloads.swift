import CryptoKit
import Foundation

public enum FileTransferValidator {
    public static let chunkSizeBytes = 262_144 // 256 KB
    public static let maxFileSizeBytes: Int64 = 2_147_483_648 // 2 GB
    public static let maxConcurrentTransfers = 2
    public static let maxConcurrentThumbnails = 4
    public static let maxBatchPhotoCount = 200

    public static func isValidFileName(_ fileName: String) -> Bool {
        guard !fileName.isEmpty, fileName.count <= 255 else { return false }
        guard fileName != ".", fileName != ".." else { return false }
        return !fileName.contains("/") && !fileName.contains("\\") && !fileName.contains("\0")
    }

    public static func isValidSha256(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        let lower = hex.lowercased()
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return lower.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    public static func isWithinSizeLimit(_ totalBytes: Int64) -> Bool {
        totalBytes >= 0 && totalBytes <= maxFileSizeBytes
    }

    public static func isContained(childURL: URL, insideAuthorizedRoot rootURL: URL) -> Bool {
        let rootPath = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        let childPath = childURL.standardizedFileURL.resolvingSymlinksInPath().path
        let normalizedPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return childPath.hasPrefix(normalizedPrefix)
    }

    public static func resolveConflictFileName(_ fileName: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(fileName) else { return fileName }
        let ns = fileName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        var counter = 1
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            if !existingNames.contains(candidate) {
                return candidate
            }
            counter += 1
        }
    }

    public static func sha256AndSize(for fileURL: URL) throws -> (sha256Hex: String, totalBytes: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: chunkSizeBytes) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
            if total > maxFileSizeBytes {
                throw MacConnectError.invalidInput("File exceeds 2 GB transfer limit")
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    public static func sha256Hex(for fileURL: URL) throws -> String {
        try sha256AndSize(for: fileURL).sha256Hex
    }
}

public enum TransferDirection: String, Codable, Sendable, Equatable {
    case upload
    case download
}

public enum ConflictPolicy: String, Codable, Sendable, CaseIterable, Equatable {
    case rename
    case skip
    case overwrite
    case fail
}

public enum FileTransferState: String, Codable, Sendable, Equatable {
    case queued
    case inProgress = "in_progress"
    case paused
    case completed
    case canceled
    case failed
}

public enum FileTransferAction: String, Codable, Sendable, Equatable {
    case pause
    case resume
    case cancel
}

public enum MediaItemType: String, Codable, Sendable, CaseIterable, Equatable {
    case image
    case video
}

public struct SafRootPayload: Codable, Sendable, Equatable, Identifiable {
    public let rootId: String
    public let displayName: String
    public let treeUriId: String

    public var id: String { rootId }

    public init(rootId: String, displayName: String, treeUriId: String) {
        self.rootId = rootId
        self.displayName = displayName
        self.treeUriId = treeUriId
    }
}

public struct FileEntryPayload: Codable, Sendable, Equatable, Identifiable {
    public let entryId: String
    public let name: String
    public let isDirectory: Bool
    public let sizeBytes: Int64
    public let mimeType: String
    public let modifiedAtMs: Int64

    public var id: String { entryId }

    public init(
        entryId: String,
        name: String,
        isDirectory: Bool,
        sizeBytes: Int64,
        mimeType: String,
        modifiedAtMs: Int64
    ) {
        self.entryId = entryId
        self.name = name
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.mimeType = mimeType
        self.modifiedAtMs = modifiedAtMs
    }
}

public struct FileRootsResponsePayload: Codable, Sendable, Equatable {
    public let kind: String
    public let roots: [SafRootPayload]

    public init(kind: String = "file_roots_response", roots: [SafRootPayload]) {
        self.kind = kind
        self.roots = roots
    }
}

public struct FileListResponsePayload: Codable, Sendable, Equatable {
    public let kind: String
    public let rootId: String
    public let parentEntryId: String?
    public let entries: [FileEntryPayload]

    public init(
        kind: String = "file_list_response",
        rootId: String,
        parentEntryId: String? = nil,
        entries: [FileEntryPayload]
    ) {
        self.kind = kind
        self.rootId = rootId
        self.parentEntryId = parentEntryId
        self.entries = entries
    }
}

public struct FileTransferInitPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let transferId: UUID
    public let direction: TransferDirection
    public let targetParentEntryId: String
    public let fileName: String
    public let mimeType: String
    public let totalBytes: Int64
    public let sha256Hex: String
    public let conflictPolicy: ConflictPolicy

    public init(
        kind: String = "file_transfer_init",
        transferId: UUID,
        direction: TransferDirection,
        targetParentEntryId: String,
        fileName: String,
        mimeType: String,
        totalBytes: Int64,
        sha256Hex: String,
        conflictPolicy: ConflictPolicy
    ) {
        self.kind = kind
        self.transferId = transferId
        self.direction = direction
        self.targetParentEntryId = targetParentEntryId
        self.fileName = fileName
        self.mimeType = mimeType
        self.totalBytes = totalBytes
        self.sha256Hex = sha256Hex.lowercased()
        self.conflictPolicy = conflictPolicy
    }
}

public struct FileTransferProgressPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let transferId: UUID
    public let state: FileTransferState
    public let bytesTransferred: Int64
    public let totalBytes: Int64
    public let errorCode: String?

    public init(
        kind: String = "file_transfer_progress",
        transferId: UUID,
        state: FileTransferState,
        bytesTransferred: Int64,
        totalBytes: Int64,
        errorCode: String? = nil
    ) {
        self.kind = kind
        self.transferId = transferId
        self.state = state
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.errorCode = errorCode
    }
}

public struct FileTransferControlPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let transferId: UUID
    public let action: FileTransferAction

    public init(
        kind: String = "file_transfer_control",
        transferId: UUID,
        action: FileTransferAction
    ) {
        self.kind = kind
        self.transferId = transferId
        self.action = action
    }
}

public struct PhotoItemPayload: Codable, Sendable, Equatable, Identifiable {
    public let mediaId: String
    public let displayName: String
    public let mediaType: MediaItemType
    public let mimeType: String
    public let sizeBytes: Int64
    public let dateTakenMs: Int64
    public let width: Int
    public let height: Int
    public let bucketName: String?

    public var id: String { mediaId }

    public init(
        mediaId: String,
        displayName: String,
        mediaType: MediaItemType,
        mimeType: String,
        sizeBytes: Int64,
        dateTakenMs: Int64,
        width: Int,
        height: Int,
        bucketName: String? = nil
    ) {
        self.mediaId = mediaId
        self.displayName = displayName
        self.mediaType = mediaType
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.dateTakenMs = dateTakenMs
        self.width = width
        self.height = height
        self.bucketName = bucketName
    }
}

public struct PhotoListResponsePayload: Codable, Sendable, Equatable {
    public let kind: String
    public let items: [PhotoItemPayload]
    public let nextCursor: String?
    public let hasMore: Bool

    public init(
        kind: String = "photo_list_response",
        items: [PhotoItemPayload],
        nextCursor: String? = nil,
        hasMore: Bool
    ) {
        self.kind = kind
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore
    }
}

public struct PhotoBatchDownloadRequestPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let mediaIds: [String]

    public init(kind: String = "photo_batch_download_request", mediaIds: [String]) {
        self.kind = kind
        self.mediaIds = mediaIds
    }
}
