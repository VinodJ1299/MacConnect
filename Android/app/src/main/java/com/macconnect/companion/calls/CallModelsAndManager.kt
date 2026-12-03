package com.macconnect.companion.calls

import android.Manifest
import android.app.role.RoleManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.telephony.PhoneStateListener
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

enum class CallState(val wireValue: String) {
    RINGING("ringing"),
    ACTIVE("active"),
    ENDED("ended"),
    MISSED("missed");

    companion object {
        fun fromWire(value: String): CallState? = entries.firstOrNull { it.wireValue == value }
    }
}

enum class CallCapabilityLevel(val wireValue: String) {
    LEVEL_1_NOTIFICATIONS("level1_notifications"),
    LEVEL_2_ROLE_GRANTED("level2_role_granted");
}

enum class CallActionType(val wireValue: String) {
    ANSWER("answer"),
    DECLINE("decline"),
    END("end");

    companion object {
        fun fromWire(value: String): CallActionType? = entries.firstOrNull { it.wireValue == value }
    }
}

/**
 * User-controlled privacy & notification filter policy for Phase 11 calls.
 */
data class CallFilterPolicy(
    val syncEnabled: Boolean = false,
    val showCallerName: Boolean = false,
    val showMaskedNumber: Boolean = true,
    val notifyMissedCalls: Boolean = true,
)

/**
 * Validated call event matching `shared/schemas/call-event.schema.json`.
 */
data class CallEventPayload(
    val callId: String,
    val state: CallState,
    val callerDisplayName: String? = null,
    val callerNumberMasked: String? = null,
    val durationSeconds: Int? = null,
    val capabilityLevel: CallCapabilityLevel = CallCapabilityLevel.LEVEL_1_NOTIFICATIONS,
    val supportedActions: List<CallActionType> = emptyList(),
    val audioForwardingSupported: Boolean = false,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", "call_event")
        put("callId", callId.take(128))
        put("state", state.wireValue)
        callerDisplayName?.takeIf { it.isNotBlank() }?.let { put("callerDisplayName", it.take(128)) }
        callerNumberMasked?.takeIf { it.isNotBlank() }?.let { put("callerNumberMasked", it.take(64)) }
        durationSeconds?.takeIf { it >= 0 }?.let { put("durationSeconds", it) }
        put("capabilityLevel", capabilityLevel.wireValue)
        put("supportedActions", JSONArray().apply { supportedActions.forEach { put(it.wireValue) } })
        put("audioForwardingSupported", false)
    }
}

interface CallTransportDelegate {
    fun sendCallEvent(payloadJson: JSONObject): Boolean
}

/**
 * Pure call-state mapper, privacy masker, and duplicate suppressor for unit-testable Phase 11 logic.
 */
object CallPrivacyAndStateMapper {
    fun mapTelephonyTransition(
        previousTelephonyState: Int,
        newTelephonyState: Int,
        currentCallId: String?,
        activeStartedAtMs: Long?,
        nowMs: Long,
        newCallIdProvider: () -> String = { UUID.randomUUID().toString() },
    ): TransitionResult? {
        return when (newTelephonyState) {
            TelephonyManager.CALL_STATE_RINGING -> {
                val id = currentCallId ?: newCallIdProvider()
                TransitionResult(
                    callId = id,
                    emittedState = CallState.RINGING,
                    nextCallId = id,
                    nextActiveStartMs = null,
                    durationSeconds = null,
                )
            }
            TelephonyManager.CALL_STATE_OFFHOOK -> {
                val id = currentCallId ?: newCallIdProvider()
                val startMs = activeStartedAtMs ?: nowMs
                TransitionResult(
                    callId = id,
                    emittedState = CallState.ACTIVE,
                    nextCallId = id,
                    nextActiveStartMs = startMs,
                    durationSeconds = null,
                )
            }
            TelephonyManager.CALL_STATE_IDLE -> {
                val id = currentCallId ?: return null
                when (previousTelephonyState) {
                    TelephonyManager.CALL_STATE_RINGING -> TransitionResult(
                        callId = id,
                        emittedState = CallState.MISSED,
                        nextCallId = null,
                        nextActiveStartMs = null,
                        durationSeconds = 0,
                    )
                    TelephonyManager.CALL_STATE_OFFHOOK -> {
                        val secs = activeStartedAtMs?.let { ((nowMs - it) / 1000L).toInt().coerceAtLeast(0) }
                        TransitionResult(
                            callId = id,
                            emittedState = CallState.ENDED,
                            nextCallId = null,
                            nextActiveStartMs = null,
                            durationSeconds = secs,
                        )
                    }
                    else -> null
                }
            }
            else -> null
        }
    }

    data class TransitionResult(
        val callId: String,
        val emittedState: CallState,
        val nextCallId: String?,
        val nextActiveStartMs: Long?,
        val durationSeconds: Int?,
    )

