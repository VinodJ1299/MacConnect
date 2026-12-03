package com.macconnect.companion.device

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Resources
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import com.macconnect.companion.pairing.PairedMacTrust
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.TlsPinningFactory
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

enum class ChargeSource(val wireValue: String) {
    NONE("none"),
    AC("ac"),
    USB("usb"),
    WIRELESS("wireless"),
    UNKNOWN("unknown");

    companion object {
        fun fromBatteryPlugged(plugged: Int): ChargeSource = when (plugged) {
            0 -> NONE
            BatteryManager.BATTERY_PLUGGED_AC -> AC
            BatteryManager.BATTERY_PLUGGED_USB -> USB
            BatteryManager.BATTERY_PLUGGED_WIRELESS -> WIRELESS
            else -> UNKNOWN
        }
    }
}

enum class BatteryHealthStatus(val wireValue: String) {
    GOOD("good"),
    OVERHEAT("overheat"),
    DEAD("dead"),
    OVER_VOLTAGE("over_voltage"),
    COLD("cold"),
    UNKNOWN("unknown");

    companion object {
        fun fromBatteryHealth(health: Int): BatteryHealthStatus = when (health) {
            BatteryManager.BATTERY_HEALTH_GOOD -> GOOD
            BatteryManager.BATTERY_HEALTH_OVERHEAT -> OVERHEAT
            BatteryManager.BATTERY_HEALTH_DEAD -> DEAD
            BatteryManager.BATTERY_HEALTH_OVER_VOLTAGE -> OVER_VOLTAGE
            BatteryManager.BATTERY_HEALTH_COLD -> COLD
            else -> UNKNOWN
        }
    }
}

/**
 * Validated battery and radio telemetry matching `shared/schemas/battery.schema.json`.
 */
data class BatteryTelemetrySnapshot(
    val levelPercent: Int,
    val isCharging: Boolean,
    val chargeSource: ChargeSource,
    val batteryHealth: BatteryHealthStatus,
    val temperatureCelsius: Double? = null,
    val voltageMv: Int? = null,
    val powerSaveMode: Boolean,
    val wifiConnected: Boolean,
    val wifiRssiDbm: Int? = null,
    val wifiLinkSpeedMbps: Int? = null,
    val sampledAtMs: Long,
) {
    fun validatedOrNull(): BatteryTelemetrySnapshot? {
        if (levelPercent !in 0..100) return null
        if (sampledAtMs < MIN_VALID_TIMESTAMP_MS) return null
        val safeTemp = temperatureCelsius?.takeIf { it.isFinite() && it in -40.0..100.0 }
        val safeVoltage = voltageMv?.takeIf { it in 0..20_000 }
        val safeRssi = wifiRssiDbm?.takeIf { it in -127..0 }
        val safeSpeed = wifiLinkSpeedMbps?.takeIf { it in 0..20_000 }
        return copy(
            temperatureCelsius = safeTemp,
            voltageMv = safeVoltage,
            wifiRssiDbm = safeRssi,
            wifiLinkSpeedMbps = safeSpeed,
        )
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("levelPercent", levelPercent.coerceIn(0, 100))
        put("isCharging", isCharging)
        put("chargeSource", chargeSource.wireValue)
        put("batteryHealth", batteryHealth.wireValue)
        temperatureCelsius?.takeIf { it.isFinite() && it in -40.0..100.0 }?.let {
            put("temperatureCelsius", it)
        }
        voltageMv?.takeIf { it in 0..20_000 }?.let { put("voltageMv", it) }
        put("powerSaveMode", powerSaveMode)
        put("wifiConnected", wifiConnected)
        wifiRssiDbm?.takeIf { it in -127..0 }?.let { put("wifiRssiDbm", it) }
        wifiLinkSpeedMbps?.takeIf { it in 0..20_000 }?.let { put("wifiLinkSpeedMbps", it) }
        put("sampledAtMs", sampledAtMs.coerceAtLeast(MIN_VALID_TIMESTAMP_MS))
    }

    companion object {
        const val MIN_VALID_TIMESTAMP_MS = 1_700_000_000_000L
    }
}

/**
 * Extended static device system details (build number, security patch, screen metrics)
 * pushed once per authenticated session over `/v1/device/system-profile`.
 */
