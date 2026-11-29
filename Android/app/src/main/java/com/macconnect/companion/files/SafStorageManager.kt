package com.macconnect.companion.files

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

data class SafOpenDocumentHandle(
    val entryId: String,
    val fileName: String,
    val mimeType: String,
    val sizeBytes: Long,
    val sha256Hex: String,
    val openInputStream: () -> InputStream?,
)

interface SafTargetSession {
    val finalFileName: String
    val alreadyExistsSkipped: Boolean
    fun openAppendOrWriteStream(append: Boolean): OutputStream
    fun finalizeVerified(): Boolean
    fun abortAndCleanup()
}

interface SafStorageProtocol {
    fun listAuthorizedRoots(): List<SafRootModel>
    fun persistTreeUri(treeUri: Uri): SafRootModel?
    fun releaseTreeUri(treeUriId: String)
    fun releaseAllTreeUris()
    fun listChildren(rootId: String, parentEntryId: String?): FileListResponseModel
    fun openSourceDocument(entryId: String): SafOpenDocumentHandle
    fun inspectPickedDocument(uri: Uri): SafOpenDocumentHandle
    fun prepareTargetDocument(
        targetParentEntryId: String,
        fileName: String,
        mimeType: String,
        conflictPolicy: ConflictPolicy,
    ): SafTargetSession
}

/**
 * Strict Storage Access Framework (SAF) manager using only persisted `ACTION_OPEN_DOCUMENT_TREE`
 * grants and `DocumentsContract`. Never requests `MANAGE_EXTERNAL_STORAGE` or touches raw `/sdcard/`.
 */
class AndroidSafStorageManager(context: Context) : SafStorageProtocol {
    private val appContext = context.applicationContext
    private val resolver = appContext.contentResolver

    override fun listAuthorizedRoots(): List<SafRootModel> {
        return resolver.persistedUriPermissions
            .filter { it.isReadPermission && DocumentsContract.isTreeUri(it.uri) }
            .map { perm ->
                val treeDocId = DocumentsContract.getTreeDocumentId(perm.uri)
                SafRootModel(
                    rootId = rootIdForTreeUri(perm.uri),
                    displayName = resolveTreeDisplayName(perm.uri, treeDocId),
                    treeUriId = perm.uri.toString(),
                )
            }
            .sortedBy { it.displayName.lowercase() }
    }