    /**
     * Applies user privacy policy and masks raw phone numbers so full numbers are never leaked
     * unless explicitly enabled, and private/restricted/unknown numbers remain hidden.
     */
    fun sanitizeCallerInfo(
        rawDisplayName: String?,
        rawNumber: String?,
        policy: CallFilterPolicy,
    ): Pair<String?, String?> {
        val cleanName = rawDisplayName?.trim()?.takeIf {
            it.isNotEmpty() && !it.equals("Private number", ignoreCase = true) && !it.equals("Unknown", ignoreCase = true)
        }
        val nameOut = if (policy.showCallerName) cleanName?.take(128) else null

        val digits = rawNumber?.filter { it.isDigit() || it == '+' }.orEmpty()
        val maskedOut = if (policy.showMaskedNumber && digits.length >= 4) {
            val tail = digits.takeLast(4)
            "***-***-$tail"
        } else {
            null
        }
        return nameOut to maskedOut
    }
}

class CallEventDeduplicator {
    private val lastEmitted = ConcurrentHashMap<String, CallState>()

    fun shouldEmit(callId: String, state: CallState): Boolean {
        val prev = lastEmitted.put(callId, state)
        if (state == CallState.ENDED || state == CallState.MISSED) {
            // Keep terminal state recorded; bounded cleanup if map grows large.
            if (lastEmitted.size > 200) {
                lastEmitted.clear()
            }
        }
        return prev != state
    }

    fun reset() {
        lastEmitted.clear()
    }
}

/**
 * Manages Android call-state observation using `TelephonyCallback` (API 31+) or `PhoneStateListener` (API 30)
 * only when `READ_PHONE_STATE` is granted and the user enables call notifications.
 */
class CallSyncController(private val appContext: Context) {
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val deduplicator = CallEventDeduplicator()
    private val executor = Executors.newSingleThreadExecutor()

    @Volatile
    private var policy: CallFilterPolicy = loadPolicy()

    @Volatile
    private var transport: CallTransportDelegate? = null

    @Volatile
    private var listenerRegistered: Boolean = false

    private var lastTelephonyState: Int = TelephonyManager.CALL_STATE_IDLE
    private var activeCallId: String? = null
    private var activeStartMs: Long? = null

    private var telephonyCallback: Any? = null
    @Suppress("DEPRECATION")
    private var legacyPhoneListener: PhoneStateListener? = null

    fun hasPhoneStatePermission(): Boolean =
        ContextCompat.checkSelfPermission(appContext, Manifest.permission.READ_PHONE_STATE) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * Checks whether MacConnect holds `ROLE_DIALER` or `ROLE_CALL_SCREENING` honestly.
     * A companion app normally returns `"none"` (`level1_notifications`).
     */
    fun detectCallControlRole(): String {
        val roleManager = appContext.getSystemService(RoleManager::class.java) ?: return "none"
        return when {
            roleManager.isRoleHeld(RoleManager.ROLE_DIALER) -> "dialer"
            roleManager.isRoleHeld(RoleManager.ROLE_CALL_SCREENING) -> "call_screening"
            else -> "none"
        }
    }

    fun getPolicy(): CallFilterPolicy = policy

    fun updatePolicy(updated: CallFilterPolicy) {
        policy = updated
        prefs.edit()
            .putBoolean(KEY_SYNC_ENABLED, updated.syncEnabled)
            .putBoolean(KEY_SHOW_NAME, updated.showCallerName)
            .putBoolean(KEY_SHOW_NUMBER, updated.showMaskedNumber)
            .putBoolean(KEY_MISSED, updated.notifyMissedCalls)
            .apply()
        refreshListenerRegistration()
    }

    fun registerTransport(delegate: CallTransportDelegate) {
        transport = delegate
        refreshListenerRegistration()
    }

    fun unregisterTransport(delegate: CallTransportDelegate) {
        if (transport === delegate) {
            transport = null
            unregisterTelephonyListener()
            deduplicator.reset()
        }
    }

    fun handleIncomingActionRequest(payload: JSONObject) {
        val actionStr = payload.optString("action", "")
        val callId = payload.optString("callId", "")
        val role = detectCallControlRole()
        if (role == "none") {
            AppLogger.log(
                LogLevel.WARN,
                "Calls",
                "Rejected call.action_request action=$actionStr id=${callId.take(8)} reason=role_not_held",
            )
            return
        }
        AppLogger.log(
            LogLevel.INFO,
            "Calls",
            "Received call.action_request action=$actionStr id=${callId.take(8)} role=$role",
        )
    }

    fun refreshListenerRegistration() {
        val shouldListen = transport != null && policy.syncEnabled && hasPhoneStatePermission()
        if (shouldListen && !listenerRegistered) {
            registerTelephonyListener()
        } else if (!shouldListen && listenerRegistered) {
            unregisterTelephonyListener()
        }
    }

