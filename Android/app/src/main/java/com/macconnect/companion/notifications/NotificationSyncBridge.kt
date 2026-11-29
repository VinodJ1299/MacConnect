package com.macconnect.companion.notifications

import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import org.json.JSONObject
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Coordinates authenticated notification forwarding and Mac-originated dismissal/action/filter commands.
 * Strictly drops outbound events whenever the TLS WebSocket session is not authenticated.
 */
object NotificationSyncBridge {
    interface TransportDelegate {
        fun isAuthenticated(): Boolean
        fun sendAuthenticatedJson(envelopeJson: JSONObject): Boolean
    }

    interface ListenerDelegate {
        fun onActiveSnapshotRequested()
        fun onDismissRequested(notificationKey: String)
        fun onActionRequested(notificationKey: String, actionId: String, replyText: String?)
    }

    private val deduplicator = NotificationDeduplicator()
    private val macDismissedKeys = CopyOnWriteArraySet<String>()

    @Volatile
    private var transportDelegate: TransportDelegate? = null

    @Volatile
    private var listenerDelegate: ListenerDelegate? = null

    @Volatile
    private var deviceId: String = ""

    @Volatile
    private var currentPolicy: NotificationFilterPolicy = NotificationFilterPolicy()

    @Volatile
    var listenerConnected: Boolean = false
        private set

    var onPolicyUpdatedFromMac: ((NotificationFilterPolicy) -> Unit)? = null
    var onNotificationCountChanged: ((Int) -> Unit)? = null

    @Volatile
    private var forwardedCount: Int = 0

    fun registerTransport(deviceIdHex: String, delegate: TransportDelegate) {
        deviceId = deviceIdHex
        transportDelegate = delegate
    }

    fun unregisterTransport(delegate: TransportDelegate) {
        if (transportDelegate === delegate) {
            transportDelegate = null
        }
    }

    fun registerListener(delegate: ListenerDelegate) {
        listenerDelegate = delegate
        listenerConnected = true
    }

    fun unregisterListener(delegate: ListenerDelegate) {
        if (listenerDelegate === delegate) {
            listenerDelegate = null
            listenerConnected = false
        }
    }

    fun updatePolicy(policy: NotificationFilterPolicy) {
        currentPolicy = policy
        if (!policy.syncEnabled) {
            deduplicator.clear()
        }
    }

    fun getPolicy(): NotificationFilterPolicy = currentPolicy

    fun notifyAuthenticatedSessionReady() {
        val delegate = listenerDelegate ?: return
        if (currentPolicy.syncEnabled) {
            delegate.onActiveSnapshotRequested()
        }
    }

    fun emitNotificationPosted(model: NotificationPostedModel): Boolean {
        val transport = transportDelegate
        if (transport == null || !transport.isAuthenticated() || deviceId.length != 64) {
            return false
        }
        if (!currentPolicy.shouldForwardPackage(model.packageName)) {
            return false
        }
        if (!deduplicator.shouldEmit(model)) {
            return false
        }
        val sent = transport.sendAuthenticatedJson(model.toEnvelopeJson(deviceId))
        if (sent) {
            forwardedCount += 1
            onNotificationCountChanged?.invoke(forwardedCount)
            AppLogger.log(
                LogLevel.INFO,
                "Notifications",
                "Forwarded notification pkg=${model.packageName} redacted=${model.isSensitiveRedacted}",
            )
        }
        return sent
    }

    fun emitNotificationRemoved(
        notificationKey: String,
        packageName: String,
        reason: NotificationRemovalReason,
    ): Boolean {
        deduplicator.markRemoved(notificationKey)
        val resolvedReason = if (macDismissedKeys.remove(notificationKey)) {
            NotificationRemovalReason.MAC_DISMISSED
        } else {
            reason
        }

        val transport = transportDelegate
        if (transport == null || !transport.isAuthenticated() || deviceId.length != 64) {
            return false
        }
        if (!currentPolicy.syncEnabled) {
            return false
        }
        val model = NotificationRemovedModel(
            notificationKey = notificationKey,
            packageName = packageName,
            reason = resolvedReason,
        )
        return transport.sendAuthenticatedJson(model.toEnvelopeJson(deviceId))
    }

    fun handleIncomingCommand(type: String, payload: JSONObject) {
        when (type) {
            "notification.dismiss_request" -> {
                val key = payload.optString("notificationKey", "")
                if (key.isNotBlank()) {
                    macDismissedKeys.add(key)
                    listenerDelegate?.onDismissRequested(key)
                }
            }

            "notification.action_request" -> {
                val key = payload.optString("notificationKey", "")
                val actionId = payload.optString("actionId", "")
                val replyText = if (payload.has("replyText") && !payload.isNull("replyText")) {
                    payload.optString("replyText")
                } else {
                    null
                }
                if (key.isNotBlank() && actionId.isNotBlank()) {
                    listenerDelegate?.onActionRequested(key, actionId, replyText)
                }
            }

            "notification.filter_policy" -> {
                val mode = FilterMode.fromWire(payload.optString("mode", "allow_all_except"))
                val arr = payload.optJSONArray("packages")
                val pkgs = buildSet {
                    if (arr != null) {
                        for (i in 0 until arr.length()) {
                            val pkg = arr.optString(i, "")
                            if (pkg.isNotBlank()) add(pkg)
                        }
                    }
                }
                val mask = payload.optBoolean("maskSensitiveContent", false)
                val updated = currentPolicy.copy(
                    mode = mode,
                    packages = pkgs,
                    maskSensitiveContent = mask,
                )
                updatePolicy(updated)
                onPolicyUpdatedFromMac?.invoke(updated)
                AppLogger.log(LogLevel.INFO, "Notifications", "Updated filter policy mode=${mode.wireValue} count=${pkgs.size}")
            }
        }
    }

    fun resetForTests() {
        deduplicator.clear()
        macDismissedKeys.clear()
        transportDelegate = null
        listenerDelegate = null
        listenerConnected = false
        deviceId = ""
        forwardedCount = 0
        currentPolicy = NotificationFilterPolicy()
        onPolicyUpdatedFromMac = null
        onNotificationCountChanged = null
    }
}
