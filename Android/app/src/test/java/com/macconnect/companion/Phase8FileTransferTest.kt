package com.macconnect.companion

import android.net.Uri
import com.macconnect.companion.files.AndroidMediaStorePhotoManager
import com.macconnect.companion.files.AndroidTransferRecord
import com.macconnect.companion.files.ChunkUploadResult
import com.macconnect.companion.files.ConflictPolicy
import com.macconnect.companion.files.FileEntryModel
import com.macconnect.companion.files.FileListResponseModel
import com.macconnect.companion.files.FileRootsResponseModel
import com.macconnect.companion.files.FileTransferAction
import com.macconnect.companion.files.FileTransferControlModel
import com.macconnect.companion.files.FileTransferCoordinator
import com.macconnect.companion.files.FileTransferInitModel
import com.macconnect.companion.files.FileTransferProgressModel
import com.macconnect.companion.files.FileTransferState
import com.macconnect.companion.files.FileTransferValidator
import com.macconnect.companion.files.InitRemoteDownloadResult
import com.macconnect.companion.files.MediaAccessStatus
import com.macconnect.companion.files.MediaItemType
import com.macconnect.companion.files.MediaOpenHandle
import com.macconnect.companion.files.MediaStorePhotoProtocol
import com.macconnect.companion.files.PhotoBatchDownloadRequestModel
import com.macconnect.companion.files.PhotoItemModel
import com.macconnect.companion.files.PhotoListResponseModel
import com.macconnect.companion.files.SafOpenDocumentHandle
import com.macconnect.companion.files.SafRootModel
import com.macconnect.companion.files.SafStorageProtocol
import com.macconnect.companion.files.SafTargetSession
import com.macconnect.companion.files.TransferDirection
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.MacConnectErrorCode
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID

private class FakeSafStorage : SafStorageProtocol {
    val roots = mutableListOf(SafRootModel("root1", "Downloads", "content://tree/1"))
    val sourceBytesById = mutableMapOf<String, ByteArray>()
    var preparedAborted = false
    var preparedFinalized = false
    val writtenOutput = ByteArrayOutputStream()

    override fun listAuthorizedRoots(): List<SafRootModel> = roots

    override fun persistTreeUri(treeUri: Uri): SafRootModel? = null

    override fun releaseTreeUri(treeUriId: String) {}

    override fun releaseAllTreeUris() {
        roots.clear()
    }

    override fun listChildren(rootId: String, parentEntryId: String?): FileListResponseModel =
        FileListResponseModel(rootId, parentEntryId, listOf(FileEntryModel("e1", "doc.txt", false, 12, "text/plain", 1000L)))

    override fun openSourceDocument(entryId: String): SafOpenDocumentHandle {
        val bytes = sourceBytesById[entryId] ?: error("Missing $entryId")
        val sha = sha256(bytes)
        return SafOpenDocumentHandle(entryId, "sample.bin", "application/octet-stream", bytes.size.toLong(), sha) {
            ByteArrayInputStream(bytes)
        }
    }

    override fun inspectPickedDocument(uri: Uri): SafOpenDocumentHandle = openSourceDocument(uri.toString())

    override fun prepareTargetDocument(
        targetParentEntryId: String,
        fileName: String,
        mimeType: String,
        conflictPolicy: ConflictPolicy,
    ): SafTargetSession {
        preparedAborted = false
        preparedFinalized = false
        writtenOutput.reset()
        return object : SafTargetSession {
            override val finalFileName: String = fileName
            override val alreadyExistsSkipped: Boolean = false
            override fun openAppendOrWriteStream(append: Boolean): OutputStream = writtenOutput
            override fun finalizeVerified(): Boolean {
                preparedFinalized = true
                return true
            }
            override fun abortAndCleanup() {
                preparedAborted = true
                writtenOutput.reset()
            }
        }
    }

