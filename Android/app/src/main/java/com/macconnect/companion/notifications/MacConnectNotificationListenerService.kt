package com.macconnect.companion.notifications

import android.app.KeyguardManager
import android.app.Notification
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import androidx.core.app.RemoteInput
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import java.util.concurrent.ConcurrentHashMap

/**
 * Android `NotificationListenerService` forwarding permitted notifications over authenticated TLS 1.3 WebSocket.
 * Respects Android 15+ OTP redaction, never logs sensitive notification content, and exposes reply actions
 * only when genuine `RemoteInput` exists.
 */
class MacConnectNotificationListenerService :
    NotificationListenerService(),
    NotificationSyncBridge.ListenerDelegate {

    private lateinit var filterStore: NotificationFilterStore
    private val cachedActions = ConcurrentHashMap<String, List<Notification.Action>>()

    override fun onCreate() {
        super.onCreate()
        filterStore = NotificationFilterStore(applicationContext)
        NotificationSyncBridge.updatePolicy(filterStore.loadPolicy())
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        NotificationSyncBridge.registerListener(this)
        NotificationSyncBridge.updatePolicy(filterStore.loadPolicy())
        AppLogger.log(LogLevel.INFO, "Notifications", "NotificationListenerService connected")
        onActiveSnapshotRequested()
    }

    override fun onListenerDisconnected() {
        NotificationSyncBridge.unregisterListener(this)
        cachedActions.clear()
        AppLogger.log(LogLevel.INFO, "Notifications", "NotificationListenerService disconnected")
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val model = extractModel(sbn) ?: return
        NotificationSyncBridge.emitNotificationPosted(model)
    }

    override fun onNotificationRemoved(
        sbn: StatusBarNotification?,
        rankingMap: RankingMap?,
        reason: Int,
    ) {
        if (sbn == null) return
        cachedActions.remove(sbn.key)
        val mappedReason = mapRemovalReason(reason)
        NotificationSyncBridge.emitNotificationRemoved(
            notificationKey = sbn.key,
            packageName = sbn.packageName,
            reason = mappedReason,
        )
    }

    override fun onActiveSnapshotRequested() {
        val active = runCatching { activeNotifications }.getOrNull() ?: return
        for (sbn in active) {
            val model = extractModel(sbn) ?: continue
            NotificationSyncBridge.emitNotificationPosted(model)
        }
    }

    override fun onDismissRequested(notificationKey: String) {
        runCatching {
            cancelNotification(notificationKey)
        }.onFailure { err ->
            AppLogger.log(LogLevel.WARN, "Notifications", "cancelNotification failed", err)
        }
    }

    override fun onActionRequested(notificationKey: String, actionId: String, replyText: String?) {
        val actions = cachedActions[notificationKey] ?: return
        val index = actionId.removePrefix("act_").toIntOrNull() ?: return
        val targetAction = actions.getOrNull(index) ?: return
        val pendingIntent = targetAction.actionIntent ?: return

        runCatching {
            val remoteInputs = targetAction.remoteInputs
            if (!remoteInputs.isNullOrEmpty() && replyText != null) {
                val fillIn = Intent()
                val bundle = Bundle()
                for (ri in remoteInputs) {
                    bundle.putCharSequence(ri.resultKey, replyText)
                }
                RemoteInput.addResultsToIntent(
                    remoteInputs.map { androidRi ->
                        RemoteInput.Builder(androidRi.resultKey).build()
                    }.toTypedArray(),
                    fillIn,
                    bundle,
                )
                pendingIntent.send(applicationContext, 0, fillIn)
            } else {
                pendingIntent.send()
            }
            AppLogger.log(LogLevel.INFO, "Notifications", "Executed notification action id=$actionId")
        }.onFailure { err ->
            AppLogger.log(LogLevel.WARN, "Notifications", "Failed to execute notification action", err)
        }
    }

    private fun extractModel(sbn: StatusBarNotification): NotificationPostedModel? {
        val policy = NotificationSyncBridge.getPolicy()
        if (!policy.shouldForwardPackage(sbn.packageName, packageName)) {
            return null
        }

        val notification = sbn.notification ?: return null
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) {
            return null
        }

        val extras = notification.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val bigText = extras?.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
        val text = bigText ?: extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()

        val appName = resolveAppName(sbn.packageName)
        val keyguard = getSystemService(KEYGUARD_SERVICE) as? KeyguardManager
        val isLocked = keyguard?.isKeyguardLocked ?: false
        val isPrivate = notification.visibility == Notification.VISIBILITY_PRIVATE

        val rawActions = notification.actions?.toList().orEmpty()
        val actionModels = rawActions.take(6).mapIndexed { idx, action ->
            val remoteInput = action.remoteInputs?.firstOrNull()
            NotificationActionModel(
                actionId = "act_$idx",
                title = action.title?.toString()?.ifBlank { "Action" } ?: "Action",
                hasRemoteInput = remoteInput != null,
                remoteInputLabel = remoteInput?.label?.toString(),
            )
        }
        if (rawActions.isNotEmpty()) {
            cachedActions[sbn.key] = rawActions
        }

        return NotificationContentSanitizer.sanitize(
            notificationKey = sbn.key,
            packageName = sbn.packageName,
            appName = appName,
            category = notification.category,
            postTimeMs = sbn.postTime,
            rawTitle = title,
            rawBody = text,
            isOngoing = sbn.isOngoing,
            isClearable = sbn.isClearable,
            systemVisibilityPrivate = isPrivate,
            isDeviceLocked = isLocked,
            userMaskSensitive = policy.maskSensitiveContent,
            actions = actionModels,
        )
    }

    private fun resolveAppName(pkg: String): String {
        return runCatching {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getApplicationInfo(pkg, PackageManager.ApplicationInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getApplicationInfo(pkg, 0)
            }
            packageManager.getApplicationLabel(info).toString()
        }.getOrElse { pkg }
    }

    companion object {
        fun mapRemovalReason(reason: Int): NotificationRemovalReason = when (reason) {
            REASON_CANCEL, REASON_CANCEL_ALL -> NotificationRemovalReason.USER_DISMISSED
            REASON_APP_CANCEL, REASON_APP_CANCEL_ALL -> NotificationRemovalReason.APP_CANCELED
            else -> NotificationRemovalReason.OTHER
        }
    }
}