data class DeviceSystemDetails(
    val buildNumber: String,
    val securityPatchLevel: String,
    val screenWidthPx: Int,
    val screenHeightPx: Int,
    val screenDensityDpi: Int,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("buildNumber", buildNumber.ifBlank { "Unknown" }.take(128))
        put("securityPatchLevel", securityPatchLevel.ifBlank { "Unknown" }.take(64))
        put("screenWidthPx", screenWidthPx.coerceAtLeast(0))
        put("screenHeightPx", screenHeightPx.coerceAtLeast(0))
        put("screenDensityDpi", screenDensityDpi.coerceAtLeast(0))
    }
}

interface TelemetryTransport {
    fun sendBatteryTelemetry(telemetryJson: JSONObject): Boolean
}

/**
 * Collects battery, power, Wi-Fi, and device display/build telemetry using standard,
 * non-intrusive Android APIs without requesting any sensitive runtime permissions.
 */
object DeviceTelemetryCollector {

    fun collectBattery(context: Context, nowMs: Long = System.currentTimeMillis()): BatteryTelemetrySnapshot {
        val batteryIntent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = batteryIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = batteryIntent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val status = batteryIntent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val plugged = batteryIntent?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        val health = batteryIntent?.getIntExtra(BatteryManager.EXTRA_HEALTH, BatteryManager.BATTERY_HEALTH_UNKNOWN)
            ?: BatteryManager.BATTERY_HEALTH_UNKNOWN
        val tempTenths = batteryIntent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE) ?: Int.MIN_VALUE
        val voltage = batteryIntent?.getIntExtra(BatteryManager.EXTRA_VOLTAGE, -1) ?: -1

        val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val powerSave = powerManager?.isPowerSaveMode ?: false

        val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val activeNetwork = connectivity?.activeNetwork
        val capabilities = activeNetwork?.let { connectivity.getNetworkCapabilities(it) }
        val wifiConnected = capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        val rawSignal = capabilities?.signalStrength ?: Int.MIN_VALUE
        val rssi = rawSignal.takeIf { wifiConnected && it in -127..0 }

        return fromRawValues(
            rawLevel = level,
            rawScale = scale,
            batteryStatus = status,
            plugged = plugged,
            health = health,
            tempTenthsCelsius = tempTenths.takeIf { it != Int.MIN_VALUE },
            voltageMv = voltage.takeIf { it in 0..20_000 },
            powerSaveMode = powerSave,
            wifiConnected = wifiConnected,
            wifiRssiDbm = rssi,
            wifiLinkSpeedMbps = null,
            sampledAtMs = nowMs,
        )
    }

    fun fromRawValues(
        rawLevel: Int,
        rawScale: Int,
        batteryStatus: Int,
        plugged: Int,
        health: Int,
        tempTenthsCelsius: Int?,
        voltageMv: Int?,
        powerSaveMode: Boolean,
        wifiConnected: Boolean,
        wifiRssiDbm: Int?,
        wifiLinkSpeedMbps: Int?,
        sampledAtMs: Long,
    ): BatteryTelemetrySnapshot {
        val levelPercent = if (rawLevel >= 0 && rawScale > 0) {
            ((rawLevel * 100.0) / rawScale).toInt().coerceIn(0, 100)
        } else {
            0
        }
        val isCharging = batteryStatus == BatteryManager.BATTERY_STATUS_CHARGING ||
            batteryStatus == BatteryManager.BATTERY_STATUS_FULL ||
            plugged != 0
        val tempC = tempTenthsCelsius?.let { it / 10.0 }?.takeIf { it in -40.0..100.0 }
        return BatteryTelemetrySnapshot(
            levelPercent = levelPercent,
            isCharging = isCharging,
            chargeSource = if (isCharging || plugged != 0) ChargeSource.fromBatteryPlugged(plugged) else ChargeSource.NONE,
            batteryHealth = BatteryHealthStatus.fromBatteryHealth(health),
            temperatureCelsius = tempC,
            voltageMv = voltageMv?.takeIf { it in 0..20_000 },
            powerSaveMode = powerSaveMode,
            wifiConnected = wifiConnected,
            wifiRssiDbm = wifiRssiDbm?.takeIf { it in -127..0 },
            wifiLinkSpeedMbps = wifiLinkSpeedMbps?.takeIf { it in 0..20_000 },
            sampledAtMs = sampledAtMs.coerceAtLeast(BatteryTelemetrySnapshot.MIN_VALID_TIMESTAMP_MS),
        )
    }

    fun collectSystemDetails(context: Context): DeviceSystemDetails {
        val metrics = context.resources?.displayMetrics ?: Resources.getSystem().displayMetrics
        return DeviceSystemDetails(
            buildNumber = Build.DISPLAY.orEmpty().ifBlank { Build.ID.orEmpty().ifBlank { "Unknown" } },
            securityPatchLevel = Build.VERSION.SECURITY_PATCH.orEmpty().ifBlank { "Unknown" },
            screenWidthPx = metrics.widthPixels,
            screenHeightPx = metrics.heightPixels,
            screenDensityDpi = metrics.densityDpi,
        )
    }
}

