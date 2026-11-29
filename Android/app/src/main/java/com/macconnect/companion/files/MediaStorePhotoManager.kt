package com.macconnect.companion.files

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Size
import androidx.core.content.ContextCompat
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import java.io.ByteArrayOutputStream
import java.io.InputStream

enum class MediaAccessStatus {
    NONE,
    PARTIAL_USER_SELECTED,
    FULL,
    ;

    val isAccessible: Boolean get() = this != NONE
}

data class MediaOpenHandle(
    val mediaId: String,
    val fileName: String,
    val mimeType: String,
    val sizeBytes: Long,
    val sha256Hex: String,
    val openInputStream: () -> InputStream?,
)

interface MediaStorePhotoProtocol {
    fun currentMediaAccessStatus(): MediaAccessStatus
    fun listMedia(cursorOffset: String?, limit: Int, mediaType: MediaItemType?): PhotoListResponseModel
    fun loadThumbnailJpeg(mediaId: String, sizePx: Int): ByteArray?
    fun openMediaForTransfer(mediaId: String): MediaOpenHandle
    fun inspectPickedMediaUri(uri: Uri): MediaOpenHandle
}

class AndroidMediaStorePhotoManager(context: Context) : MediaStorePhotoProtocol {
    private val appContext = context.applicationContext
    private val resolver = appContext.contentResolver

    override fun currentMediaAccessStatus(): MediaAccessStatus {
        return when {
            Build.VERSION.SDK_INT >= 34 -> {
                val images = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
                val video = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
                val selected = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
                when {
                    images || video -> MediaAccessStatus.FULL
                    selected -> MediaAccessStatus.PARTIAL_USER_SELECTED
                    else -> MediaAccessStatus.NONE
                }
            }
            Build.VERSION.SDK_INT == 33 -> {
                val images = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
                val video = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
                if (images || video) MediaAccessStatus.FULL else MediaAccessStatus.NONE
            }
            else -> {
                val legacy = ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
                if (legacy) MediaAccessStatus.FULL else MediaAccessStatus.NONE
            }
        }
    }