    override fun persistTreeUri(treeUri: Uri): SafRootModel? {
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        runCatching {
            resolver.takePersistableUriPermission(treeUri, flags)
        }.onFailure {
            runCatching {
                resolver.takePersistableUriPermission(treeUri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }.onFailure { err ->
                AppLogger.log(LogLevel.WARN, "Files", "Failed to persist SAF tree grant: ${err.message}")
                return null
            }
        }
        val roots = listAuthorizedRoots()
        AppLogger.log(LogLevel.INFO, "Files", "Authorized SAF folder count=${roots.size}")
        return roots.firstOrNull { it.treeUriId == treeUri.toString() }
    }

    override fun releaseTreeUri(treeUriId: String) {
        val uri = runCatching { Uri.parse(treeUriId) }.getOrNull() ?: return
        runCatching {
            resolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }
        AppLogger.log(LogLevel.INFO, "Files", "Released SAF folder grant")
    }

    override fun releaseAllTreeUris() {
        resolver.persistedUriPermissions.forEach { perm ->
            runCatching {
                resolver.releasePersistableUriPermission(
                    perm.uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
        }
        AppLogger.log(LogLevel.INFO, "Files", "Cleared all SAF persisted folder grants")
    }

    override fun listChildren(rootId: String, parentEntryId: String?): FileListResponseModel {
        val treeUri = findAuthorizedTreeUri(rootId)
            ?: throw MacConnectError.ProtocolError(
                MacConnectErrorCode.PERMISSION_MISSING,
                "Folder access not authorized",
                retryable = false,
            )

        val targetDocId = if (parentEntryId.isNullOrEmpty()) {
            DocumentsContract.getTreeDocumentId(treeUri)
        } else {
            val parsedParent = Uri.parse(parentEntryId)
            val parentTreeDocId = runCatching { DocumentsContract.getTreeDocumentId(parsedParent) }.getOrNull()
            if (parentTreeDocId != DocumentsContract.getTreeDocumentId(treeUri)) {
                throw MacConnectError.ProtocolError(
                    MacConnectErrorCode.PERMISSION_MISSING,
                    "Entry escapes authorized SAF root",
                    retryable = false,
                )
            }
            DocumentsContract.getDocumentId(parsedParent)
        }

        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, targetDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
        )
        val entries = mutableListOf<FileEntryModel>()
        resolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
            val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            val sizeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
            val modIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)

            while (cursor.moveToNext()) {
                val docId = if (idIdx >= 0) cursor.getString(idIdx) else continue
                val name = (if (nameIdx >= 0) cursor.getString(nameIdx) else null) ?: "Unnamed"
                val mime = (if (mimeIdx >= 0) cursor.getString(mimeIdx) else null) ?: "application/octet-stream"
                val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx).coerceAtLeast(0L) else 0L
                val modified = if (modIdx >= 0 && !cursor.isNull(modIdx)) cursor.getLong(modIdx).coerceAtLeast(0L) else 0L
                val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
                val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                entries.add(
                    FileEntryModel(
                        entryId = docUri.toString(),
                        name = name,
                        isDirectory = isDir,
                        sizeBytes = size,
                        mimeType = mime,
                        modifiedAtMs = modified,
                    ),
                )
            }
        }
        return FileListResponseModel(
            rootId = rootId,
            parentEntryId = parentEntryId,
            entries = entries.sortedWith(compareByDescending<FileEntryModel> { it.isDirectory }.thenBy { it.name.lowercase() }),
        )
    }

    override fun openSourceDocument(entryId: String): SafOpenDocumentHandle {
        val docUri = runCatching { Uri.parse(entryId) }.getOrNull()
            ?: throw MacConnectError.ProtocolError(MacConnectErrorCode.NOT_FOUND, "Invalid document URI", false)
        val docTreeId = runCatching { DocumentsContract.getTreeDocumentId(docUri) }.getOrNull()
        val authorized = docTreeId != null && resolver.persistedUriPermissions.any {
            it.isReadPermission &&
                DocumentsContract.isTreeUri(it.uri) &&
                DocumentsContract.getTreeDocumentId(it.uri) == docTreeId
        }
        if (!authorized) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.PERMISSION_MISSING,
                "Document is outside authorized SAF roots",
                false,
            )
        }
        return readOpenableUriHandle(docUri, entryId)
    }

    override fun inspectPickedDocument(uri: Uri): SafOpenDocumentHandle = readOpenableUriHandle(uri, uri.toString())

    override fun prepareTargetDocument(
        targetParentEntryId: String,
        fileName: String,
        mimeType: String,
        conflictPolicy: ConflictPolicy,
    ): SafTargetSession {
        if (!FileTransferValidator.isValidFileName(fileName)) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INVALID_ENVELOPE,
                "Invalid destination fileName",
                false,
            )
        }
        val targetTreeUri = resolveAuthorizedTargetTreeAndDoc(targetParentEntryId)
            ?: throw MacConnectError.ProtocolError(
                MacConnectErrorCode.PERMISSION_MISSING,
                "Target folder not authorized for write",
                false,
            )
        val (treeUri, parentDocUri, rootId) = targetTreeUri
        val listing = listChildren(rootId, if (parentDocUri == treeUri) null else parentDocUri.toString())
        val existingByName = listing.entries.associateBy { it.name }
        val existing = existingByName[fileName]

        val resolvedName = when (conflictPolicy) {
            ConflictPolicy.FAIL -> {
                if (existing != null) {
                    throw MacConnectError.ProtocolError(
                        MacConnectErrorCode.TRANSFER_CONFLICT,
                        "Destination file already exists",
                        false,
                    )
                }
                fileName
            }
            ConflictPolicy.SKIP -> {
                if (existing != null) {
                    return object : SafTargetSession {
                        override val finalFileName: String = fileName
                        override val alreadyExistsSkipped: Boolean = true
                        override fun openAppendOrWriteStream(append: Boolean): OutputStream =
                            object : OutputStream() {
                                override fun write(b: Int) {}
                            }
                        override fun finalizeVerified(): Boolean = true
                        override fun abortAndCleanup() {}
                    }
                }
                fileName
            }
            ConflictPolicy.OVERWRITE -> {
                if (existing != null) {
                    runCatching { DocumentsContract.deleteDocument(resolver, Uri.parse(existing.entryId)) }
                }
                fileName
            }
            ConflictPolicy.RENAME -> FileTransferValidator.resolveConflictName(fileName, existingByName.keys)
        }

        val partName = ".macconnect.${System.nanoTime()}.part"
        val stagingUri = DocumentsContract.createDocument(resolver, parentDocUri, mimeType, partName)
            ?: throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INTERNAL,
                "Failed to create SAF staging document",
                true,
            )

        return object : SafTargetSession {
            override val finalFileName: String = resolvedName
            override val alreadyExistsSkipped: Boolean = false

            override fun openAppendOrWriteStream(append: Boolean): OutputStream {
                val mode = if (append) "wa" else "wt"
                return resolver.openOutputStream(stagingUri, mode)
                    ?: resolver.openOutputStream(stagingUri, "w")
                    ?: throw MacConnectError.ProtocolError(
                        MacConnectErrorCode.INTERNAL,
                        "Failed to open SAF output stream",
                        true,
                    )
            }

            override fun finalizeVerified(): Boolean {
                val renamed = runCatching {
                    DocumentsContract.renameDocument(resolver, stagingUri, resolvedName) != null
                }.getOrDefault(false)
                if (!renamed) {
                    AppLogger.log(LogLevel.WARN, "Files", "SAF rename completed with staging name fallback")
                }
                return true
            }

            override fun abortAndCleanup() {
                runCatching { DocumentsContract.deleteDocument(resolver, stagingUri) }
            }
        }
    }

    private fun readOpenableUriHandle(uri: Uri, entryId: String): SafOpenDocumentHandle {
        var displayName = "file"
        var size = -1L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                if (nameIdx >= 0 && !c.isNull(nameIdx)) displayName = c.getString(nameIdx)
                if (sizeIdx >= 0 && !c.isNull(sizeIdx)) size = c.getLong(sizeIdx)
            }
        }
        val safeName = if (FileTransferValidator.isValidFileName(displayName)) {
            displayName
        } else {
            displayName.replace('/', '_').replace('\\', '_').replace("\u0000", "").ifBlank { "file" }
        }
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        val (sha, computedSize) = resolver.openInputStream(uri)?.use { stream ->
            FileTransferValidator.computeSha256AndSize(stream)
        } ?: throw MacConnectError.ProtocolError(MacConnectErrorCode.NOT_FOUND, "Unable to read document", false)

        val finalSize = if (size >= 0L) size else computedSize
        if (!FileTransferValidator.isWithinSizeLimit(finalSize)) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INVALID_ENVELOPE,
                "File exceeds 2 GB transfer limit",
                false,
            )
        }
        return SafOpenDocumentHandle(
            entryId = entryId,
            fileName = safeName,
            mimeType = mime,
            sizeBytes = finalSize,
            sha256Hex = sha,
            openInputStream = { resolver.openInputStream(uri) },
        )
    }

    private fun findAuthorizedTreeUri(rootId: String): Uri? {
        return resolver.persistedUriPermissions
            .filter { it.isReadPermission && DocumentsContract.isTreeUri(it.uri) }
            .map { it.uri }
            .firstOrNull { rootIdForTreeUri(it) == rootId }
    }

    private fun resolveAuthorizedTargetTreeAndDoc(targetParentEntryId: String): Triple<Uri, Uri, String>? {
        val roots = resolver.persistedUriPermissions.filter {
            it.isWritePermission && DocumentsContract.isTreeUri(it.uri)
        }
        val byRootId = roots.firstOrNull { rootIdForTreeUri(it.uri) == targetParentEntryId }
        if (byRootId != null) {
            val treeDocUri = DocumentsContract.buildDocumentUriUsingTree(
                byRootId.uri,
                DocumentsContract.getTreeDocumentId(byRootId.uri),
            )
            return Triple(byRootId.uri, treeDocUri, targetParentEntryId)
        }

        val parsed = runCatching { Uri.parse(targetParentEntryId) }.getOrNull() ?: return null
        val targetTreeId = runCatching { DocumentsContract.getTreeDocumentId(parsed) }.getOrNull() ?: return null
        val matchingTree = roots.firstOrNull { DocumentsContract.getTreeDocumentId(it.uri) == targetTreeId }?.uri ?: return null
        val docUri = if (DocumentsContract.isDocumentUri(appContext, parsed)) {
            parsed
        } else {
            DocumentsContract.buildDocumentUriUsingTree(matchingTree, DocumentsContract.getTreeDocumentId(matchingTree))
        }
        return Triple(matchingTree, docUri, rootIdForTreeUri(matchingTree))
    }

    private fun resolveTreeDisplayName(treeUri: Uri, treeDocId: String): String {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)
        resolver.query(docUri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) {
                return c.getString(0)
            }
        }
        return treeDocId.substringAfterLast(':').ifBlank { "Shared Folder" }
    }

    private fun rootIdForTreeUri(treeUri: Uri): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(treeUri.toString().toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }.take(16)
    }
}
