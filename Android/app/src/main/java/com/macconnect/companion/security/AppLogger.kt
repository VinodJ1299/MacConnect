package com.macconnect.companion.security

import android.util.Log
import java.util.Collections

enum class LogLevel {
    DEBUG,
    INFO,
    WARN,
    ERROR,
}

data class LogEntry(
    val timestampMs: Long,
    val level: LogLevel,
    val category: String,
    val message: String,
)

/**
 * Thread-safe structured logger with automatic token/challenge/secret redaction.
 * Mirrors MacConnect's macOS AppLogger contract.
 */
object AppLogger {
    private const val TAG_PREFIX = "MacConnect"
    private const val MAX_ENTRIES = 250

    private val entries: MutableList<LogEntry> = Collections.synchronizedList(mutableListOf())

    private val bearerRegex = Regex("(?i)(bearer\\s+)[A-Za-z0-9._-]+")
    private val keyValRegex =
        Regex("(?i)(token|refreshToken|accessToken|challenge|secret|signature|textUtf8)\\s*[:=]\\s*[^\\s,;]+")

    fun log(level: LogLevel, category: String, rawMessage: String, throwable: Throwable? = null) {
        val safeMessage = redactSensitive(rawMessage)
        val tag = "$TAG_PREFIX/$category"
        runCatching {
            when (level) {
                LogLevel.DEBUG -> Log.d(tag, safeMessage, throwable)
                LogLevel.INFO -> Log.i(tag, safeMessage, throwable)
                LogLevel.WARN -> Log.w(tag, safeMessage, throwable)
                LogLevel.ERROR -> Log.e(tag, safeMessage, throwable)
            }
        }

        synchronized(entries) {
            entries.add(
                LogEntry(
                    timestampMs = System.currentTimeMillis(),
                    level = level,
                    category = category,
                    message = safeMessage,
                ),
            )
            if (entries.size > MAX_ENTRIES) {
                entries.removeAt(0)
            }
        }
    }

    fun recentEntries(): List<LogEntry> = synchronized(entries) { entries.toList().reversed() }

    fun clear() {
        synchronized(entries) { entries.clear() }
    }

    fun redactSensitive(input: String): String {
        var result = bearerRegex.replace(input, "$1[REDACTED]")
        result = keyValRegex.replace(result, "$1=[REDACTED]")
        return result
    }
}
