package com.macconnect.companion.files

import org.json.JSONArray
import org.json.JSONObject
import java.io.InputStream
import java.security.MessageDigest

object FileTransferValidator {
    const val CHUNK_SIZE_BYTES = 262_144 // 256 KB
    const val MAX_FILE_BYTES = 2_147_483_648L // 2 GB
    const val MAX_CONCURRENT_TRANSFERS = 2
    const val MAX_BATCH_PHOTO_COUNT = 200

    private val FILE_NAME_REGEX = Regex("^[^/\\\\\\u0000]+$")
    private val SHA256_REGEX = Regex("^[a-f0-9]{64}$")

    fun isValidFileName(fileName: String): Boolean {
        if (fileName.isEmpty() || fileName.length > 255) return false
        if (fileName == "." || fileName == "..") return false
        return FILE_NAME_REGEX.matches(fileName)
    }

    fun isValidSha256(hex: String): Boolean = SHA256_REGEX.matches(hex.lowercase())

    fun isWithinSizeLimit(totalBytes: Long): Boolean = totalBytes in 0..MAX_FILE_BYTES

    fun resolveConflictName(fileName: String, existingNames: Set<String>): String {
        if (fileName !in existingNames) return fileName
        val dotIdx = fileName.lastIndexOf('.')
        val stem = if (dotIdx > 0) fileName.substring(0, dotIdx) else fileName
        val ext = if (dotIdx > 0) fileName.substring(dotIdx) else ""
        var counter = 1
        while (true) {
            val candidate = "$stem ($counter)$ext"
            if (candidate !in existingNames) return candidate
            counter++
        }
    }

    fun computeSha256AndSize(inputStream: InputStream): Pair<String, Long> {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(CHUNK_SIZE_BYTES)
        var total = 0L
        while (true) {
            val read = inputStream.read(buffer)
            if (read <= 0) break
            digest.update(buffer, 0, read)
            total += read
            if (total > MAX_FILE_BYTES) {
                throw IllegalArgumentException("File exceeds 2 GB limit")
            }
        }
        val hex = digest.digest().joinToString("") { "%02x".format(it) }
        return hex to total
    }
}

enum class TransferDirection(val wireValue: String) {
    UPLOAD("upload"),
    DOWNLOAD("download"),
    ;

    companion object {
        fun fromWire(value: String): TransferDirection? = entries.firstOrNull { it.wireValue == value }
    }
}

enum class ConflictPolicy(val wireValue: String) {
    RENAME("rename"),
    SKIP("skip"),
    OVERWRITE("overwrite"),
    FAIL("fail"),
    ;

    companion object {
        fun fromWire(value: String): ConflictPolicy = entries.firstOrNull { it.wireValue == value } ?: RENAME
    }
}

enum class FileTransferState(val wireValue: String) {
    QUEUED("queued"),
    IN_PROGRESS("in_progress"),
    PAUSED("paused"),
    COMPLETED("completed"),
    CANCELED("canceled"),
    FAILED("failed"),
    ;

    companion object {
        fun fromWire(value: String): FileTransferState = entries.firstOrNull { it.wireValue == value } ?: FAILED
    }
}

enum class FileTransferAction(val wireValue: String) {
    PAUSE("pause"),
    RESUME("resume"),
    CANCEL("cancel"),
    ;

    companion object {
        fun fromWire(value: String): FileTransferAction? = entries.firstOrNull { it.wireValue == value }
    }
}

enum class MediaItemType(val wireValue: String) {
    IMAGE("image"),
    VIDEO("video"),
    ;

    companion object {
        fun fromWire(value: String): MediaItemType = entries.firstOrNull { it.wireValue == value } ?: IMAGE
    }
}

data class SafRootModel(
    val rootId: String,
    val displayName: String,
    val treeUriId: String,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("rootId", rootId)
        put("displayName", displayName)
        put("treeUriId", treeUriId)
    }

    companion object {
        fun fromJson(json: JSONObject): SafRootModel? {
            val rootId = json.optString("rootId")
            val displayName = json.optString("displayName")
            val treeUriId = json.optString("treeUriId")
            if (rootId.isEmpty() || displayName.isEmpty() || treeUriId.isEmpty()) return null
            return SafRootModel(rootId, displayName, treeUriId)
        }
    }
}

data class FileEntryModel(
    val entryId: String,
    val name: String,
    val isDirectory: Boolean,
    val sizeBytes: Long,
    val mimeType: String,
    val modifiedAtMs: Long,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("entryId", entryId)
        put("name", name)
        put("isDirectory", isDirectory)
        put("sizeBytes", sizeBytes)
        put("mimeType", mimeType)
        put("modifiedAtMs", modifiedAtMs)
    }
}

data class FileRootsResponseModel(
    val roots: List<SafRootModel>,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("roots", JSONArray().apply { roots.forEach { put(it.toJson()) } })
    }

    companion object {
        const val KIND = "file_roots_response"
    }
}

data class FileListResponseModel(
    val rootId: String,
    val parentEntryId: String? = null,
    val entries: List<FileEntryModel>,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("rootId", rootId)
        if (!parentEntryId.isNullOrEmpty()) {
            put("parentEntryId", parentEntryId)
        }
        put("entries", JSONArray().apply { entries.forEach { put(it.toJson()) } })
    }

    companion object {
        const val KIND = "file_list_response"
    }
}

