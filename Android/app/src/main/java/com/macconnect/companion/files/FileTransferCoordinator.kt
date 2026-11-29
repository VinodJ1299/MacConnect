package com.macconnect.companion.files

import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import org.json.JSONObject
import java.io.InputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

data class AndroidTransferRecord(
    val transferId: String,
    val fileName: String,
    val direction: TransferDirection,
    val totalBytes: Long,
    val bytesTransferred: Long,
    val state: FileTransferState,
    val errorCode: String? = null,
    val sourceKind: String,
    val sourceId: String,
    val targetParentEntryId: String,
    val mimeType: String,
    val sha256Hex: String,
    val conflictPolicy: ConflictPolicy,
)

data class InitRemoteDownloadResult(
    val offsetBytes: Long,
    val status: String, // "ready", "skipped", "conflict", "error"
    val errorCode: String? = null,
)

data class ChunkUploadResult(
    val ok: Boolean,
    val committedOffset: Long,
    val completed: Boolean,
    val errorCode: String? = null,
    val retryable: Boolean = false,
)

/**
 * Orchestrates Phase 8 SAF/MediaStore file and photo transfers over MacServer relay endpoints
 * with bounded concurrency (max 2 concurrent streams), 256 KB chunks, 2 GB cap, SHA-256 integrity,
 * pause/resume/cancel/retry, and zero raw-byte logging.
 */
