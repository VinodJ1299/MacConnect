package com.macconnect.companion

import android.os.BatteryManager
import com.macconnect.companion.device.BatteryHealthStatus
import com.macconnect.companion.device.BatteryTelemetrySnapshot
import com.macconnect.companion.device.ChargeSource
import com.macconnect.companion.device.DeviceCapabilityDetector
import com.macconnect.companion.device.DeviceSystemDetails
import com.macconnect.companion.device.DeviceTelemetryCollector
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class Phase10DeviceTelemetryTest {

    @Test
    fun batteryTelemetryComputesPercentageSourceHealthAndSchemaJson() {
        val snapshot = DeviceTelemetryCollector.fromRawValues(
            rawLevel = 84,
            rawScale = 100,
            batteryStatus = BatteryManager.BATTERY_STATUS_CHARGING,
            plugged = BatteryManager.BATTERY_PLUGGED_AC,
            health = BatteryManager.BATTERY_HEALTH_GOOD,
            tempTenthsCelsius = 325,
            voltageMv = 4150,
            powerSaveMode = false,
            wifiConnected = true,
            wifiRssiDbm = -54,
            wifiLinkSpeedMbps = 433,
            sampledAtMs = 1_750_000_000_000L,
        )

        assertEquals(84, snapshot.levelPercent)
        assertTrue(snapshot.isCharging)
        assertEquals(ChargeSource.AC, snapshot.chargeSource)
        assertEquals(BatteryHealthStatus.GOOD, snapshot.batteryHealth)
        assertEquals(32.5, snapshot.temperatureCelsius!!, 0.01)
        assertEquals(4150, snapshot.voltageMv)
        assertFalse(snapshot.powerSaveMode)
        assertTrue(snapshot.wifiConnected)
        assertEquals(-54, snapshot.wifiRssiDbm)

        val json = snapshot.toJson()
        assertEquals(84, json.getInt("levelPercent"))
        assertEquals("ac", json.getString("chargeSource"))
        assertEquals("good", json.getString("batteryHealth"))
        assertEquals(32.5, json.getDouble("temperatureCelsius"), 0.01)
        assertEquals(1_750_000_000_000L, json.getLong("sampledAtMs"))
    }

    @Test
    fun malformedOrUnavailableValuesAreClampedOrOmittedGracefully() {
        val snapshot = DeviceTelemetryCollector.fromRawValues(
            rawLevel = -1,
            rawScale = -1,
            batteryStatus = BatteryManager.BATTERY_STATUS_DISCHARGING,
            plugged = 0,
            health = 999,
            tempTenthsCelsius = 5000, // 500.0 C -> invalid, omitted
            voltageMv = 99_999,       // > 20_000 -> invalid, omitted
            powerSaveMode = true,
            wifiConnected = false,
            wifiRssiDbm = -200,       // < -127 -> invalid, omitted
            wifiLinkSpeedMbps = -5,   // < 0 -> invalid, omitted
            sampledAtMs = 1000L,      // < MIN_VALID_TIMESTAMP_MS -> clamped
        )

        assertEquals(0, snapshot.levelPercent)
        assertFalse(snapshot.isCharging)
        assertEquals(ChargeSource.NONE, snapshot.chargeSource)
        assertEquals(BatteryHealthStatus.UNKNOWN, snapshot.batteryHealth)
        assertNull(snapshot.temperatureCelsius)
        assertNull(snapshot.voltageMv)
        assertNull(snapshot.wifiRssiDbm)
        assertNull(snapshot.wifiLinkSpeedMbps)
        assertTrue(snapshot.powerSaveMode)
        assertEquals(BatteryTelemetrySnapshot.MIN_VALID_TIMESTAMP_MS, snapshot.sampledAtMs)
    }

    @Test
    fun validationRejectsOutOfRangeBatteryLevelAndOldTimestamps() {
        val invalidLevel = BatteryTelemetrySnapshot(
            levelPercent = 120,
            isCharging = false,
            chargeSource = ChargeSource.NONE,
            batteryHealth = BatteryHealthStatus.UNKNOWN,
            powerSaveMode = false,
            wifiConnected = false,
            sampledAtMs = 1_750_000_000_000L,
        )
        assertNull(invalidLevel.validatedOrNull())

        val staleTimestamp = invalidLevel.copy(levelPercent = 50, sampledAtMs = 100_000L)
        assertNull(staleTimestamp.validatedOrNull())
    }

    @Test
    fun deviceProfileAndSystemDetailsFormatCleanlyWithoutSecrets() {
        val profile = DeviceCapabilityDetector.fromRuntimeValues(
            manufacturer = "Xiaomi",
            model = "23076RN4BI",
            androidRelease = "15",
            apiLevel = 35,
            isBatteryOptimizationIgnored = true,
        )
        assertEquals("Xiaomi 23076RN4BI", profile.marketName)
        assertTrue(profile.appliesAndroid15OtpRedaction)

        val details = DeviceSystemDetails(
            buildNumber = "AP3A.240905.015",
            securityPatchLevel = "2026-10-01",
            screenWidthPx = 1080,
            screenHeightPx = 2460,
            screenDensityDpi = 440,
        )
        val json = details.toJson()
        assertEquals("AP3A.240905.015", json.getString("buildNumber"))
        assertEquals("2026-10-01", json.getString("securityPatchLevel"))
        assertEquals(1080, json.getInt("screenWidthPx"))
        assertEquals(2460, json.getInt("screenHeightPx"))
        assertEquals(440, json.getInt("screenDensityDpi"))
    }
}
