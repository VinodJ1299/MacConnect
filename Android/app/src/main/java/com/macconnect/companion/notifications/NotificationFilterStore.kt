package com.macconnect.companion.notifications

import android.content.Context
import java.security.MessageDigest

/**
 * Persists user-controlled per-app notification filtering and sensitive masking settings.
 */
class NotificationFilterStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    fun loadPolicy(): NotificationFilterPolicy {
        val enabled = prefs.getBoolean(KEY_SYNC_ENABLED, true)
        val mode = FilterMode.fromWire(prefs.getString(KEY_MODE, FilterMode.ALLOW_ALL_EXCEPT.wireValue)!!)
        val packages = prefs.getStringSet(KEY_PACKAGES, emptySet())?.toSet() ?: emptySet()
        val maskSensitive = prefs.getBoolean(KEY_MASK_SENSITIVE, false)
        return NotificationFilterPolicy(
            syncEnabled = enabled,
            mode = mode,
            packages = packages,
            maskSensitiveContent = maskSensitive,
        )
    }

    @Synchronized
    fun savePolicy(policy: NotificationFilterPolicy) {
        prefs.edit()
            .putBoolean(KEY_SYNC_ENABLED, policy.syncEnabled)
            .putString(KEY_MODE, policy.mode.wireValue)
            .putStringSet(KEY_PACKAGES, policy.packages)
            .putBoolean(KEY_MASK_SENSITIVE, policy.maskSensitiveContent)
            .apply()
    }

    @Synchronized
    fun setSyncEnabled(enabled: Boolean): NotificationFilterPolicy {
        val updated = loadPolicy().copy(syncEnabled = enabled)
        savePolicy(updated)
        return updated
    }

    companion object {
        private const val PREFS_NAME = "macconnect_notification_filters"
        private const val KEY_SYNC_ENABLED = "sync_enabled"
        private const val KEY_MODE = "filter_mode"
        private const val KEY_PACKAGES = "filter_packages"
        private const val KEY_MASK_SENSITIVE = "mask_sensitive"
    }
}

/**
 * Bounded deduplicator preventing redundant forwarding of identical notification snapshots/updates
 * across Android rebinds or WebSocket reconnects.
 */
class NotificationDeduplicator(
    private val maxEntries: Int = 500,
) {
    private val seenHashes = linkedMapOf<String, String>()

    @Synchronized
    fun shouldEmit(model: NotificationPostedModel): Boolean {
        val signature = signatureFor(model)
        val existing = seenHashes[model.notificationKey]
        if (existing == signature) {
            return false
        }
        seenHashes[model.notificationKey] = signature
        if (seenHashes.size > maxEntries) {
            val firstKey = seenHashes.keys.firstOrNull()
            if (firstKey != null) {
                seenHashes.remove(firstKey)
            }
        }
        return true
    }

    @Synchronized
    fun markRemoved(notificationKey: String) {
        seenHashes.remove(notificationKey)
    }

    @Synchronized
    fun clear() {
        seenHashes.clear()
    }

    companion object {
        fun signatureFor(model: NotificationPostedModel): String {
            val raw = "${model.notificationKey}|${model.postTimeMs}|${model.title}|${model.body}|${model.isSensitiveRedacted}"
            val digest = MessageDigest.getInstance("SHA-256").digest(raw.toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}

/**
 * Pure extraction & Android 15+ sensitive redaction normalizer (unit-testable without Android framework mocks).
 */
object NotificationContentSanitizer {
    private val SYSTEM_REDACTED_MARKERS = listOf(
        "sensitive notification content hidden",
        "contents hidden",
    )

    fun sanitize(
        notificationKey: String,
        packageName: String,
        appName: String,
        category: String?,
        postTimeMs: Long,
        rawTitle: String,
        rawBody: String,
        isOngoing: Boolean,
        isClearable: Boolean,
        systemVisibilityPrivate: Boolean,
        isDeviceLocked: Boolean,
        userMaskSensitive: Boolean,
        actions: List<NotificationActionModel>,
    ): NotificationPostedModel {
        val systemRedactedBody = SYSTEM_REDACTED_MARKERS.any { marker ->
            rawBody.contains(marker, ignoreCase = true)
        }
        val lockedPrivate = systemVisibilityPrivate && isDeviceLocked
        val isRedacted = systemRedactedBody || lockedPrivate || userMaskSensitive

        val finalTitle = if (userMaskSensitive || lockedPrivate) {
            appName.ifBlank { packageName }
        } else {
            rawTitle
        }

        val finalBody = when {
            systemRedactedBody -> "Sensitive notification content hidden by Android."
            lockedPrivate || userMaskSensitive -> "Notification content hidden (privacy setting)."
            else -> rawBody
        }

        val exposedActions = if (isRedacted) emptyList() else actions

        return NotificationPostedModel(
            notificationKey = notificationKey,
            packageName = packageName,
            appName = appName,
            category = category,
            postTimeMs = postTimeMs,
            title = finalTitle,
            body = finalBody,
            isSensitiveRedacted = isRedacted,
            isOngoing = isOngoing,
            isClearable = isClearable,
            actions = exposedActions,
        )
    }
}
