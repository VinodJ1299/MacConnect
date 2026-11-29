package com.macconnect.companion.notifications

import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

data class NotificationActionModel(
    val actionId: String,
    val title: String,
    val hasRemoteInput: Boolean,
    val remoteInputLabel: String? = null,
)

data class NotificationPostedModel(
    val notificationKey: String,
    val packageName: String,
    val appName: String,
    val category: String?,
    val postTimeMs: Long,
    val title: String,
    val body: String,
    val isSensitiveRedacted: Boolean,
    val isOngoing: Boolean,
    val isClearable: Boolean,
    val actions: List<NotificationActionModel>,
) {
    fun toPayloadJson(): JSONObject = JSONObject().apply {
        put("kind", "notification_posted")
        put("notificationKey", notificationKey.take(256))
        put("packageName", packageName)
        put("appName", appName.ifBlank { packageName }.take(128))
        if (!category.isNullOrBlank()) {
            put("category", category.take(64))
        }
        put("postTimeMs", postTimeMs.coerceAtLeast(1_700_000_000_000L))
        put("title", title.take(512))
        put("body", body.take(4096))
        put("isSensitiveRedacted", isSensitiveRedacted)
        put("isOngoing", isOngoing)
        put("isClearable", isClearable)
        put(
            "actions",
            JSONArray().apply {
                actions.take(6).forEach { act ->
                    put(
                        JSONObject().apply {
                            put("actionId", act.actionId.take(128))
                            put("title", act.title.take(64))
                            put("hasRemoteInput", act.hasRemoteInput)
                            if (!act.remoteInputLabel.isNullOrBlank()) {
                                put("remoteInputLabel", act.remoteInputLabel.take(64))
                            }
                        },
                    )
                }
            },
        )
    }

    fun toEnvelopeJson(deviceId: String): JSONObject = JSONObject().apply {
        put("id", UUID.randomUUID().toString())
        put("type", MessageType.NOTIFICATION_POSTED.wireValue)
        put("timestamp", System.currentTimeMillis())
        put("deviceId", deviceId)
        put("version", ProtocolEnvelope.SUPPORTED_VERSION)
        put("payload", toPayloadJson())
    }
}

enum class NotificationRemovalReason(val wireValue: String) {
    USER_DISMISSED("user_dismissed"),
    APP_CANCELED("app_canceled"),
    MAC_DISMISSED("mac_dismissed"),
    OTHER("other"),
}

data class NotificationRemovedModel(
    val notificationKey: String,
    val packageName: String,
    val reason: NotificationRemovalReason,
) {
    fun toPayloadJson(): JSONObject = JSONObject().apply {
        put("kind", "notification_removed")
        put("notificationKey", notificationKey.take(256))
        put("packageName", packageName)
        put("reason", reason.wireValue)
    }

    fun toEnvelopeJson(deviceId: String): JSONObject = JSONObject().apply {
        put("id", UUID.randomUUID().toString())
        put("type", MessageType.NOTIFICATION_REMOVED.wireValue)
        put("timestamp", System.currentTimeMillis())
        put("deviceId", deviceId)
        put("version", ProtocolEnvelope.SUPPORTED_VERSION)
        put("payload", toPayloadJson())
    }
}

enum class FilterMode(val wireValue: String) {
    ALLOW_ALL_EXCEPT("allow_all_except"),
    ALLOW_ONLY("allow_only");

    companion object {
        fun fromWire(value: String): FilterMode =
            entries.firstOrNull { it.wireValue == value } ?: ALLOW_ALL_EXCEPT
    }
}

data class NotificationFilterPolicy(
    val syncEnabled: Boolean = true,
    val mode: FilterMode = FilterMode.ALLOW_ALL_EXCEPT,
    val packages: Set<String> = emptySet(),
    val maskSensitiveContent: Boolean = false,
) {
    fun shouldForwardPackage(packageName: String, selfPackage: String = "com.macconnect.companion"): Boolean {
        if (!syncEnabled) return false
        if (packageName == selfPackage) return false
        if (!PACKAGE_REGEX.matches(packageName)) return false
        return when (mode) {
            FilterMode.ALLOW_ALL_EXCEPT -> packageName !in packages
            FilterMode.ALLOW_ONLY -> packageName in packages
        }
    }

    companion object {
        private val PACKAGE_REGEX = Regex("^[A-Za-z0-9_]+(\\.[A-Za-z0-9_]+)+$")
    }
}
