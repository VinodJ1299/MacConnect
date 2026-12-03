package com.macconnect.companion

import android.telephony.TelephonyManager
import com.macconnect.companion.calls.CallActionType
import com.macconnect.companion.calls.CallCapabilityLevel
import com.macconnect.companion.calls.CallEventDeduplicator
import com.macconnect.companion.calls.CallEventPayload
import com.macconnect.companion.calls.CallFilterPolicy
import com.macconnect.companion.calls.CallPrivacyAndStateMapper
import com.macconnect.companion.calls.CallState
import com.macconnect.companion.pairing.PermissionCategory
import com.macconnect.companion.pairing.PermissionOnboardingBuilder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class Phase11CallSyncTest {

    @Test
    fun telephonyStateTransitionsMapRingingActiveEndedAndMissedAccurately() {
        // IDLE -> RINGING
        val r1 = CallPrivacyAndStateMapper.mapTelephonyTransition(
            previousTelephonyState = TelephonyManager.CALL_STATE_IDLE,
            newTelephonyState = TelephonyManager.CALL_STATE_RINGING,
            currentCallId = null,
            activeStartedAtMs = null,
            nowMs = 1_000L,
            newCallIdProvider = { "call-1" },
        )
        assertNotNull(r1)
        assertEquals("call-1", r1?.callId)
        assertEquals(CallState.RINGING, r1?.emittedState)

        // RINGING -> OFFHOOK (active)
        val r2 = CallPrivacyAndStateMapper.mapTelephonyTransition(
            previousTelephonyState = TelephonyManager.CALL_STATE_RINGING,
            newTelephonyState = TelephonyManager.CALL_STATE_OFFHOOK,
            currentCallId = r1?.nextCallId,
            activeStartedAtMs = r1?.nextActiveStartMs,
            nowMs = 5_000L,
        )
        assertEquals(CallState.ACTIVE, r2?.emittedState)
        assertEquals(5_000L, r2?.nextActiveStartMs)

        // OFFHOOK -> IDLE (ended, 12s duration)
        val r3 = CallPrivacyAndStateMapper.mapTelephonyTransition(
            previousTelephonyState = TelephonyManager.CALL_STATE_OFFHOOK,
            newTelephonyState = TelephonyManager.CALL_STATE_IDLE,
            currentCallId = r2?.nextCallId,
            activeStartedAtMs = r2?.nextActiveStartMs,
            nowMs = 17_000L,
        )
        assertEquals(CallState.ENDED, r3?.emittedState)
        assertEquals(12, r3?.durationSeconds)
        assertNull(r3?.nextCallId)

        // RINGING -> IDLE (missed)
        val r4 = CallPrivacyAndStateMapper.mapTelephonyTransition(
            previousTelephonyState = TelephonyManager.CALL_STATE_RINGING,
            newTelephonyState = TelephonyManager.CALL_STATE_IDLE,
            currentCallId = "call-2",
            activeStartedAtMs = null,
            nowMs = 20_000L,
        )
        assertEquals(CallState.MISSED, r4?.emittedState)
        assertEquals(0, r4?.durationSeconds)
    }

    @Test
    fun privacyFilterMasksPhoneNumbersAndHidesPrivateOrDisallowedCallerNames() {
        val strictPolicy = CallFilterPolicy(
            syncEnabled = true,
            showCallerName = false,
            showMaskedNumber = true,
            notifyMissedCalls = true,
        )
        val (name1, num1) = CallPrivacyAndStateMapper.sanitizeCallerInfo(
            rawDisplayName = "Alice",
            rawNumber = "+91 98765 43210",
            policy = strictPolicy,
        )
        assertNull(name1)
        assertEquals("***-***-3210", num1)

        val permissivePolicy = strictPolicy.copy(showCallerName = true)
        val (name2, _) = CallPrivacyAndStateMapper.sanitizeCallerInfo(
            rawDisplayName = "Private number",
            rawNumber = "",
            policy = permissivePolicy,
        )
        assertNull(name2)

        val (name3, num3) = CallPrivacyAndStateMapper.sanitizeCallerInfo(
            rawDisplayName = "Bob",
            rawNumber = "5551234",
            policy = permissivePolicy,
        )
        assertEquals("Bob", name3)
        assertEquals("***-***-1234", num3)
    }

    @Test
    fun deduplicatorSuppressesRepeatedSameStateAndAllowsNextState() {
        val dedup = CallEventDeduplicator()
        assertTrue(dedup.shouldEmit("c1", CallState.RINGING))
        assertFalse(dedup.shouldEmit("c1", CallState.RINGING))
        assertTrue(dedup.shouldEmit("c1", CallState.ACTIVE))
        assertFalse(dedup.shouldEmit("c1", CallState.ACTIVE))
        assertTrue(dedup.shouldEmit("c1", CallState.ENDED))
    }

    @Test
    fun onboardingIncludesCallPermissionRationaleAndPayloadEnforcesAudioFalse() {
        val rationales = PermissionOnboardingBuilder.buildRationales(
            apiLevel = 35,
            postNotificationsGranted = true,
            phoneStateGranted = false,
            batteryOptimizationIgnored = true,
        )
        val callItem = rationales.firstOrNull { it.category == PermissionCategory.CALL_NOTIFICATIONS }
        assertNotNull(callItem)
        assertFalse(callItem!!.isGranted)
        assertFalse(callItem.isRequiredNow)

        val json = CallEventPayload(
            callId = "call-99",
            state = CallState.RINGING,
            capabilityLevel = CallCapabilityLevel.LEVEL_1_NOTIFICATIONS,
            supportedActions = listOf(CallActionType.ANSWER),
            audioForwardingSupported = false,
        ).toJson()
        assertEquals("call_event", json.getString("kind"))
        assertFalse(json.getBoolean("audioForwardingSupported"))
    }
}