/**
 * Manages battery-efficient telemetry synchronization:
 * - Polls at a 30s cadence only while an authenticated WebSocket session is active.
 * - Stops immediately on disconnect or revocation.
 * - Pushes static build/screen details once per authenticated session.
 */
class DeviceTelemetryController(
    private val appContext: Context,
    private val intervalSeconds: Long = 30L,
) {
    private val scheduler: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "MacConnect-Telemetry").apply { isDaemon = true }
    }
    private var periodicFuture: ScheduledFuture<*>? = null
    private val running = AtomicBoolean(false)

    @Volatile
    private var transport: TelemetryTransport? = null

    fun startSession(trust: PairedMacTrust, deviceId: String, wsTransport: TelemetryTransport) {
        stopSession()
        transport = wsTransport
        running.set(true)

        // Push static system profile once off the main thread.
        scheduler.execute {
            if (!running.get()) return@execute
            pushSystemProfile(trust, deviceId)
        }

        // Send initial battery sample immediately, then every 30s while connected.
        periodicFuture = scheduler.scheduleAtFixedRate(
            {
                if (!running.get()) return@scheduleAtFixedRate
                sendTelemetrySample()
            },
            0L,
            intervalSeconds,
            TimeUnit.SECONDS,
        )
    }

    fun stopSession() {
        running.set(false)
        periodicFuture?.cancel(false)
        periodicFuture = null
        transport = null
    }

    internal fun sendTelemetrySample(): Boolean {
        val activeTransport = transport ?: return false
        return try {
            val snapshot = DeviceTelemetryCollector.collectBattery(appContext)
            val sent = activeTransport.sendBatteryTelemetry(snapshot.toJson())
            if (sent) {
                AppLogger.log(
                    LogLevel.DEBUG,
                    "Telemetry",
                    "Sent telemetry.battery level=${snapshot.levelPercent}% charging=${snapshot.isCharging}",
                )
            }
            sent
        } catch (t: Throwable) {
            AppLogger.log(LogLevel.WARN, "Telemetry", "Failed to collect/send battery telemetry: ${t.message}")
            false
        }
    }

    private fun pushSystemProfile(trust: PairedMacTrust, deviceId: String) {
        try {
            val details = DeviceTelemetryCollector.collectSystemDetails(appContext)
            val client = TlsPinningFactory.createPinnedClient(
                expectedSpkiSha256Hex = trust.macCertFingerprint,
                callTimeoutSeconds = 10,
            )
            val url = "https://${trust.macHost}:${trust.macPort}/v1/device/system-profile"
            val body = details.toJson().toString().toRequestBody("application/json; charset=utf-8".toMediaType())
            val req = Request.Builder()
                .url(url)
                .header("Authorization", "Bearer ${trust.accessToken}")
                .header("X-MacConnect-Device-Id", deviceId)
                .post(body)
                .build()
            client.newCall(req).execute().use { resp ->
                if (resp.isSuccessful) {
                    AppLogger.log(LogLevel.INFO, "Telemetry", "Synced device system profile")
                } else {
                    AppLogger.log(LogLevel.WARN, "Telemetry", "System profile sync returned HTTP ${resp.code}")
                }
            }
        } catch (t: Throwable) {
            AppLogger.log(LogLevel.WARN, "Telemetry", "System profile sync failed: ${t.message}")
        }
    }
}

object DeviceTelemetryBridge {
    @Volatile
    private var controller: DeviceTelemetryController? = null

    fun initialize(context: Context): DeviceTelemetryController {
        val existing = controller
        if (existing != null) return existing
        val created = DeviceTelemetryController(context.applicationContext)
        controller = created
        return created
    }

    fun getOrNull(): DeviceTelemetryController? = controller
}
