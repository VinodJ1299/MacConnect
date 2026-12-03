package com.macconnect.companion.pairing

enum class PermissionCategory {
    LOCAL_NETWORK,
    NOTIFICATIONS_RUNTIME,
    CAMERA_QR_PAIRING,
    NOTIFICATION_LISTENER_ACCESS,
    BATTERY_OPTIMIZATION,
    MEDIA_AND_SAF_ACCESS,
    CALL_NOTIFICATIONS,
}

data class PermissionRationaleItem(
    val category: PermissionCategory,
    val title: String,
    val rationale: String,
    val phaseNote: String,
    val isRequiredNow: Boolean,
    val isGranted: Boolean,
)

/**
 * Builds transparent permission rationale items explaining *why* each grant is needed
 * before prompting the user. Never collects data silently.
 */
object PermissionOnboardingBuilder {
    fun buildRationales(
        apiLevel: Int,
        postNotificationsGranted: Boolean,
        cameraGranted: Boolean = false,
        notificationListenerGranted: Boolean = false,
        mediaAndSafGranted: Boolean = false,
        phoneStateGranted: Boolean = false,
        batteryOptimizationIgnored: Boolean,
    ): List<PermissionRationaleItem> {
        return buildList {
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.LOCAL_NETWORK,
                    title = "Local Wi-Fi & Bonjour Discovery",
                    rationale = "Used solely to discover your paired Mac on the same Wi-Fi network without internet servers.",
                    phaseNote = "Active in Phase 5+",
                    isRequiredNow = true,
                    isGranted = true,
                ),
            )
            if (apiLevel >= 33) {
                add(
                    PermissionRationaleItem(
                        category = PermissionCategory.NOTIFICATIONS_RUNTIME,
                        title = "Companion Status Notification (Android 13+)",
                        rationale = "Shows a transparent ongoing notification whenever the MacConnect Wi-Fi companion service is active.",
                        phaseNote = "Active in Phase 4+",
                        isRequiredNow = true,
                        isGranted = postNotificationsGranted,
                    ),
                )
            }
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.CAMERA_QR_PAIRING,
                    title = "Camera (QR Pairing Only)",
                    rationale = "Used strictly to scan the temporary TLS pairing QR code displayed on your Mac.",
                    phaseNote = "Active in Phase 5+",
                    isRequiredNow = false,
                    isGranted = cameraGranted,
                ),
            )
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.NOTIFICATION_LISTENER_ACCESS,
                    title = "Notification Access (Notification Sync)",
                    rationale = "Allows MacConnect to forward permitted phone notifications over encrypted TLS to your paired Mac, and lets you dismiss or pause mirroring anytime. Android 15+ OTP redaction is strictly respected.",
                    phaseNote = "Active in Phase 6",
                    isRequiredNow = false,
                    isGranted = notificationListenerGranted,
                ),
            )
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.BATTERY_OPTIMIZATION,
                    title = "Background Reliability (Xiaomi / OnePlus Power Policy)",
                    rationale = "Prevents aggressive OEM power management from terminating the Wi-Fi companion connection while your screen is off.",
                    phaseNote = "Recommended",
                    isRequiredNow = false,
                    isGranted = batteryOptimizationIgnored,
                ),
            )
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.MEDIA_AND_SAF_ACCESS,
                    title = "Scoped Folder & Photo Access (SAF / MediaStore)",
                    rationale = "Shares only folders you explicitly grant via the system folder picker and photos/videos you authorize for transfer with your Mac.",
                    phaseNote = "Active in Phase 8",
                    isRequiredNow = false,
                    isGranted = mediaAndSafGranted,
                ),
            )
            add(
                PermissionRationaleItem(
                    category = PermissionCategory.CALL_NOTIFICATIONS,
                    title = "Phone Call Alerts (Read Phone State)",
                    rationale = "Detects incoming, active, ended, and missed call states to alert your Mac. Caller info respects your privacy filter; call audio forwarding is unsupported by Android.",
                    phaseNote = "Active in Phase 11 (Optional)",
                    isRequiredNow = false,
                    isGranted = phoneStateGranted,
                ),
            )
        }
    }
}
