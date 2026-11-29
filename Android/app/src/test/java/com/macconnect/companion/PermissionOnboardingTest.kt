package com.macconnect.companion

import com.macconnect.companion.device.DeviceCapabilityDetector
import com.macconnect.companion.pairing.PermissionCategory
import com.macconnect.companion.pairing.PermissionOnboardingBuilder
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PermissionOnboardingTest {
    @Test
    fun android15ProfileDetectsOtpRedactionAndNotificationRequirement() {
        val profile = DeviceCapabilityDetector.fromRuntimeValues(
            manufacturer = "OnePlus",
            model = "CPH2613",
            androidRelease = "15",
            apiLevel = 35,
            isBatteryOptimizationIgnored = false,
        )
        assertTrue(profile.marketName.contains("Nord CE 4"))
        assertTrue(profile.requiresPostNotificationsRuntime)
        assertTrue(profile.supportsPartialMediaAccess)
        assertTrue(profile.appliesAndroid15OtpRedaction)
    }

    @Test
    fun rationalesAlwaysIncludeTransparentExplanations() {
        val items = PermissionOnboardingBuilder.buildRationales(
            apiLevel = 35,
            postNotificationsGranted = false,
            batteryOptimizationIgnored = false,
        )
        assertTrue(items.any { it.category == PermissionCategory.NOTIFICATIONS_RUNTIME && !it.isGranted })
        assertTrue(items.any { it.category == PermissionCategory.BATTERY_OPTIMIZATION })
        assertTrue(items.all { it.rationale.isNotBlank() })
        assertFalse(items.any { it.category == PermissionCategory.NOTIFICATION_LISTENER_ACCESS && it.isGranted })
    }
}