    override fun listMedia(cursorOffset: String?, limit: Int, mediaType: MediaItemType?): PhotoListResponseModel {
        if (!currentMediaAccessStatus().isAccessible) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.PERMISSION_MISSING,
                "Media permission not granted",
                false,
            )
        }
        val offset = cursorOffset?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val clampedLimit = limit.coerceIn(1, 100)
        val collection = MediaStore.Files.getContentUri("external")

        val selection = when (mediaType) {
            MediaItemType.IMAGE -> "${MediaStore.Files.FileColumns.MEDIA_TYPE} = ?"
            MediaItemType.VIDEO -> "${MediaStore.Files.FileColumns.MEDIA_TYPE} = ?"
            null -> "(${MediaStore.Files.FileColumns.MEDIA_TYPE} = ? OR ${MediaStore.Files.FileColumns.MEDIA_TYPE} = ?)"
        }
        val selectionArgs = when (mediaType) {
            MediaItemType.IMAGE -> arrayOf(MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString())
            MediaItemType.VIDEO -> arrayOf(MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString())
            null -> arrayOf(
                MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
                MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
            )
        }
        val projection = arrayOf(
            MediaStore.Files.FileColumns._ID,
            MediaStore.Files.FileColumns.DISPLAY_NAME,
            MediaStore.Files.FileColumns.MEDIA_TYPE,
            MediaStore.Files.FileColumns.MIME_TYPE,
            MediaStore.Files.FileColumns.SIZE,
            MediaStore.MediaColumns.DATE_TAKEN,
            MediaStore.MediaColumns.DATE_ADDED,
            MediaStore.MediaColumns.WIDTH,
            MediaStore.MediaColumns.HEIGHT,
            MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
        )

        val collected = mutableListOf<PhotoItemModel>()
        var hasMore = false
        resolver.query(
            collection,
            projection,
            selection,
            selectionArgs,
            "${MediaStore.MediaColumns.DATE_ADDED} DESC, ${MediaStore.Files.FileColumns._ID} DESC",
        )?.use { cursor ->
            if (offset > 0 && !cursor.moveToPosition(offset - 1)) {
                return PhotoListResponseModel(items = emptyList(), nextCursor = null, hasMore = false)
            }
            val idIdx = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
            val nameIdx = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.DISPLAY_NAME)
            val typeIdx = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
            val mimeIdx = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MIME_TYPE)
            val sizeIdx = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.SIZE)
            val takenIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN)
            val addedIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
            val widthIdx = cursor.getColumnIndex(MediaStore.MediaColumns.WIDTH)
            val heightIdx = cursor.getColumnIndex(MediaStore.MediaColumns.HEIGHT)
            val bucketIdx = cursor.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)

            while (cursor.moveToNext()) {
                if (collected.size >= clampedLimit) {
                    hasMore = true
                    break
                }
                val id = cursor.getLong(idIdx)
                val rawType = cursor.getInt(typeIdx)
                val itemMediaType = if (rawType == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO) {
                    MediaItemType.VIDEO
                } else {
                    MediaItemType.IMAGE
                }
                val name = cursor.getString(nameIdx) ?: "media_$id"
                val mime = cursor.getString(mimeIdx) ?: if (itemMediaType == MediaItemType.VIDEO) "video/mp4" else "image/jpeg"
                val size = cursor.getLong(sizeIdx).coerceAtLeast(0L)
                val dateTaken = if (takenIdx >= 0 && !cursor.isNull(takenIdx)) {
                    cursor.getLong(takenIdx)
                } else if (addedIdx >= 0 && !cursor.isNull(addedIdx)) {
                    cursor.getLong(addedIdx) * 1000L
                } else {
                    0L
                }
                val w = if (widthIdx >= 0 && !cursor.isNull(widthIdx)) cursor.getInt(widthIdx).coerceAtLeast(1) else 1
                val h = if (heightIdx >= 0 && !cursor.isNull(heightIdx)) cursor.getInt(heightIdx).coerceAtLeast(1) else 1
                val bucket = if (bucketIdx >= 0 && !cursor.isNull(bucketIdx)) cursor.getString(bucketIdx) else null

                collected.add(
                    PhotoItemModel(
                        mediaId = "${itemMediaType.wireValue}:$id",
                        displayName = name,
                        mediaType = itemMediaType,
                        mimeType = mime,
                        sizeBytes = size,
                        dateTakenMs = dateTaken.coerceAtLeast(0L),
                        width = w,
                        height = h,
                        bucketName = bucket,
                    ),
                )
            }
        }

        val nextCursor = if (hasMore) (offset + collected.size).toString() else null
        return PhotoListResponseModel(items = collected, nextCursor = nextCursor, hasMore = hasMore)
    }

    override fun loadThumbnailJpeg(mediaId: String, sizePx: Int): ByteArray? {
        if (!currentMediaAccessStatus().isAccessible) return null
        val contentUri = parseMediaContentUri(mediaId) ?: return null
        val boundedSize = sizePx.coerceIn(96, 512)
        return runCatching {
            val bitmap = resolver.loadThumbnail(contentUri, Size(boundedSize, boundedSize), null)
            val baos = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.JPEG, 82, baos)
            bitmap.recycle()
            baos.toByteArray()
        }.getOrNull()
    }

    override fun openMediaForTransfer(mediaId: String): MediaOpenHandle {
        if (!currentMediaAccessStatus().isAccessible) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.PERMISSION_MISSING,
                "Media permission not granted",
                false,
            )
        }
        val contentUri = parseMediaContentUri(mediaId)
            ?: throw MacConnectError.ProtocolError(MacConnectErrorCode.NOT_FOUND, "Unknown mediaId", false)
        return inspectPickedUriInternal(contentUri, mediaId)
    }

    override fun inspectPickedMediaUri(uri: Uri): MediaOpenHandle = inspectPickedUriInternal(uri, uri.toString())

    private fun inspectPickedUriInternal(uri: Uri, mediaId: String): MediaOpenHandle {
        var displayName = "photo_${System.currentTimeMillis()}.jpg"
        var declaredSize = -1L
        resolver.query(
            uri,
            arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE),
            null,
            null,
            null,
        )?.use { c ->
            if (c.moveToFirst()) {
                if (!c.isNull(0)) displayName = c.getString(0)
                if (!c.isNull(1)) declaredSize = c.getLong(1)
            }
        }
        val safeName = if (FileTransferValidator.isValidFileName(displayName)) {
            displayName
        } else {
            displayName.replace('/', '_').replace('\\', '_').replace("\u0000", "").ifBlank { "media_item" }
        }
        val mime = resolver.getType(uri) ?: "image/jpeg"
        val (sha, computedSize) = resolver.openInputStream(uri)?.use { stream ->
            FileTransferValidator.computeSha256AndSize(stream)
        } ?: throw MacConnectError.ProtocolError(MacConnectErrorCode.NOT_FOUND, "Media unreadable", false)

        val totalBytes = if (declaredSize >= 0L) declaredSize else computedSize
        if (!FileTransferValidator.isWithinSizeLimit(totalBytes)) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INVALID_ENVELOPE,
                "Media exceeds 2 GB transfer limit",
                false,
            )
        }
        return MediaOpenHandle(
            mediaId = mediaId,
            fileName = safeName,
            mimeType = mime,
            sizeBytes = totalBytes,
            sha256Hex = sha,
            openInputStream = { resolver.openInputStream(uri) },
        )
    }

    private fun parseMediaContentUri(mediaId: String): Uri? {
        val parts = mediaId.split(":", limit = 2)
        if (parts.size != 2) return null
        val numericId = parts[1].toLongOrNull() ?: return null
        return when (parts[0]) {
            "image" -> ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, numericId)
            "video" -> ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, numericId)
            else -> null
        }
    }
}
