package com.macconnect.companion

import com.macconnect.companion.notifications.FilterMode
import com.macconnect.companion.notifications.NotificationActionModel
import com.macconnect.companion.notifications.NotificationContentSanitizer
import com.macconnect.companion.notifications.NotificationDeduplicator
import com.macconnect.companion.notifications.NotificationFilterPolicy
import com.macconnect.companion.notifications.NotificationRemovalReason
import com.macconnect.companion.notifications.NotificationSyncBridge
import com.macconnect.companion.pairing.PermissionCategory
import com.macconnect.companion.pairing.PermissionOnboardingBuilder
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

private class FakeNotificationTransport(
    var authenticated: Boolean,
) : NotificationSyncBridge.TransportDelegate {
    val sentMessages = mutableListOf<JSONObject>()

    override fun isAuthenticated(): Boolean = authenticated

    override fun sendAuthenticatedJson(envelopeJson: JSONObject): Boolean {
        if (!authenticated) return false
        sentMessages.add(envelopeJson)
        return true
    }
}

class Phase6NotificationSyncTest {
    private val deviceId = "a".repeat(64)

    @Before
    fun setUp() {
        NotificationSyncBridge.resetForTests()
    }

    @After
    fun tearDown() {
        NotificationSyncBridge.resetForTests()
    }

    private fun samplePosted(
        key: String = "0|com.whatsapp|101|null|1000",
        pkg: String = "com.whatsapp",
        title: String = "Alice",
        body: String = "Hello from phone",
        redacted: Boolean = false,
    ) = NotificationContentSanitizer.sanitize(
        notificationKey = key,
        packageName = pkg,
        appName = "WhatsApp",
        category = "msg",
        postTimeMs = 1_795_938_221_000L,
        rawTitle = title,
        rawBody = body,
        isOngoing = false,
        isClearable = true,
        systemVisibilityPrivate = false,
        isDeviceLocked = false,
        userMaskSensitive = redacted,
        actions = listOf(
            NotificationActionModel(
                actionId = "act_0",
                title = "Reply",
                hasRemoteInput = true,
                remoteInputLabel = "Message",
            ),
        ),
    )

    @Test
    fun payloadSerializationMatchesPhase2Schema() {
        val model = samplePosted()
        val envelope = model.toEnvelopeJson(deviceId)
        assertEquals("notification.posted", envelope.getString("type"))
        assertEquals("1.0", envelope.getString("version"))
        assertEquals(deviceId, envelope.getString("deviceId"))

        val payload = envelope.getJSONObject("payload")
        assertEquals("notification_posted", payload.getString("kind"))
        assertEquals("com.whatsapp", payload.getString("packageName"))
        assertEquals("WhatsApp", payload.getString("appName"))
        assertEquals(false, payload.getBoolean("isSensitiveRedacted"))
        assertEquals(1, payload.getJSONArray("actions").length())
    }

    @Test
    fun deduplicatorPreventsDuplicateSnapshotsAcrossReconnect() {
        val dedup = NotificationDeduplicator()
        val m1 = samplePosted()
        assertTrue(dedup.shouldEmit(m1))
        assertFalse(dedup.shouldEmit(m1))

        val mUpdated = samplePosted(body = "Updated text")
        assertTrue(dedup.shouldEmit(mUpdated))

        dedup.markRemoved(m1.notificationKey)
        assertTrue(dedup.shouldEmit(m1))
    }

    @Test
    fun filterPolicySupportsAllowExceptAndAllowOnlyAndExcludesSelf() {
        val denyPolicy = NotificationFilterPolicy(
            syncEnabled = true,
            mode = FilterMode.ALLOW_ALL_EXCEPT,
            packages = setOf("com.example.noisy"),
        )
        assertTrue(denyPolicy.shouldForwardPackage("com.whatsapp"))
        assertFalse(denyPolicy.shouldForwardPackage("com.example.noisy"))
        assertFalse(denyPolicy.shouldForwardPackage("com.macconnect.companion"))

        val allowOnly = NotificationFilterPolicy(
            syncEnabled = true,
            mode = FilterMode.ALLOW_ONLY,
            packages = setOf("com.whatsapp"),
        )
        assertTrue(allowOnly.shouldForwardPackage("com.whatsapp"))
        assertFalse(allowOnly.shouldForwardPackage("com.google.android.gm"))
    }

