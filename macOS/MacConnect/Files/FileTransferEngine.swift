import CryptoKit
import Foundation

public struct RelayCommandPayload: Codable, Sendable {
    public let requestId: String
    public let kind: String
    public let rootId: String?
    public let parentEntryId: String?
    public let cursor: String?
    public let limit: Int?
    public let mediaType: String?
    public let mediaId: String?
    public let size: Int?
    public let transferId: String?
    public let sourceKind: String?
    public let sourceId: String?
    public let conflictPolicy: String?
    public let `init`: FileTransferInitPayload?

    public init(
        requestId: String = UUID().uuidString,
        kind: String,
        rootId: String? = nil,
        parentEntryId: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil,
        mediaType: String? = nil,
        mediaId: String? = nil,
        size: Int? = nil,
        transferId: String? = nil,
        sourceKind: String? = nil,
        sourceId: String? = nil,
        conflictPolicy: String? = nil,
        initPayload: FileTransferInitPayload? = nil
    ) {
        self.requestId = requestId
        self.kind = kind
        self.rootId = rootId
        self.parentEntryId = parentEntryId
        self.cursor = cursor
        self.limit = limit
        self.mediaType = mediaType
        self.mediaId = mediaId
        self.size = size
        self.transferId = transferId
        self.sourceKind = sourceKind
        self.sourceId = sourceId
        self.conflictPolicy = conflictPolicy
        self.`init` = initPayload
    }
}

public struct TransferStatusSnapshot: Sendable, Equatable, Identifiable {
    public let transferId: UUID
    public let fileName: String
    public let direction: TransferDirection
    public let bytesTransferred: Int64
    public let totalBytes: Int64
    public let state: FileTransferState
    public let errorCode: String?
    public let finalLocalURL: URL?
    public let sha256Hex: String

    public var id: UUID { transferId }
}

public struct RelayCommandOutcome: Sendable {
    public let statusCode: Int
    public let contentType: String
    public let data: Data
    public let isError: Bool
}

public struct TransferHTTPJSONResponse: Sendable {
    public let statusCode: Int
    public let data: Data
}

/// Thread-safe relay & chunked staging engine backing MacServer Phase 8 HTTPS endpoints.
/// Enforces strict transfer ownership (`ownerDeviceId`), standardized directory containment,
/// 256 KB chunk limits, 2 GB per-file cap, SHA-256 verification, conflict policies, and `.part` cleanup.
public final class FileTransferEngine: @unchecked Sendable {
    private struct ActiveTransfer {
        let transferId: UUID
        let ownerDeviceId: String
        let direction: TransferDirection
        var fileName: String
        let mimeType: String
        let totalBytes: Int64
        let sha256Hex: String
        let conflictPolicy: ConflictPolicy
        var bytesTransferred: Int64
        var state: FileTransferState
        var errorCode: String?
        let partFileURL: URL?
        let sourceFileURL: URL?
        var finalLocalURL: URL?
        let targetParentEntryId: String
    }

    private struct PendingCommandRequest {
        let ownerDeviceId: String
        let continuation: CheckedContinuation<RelayCommandOutcome, Error>
    }

    private struct LongPollWaiter {
        let deviceId: String
        let continuation: CheckedContinuation<[RelayCommandPayload], Never>
    }

    private let lock = NSLock()
    private let logger: AppLogger
    private let onTransfersUpdated: @Sendable ([TransferStatusSnapshot]) -> Void

    private var authorizedDownloadDirectory: URL?
    private var transfers: [UUID: ActiveTransfer] = [:]
    private var commandQueuesByDevice: [String: [RelayCommandPayload]] = [:]
    private var commandWaitersByDevice: [String: LongPollWaiter] = [:]
    private var pendingCommandResponses: [String: PendingCommandRequest] = [:]

    public init(
        logger: AppLogger = .shared,
        onTransfersUpdated: @escaping @Sendable ([TransferStatusSnapshot]) -> Void = { _ in }
    ) {
        self.logger = logger
        self.onTransfersUpdated = onTransfersUpdated
    }

