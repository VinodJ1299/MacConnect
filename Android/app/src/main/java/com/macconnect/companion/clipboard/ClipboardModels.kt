package com.macconnect.companion.clipboard

import org.json.JSONObject
import java.security.MessageDigest

enum class ClipboardOriginTrigger(val wireValue: String) {
    MANUAL_BUTTON("manual_button"),
    QUICK_TILE("quick_tile"),
    PASTEBOARD_OBSERVER("pasteboard_observer"),
    ;

    companion object {
        fun fromWire(value: String): ClipboardOriginTrigger =
            entries.firstOrNull { it.wireValue == value } ?: MANUAL_BUTTON
    }
}

enum class ClipboardSkippedReason(val wireValue: String) {
    DISABLED("disabled"),
    DUPLICATE("duplicate"),
    CONCEALED_EXCLUDED("concealed_excluded"),
    OVERSIZED("oversized"),
    ;

    companion object {
        fun fromWire(value: String?): ClipboardSkippedReason? =
            entries.firstOrNull { it.wireValue == value }
    }
}

data class ClipboardPushPayload(
    val textUtf8: String,
    val contentSha256: String,
    val sourcePlatform: String,
    val originTrigger: ClipboardOriginTrigger,
    val kind: String = KIND,
    val contentType: String = CONTENT_TYPE_PLAIN,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("contentType", contentType)
        put("textUtf8", textUtf8)
        put("contentSha256", contentSha256)
        put("sourcePlatform", sourcePlatform)
        put("originTrigger", originTrigger.wireValue)
    }

    companion object {
        const val KIND = "clipboard_push"
        const val CONTENT_TYPE_PLAIN = "text/plain"
        const val MAX_TEXT_LENGTH = 65_536

        fun create(
            textUtf8: String,
            sourcePlatform: String = "android",
            originTrigger: ClipboardOriginTrigger = ClipboardOriginTrigger.MANUAL_BUTTON,
        ): ClipboardPushPayload = ClipboardPushPayload(
            textUtf8 = textUtf8,
            contentSha256 = sha256Hex(textUtf8),
            sourcePlatform = sourcePlatform,
            originTrigger = originTrigger,
        )

        fun fromJson(json: JSONObject): ClipboardPushPayload? {
            if (json.optString("kind") != KIND) return null
            if (json.optString("contentType") != CONTENT_TYPE_PLAIN) return null
            val text = json.optString("textUtf8", "")
            val sha = json.optString("contentSha256", "").lowercase()
            val platform = json.optString("sourcePlatform", "")
            if (platform != "macos" && platform != "android") return null
            if (!SHA256_REGEX.matches(sha)) return null
            return ClipboardPushPayload(
                textUtf8 = text,
                contentSha256 = sha,
                sourcePlatform = platform,
                originTrigger = ClipboardOriginTrigger.fromWire(json.optString("originTrigger", "manual_button")),
            )
        }

        fun sha256Hex(text: String): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
            return digest.joinToString(separator = "") { "%02x".format(it) }
        }

        private val SHA256_REGEX = Regex("^[a-f0-9]{64}$")
    }
}

data class ClipboardAckPayload(
    val applied: Boolean,
    val contentSha256: String,
    val skippedReason: ClipboardSkippedReason? = null,
    val kind: String = KIND,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind)
        put("applied", applied)
        put("contentSha256", contentSha256)
        if (skippedReason != null) {
            put("skippedReason", skippedReason.wireValue)
        }
    }

    companion object {
        const val KIND = "clipboard_ack"

        fun fromJson(json: JSONObject): ClipboardAckPayload? {
            if (json.optString("kind") != KIND) return null
            val sha = json.optString("contentSha256", "").lowercase()
            if (sha.length != 64) return null
            val skippedRaw = if (json.isNull("skippedReason")) "" else json.optString("skippedReason", "")
            return ClipboardAckPayload(
                applied = json.optBoolean("applied", false),
                contentSha256 = sha,
                skippedReason = skippedRaw
                    .takeIf { it.isNotEmpty() }
                    ?.let { ClipboardSkippedReason.fromWire(it) },
            )
        }
    }
}