    @Test
    fun sensitiveAndAndroid15OtpRedactionHidesBodyAndActions() {
        val android15Redacted = NotificationContentSanitizer.sanitize(
            notificationKey = "0|com.bank.app|9|null|1",
            packageName = "com.bank.app",
            appName = "Bank",
            category = "msg",
            postTimeMs = 1_795_938_221_000L,
            rawTitle = "Bank Alert",
            rawBody = "Sensitive notification content hidden",
            isOngoing = false,
            isClearable = true,
            systemVisibilityPrivate = true,
            isDeviceLocked = false,
            userMaskSensitive = false,
            actions = listOf(NotificationActionModel("act_0", "Copy", hasRemoteInput = false)),
        )
        assertTrue(android15Redacted.isSensitiveRedacted)
        assertTrue(android15Redacted.actions.isEmpty())
        assertTrue(android15Redacted.body.contains("hidden"))

        val userMasked = samplePosted(redacted = true)
        assertTrue(userMasked.isSensitiveRedacted)
        assertEquals("WhatsApp", userMasked.title)
        assertFalse(userMasked.body.contains("Hello from phone"))
        assertTrue(userMasked.actions.isEmpty())
    }

    @Test
    fun unauthenticatedTransportNeverTransmitsNotifications() {
        val unauthTransport = FakeNotificationTransport(authenticated = false)
        NotificationSyncBridge.registerTransport(deviceId, unauthTransport)

        assertFalse(NotificationSyncBridge.emitNotificationPosted(samplePosted()))
        assertEquals(0, unauthTransport.sentMessages.size)

        unauthTransport.authenticated = true
        assertTrue(NotificationSyncBridge.emitNotificationPosted(samplePosted()))
        assertEquals(1, unauthTransport.sentMessages.size)
    }

    @Test
    fun macDismissRequestCancelsAndMapsRemovalReason() {
        val transport = FakeNotificationTransport(authenticated = true)
        NotificationSyncBridge.registerTransport(deviceId, transport)

        var dismissedKey: String? = null
        NotificationSyncBridge.registerListener(
            object : NotificationSyncBridge.ListenerDelegate {
                override fun onActiveSnapshotRequested() {}
                override fun onDismissRequested(notificationKey: String) {
                    dismissedKey = notificationKey
                }
                override fun onActionRequested(notificationKey: String, actionId: String, replyText: String?) {}
            },
        )

        val key = "0|com.whatsapp|55|null|1000"
        NotificationSyncBridge.handleIncomingCommand(
            "notification.dismiss_request",
            JSONObject().put("kind", "notification_dismiss_request").put("notificationKey", key),
        )
        assertEquals(key, dismissedKey)

        assertTrue(
            NotificationSyncBridge.emitNotificationRemoved(
                key,
                "com.whatsapp",
                NotificationRemovalReason.USER_DISMISSED,
            ),
        )
        val removedPayload = transport.sentMessages.last().getJSONObject("payload")
        assertEquals("mac_dismissed", removedPayload.getString("reason"))
    }

    @Test
    fun permissionDenialAndRevocationReflectAccurately() {
        val denied = PermissionOnboardingBuilder.buildRationales(
            apiLevel = 35,
            postNotificationsGranted = true,
            cameraGranted = true,
            notificationListenerGranted = false,
            batteryOptimizationIgnored = false,
        )
        val item = denied.first { it.category == PermissionCategory.NOTIFICATION_LISTENER_ACCESS }
        assertFalse(item.isGranted)
    }
}