    private fun registerTelephonyListener() {
        val tm = appContext.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val cb = Api31CallStateCallback { state -> onTelephonyStateChanged(state) }
                tm.registerTelephonyCallback(executor, cb)
                telephonyCallback = cb
            } else {
                @Suppress("DEPRECATION")
                val listener = object : PhoneStateListener() {
                    @Deprecated("Deprecated in Java")
                    override fun onCallStateChanged(state: Int, phoneNumber: String?) {
                        onTelephonyStateChanged(state)
                    }
                }
                @Suppress("DEPRECATION")
                tm.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
                legacyPhoneListener = listener
            }
            listenerRegistered = true
            AppLogger.log(LogLevel.INFO, "Calls", "Registered Android call-state listener (Level 1)")
        } catch (se: SecurityException) {
            listenerRegistered = false
            AppLogger.log(LogLevel.WARN, "Calls", "Call-state listener denied by OS security policy")
        }
    }

    private fun unregisterTelephonyListener() {
        if (!listenerRegistered) return
        val tm = appContext.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (telephonyCallback as? TelephonyCallback)?.let { tm.unregisterTelephonyCallback(it) }
            telephonyCallback = null
        } else {
            @Suppress("DEPRECATION")
            legacyPhoneListener?.let { tm.listen(it, PhoneStateListener.LISTEN_NONE) }
            legacyPhoneListener = null
        }
        listenerRegistered = false
        lastTelephonyState = TelephonyManager.CALL_STATE_IDLE
        activeCallId = null
        activeStartMs = null
    }

    @Synchronized
    internal fun onTelephonyStateChanged(newState: Int, nowMs: Long = System.currentTimeMillis()) {
        val activeTransport = transport ?: return
        if (!policy.syncEnabled) return
        val transition = CallPrivacyAndStateMapper.mapTelephonyTransition(
            previousTelephonyState = lastTelephonyState,
            newTelephonyState = newState,
            currentCallId = activeCallId,
            activeStartedAtMs = activeStartMs,
            nowMs = nowMs,
        )
        lastTelephonyState = newState
        if (transition == null) return

        activeCallId = transition.nextCallId
        activeStartMs = transition.nextActiveStartMs

        if (transition.emittedState == CallState.MISSED && !policy.notifyMissedCalls) {
            return
        }
        if (!deduplicator.shouldEmit(transition.callId, transition.emittedState)) {
            return
        }

        val role = detectCallControlRole()
        val capabilityLevel = if (role == "dialer") {
            CallCapabilityLevel.LEVEL_2_ROLE_GRANTED
        } else {
            CallCapabilityLevel.LEVEL_1_NOTIFICATIONS
        }
        val payload = CallEventPayload(
            callId = transition.callId,
            state = transition.emittedState,
            callerDisplayName = if (policy.showCallerName) "Incoming Call" else null,
            callerNumberMasked = null,
            durationSeconds = transition.durationSeconds,
            capabilityLevel = capabilityLevel,
            supportedActions = emptyList(),
            audioForwardingSupported = false,
        )
        val sent = activeTransport.sendCallEvent(payload.toJson())
        if (sent) {
            AppLogger.log(
                LogLevel.INFO,
                "Calls",
                "Sent call.event state=${transition.emittedState.wireValue} id=${transition.callId.take(8)} level=${capabilityLevel.wireValue}",
            )
        }
    }

    private fun loadPolicy(): CallFilterPolicy = CallFilterPolicy(
        syncEnabled = prefs.getBoolean(KEY_SYNC_ENABLED, false),
        showCallerName = prefs.getBoolean(KEY_SHOW_NAME, false),
        showMaskedNumber = prefs.getBoolean(KEY_SHOW_NUMBER, true),
        notifyMissedCalls = prefs.getBoolean(KEY_MISSED, true),
    )

    @RequiresApi(Build.VERSION_CODES.S)
    private class Api31CallStateCallback(
        private val onState: (Int) -> Unit,
    ) : TelephonyCallback(), TelephonyCallback.CallStateListener {
        override fun onCallStateChanged(state: Int) {
            onState(state)
        }
    }

    companion object {
        private const val PREFS_NAME = "macconnect_call_prefs"
        private const val KEY_SYNC_ENABLED = "call_sync_enabled"
        private const val KEY_SHOW_NAME = "call_show_name"
        private const val KEY_SHOW_NUMBER = "call_show_number"
        private const val KEY_MISSED = "call_notify_missed"
    }
}

object CallSyncBridge {
    @Volatile
    private var controller: CallSyncController? = null

    fun initialize(context: Context): CallSyncController {
        val existing = controller
        if (existing != null) return existing
        val created = CallSyncController(context.applicationContext)
        controller = created
        return created
    }

    fun getOrNull(): CallSyncController? = controller
}
