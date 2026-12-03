package com.macconnect.companion

import com.macconnect.companion.networking.MacConnectWebSocketClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class Phase12ReliabilityTest {

    @Test
    fun revocationCloseCodes4001And4003PreventReconnectLoops() {
        assertFalse(MacConnectWebSocketClient.shouldReconnectAfterClose(4001))
        assertFalse(MacConnectWebSocketClient.shouldReconnectAfterClose(4003))
        assertTrue(MacConnectWebSocketClient.shouldReconnectAfterClose(1000))
        assertTrue(MacConnectWebSocketClient.shouldReconnectAfterClose(1001))
        assertTrue(MacConnectWebSocketClient.shouldReconnectAfterClose(1006))
    }

    @Test
    fun exponentialBackoffIsMonotonicAndCappedAt30Seconds() {
        val expected = listOf(1L, 2L, 4L, 8L, 16L, 30L, 30L)
        val actual = (1..7).map { MacConnectWebSocketClient.backoffSecondsForAttempt(it) }
        assertEquals(expected, actual)
    }
}