    companion object {
        fun sha256(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}

private class FakeMediaStoreManager : MediaStorePhotoProtocol {
    var accessStatus = MediaAccessStatus.FULL
    override fun currentMediaAccessStatus(): MediaAccessStatus = accessStatus
    override fun listMedia(cursorOffset: String?, limit: Int, mediaType: MediaItemType?): PhotoListResponseModel =
        PhotoListResponseModel(
            items = listOf(PhotoItemModel("image:1", "IMG_001.jpg", MediaItemType.IMAGE, "image/jpeg", 2048, 1000L, 1920, 1080, "Camera")),
            nextCursor = null,
            hasMore = false,
        )
    override fun loadThumbnailJpeg(mediaId: String, sizePx: Int): ByteArray? = byteArrayOf(1, 2, 3)
    override fun openMediaForTransfer(mediaId: String): MediaOpenHandle {
        val bytes = "PHOTO_BYTES".toByteArray()
        return MediaOpenHandle(mediaId, "IMG_001.jpg", "image/jpeg", bytes.size.toLong(), FakeSafStorage.sha256(bytes)) {
            ByteArrayInputStream(bytes)
        }
    }
    override fun inspectPickedMediaUri(uri: Uri): MediaOpenHandle = openMediaForTransfer(uri.toString())
}

private class FakeRelayTransport(var authenticated: Boolean = true) : FileTransferCoordinator.TransportDelegate {
    val wsMessages = mutableListOf<JSONObject>()
    val uploadedOffsets = mutableListOf<Pair<Long, Int>>()
    val assembledByTransfer = mutableMapOf<String, ByteArrayOutputStream>()
    val uploadSourceByTransfer = mutableMapOf<String, ByteArray>()
    var initialResumeOffset = 0L
    var initStatus = "ready"
    var initErrorCode: String? = null

    override fun isAuthenticated(): Boolean = authenticated
    override fun sendAuthenticatedWsJson(envelopeJson: JSONObject): Boolean {
        if (!authenticated) return false
        wsMessages.add(envelopeJson)
        return true
    }
    override fun pushCatalogRoots(roots: FileRootsResponseModel): Boolean = authenticated
    override fun postCommandJsonResult(requestId: String, body: JSONObject, isError: Boolean): Boolean = authenticated
    override fun postCommandBinaryResult(requestId: String, contentType: String, bytes: ByteArray): Boolean = authenticated

    override fun initDownloadToMac(initPayload: FileTransferInitModel): InitRemoteDownloadResult =
        InitRemoteDownloadResult(initialResumeOffset, initStatus, initErrorCode)

    override fun uploadChunkToMac(
        transferId: String,
        startOffset: Long,
        totalBytes: Long,
        chunk: ByteArray,
    ): ChunkUploadResult {
        uploadedOffsets.add(startOffset to chunk.size)
        val stream = assembledByTransfer.getOrPut(transferId) { ByteArrayOutputStream() }
        stream.write(chunk)
        val committed = startOffset + chunk.size
        return ChunkUploadResult(ok = true, committedOffset = committed, completed = committed >= totalBytes)
    }

    override fun fetchUploadChunkFromMac(transferId: String, startOffset: Long, endInclusive: Long): ByteArray? {
        val full = uploadSourceByTransfer[transferId] ?: return null
        val start = startOffset.toInt().coerceIn(0, full.size)
        val endExcl = (endInclusive.toInt() + 1).coerceIn(start, full.size)
        return full.copyOfRange(start, endExcl)
    }
}

class Phase8FileTransferTest {
    private val validDeviceId = "c".repeat(64)

    @Test
    fun validatorRejectsTraversalOversizedAndResolvesConflictNames() {
        assertFalse(FileTransferValidator.isValidFileName("../secret.txt"))
        assertFalse(FileTransferValidator.isValidFileName("dir/file.txt"))
        assertFalse(FileTransferValidator.isValidFileName("dir\\file.txt"))
        assertFalse(FileTransferValidator.isValidFileName("bad\u0000name"))
        assertFalse(FileTransferValidator.isValidFileName(".."))
        assertFalse(FileTransferValidator.isValidFileName("."))
        assertTrue(FileTransferValidator.isValidFileName("vacation photo (1).jpg"))

        assertTrue(FileTransferValidator.isWithinSizeLimit(FileTransferValidator.MAX_FILE_BYTES))
        assertFalse(FileTransferValidator.isWithinSizeLimit(FileTransferValidator.MAX_FILE_BYTES + 1L))

        val renamed = FileTransferValidator.resolveConflictName(
            "report.pdf",
            setOf("report.pdf", "report (1).pdf"),
        )
        assertEquals("report (2).pdf", renamed)
    }

    @Test
    fun schemaPayloadsValidateLimitsAndBatchPhotoCap() {
        val tooManyIds = JSONArray().apply {
            for (i in 1..201) put("image:$i")
        }
        assertNull(
            PhotoBatchDownloadRequestModel.fromJson(
                JSONObject().apply {
                    put("kind", "photo_batch_download_request")
                    put("mediaIds", tooManyIds)
                },
            ),
        )

        val validBatch = PhotoBatchDownloadRequestModel(listOf("image:1", "video:2"))
        val parsed = PhotoBatchDownloadRequestModel.fromJson(validBatch.toJson())
        assertEquals(2, parsed?.mediaIds?.size)

        val initModel = FileTransferInitModel(
            transferId = UUID.randomUUID().toString(),
            direction = TransferDirection.UPLOAD,
            targetParentEntryId = "root1",
            fileName = "archive.zip",
            mimeType = "application/zip",
            totalBytes = 1024L,
            sha256Hex = "a".repeat(64),
            conflictPolicy = ConflictPolicy.OVERWRITE,
        )
        assertEquals(initModel, FileTransferInitModel.fromJson(initModel.toJson()))
    }

    @Test
    fun chunked256KBDownloadAndResumeOffsetStreamCleanlyAndRejectUnauthenticated() {
        val saf = FakeSafStorage()
        val media = FakeMediaStoreManager()
        val coordinator = FileTransferCoordinator(saf, media)
        val transport = FakeRelayTransport(authenticated = false)
        coordinator.registerTransport(validDeviceId, transport)

        val payloadBytes = ByteArray(FileTransferValidator.CHUNK_SIZE_BYTES + 12_345) { (it % 251).toByte() }
        saf.sourceBytesById["doc-1"] = payloadBytes
        val sha = FakeSafStorage.sha256(payloadBytes)
        val transferId = UUID.randomUUID().toString()
        val rec = AndroidTransferRecord(
            transferId = transferId,
            fileName = "large.bin",
            direction = TransferDirection.DOWNLOAD,
            totalBytes = payloadBytes.size.toLong(),
            bytesTransferred = 0L,
            state = FileTransferState.QUEUED,
            sourceKind = "saf",
            sourceId = "doc-1",
            targetParentEntryId = "mac_downloads",
            mimeType = "application/octet-stream",
            sha256Hex = sha,
            conflictPolicy = ConflictPolicy.RENAME,
        )

        // Unauthenticated -> fails closed with ERR_UNAUTHORIZED
        coordinator.startTransferSyncForTesting(rec)
        assertEquals(FileTransferState.FAILED, coordinator.snapshotTransfers().first().state)
        assertEquals(MacConnectErrorCode.UNAUTHORIZED.wireValue, coordinator.snapshotTransfers().first().errorCode)
        assertTrue(transport.uploadedOffsets.isEmpty())

        // Authenticated + resume offset 262,144 -> sends only remaining tail chunk
        transport.authenticated = true
        transport.initialResumeOffset = FileTransferValidator.CHUNK_SIZE_BYTES.toLong()
        coordinator.startTransferSyncForTesting(rec)
        val completed = coordinator.snapshotTransfers().first()
        assertEquals(FileTransferState.COMPLETED, completed.state)
        assertEquals(1, transport.uploadedOffsets.size)
        assertEquals(FileTransferValidator.CHUNK_SIZE_BYTES.toLong() to 12_345, transport.uploadedOffsets.first())
    }

    @Test
    fun macToAndroidUploadVerifiesSha256AndAbortsCorruptedTransferWithoutSecretLogs() {
        val saf = FakeSafStorage()
        val media = FakeMediaStoreManager()
        val coordinator = FileTransferCoordinator(saf, media)
        val transport = FakeRelayTransport(authenticated = true)
        coordinator.registerTransport(validDeviceId, transport)

        val secretFileBody = "CONFIDENTIAL_PHASE8_BINARY_PAYLOAD_XYZ".toByteArray()
        val goodSha = FakeSafStorage.sha256(secretFileBody)
        val badSha = "0".repeat(64)

        // 1. Mismatched SHA-256 -> ERR_TRANSFER_CHECKSUM + abortAndCleanup()
        val badId = UUID.randomUUID().toString()
        transport.uploadSourceByTransfer[badId] = secretFileBody
        val badRec = AndroidTransferRecord(
            transferId = badId,
            fileName = "secret.txt",
            direction = TransferDirection.UPLOAD,
            totalBytes = secretFileBody.size.toLong(),
            bytesTransferred = 0L,
            state = FileTransferState.QUEUED,
            sourceKind = "mac_upload",
            sourceId = badId,
            targetParentEntryId = "root1",
            mimeType = "text/plain",
            sha256Hex = badSha,
            conflictPolicy = ConflictPolicy.RENAME,
        )
        coordinator.startTransferSyncForTesting(badRec)
        assertTrue(saf.preparedAborted)
        assertFalse(saf.preparedFinalized)
        assertEquals(FileTransferState.FAILED, coordinator.snapshotTransfers().first { it.transferId == badId }.state)
        assertEquals(MacConnectErrorCode.TRANSFER_CHECKSUM.wireValue, coordinator.snapshotTransfers().first { it.transferId == badId }.errorCode)

        // 2. Matching SHA-256 -> finalized cleanly
        val goodId = UUID.randomUUID().toString()
        transport.uploadSourceByTransfer[goodId] = secretFileBody
        coordinator.startTransferSyncForTesting(badRec.copy(transferId = goodId, sourceId = goodId, sha256Hex = goodSha))
        assertFalse(saf.preparedAborted)
        assertTrue(saf.preparedFinalized)
        assertEquals(FileTransferState.COMPLETED, coordinator.snapshotTransfers().first { it.transferId == goodId }.state)

        // Verify metadata-only logs never expose raw payload text
        val joinedLogs = AppLogger.recentEntries().joinToString("\n") { it.message }
        assertFalse(joinedLogs.contains("CONFIDENTIAL_PHASE8_BINARY_PAYLOAD_XYZ"))

        // Revocation / cancel cleanup clears all records
        coordinator.cancelAllAndCleanup()
        assertTrue(coordinator.snapshotTransfers().isEmpty())
    }
}