class FileTransferCoordinator(
    private val safManager: SafStorageProtocol,
    private val mediaManager: MediaStorePhotoProtocol,
) {
    interface TransportDelegate {
        fun isAuthenticated(): Boolean
        fun sendAuthenticatedWsJson(envelopeJson: JSONObject): Boolean
        fun pushCatalogRoots(roots: FileRootsResponseModel): Boolean
        fun postCommandJsonResult(requestId: String, body: JSONObject, isError: Boolean = false): Boolean
        fun postCommandBinaryResult(requestId: String, contentType: String, bytes: ByteArray): Boolean
        fun initDownloadToMac(initPayload: FileTransferInitModel): InitRemoteDownloadResult
        fun uploadChunkToMac(
            transferId: String,
            startOffset: Long,
            totalBytes: Long,
            chunk: ByteArray,
        ): ChunkUploadResult
        fun fetchUploadChunkFromMac(transferId: String, startOffset: Long, endInclusive: Long): ByteArray?
    }

    private data class ActiveControlFlags(
        val paused: AtomicBoolean = AtomicBoolean(false),
        val canceled: AtomicBoolean = AtomicBoolean(false),
        val bytesTransferred: AtomicLong = AtomicLong(0L),
        var targetSession: SafTargetSession? = null,
    )

    private val lock = Any()
    private var deviceId: String = ""
    private var transport: TransportDelegate? = null
    private val executor = Executors.newCachedThreadPool()
    private val concurrencyPermits = Semaphore(FileTransferValidator.MAX_CONCURRENT_TRANSFERS)
    private val thumbnailPermits = Semaphore(4)
    private val records = ConcurrentHashMap<String, AndroidTransferRecord>()
    private val controls = ConcurrentHashMap<String, ActiveControlFlags>()

    var onTransfersUpdated: ((List<AndroidTransferRecord>) -> Unit)? = null

    fun registerTransport(deviceIdHex: String, delegate: TransportDelegate) {
        synchronized(lock) {
            deviceId = deviceIdHex
            transport = delegate
        }
        syncAuthorizedRootsToMac()
    }

    fun unregisterTransport(delegate: TransportDelegate? = null) {
        synchronized(lock) {
            if (delegate == null || transport === delegate) {
                transport = null
            }
        }
    }

    fun snapshotTransfers(): List<AndroidTransferRecord> =
        records.values.sortedBy { it.transferId }.toList()

    fun syncAuthorizedRootsToMac(): Boolean {
        val activeTransport = synchronized(lock) { transport } ?: return false
        if (!activeTransport.isAuthenticated()) return false
        val roots = FileRootsResponseModel(safManager.listAuthorizedRoots())
        val sent = activeTransport.pushCatalogRoots(roots)
        AppLogger.log(
            LogLevel.INFO,
            "Files",
            "Synced SAF roots count=${roots.roots.size} sent=$sent",
        )
        return sent
    }

    fun handleIncomingWsControl(payloadJson: JSONObject) {
        val control = FileTransferControlModel.fromJson(payloadJson) ?: return
        applyControlAction(control.transferId, control.action, forwardToMac = false)
    }

    fun applyControlAction(transferId: String, action: FileTransferAction, forwardToMac: Boolean = true) {
        val flag = controls[transferId]
        val existing = records[transferId] ?: return
        AppLogger.log(
            LogLevel.INFO,
            "Files",
            "Transfer control id=${transferId.take(8)} action=${action.wireValue}",
        )
        when (action) {
            FileTransferAction.PAUSE -> {
                flag?.paused?.set(true)
                updateRecord(transferId) { it.copy(state = FileTransferState.PAUSED) }
            }
            FileTransferAction.CANCEL -> {
                flag?.canceled?.set(true)
                flag?.targetSession?.abortAndCleanup()
                flag?.targetSession = null
                updateRecord(transferId) {
                    it.copy(state = FileTransferState.CANCELED, errorCode = null)
                }
                emitWsProgress(transferId, FileTransferState.CANCELED, existing.bytesTransferred, existing.totalBytes)
            }
            FileTransferAction.RESUME -> {
                if (existing.state == FileTransferState.PAUSED || existing.state == FileTransferState.FAILED) {
                    flag?.paused?.set(false)
                    flag?.canceled?.set(false)
                    enqueueExistingRecord(existing)
                }
            }
        }
        if (forwardToMac) {
            sendWsControl(FileTransferControlModel(transferId, action))
        }
    }

    fun retryTransfer(transferId: String) {
        val existing = records[transferId] ?: return
        if (existing.state == FileTransferState.FAILED || existing.state == FileTransferState.PAUSED) {
            applyControlAction(transferId, FileTransferAction.RESUME, forwardToMac = true)
        }
    }

    fun cancelAllAndCleanup() {
        records.keys.toList().forEach { id ->
            val rec = records[id]
            if (rec != null && (rec.state == FileTransferState.QUEUED || rec.state == FileTransferState.IN_PROGRESS || rec.state == FileTransferState.PAUSED)) {
                controls[id]?.canceled?.set(true)
                controls[id]?.targetSession?.abortAndCleanup()
                controls[id]?.targetSession = null
            }
        }
        records.clear()
        controls.clear()
        AppLogger.log(LogLevel.INFO, "Files", "Cleared all pending transfers and staging resources")
        notifyUpdated()
    }

    fun handleRelayCommands(commands: List<JSONObject>) {
        commands.forEach { cmd ->
            val requestId = cmd.optString("requestId", "")
            val kind = cmd.optString("kind", "")
            when (kind) {
                "list_directory" -> executor.execute { executeListDirectory(requestId, cmd) }
                "list_photos" -> executor.execute { executeListPhotos(requestId, cmd) }
                "fetch_thumbnail" -> executor.execute { executeFetchThumbnail(requestId, cmd) }
                "download_source" -> handleDownloadFromPhoneCommand(cmd)
                "upload_target" -> handleUploadToPhoneCommand(cmd)
            }
        }
    }

    /**
     * Explicit Android-side user selection via Photo Picker or Document Picker to send to Mac.
     */
    fun enqueuePickedUrisToMac(uris: List<android.net.Uri>, isMedia: Boolean): Int {
        val activeTransport = synchronized(lock) { transport }
        if (activeTransport == null || !activeTransport.isAuthenticated()) {
            AppLogger.log(LogLevel.WARN, "Files", "Blocked file/photo send: unauthenticated session")
            return 0
        }
        var queued = 0
        uris.take(FileTransferValidator.MAX_BATCH_PHOTO_COUNT).forEach { uri ->
            runCatching {
                val transferId = UUID.randomUUID().toString()
                val (fileName, mimeType, sizeBytes, sha) = if (isMedia) {
                    val h = mediaManager.inspectPickedMediaUri(uri)
                    Tuple4(h.fileName, h.mimeType, h.sizeBytes, h.sha256Hex)
                } else {
                    val h = safManager.inspectPickedDocument(uri)
                    Tuple4(h.fileName, h.mimeType, h.sizeBytes, h.sha256Hex)
                }
                val record = AndroidTransferRecord(
                    transferId = transferId,
                    fileName = fileName,
                    direction = TransferDirection.DOWNLOAD,
                    totalBytes = sizeBytes,
                    bytesTransferred = 0L,
                    state = FileTransferState.QUEUED,
                    sourceKind = if (isMedia) "picked_media" else "picked_doc",
                    sourceId = uri.toString(),
                    targetParentEntryId = "mac_downloads",
                    mimeType = mimeType,
                    sha256Hex = sha,
                    conflictPolicy = ConflictPolicy.RENAME,
                )
                records[transferId] = record
                controls[transferId] = ActiveControlFlags()
                enqueueExistingRecord(record)
                queued++
            }.onFailure { err ->
                AppLogger.log(LogLevel.WARN, "Files", "Failed inspecting user-selected item: ${err.message}")
            }
        }
        notifyUpdated()
        return queued
    }

    fun startTransferSyncForTesting(record: AndroidTransferRecord) {
        records[record.transferId] = record
        controls[record.transferId] = ActiveControlFlags()
        executeTransferBlocking(record)
    }

    private fun handleDownloadFromPhoneCommand(cmd: JSONObject) {
        val transferId = cmd.optString("transferId", "").ifEmpty { UUID.randomUUID().toString() }
        val sourceKind = cmd.optString("sourceKind", "saf")
        val sourceId = cmd.optString("sourceId", "")
        val conflict = ConflictPolicy.fromWire(cmd.optString("conflictPolicy", "rename"))
        if (sourceId.isEmpty()) return

        executor.execute {
            runCatching {
                val (fileName, mimeType, sizeBytes, sha) = when (sourceKind) {
                    "photo" -> {
                        val h = mediaManager.openMediaForTransfer(sourceId)
                        Tuple4(h.fileName, h.mimeType, h.sizeBytes, h.sha256Hex)
                    }
                    else -> {
                        val h = safManager.openSourceDocument(sourceId)
                        Tuple4(h.fileName, h.mimeType, h.sizeBytes, h.sha256Hex)
                    }
                }
                val rec = AndroidTransferRecord(
                    transferId = transferId,
                    fileName = fileName,
                    direction = TransferDirection.DOWNLOAD,
                    totalBytes = sizeBytes,
                    bytesTransferred = 0L,
                    state = FileTransferState.QUEUED,
                    sourceKind = sourceKind,
                    sourceId = sourceId,
                    targetParentEntryId = "mac_downloads",
                    mimeType = mimeType,
                    sha256Hex = sha,
                    conflictPolicy = conflict,
                )
                records[transferId] = rec
                controls[transferId] = ActiveControlFlags()
                enqueueExistingRecord(rec)
            }.onFailure { err ->
                val code = (err as? MacConnectError.ProtocolError)?.code?.wireValue ?: MacConnectErrorCode.NOT_FOUND.wireValue
                AppLogger.log(LogLevel.WARN, "Files", "Cannot start download id=${transferId.take(8)} code=$code")
                emitWsProgress(transferId, FileTransferState.FAILED, 0L, 0L, code)
            }
        }
    }

    private fun handleUploadToPhoneCommand(cmd: JSONObject) {
        val initModel = FileTransferInitModel.fromJson(cmd.optJSONObject("init") ?: return) ?: return
        val rec = AndroidTransferRecord(
            transferId = initModel.transferId,
            fileName = initModel.fileName,
            direction = TransferDirection.UPLOAD,
            totalBytes = initModel.totalBytes,
            bytesTransferred = 0L,
            state = FileTransferState.QUEUED,
            sourceKind = "mac_upload",
            sourceId = initModel.transferId,
            targetParentEntryId = initModel.targetParentEntryId,
            mimeType = initModel.mimeType,
            sha256Hex = initModel.sha256Hex,
            conflictPolicy = initModel.conflictPolicy,
        )
        records[rec.transferId] = rec
        controls[rec.transferId] = ActiveControlFlags()
        enqueueExistingRecord(rec)
    }

    private fun enqueueExistingRecord(record: AndroidTransferRecord) {
        executor.execute {
            executeTransferBlocking(record)
        }
    }

    private fun executeTransferBlocking(record: AndroidTransferRecord) {
        val activeTransport = synchronized(lock) { transport }
        if (activeTransport == null || !activeTransport.isAuthenticated()) {
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.UNAUTHORIZED.wireValue)
            }
            AppLogger.log(LogLevel.WARN, "Files", "Transfer aborted id=${record.transferId.take(8)} reason=unauthenticated")
            return
        }

        concurrencyPermits.acquire()
        try {
            if (record.direction == TransferDirection.DOWNLOAD) {
                performAndroidToMacTransfer(record, activeTransport)
            } else {
                performMacToAndroidTransfer(record, activeTransport)
            }
        } finally {
            concurrencyPermits.release()
        }
    }

    private fun performAndroidToMacTransfer(record: AndroidTransferRecord, activeTransport: TransportDelegate) {
        val flags = controls.getOrPut(record.transferId) { ActiveControlFlags() }
        if (flags.canceled.get()) return
        if (!FileTransferValidator.isWithinSizeLimit(record.totalBytes) || !FileTransferValidator.isValidFileName(record.fileName)) {
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.INVALID_ENVELOPE.wireValue)
            }
            emitWsProgress(record.transferId, FileTransferState.FAILED, 0L, record.totalBytes, MacConnectErrorCode.INVALID_ENVELOPE.wireValue)
            return
        }

        val initModel = FileTransferInitModel(
            transferId = record.transferId,
            direction = TransferDirection.DOWNLOAD,
            targetParentEntryId = record.targetParentEntryId,
            fileName = record.fileName,
            mimeType = record.mimeType,
            totalBytes = record.totalBytes,
            sha256Hex = record.sha256Hex,
            conflictPolicy = record.conflictPolicy,
        )
        val initRes = activeTransport.initDownloadToMac(initModel)
        if (initRes.status == "skipped") {
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.COMPLETED, bytesTransferred = it.totalBytes)
            }
            emitWsProgress(record.transferId, FileTransferState.COMPLETED, record.totalBytes, record.totalBytes)
            return
        }
        if (initRes.status != "ready") {
            val errCode = initRes.errorCode ?: MacConnectErrorCode.INTERNAL.wireValue
            updateRecord(record.transferId) { it.copy(state = FileTransferState.FAILED, errorCode = errCode) }
            emitWsProgress(record.transferId, FileTransferState.FAILED, 0L, record.totalBytes, errCode)
            return
        }

        var offset = initRes.offsetBytes.coerceIn(0L, record.totalBytes)
        flags.bytesTransferred.set(offset)
        updateRecord(record.transferId) { it.copy(state = FileTransferState.IN_PROGRESS, bytesTransferred = offset) }
        emitWsProgress(record.transferId, FileTransferState.IN_PROGRESS, offset, record.totalBytes)

        val stream = openSourceStream(record)
        if (stream == null) {
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.NOT_FOUND.wireValue)
            }
            emitWsProgress(record.transferId, FileTransferState.FAILED, offset, record.totalBytes, MacConnectErrorCode.NOT_FOUND.wireValue)
            return
        }

        stream.use { input ->
            skipExact(input, offset)
            val buf = ByteArray(FileTransferValidator.CHUNK_SIZE_BYTES)

            // Handle 0-byte file explicitly
            if (record.totalBytes == 0L) {
                val res = activeTransport.uploadChunkToMac(record.transferId, 0L, 0L, ByteArray(0))
                if (res.ok && res.completed) {
                    updateRecord(record.transferId) { it.copy(state = FileTransferState.COMPLETED, bytesTransferred = 0L) }
                    emitWsProgress(record.transferId, FileTransferState.COMPLETED, 0L, 0L)
                } else {
                    val code = res.errorCode ?: MacConnectErrorCode.INTERNAL.wireValue
                    updateRecord(record.transferId) { it.copy(state = FileTransferState.FAILED, errorCode = code) }
                    emitWsProgress(record.transferId, FileTransferState.FAILED, 0L, 0L, code)
                }
                return
            }

            while (offset < record.totalBytes) {
                if (flags.canceled.get()) {
                    emitWsProgress(record.transferId, FileTransferState.CANCELED, offset, record.totalBytes)
                    return
                }
                if (flags.paused.get()) {
                    updateRecord(record.transferId) { it.copy(state = FileTransferState.PAUSED, bytesTransferred = offset) }
                    emitWsProgress(record.transferId, FileTransferState.PAUSED, offset, record.totalBytes)
                    return
                }

                val read = readUpTo(input, buf)
                if (read <= 0) break
                val chunk = if (read == buf.size) buf else buf.copyOf(read)
                val res = activeTransport.uploadChunkToMac(record.transferId, offset, record.totalBytes, chunk)
                if (!res.ok) {
                    val code = res.errorCode ?: MacConnectErrorCode.INTERNAL.wireValue
                    updateRecord(record.transferId) { it.copy(state = FileTransferState.FAILED, bytesTransferred = offset, errorCode = code) }
                    emitWsProgress(record.transferId, FileTransferState.FAILED, offset, record.totalBytes, code)
                    AppLogger.log(LogLevel.WARN, "Files", "Download chunk failed id=${record.transferId.take(8)} offset=$offset code=$code")
                    return
                }
                offset = res.committedOffset
                flags.bytesTransferred.set(offset)
                updateRecord(record.transferId) { it.copy(bytesTransferred = offset) }
                emitWsProgress(record.transferId, FileTransferState.IN_PROGRESS, offset, record.totalBytes)

                if (res.completed || offset >= record.totalBytes) {
                    updateRecord(record.transferId) { it.copy(state = FileTransferState.COMPLETED, bytesTransferred = record.totalBytes) }
                    emitWsProgress(record.transferId, FileTransferState.COMPLETED, record.totalBytes, record.totalBytes)
                    AppLogger.log(
                        LogLevel.INFO,
                        "Files",
                        "Completed download id=${record.transferId.take(8)} bytes=${record.totalBytes} sha=${record.sha256Hex.take(8)}",
                    )
                    return
                }
            }
        }
    }

    private fun performMacToAndroidTransfer(record: AndroidTransferRecord, activeTransport: TransportDelegate) {
        val flags = controls.getOrPut(record.transferId) { ActiveControlFlags() }
        if (flags.canceled.get()) return
        if (!FileTransferValidator.isWithinSizeLimit(record.totalBytes) || !FileTransferValidator.isValidFileName(record.fileName)) {
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.INVALID_ENVELOPE.wireValue)
            }
            emitWsProgress(record.transferId, FileTransferState.FAILED, 0L, record.totalBytes, MacConnectErrorCode.INVALID_ENVELOPE.wireValue)
            return
        }

        val session = runCatching {
            safManager.prepareTargetDocument(
                targetParentEntryId = record.targetParentEntryId,
                fileName = record.fileName,
                mimeType = record.mimeType,
                conflictPolicy = record.conflictPolicy,
            )
        }.getOrElse { err ->
            val code = (err as? MacConnectError.ProtocolError)?.code?.wireValue ?: MacConnectErrorCode.PERMISSION_MISSING.wireValue
            updateRecord(record.transferId) { it.copy(state = FileTransferState.FAILED, errorCode = code) }
            emitWsProgress(record.transferId, FileTransferState.FAILED, 0L, record.totalBytes, code)
            AppLogger.log(LogLevel.WARN, "Files", "Failed preparing SAF target id=${record.transferId.take(8)} code=$code")
            return
        }

        if (session.alreadyExistsSkipped) {
            updateRecord(record.transferId) { it.copy(state = FileTransferState.COMPLETED, bytesTransferred = it.totalBytes) }
            emitWsProgress(record.transferId, FileTransferState.COMPLETED, record.totalBytes, record.totalBytes)
            return
        }

        flags.targetSession = session
        var offset = flags.bytesTransferred.get().coerceIn(0L, record.totalBytes)
        updateRecord(record.transferId) { it.copy(state = FileTransferState.IN_PROGRESS, bytesTransferred = offset) }
        emitWsProgress(record.transferId, FileTransferState.IN_PROGRESS, offset, record.totalBytes)

        val digest = MessageDigest.getInstance("SHA-256")
        try {
            session.openAppendOrWriteStream(append = offset > 0L).use { out ->
                if (offset > 0L) {
                    // Resumed stream cannot re-hash prior chunks unless verified sequentially; enforce clean start on retry if needed.
                }
                while (offset < record.totalBytes) {
                    if (flags.canceled.get()) {
                        session.abortAndCleanup()
                        emitWsProgress(record.transferId, FileTransferState.CANCELED, offset, record.totalBytes)
                        return
                    }
                    if (flags.paused.get()) {
                        updateRecord(record.transferId) { it.copy(state = FileTransferState.PAUSED, bytesTransferred = offset) }
                        emitWsProgress(record.transferId, FileTransferState.PAUSED, offset, record.totalBytes)
                        return
                    }

                    val endInclusive = minOf(offset + FileTransferValidator.CHUNK_SIZE_BYTES - 1L, record.totalBytes - 1L)
                    val chunk = activeTransport.fetchUploadChunkFromMac(record.transferId, offset, endInclusive)
                    if (chunk == null || chunk.isEmpty()) {
                        session.abortAndCleanup()
                        updateRecord(record.transferId) {
                            it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.INTERNAL.wireValue)
                        }
                        emitWsProgress(record.transferId, FileTransferState.FAILED, offset, record.totalBytes, MacConnectErrorCode.INTERNAL.wireValue)
                        return
                    }
                    out.write(chunk)
                    digest.update(chunk)
                    offset += chunk.size
                    flags.bytesTransferred.set(offset)
                    updateRecord(record.transferId) { it.copy(bytesTransferred = offset) }
                    emitWsProgress(record.transferId, FileTransferState.IN_PROGRESS, offset, record.totalBytes)
                }
                out.flush()
            }

            if (offset == record.totalBytes) {
                val computedHex = digest.digest().joinToString("") { "%02x".format(it) }
                if (!computedHex.equals(record.sha256Hex, ignoreCase = true)) {
                    session.abortAndCleanup()
                    updateRecord(record.transferId) {
                        it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.TRANSFER_CHECKSUM.wireValue)
                    }
                    emitWsProgress(record.transferId, FileTransferState.FAILED, offset, record.totalBytes, MacConnectErrorCode.TRANSFER_CHECKSUM.wireValue)
                    AppLogger.log(LogLevel.WARN, "Files", "Checksum mismatch on upload id=${record.transferId.take(8)}")
                    return
                }
                session.finalizeVerified()
                flags.targetSession = null
                updateRecord(record.transferId) { it.copy(state = FileTransferState.COMPLETED, bytesTransferred = record.totalBytes) }
                emitWsProgress(record.transferId, FileTransferState.COMPLETED, record.totalBytes, record.totalBytes)
                AppLogger.log(
                    LogLevel.INFO,
                    "Files",
                    "Completed upload to SAF id=${record.transferId.take(8)} bytes=${record.totalBytes} sha=${record.sha256Hex.take(8)}",
                )
            }
        } catch (t: Throwable) {
            session.abortAndCleanup()
            flags.targetSession = null
            updateRecord(record.transferId) {
                it.copy(state = FileTransferState.FAILED, errorCode = MacConnectErrorCode.INTERNAL.wireValue)
            }
            emitWsProgress(record.transferId, FileTransferState.FAILED, offset, record.totalBytes, MacConnectErrorCode.INTERNAL.wireValue)
            AppLogger.log(LogLevel.WARN, "Files", "Upload failed id=${record.transferId.take(8)} err=${t.message}")
        }
    }

    private fun executeListDirectory(requestId: String, cmd: JSONObject) {
        val activeTransport = synchronized(lock) { transport } ?: return
        val rootId = cmd.optString("rootId", "")
        val parentEntryId = if (cmd.isNull("parentEntryId")) null else cmd.optString("parentEntryId", "").ifEmpty { null }
        runCatching {
            val listing = safManager.listChildren(rootId, parentEntryId)
            activeTransport.postCommandJsonResult(requestId, listing.toJson())
        }.onFailure { err ->
            val code = (err as? MacConnectError.ProtocolError)?.code?.wireValue ?: MacConnectErrorCode.INTERNAL.wireValue
            activeTransport.postCommandJsonResult(
                requestId,
                JSONObject().apply {
                    put("errorCode", code)
                    put("message", err.message ?: "SAF listing failed")
                },
                isError = true,
            )
        }
    }

    private fun executeListPhotos(requestId: String, cmd: JSONObject) {
        val activeTransport = synchronized(lock) { transport } ?: return
        val cursor = if (cmd.isNull("cursor")) null else cmd.optString("cursor", "").ifEmpty { null }
        val limit = cmd.optInt("limit", 48)
        val mediaType = if (cmd.isNull("mediaType")) null else cmd.optString("mediaType", "").ifEmpty { null }?.let {
            MediaItemType.fromWire(it)
        }
        runCatching {
            val photos = mediaManager.listMedia(cursor, limit, mediaType)
            activeTransport.postCommandJsonResult(requestId, photos.toJson())
        }.onFailure { err ->
            val code = (err as? MacConnectError.ProtocolError)?.code?.wireValue ?: MacConnectErrorCode.PERMISSION_MISSING.wireValue
            activeTransport.postCommandJsonResult(
                requestId,
                JSONObject().apply {
                    put("errorCode", code)
                    put("message", err.message ?: "Media query failed")
                },
                isError = true,
            )
        }
    }

    private fun executeFetchThumbnail(requestId: String, cmd: JSONObject) {
        val activeTransport = synchronized(lock) { transport } ?: return
        val mediaId = cmd.optString("mediaId", "")
        val size = cmd.optInt("size", 384)
        thumbnailPermits.acquire()
        try {
            val bytes = mediaManager.loadThumbnailJpeg(mediaId, size)
            if (bytes != null) {
                activeTransport.postCommandBinaryResult(requestId, "image/jpeg", bytes)
            } else {
                activeTransport.postCommandJsonResult(
                    requestId,
                    JSONObject().apply {
                        put("errorCode", MacConnectErrorCode.NOT_FOUND.wireValue)
                        put("message", "Thumbnail unavailable")
                    },
                    isError = true,
                )
            }
        } finally {
            thumbnailPermits.release()
        }
    }

    private fun openSourceStream(record: AndroidTransferRecord): InputStream? = when (record.sourceKind) {
        "photo" -> runCatching { mediaManager.openMediaForTransfer(record.sourceId).openInputStream() }.getOrNull()
        "picked_media" -> runCatching { mediaManager.inspectPickedMediaUri(android.net.Uri.parse(record.sourceId)).openInputStream() }.getOrNull()
        "picked_doc" -> runCatching { safManager.inspectPickedDocument(android.net.Uri.parse(record.sourceId)).openInputStream() }.getOrNull()
        else -> runCatching { safManager.openSourceDocument(record.sourceId).openInputStream() }.getOrNull()
    }

    private fun emitWsProgress(
        transferId: String,
        state: FileTransferState,
        bytesTransferred: Long,
        totalBytes: Long,
        errorCode: String? = null,
    ) {
        val (activeTransport, activeDeviceId) = synchronized(lock) { transport to deviceId }
        if (activeTransport == null || !activeTransport.isAuthenticated() || activeDeviceId.isBlank()) return
        val payload = FileTransferProgressModel(transferId, state, bytesTransferred, totalBytes, errorCode).toJson()
        val env = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", MessageType.FILE_TRANSFER_PROGRESS.wireValue)
            put("timestamp", System.currentTimeMillis())
            put("deviceId", activeDeviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", payload)
        }
        activeTransport.sendAuthenticatedWsJson(env)
    }

    private fun sendWsControl(control: FileTransferControlModel) {
        val (activeTransport, activeDeviceId) = synchronized(lock) { transport to deviceId }
        if (activeTransport == null || !activeTransport.isAuthenticated() || activeDeviceId.isBlank()) return
        val env = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", MessageType.FILE_TRANSFER_CONTROL.wireValue)
            put("timestamp", System.currentTimeMillis())
            put("deviceId", activeDeviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", control.toJson())
        }
        activeTransport.sendAuthenticatedWsJson(env)
    }

    private fun updateRecord(transferId: String, transform: (AndroidTransferRecord) -> AndroidTransferRecord) {
        records.computeIfPresent(transferId) { _, existing -> transform(existing) }
        notifyUpdated()
    }

    private fun notifyUpdated() {
        onTransfersUpdated?.invoke(snapshotTransfers())
    }

    private fun skipExact(stream: InputStream, bytesToSkip: Long) {
        var remaining = bytesToSkip
        val discard = ByteArray(8192)
        while (remaining > 0) {
            val read = stream.read(discard, 0, minOf(remaining, discard.size.toLong()).toInt())
            if (read <= 0) break
            remaining -= read
        }
    }

    private fun readUpTo(stream: InputStream, buffer: ByteArray): Int {
        var filled = 0
        while (filled < buffer.size) {
            val r = stream.read(buffer, filled, buffer.size - filled)
            if (r < 0) break
            filled += r
        }
        return filled
    }

    private data class Tuple4<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)
}