    public func setAuthorizedDownloadDirectory(_ url: URL?) {
        lock.lock()
        self.authorizedDownloadDirectory = url?.standardizedFileURL
        lock.unlock()
    }

    public func currentAuthorizedDownloadDirectory() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return authorizedDownloadDirectory
    }

    public func snapshotTransfers() -> [TransferStatusSnapshot] {
        lock.lock()
        let list = transfers.values.map {
            TransferStatusSnapshot(
                transferId: $0.transferId,
                fileName: $0.fileName,
                direction: $0.direction,
                bytesTransferred: $0.bytesTransferred,
                totalBytes: $0.totalBytes,
                state: $0.state,
                errorCode: $0.errorCode,
                finalLocalURL: $0.finalLocalURL,
                sha256Hex: $0.sha256Hex
            )
        }.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
        lock.unlock()
        return list
    }

    // MARK: - Command Queue & Relay RPCs

    public func enqueueCommand(_ cmd: RelayCommandPayload, forDeviceId rawDeviceId: String) {
        let deviceId = rawDeviceId.lowercased()
        lock.lock()
        if let waiter = commandWaitersByDevice.removeValue(forKey: deviceId) {
            lock.unlock()
            waiter.continuation.resume(returning: [cmd])
            return
        }
        var q = commandQueuesByDevice[deviceId] ?? []
        q.append(cmd)
        commandQueuesByDevice[deviceId] = q
        lock.unlock()
    }

    public func executeRelayCommand(_ cmd: RelayCommandPayload, forDeviceId rawDeviceId: String, timeoutSeconds: TimeInterval = 20.0) async throws -> RelayCommandOutcome {
        let deviceId = rawDeviceId.lowercased()
        let reqId = cmd.requestId
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                pendingCommandResponses[reqId] = PendingCommandRequest(ownerDeviceId: deviceId, continuation: continuation)
            }

            enqueueCommand(cmd, forDeviceId: deviceId)

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                let pending = self.lock.withLock {
                    self.pendingCommandResponses.removeValue(forKey: reqId)
                }
                pending?.continuation.resume(throwing: MacConnectError.connectionFailed(reason: "Timed out waiting for Android response"))
            }
        }
    }

    public func awaitNextCommands(forDeviceId rawDeviceId: String, waitMs: Int) async -> [RelayCommandPayload] {
        let deviceId = rawDeviceId.lowercased()
        let (immediate, previousWaiter): ([RelayCommandPayload]?, LongPollWaiter?) = lock.withLock {
            if let existing = commandQueuesByDevice[deviceId], !existing.isEmpty {
                commandQueuesByDevice[deviceId] = []
                return (existing, nil)
            }
            let prev = commandWaitersByDevice.removeValue(forKey: deviceId)
            return (nil, prev)
        }
        if let immediate {
            return immediate
        }
        previousWaiter?.continuation.resume(returning: [])

        let clampedMs = max(100, min(waitMs, 20_000))
        return await withCheckedContinuation { continuation in
            let queuedImmediately: [RelayCommandPayload]? = lock.withLock {
                if let existing = commandQueuesByDevice[deviceId], !existing.isEmpty {
                    commandQueuesByDevice[deviceId] = []
                    return existing
                }
                commandWaitersByDevice[deviceId] = LongPollWaiter(deviceId: deviceId, continuation: continuation)
                return nil
            }
            if let queuedImmediately {
                continuation.resume(returning: queuedImmediately)
                return
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(clampedMs)) { [weak self] in
                guard let self else { return }
                let timedOut = self.lock.withLock {
                    self.commandWaitersByDevice.removeValue(forKey: deviceId)
                }
                timedOut?.continuation.resume(returning: [])
            }
        }
    }

    public func completeCommandResponse(requestId: String, fromDeviceId rawDeviceId: String, contentType: String, data: Data, isError: Bool) -> Bool {
        let deviceId = rawDeviceId.lowercased()
        lock.lock()
        guard let pending = pendingCommandResponses[requestId] else {
            lock.unlock()
            return false
        }
        guard pending.ownerDeviceId == deviceId else {
            lock.unlock()
            logger.log(.warning, category: "Files", "Rejected command response ownership mismatch id=\(requestId.prefix(8))")
            return false
        }
        pendingCommandResponses.removeValue(forKey: requestId)
        lock.unlock()

        pending.continuation.resume(returning: RelayCommandOutcome(
            statusCode: isError ? 422 : 200,
            contentType: contentType,
            data: data,
            isError: isError
        ))
        return true
    }

    // MARK: - Android -> Mac Chunked Downloads

    public func handleInitDownloadFromPhone(_ initPayload: FileTransferInitPayload, ownerDeviceId rawDeviceId: String) -> TransferHTTPJSONResponse {
        let ownerDeviceId = rawDeviceId.lowercased()
        guard FileTransferValidator.isValidFileName(initPayload.fileName) else {
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Invalid fileName", retryable: false)
        }
        guard FileTransferValidator.isWithinSizeLimit(initPayload.totalBytes) else {
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "File exceeds 2 GB limit", retryable: false)
        }
        guard FileTransferValidator.isValidSha256(initPayload.sha256Hex) else {
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Invalid sha256Hex", retryable: false)
        }

        lock.lock()
        guard let downloadDir = authorizedDownloadDirectory else {
            lock.unlock()
            return errorJSON(statusCode: 403, code: .permissionMissing, message: "Mac download folder not authorized", retryable: false)
        }

        if let existing = transfers[initPayload.transferId] {
            guard existing.ownerDeviceId == ownerDeviceId else {
                lock.unlock()
                return errorJSON(statusCode: 403, code: .unauthorized, message: "Transfer ownership mismatch", retryable: false)
            }
            let offset = existing.bytesTransferred
            let status = existing.state == .completed ? "skipped" : "ready"
            lock.unlock()
            return okJSON(["transferId": initPayload.transferId.uuidString, "offsetBytes": offset, "status": status])
        }

        let targetCandidate = downloadDir.appendingPathComponent(initPayload.fileName).standardizedFileURL
        guard FileTransferValidator.isContained(childURL: targetCandidate, insideAuthorizedRoot: downloadDir) else {
            lock.unlock()
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Path escapes authorized folder", retryable: false)
        }

        let exists = FileManager.default.fileExists(atPath: targetCandidate.path)
        if exists {
            switch initPayload.conflictPolicy {
            case .fail:
                lock.unlock()
                return errorJSON(statusCode: 409, code: .transferConflict, message: "Destination file already exists", retryable: false)
            case .skip:
                let skipped = ActiveTransfer(
                    transferId: initPayload.transferId,
                    ownerDeviceId: ownerDeviceId,
                    direction: .download,
                    fileName: initPayload.fileName,
                    mimeType: initPayload.mimeType,
                    totalBytes: initPayload.totalBytes,
                    sha256Hex: initPayload.sha256Hex,
                    conflictPolicy: initPayload.conflictPolicy,
                    bytesTransferred: initPayload.totalBytes,
                    state: .completed,
                    errorCode: nil,
                    partFileURL: nil,
                    sourceFileURL: nil,
                    finalLocalURL: targetCandidate,
                    targetParentEntryId: initPayload.targetParentEntryId
                )
                transfers[initPayload.transferId] = skipped
                lock.unlock()
                notifySnapshots()
                return okJSON(["transferId": initPayload.transferId.uuidString, "offsetBytes": initPayload.totalBytes, "status": "skipped"])
            case .rename, .overwrite:
                break
            }
        }

        let partURL = downloadDir.appendingPathComponent(".\(initPayload.transferId.uuidString).macconnect.part").standardizedFileURL
        guard FileTransferValidator.isContained(childURL: partURL, insideAuthorizedRoot: downloadDir) else {
            lock.unlock()
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Staging path escaped", retryable: false)
        }
        FileManager.default.createFile(atPath: partURL.path, contents: Data())

        let record = ActiveTransfer(
            transferId: initPayload.transferId,
            ownerDeviceId: ownerDeviceId,
            direction: .download,
            fileName: initPayload.fileName,
            mimeType: initPayload.mimeType,
            totalBytes: initPayload.totalBytes,
            sha256Hex: initPayload.sha256Hex,
            conflictPolicy: initPayload.conflictPolicy,
            bytesTransferred: 0,
            state: .inProgress,
            errorCode: nil,
            partFileURL: partURL,
            sourceFileURL: nil,
            finalLocalURL: nil,
            targetParentEntryId: initPayload.targetParentEntryId
        )
        transfers[initPayload.transferId] = record
        lock.unlock()

        logger.log(.info, category: "Files", "Initialized download id=\(initPayload.transferId.uuidString.prefix(8)) bytes=\(initPayload.totalBytes) policy=\(initPayload.conflictPolicy.rawValue)")
        notifySnapshots()
        return okJSON(["transferId": initPayload.transferId.uuidString, "offsetBytes": 0, "status": "ready"])
    }

    public func handleIncomingChunk(transferId: UUID, ownerDeviceId rawDeviceId: String, contentRangeHeader: String?, chunkData: Data) -> TransferHTTPJSONResponse {
        let ownerDeviceId = rawDeviceId.lowercased()
        guard chunkData.count <= FileTransferValidator.chunkSizeBytes else {
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Chunk exceeds 256 KB limit", retryable: false)
        }

        lock.lock()
        guard var transfer = transfers[transferId] else {
            lock.unlock()
            return errorJSON(statusCode: 404, code: .notFound, message: "Unknown transfer", retryable: false)
        }
        guard transfer.ownerDeviceId == ownerDeviceId else {
            lock.unlock()
            return errorJSON(statusCode: 403, code: .unauthorized, message: "Transfer ownership denied", retryable: false)
        }
        guard transfer.state != .canceled else {
            lock.unlock()
            return errorJSON(statusCode: 409, code: .transferConflict, message: "Transfer canceled", retryable: false)
        }
        guard transfer.state != .paused else {
            lock.unlock()
            return errorJSON(statusCode: 409, code: .transferConflict, message: "Transfer paused", retryable: true)
        }
        guard let partURL = transfer.partFileURL, let downloadDir = authorizedDownloadDirectory else {
            lock.unlock()
            return errorJSON(statusCode: 500, code: .internal, message: "Staging unavailable", retryable: false)
        }

        let expectedStart = transfer.bytesTransferred
        if let contentRangeHeader, let parsedStart = Self.parseContentRangeStart(contentRangeHeader) {
            if parsedStart != expectedStart {
                lock.unlock()
                return errorJSON(statusCode: 409, code: .transferConflict, message: "Unexpected chunk offset \(parsedStart), expected \(expectedStart)", retryable: true)
            }
        }

        if transfer.bytesTransferred + Int64(chunkData.count) > transfer.totalBytes ||
            transfer.bytesTransferred + Int64(chunkData.count) > FileTransferValidator.maxFileSizeBytes {
            try? FileManager.default.removeItem(at: partURL)
            transfer.state = .failed
            transfer.errorCode = MacConnectErrorCode.invalidEnvelope.rawValue
            transfers[transferId] = transfer
            lock.unlock()
            notifySnapshots()
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Chunk exceeds declared totalBytes", retryable: false)
        }

        if !chunkData.isEmpty {
            do {
                let handle = try FileHandle(forWritingTo: partURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: chunkData)
            } catch {
                lock.unlock()
                return errorJSON(statusCode: 500, code: .internal, message: "Failed writing staging chunk", retryable: true)
            }
        }

        transfer.bytesTransferred += Int64(chunkData.count)
        transfer.state = .inProgress
        transfers[transferId] = transfer

        let reachedEnd = transfer.bytesTransferred == transfer.totalBytes
        if !reachedEnd {
            let committed = transfer.bytesTransferred
            lock.unlock()
            notifySnapshots()
            return okJSON(["bytesTransferred": committed, "completed": false])
        }

        // Completed: verify SHA-256 over full `.part` file
        let actualSha = (try? FileTransferValidator.sha256Hex(for: partURL)) ?? ""
        guard actualSha == transfer.sha256Hex else {
            try? FileManager.default.removeItem(at: partURL)
            transfer.state = .failed
            transfer.errorCode = MacConnectErrorCode.transferChecksum.rawValue
            transfers[transferId] = transfer
            lock.unlock()
            logger.log(.warning, category: "Files", "Download checksum mismatch id=\(transferId.uuidString.prefix(8)) expected=\(transfer.sha256Hex.prefix(8)) actual=\(actualSha.prefix(8))")
            notifySnapshots()
            return errorJSON(statusCode: 422, code: .transferChecksum, message: "SHA-256 verification failed", retryable: true)
        }

        let existingNames = Set((try? FileManager.default.contentsOfDirectory(atPath: downloadDir.path)) ?? [])
        let resolvedName: String
        switch transfer.conflictPolicy {
        case .rename:
            resolvedName = FileTransferValidator.resolveConflictFileName(transfer.fileName, existingNames: existingNames)
        case .overwrite:
            resolvedName = transfer.fileName
        case .skip, .fail:
            resolvedName = FileTransferValidator.resolveConflictFileName(transfer.fileName, existingNames: existingNames)
        }

        let finalURL = downloadDir.appendingPathComponent(resolvedName).standardizedFileURL
        guard FileTransferValidator.isContained(childURL: finalURL, insideAuthorizedRoot: downloadDir) else {
            try? FileManager.default.removeItem(at: partURL)
            transfer.state = .failed
            transfer.errorCode = MacConnectErrorCode.invalidEnvelope.rawValue
            transfers[transferId] = transfer
            lock.unlock()
            return errorJSON(statusCode: 400, code: .invalidEnvelope, message: "Final destination escaped authorized folder", retryable: false)
        }

        do {
            if transfer.conflictPolicy == .overwrite, FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: partURL, to: finalURL)
        } catch {
            try? FileManager.default.removeItem(at: partURL)
            transfer.state = .failed
            transfer.errorCode = MacConnectErrorCode.internal.rawValue
            transfers[transferId] = transfer
            lock.unlock()
            return errorJSON(statusCode: 500, code: .internal, message: "Failed finalizing destination file", retryable: true)
        }

        transfer.fileName = resolvedName
        transfer.finalLocalURL = finalURL
        transfer.state = .completed
        transfer.errorCode = nil
        transfers[transferId] = transfer
        let total = transfer.totalBytes
        lock.unlock()

        logger.log(.info, category: "Files", "Completed download id=\(transferId.uuidString.prefix(8)) bytes=\(total) sha=\(actualSha.prefix(8))")
        notifySnapshots()
        return okJSON(["bytesTransferred": total, "completed": true, "fileName": resolvedName])
    }

    // MARK: - Mac -> Android Uploads

    public func stageMacToPhoneUpload(
        transferId: UUID = UUID(),
        ownerDeviceId rawDeviceId: String,
        sourceFileURL: URL,
        targetParentEntryId: String,
        mimeType: String = "application/octet-stream",
        conflictPolicy: ConflictPolicy = .rename
    ) throws -> FileTransferInitPayload {
        let ownerDeviceId = rawDeviceId.lowercased()
        let fileName = sourceFileURL.lastPathComponent
        guard FileTransferValidator.isValidFileName(fileName) else {
            throw MacConnectError.invalidInput("Invalid file name")
        }
        let (sha, totalBytes) = try FileTransferValidator.sha256AndSize(for: sourceFileURL)
        guard FileTransferValidator.isWithinSizeLimit(totalBytes) else {
            throw MacConnectError.invalidInput("File exceeds 2 GB transfer limit")
        }

        let initPayload = FileTransferInitPayload(
            transferId: transferId,
            direction: .upload,
            targetParentEntryId: targetParentEntryId,
            fileName: fileName,
            mimeType: mimeType,
            totalBytes: totalBytes,
            sha256Hex: sha,
            conflictPolicy: conflictPolicy
        )

        lock.lock()
        transfers[transferId] = ActiveTransfer(
            transferId: transferId,
            ownerDeviceId: ownerDeviceId,
            direction: .upload,
            fileName: fileName,
            mimeType: mimeType,
            totalBytes: totalBytes,
            sha256Hex: sha,
            conflictPolicy: conflictPolicy,
            bytesTransferred: 0,
            state: .queued,
            errorCode: nil,
            partFileURL: nil,
            sourceFileURL: sourceFileURL,
            finalLocalURL: sourceFileURL,
            targetParentEntryId: targetParentEntryId
        )
        lock.unlock()

        logger.log(.info, category: "Files", "Staged upload id=\(transferId.uuidString.prefix(8)) bytes=\(totalBytes) sha=\(sha.prefix(8))")
        notifySnapshots()
        return initPayload
    }

    public func readUploadChunk(transferId: UUID, ownerDeviceId rawDeviceId: String, rangeHeader: String?) -> (statusCode: Int, data: Data?, contentRange: String?, error: ErrorPayload?) {
        let ownerDeviceId = rawDeviceId.lowercased()
        lock.lock()
        guard let transfer = transfers[transferId] else {
            lock.unlock()
            return (404, nil, nil, ErrorPayload(code: .notFound, category: "transfer", message: "Transfer not found", retryable: false, retryAfterMs: nil, details: nil))
        }
        guard transfer.ownerDeviceId == ownerDeviceId else {
            lock.unlock()
            return (403, nil, nil, ErrorPayload(code: .unauthorized, category: "auth", message: "Transfer ownership denied", retryable: false, retryAfterMs: nil, details: nil))
        }
        guard transfer.direction == .upload, let sourceURL = transfer.sourceFileURL else {
            lock.unlock()
            return (400, nil, nil, ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Invalid upload source", retryable: false, retryAfterMs: nil, details: nil))
        }
        guard transfer.state != .canceled && transfer.state != .paused else {
            lock.unlock()
            return (409, nil, nil, ErrorPayload(code: .transferConflict, category: "transfer", message: "Transfer paused or canceled", retryable: true, retryAfterMs: nil, details: nil))
        }
        let total = transfer.totalBytes
        lock.unlock()

        if total == 0 {
            return (200, Data(), "bytes */0", nil)
        }

        let (start, reqEnd) = Self.parseRangeHeader(rangeHeader, totalBytes: total)
        let boundedEnd = min(total - 1, min(reqEnd, start + Int64(FileTransferValidator.chunkSizeBytes) - 1))
        guard start >= 0, boundedEnd >= start else {
            return (416, nil, nil, ErrorPayload(code: .invalidEnvelope, category: "transfer", message: "Invalid byte range", retryable: false, retryAfterMs: nil, details: nil))
        }

        let length = Int(boundedEnd - start + 1)
        do {
            let handle = try FileHandle(forReadingFrom: sourceURL)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            let bytes = try handle.read(upToCount: length) ?? Data()
            return (206, bytes, "bytes \(start)-\(start + Int64(bytes.count) - 1)/\(total)", nil)
        } catch {
            return (500, nil, nil, ErrorPayload(code: .internal, category: "transfer", message: "Failed reading staged file", retryable: true, retryAfterMs: nil, details: nil))
        }
    }

    // MARK: - Progress, Control & Revocation Cleanup

    public func updateFromPhoneProgress(_ progress: FileTransferProgressPayload, ownerDeviceId rawDeviceId: String?) {
        lock.lock()
        guard var transfer = transfers[progress.transferId] else {
            // Track transfers initiated directly on Android (e.g. Photo Picker / Document Picker)
            lock.unlock()
            notifySnapshots()
            return
        }
        if let rawDeviceId, transfer.ownerDeviceId != rawDeviceId.lowercased() {
            lock.unlock()
            return
        }
        if transfer.direction == .upload || transfer.state != .completed {
            transfer.bytesTransferred = progress.bytesTransferred
            transfer.state = progress.state
            transfer.errorCode = progress.errorCode
            transfers[progress.transferId] = transfer
        }
        lock.unlock()
        notifySnapshots()
    }

    public func applyControl(_ control: FileTransferControlPayload, ownerDeviceId rawDeviceId: String?) {
        lock.lock()
        guard var transfer = transfers[control.transferId] else {
            lock.unlock()
            return
        }
        if let rawDeviceId, transfer.ownerDeviceId != rawDeviceId.lowercased() {
            lock.unlock()
            return
        }
        switch control.action {
        case .pause:
            if transfer.state == .inProgress || transfer.state == .queued {
                transfer.state = .paused
            }
        case .resume:
            if transfer.state == .paused || transfer.state == .failed {
                transfer.state = .queued
                transfer.errorCode = nil
            }
        case .cancel:
            transfer.state = .canceled
            if let part = transfer.partFileURL {
                try? FileManager.default.removeItem(at: part)
            }
        }
        transfers[control.transferId] = transfer
        lock.unlock()
        logger.log(.info, category: "Files", "Applied transfer control id=\(control.transferId.uuidString.prefix(8)) action=\(control.action.rawValue)")
        notifySnapshots()
    }

    public func purgeAllOnRevocationOrDisconnect(clearAuthorizedDirectory: Bool) {
        lock.lock()
        for transfer in transfers.values {
            if transfer.state != .completed, let partURL = transfer.partFileURL {
                try? FileManager.default.removeItem(at: partURL)
            }
        }
        transfers.removeAll()
        let waiters = Array(commandWaitersByDevice.values)
        commandWaitersByDevice.removeAll()
        commandQueuesByDevice.removeAll()
        let pending = Array(pendingCommandResponses.values)
        pendingCommandResponses.removeAll()
        if clearAuthorizedDirectory {
            authorizedDownloadDirectory = nil
        }
        lock.unlock()

        waiters.forEach { $0.continuation.resume(returning: []) }
        pending.forEach {
            $0.continuation.resume(throwing: MacConnectError.connectionFailed(reason: "Session disconnected or revoked"))
        }
        logger.log(.info, category: "Files", "Cleaned up pending transfers, staging .part files, and relay waiters")
        notifySnapshots()
    }

    private func notifySnapshots() {
        onTransfersUpdated(snapshotTransfers())
    }

    private func okJSON(_ dict: [String: Any]) -> TransferHTTPJSONResponse {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        return TransferHTTPJSONResponse(statusCode: 200, data: data)
    }

    private func errorJSON(statusCode: Int, code: MacConnectErrorCode, message: String, retryable: Bool) -> TransferHTTPJSONResponse {
        let payload = ErrorPayload(code: code, category: "transfer", message: message, retryable: retryable, retryAfterMs: nil, details: nil)
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
        return TransferHTTPJSONResponse(statusCode: statusCode, data: data)
    }

    private static func parseContentRangeStart(_ header: String) -> Int64? {
        // Expected: "bytes 0-262143/500000" or "bytes */0"
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6)
        if rest.hasPrefix("*/0") { return 0 }
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[..<dash])
    }

    private static func parseRangeHeader(_ header: String?, totalBytes: Int64) -> (Int64, Int64) {
        guard let header, header.lowercased().hasPrefix("bytes=") else {
            return (0, min(totalBytes - 1, Int64(FileTransferValidator.chunkSizeBytes - 1)))
        }
        let rangePart = String(header.dropFirst(6)).split(separator: ",", maxSplits: 1).first ?? ""
        let parts = rangePart.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 2, let start = Int64(parts[0]) {
            let end = Int64(parts[1]) ?? (totalBytes - 1)
            return (start, min(end, totalBytes - 1))
        }
        return (0, min(totalBytes - 1, Int64(FileTransferValidator.chunkSizeBytes - 1)))
    }
}
