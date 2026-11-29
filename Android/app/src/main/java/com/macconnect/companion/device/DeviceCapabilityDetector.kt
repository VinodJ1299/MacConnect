package com.macconnect.companion.device

import android.content.Context
import android.os.Build
import android.os.PowerManager

data class DeviceProfileSnapshot(
    val manufacturer: String,
    val model: String,
    val marketName: String,
    val androidRelease: String,
    val apiLevel: Int,
    val isBatteryOptimizationIgnored: Boolean,
    val requiresPostNotificationsRuntime: Boolean,
    val supportsPartialMediaAccess: Boolean,
    val appliesAndroid15OtpRedaction: Boolean,
)

/**
 * Inspects actual runtime OS/API levels and power policies without hardcoding OS assumptions.
 */
object DeviceCapabilityDetector {
    fun snapshot(context: Context): DeviceProfileSnapshot {
        val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val batteryIgnored = powerManager?.isIgnoringBatteryOptimizations(context.packageName) ?: false
        return fromRuntimeValues(
            manufacturer = Build.MANUFACTURER.orEmpty().ifBlank { "Unknown" },
            model = Build.MODEL.orEmpty().ifBlank { "Unknown" },
            androidRelease = Build.VERSION.RELEASE.orEmpty().ifBlank { "Unknown" },
            apiLevel = Build.VERSION.SDK_INT,
            isBatteryOptimizationIgnored = batteryIgnored,
        )
    }

    fun fromRuntimeValues(
        manufacturer: String,
        model: String,
        androidRelease: String,
        apiLevel: Int,
        isBatteryOptimizationIgnored: Boolean,
    ): DeviceProfileSnapshot {
        val marketName = if (manufacturer.equals("OnePlus", ignoreCase = true) && model.contains("2613")) {
            "OnePlus Nord CE 4"
        } else {
            "$manufacturer $model".trim()
        }
        return DeviceProfileSnapshot(
            manufacturer = manufacturer,
            model = model,
            marketName = marketName,
            androidRelease = androidRelease,
            apiLevel = apiLevel,
            isBatteryOptimizationIgnored = isBatteryOptimizationIgnored,
            requiresPostNotificationsRuntime = apiLevel >= 33,
            supportsPartialMediaAccess = apiLevel >= 34,
            appliesAndroid15OtpRedaction = apiLevel >= 35,
        )
    }
}