data class FileTransferInitModel(
    val transferId: String,
    val direction: TransferDirection,
    val targetParentEntryId: String,
    val fileName: String,
    val mimeType: String,
    val totalBytes: Long,
    val sha256Hex: String,
    val conflictPolicy: ConflictPolicy,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("transferId", transferId)
        put("direction", direction.wireValue)
        put("targetParentEntryId", targetParentEntryId)
        put("fileName", fileName)
        put("mimeType", mimeType)
        put("totalBytes", totalBytes)
        put("sha256Hex", sha256Hex.lowercase())
        put("conflictPolicy", conflictPolicy.wireValue)
    }

    companion object {
        const val KIND = "file_transfer_init"

        fun fromJson(json: JSONObject): FileTransferInitModel? {
            if (json.optString("kind") != KIND) return null
            val transferId = json.optString("transferId")
            val direction = TransferDirection.fromWire(json.optString("direction")) ?: return null
            val targetParent = json.optString("targetParentEntryId")
            val fileName = json.optString("fileName")
            val mimeType = json.optString("mimeType")
            val totalBytes = json.optLong("totalBytes", -1L)
            val sha = json.optString("sha256Hex").lowercase()
            val policy = ConflictPolicy.fromWire(json.optString("conflictPolicy"))
            if (transferId.isEmpty() || targetParent.isEmpty() || mimeType.isEmpty()) return null
            if (!FileTransferValidator.isValidFileName(fileName)) return null
            if (!FileTransferValidator.isWithinSizeLimit(totalBytes)) return null
            if (!FileTransferValidator.isValidSha256(sha)) return null
            return FileTransferInitModel(
                transferId = transferId,
                direction = direction,
                targetParentEntryId = targetParent,
                fileName = fileName,
                mimeType = mimeType,
                totalBytes = totalBytes,
                sha256Hex = sha,
                conflictPolicy = policy,
            )
        }
    }
}

data class FileTransferProgressModel(
    val transferId: String,
    val state: FileTransferState,
    val bytesTransferred: Long,
    val totalBytes: Long,
    val errorCode: String? = null,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("transferId", transferId)
        put("state", state.wireValue)
        put("bytesTransferred", bytesTransferred)
        put("totalBytes", totalBytes)
        if (!errorCode.isNullOrEmpty()) {
            put("errorCode", errorCode)
        }
    }

    companion object {
        const val KIND = "file_transfer_progress"

        fun fromJson(json: JSONObject): FileTransferProgressModel? {
            if (json.optString("kind") != KIND) return null
            val transferId = json.optString("transferId")
            if (transferId.isEmpty()) return null
            val state = FileTransferState.fromWire(json.optString("state"))
            val bytes = json.optLong("bytesTransferred", -1L)
            val total = json.optLong("totalBytes", -1L)
            if (bytes < 0 || total < 0) return null
            val err = if (json.isNull("errorCode")) null else json.optString("errorCode", "").ifEmpty { null }
            return FileTransferProgressModel(transferId, state, bytes, total, err)
        }
    }
}

data class FileTransferControlModel(
    val transferId: String,
    val action: FileTransferAction,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("transferId", transferId)
        put("action", action.wireValue)
    }

    companion object {
        const val KIND = "file_transfer_control"

        fun fromJson(json: JSONObject): FileTransferControlModel? {
            if (json.optString("kind") != KIND) return null
            val transferId = json.optString("transferId")
            val action = FileTransferAction.fromWire(json.optString("action")) ?: return null
            if (transferId.isEmpty()) return null
            return FileTransferControlModel(transferId, action)
        }
    }
}

data class PhotoItemModel(
    val mediaId: String,
    val displayName: String,
    val mediaType: MediaItemType,
    val mimeType: String,
    val sizeBytes: Long,
    val dateTakenMs: Long,
    val width: Int,
    val height: Int,
    val bucketName: String? = null,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("mediaId", mediaId)
        put("displayName", displayName)
        put("mediaType", mediaType.wireValue)
        put("mimeType", mimeType)
        put("sizeBytes", sizeBytes)
        put("dateTakenMs", dateTakenMs)
        put("width", width.coerceAtLeast(1))
        put("height", height.coerceAtLeast(1))
        if (!bucketName.isNullOrEmpty()) {
            put("bucketName", bucketName)
        }
    }
}

data class PhotoListResponseModel(
    val items: List<PhotoItemModel>,
    val nextCursor: String? = null,
    val hasMore: Boolean,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("items", JSONArray().apply { items.forEach { put(it.toJson()) } })
        if (!nextCursor.isNullOrEmpty()) {
            put("nextCursor", nextCursor)
        }
        put("hasMore", hasMore)
    }

    companion object {
        const val KIND = "photo_list_response"
    }
}

data class PhotoBatchDownloadRequestModel(
    val mediaIds: List<String>,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("mediaIds", JSONArray().apply { mediaIds.forEach { put(it) } })
    }

    companion object {
        const val KIND = "photo_batch_download_request"

        fun fromJson(json: JSONObject): PhotoBatchDownloadRequestModel? {
            if (json.optString("kind") != KIND) return null
            val arr = json.optJSONArray("mediaIds") ?: return null
            if (arr.length() == 0 || arr.length() > FileTransferValidator.MAX_BATCH_PHOTO_COUNT) return null
            val ids = mutableListOf<String>()
            for (i in 0 until arr.length()) {
                val id = arr.optString(i, "")
                if (id.isEmpty()) return null
                ids.add(id)
            }
            return PhotoBatchDownloadRequestModel(ids)
        }
    }
}
