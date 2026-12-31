package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WirelessReconnectPolicyTest {
    @Test
    fun theFirstRetryAfterALiveDropIsPatient() {
        assertEquals(
            StreamClient.Companion.WirelessReconnectBudget.INITIAL,
            StreamClient.wirelessReconnectBudget(reconnecting = false, reconnectAttempt = 0),
        )
        // The counter increments after the drop, so the first retry is 1.
        assertEquals(
            StreamClient.Companion.WirelessReconnectBudget.PATIENT,
            StreamClient.wirelessReconnectBudget(reconnecting = true, reconnectAttempt = 1),
        )
        assertEquals(
            StreamClient.Companion.WirelessReconnectBudget.SHORT,
            StreamClient.wirelessReconnectBudget(reconnecting = true, reconnectAttempt = 2),
        )
    }

    @Test
    fun openingTheSocketWithoutASyncFrameDoesNotRestartTheBudget() {
        var reconnectAttempt = 0
        var everConnected = false
        var iterations = 0
        var sawPatientRetry = false
        while (iterations < 30) {
            val reconnecting = everConnected
            val budget = StreamClient.wirelessReconnectBudget(reconnecting, reconnectAttempt)
            if (reconnecting && reconnectAttempt == 1) {
                assertEquals(StreamClient.Companion.WirelessReconnectBudget.PATIENT, budget)
                sawPatientRetry = true
            }
            if (reconnecting && reconnectAttempt > 1) {
                assertEquals(StreamClient.Companion.WirelessReconnectBudget.SHORT, budget)
            }
            everConnected = true
            reconnectAttempt =
                StreamClient.reconnectAttemptAfterSession(
                    reconnectAttempt,
                    receivedKeyframe = false,
                )
            reconnectAttempt += 1
            iterations += 1
            if (reconnectAttempt >= StreamClient.MAX_WIRELESS_RECONNECT_ATTEMPTS) break
        }
        assertTrue(sawPatientRetry)
        assertEquals(8, iterations)
        assertEquals(8, reconnectAttempt)
    }

    @Test
    fun aDeliveredSyncFrameRearmsASinglePatientRetry() {
        val afterFrame =
            StreamClient.reconnectAttemptAfterSession(
                reconnectAttempt = 6,
                receivedKeyframe = true,
            )
        val next = afterFrame + 1
        assertEquals(1, next)
        assertEquals(
            StreamClient.Companion.WirelessReconnectBudget.PATIENT,
            StreamClient.wirelessReconnectBudget(reconnecting = true, reconnectAttempt = next),
        )
    }

    @Test
    fun briefWirelessOutageGetsSeveralRecoveryAttempts() {
        assertEquals(8, StreamClient.MAX_WIRELESS_RECONNECT_ATTEMPTS)
    }

    @Test
    fun reconnectBackoffStartsFastAndCapsAtFiveSeconds() {
        val expected = listOf(250L, 500L, 1000L, 2000L, 4000L, 5000L, 5000L, 5000L)
        val actual = (1..expected.size).map { attempt -> StreamClient.reconnectDelayMs(attempt) }
        assertEquals(expected, actual)
    }

    @Test
    fun invalidAttemptStillReturnsSafeInitialDelay() {
        assertEquals(250L, StreamClient.reconnectDelayMs(0))
        assertEquals(250L, StreamClient.reconnectDelayMs(-100))
    }

    @Test
    fun quietVideoGapRequiresStrictlyMoreThanFreshnessWindow() {
        val previous = 10_000_000_000L
        assertEquals(35_000_000_000L, StreamClient.KEYFRAME_STALE_INTERVAL_NS)
        assertFalse(StreamClient.isLongVideoGap(previous, previous + StreamClient.KEYFRAME_STALE_INTERVAL_NS))
        assertTrue(StreamClient.isLongVideoGap(previous, previous + StreamClient.KEYFRAME_STALE_INTERVAL_NS + 1L))
    }

    @Test
    fun aLiveNetworkLossOnlyUpdatesStatus() {
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.REPORT_DISCONNECT,
            StreamClient.wirelessLoopOutcome(
                cancelled = false,
                everConnected = true,
                terminal = StreamClient.WirelessConnectError.NetworkUnreachable,
            ),
        )
    }

    @Test
    fun aLiveIdentityFailureOnlyThrowsSoTheCallerOwnsRepair() {
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.THROW,
            StreamClient.wirelessLoopOutcome(
                cancelled = false,
                everConnected = true,
                terminal = StreamClient.WirelessConnectError.TokenRejected,
            ),
        )
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.THROW,
            StreamClient.wirelessLoopOutcome(
                cancelled = false,
                everConnected = true,
                terminal = StreamClient.WirelessConnectError.ProtocolError,
            ),
        )
    }

    @Test
    fun aConnectThatNeverSucceededStillThrowsWithoutAStatusCallback() {
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.THROW,
            StreamClient.wirelessLoopOutcome(
                cancelled = false,
                everConnected = false,
                terminal = StreamClient.WirelessConnectError.TokenRejected,
            ),
        )
    }

    @Test
    fun userCancelSuppressesTheTerminalSignal() {
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.CANCELLED,
            StreamClient.wirelessLoopOutcome(
                cancelled = true,
                everConnected = true,
                terminal = StreamClient.WirelessConnectError.TokenRejected,
            ),
        )
    }

    @Test
    fun wirelessQuietVideoGapMatchesThirtySecondHostGop() {
        val previous = 10_000_000_000L
        assertEquals(35_000_000_000L, StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS)
        assertFalse(
            StreamClient.isLongVideoGap(
                previous,
                previous + StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS,
                StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS,
            ),
        )
        assertTrue(
            StreamClient.isLongVideoGap(
                previous,
                previous + StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS + 1L,
                StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS,
            ),
        )
    }

    @Test
    fun missingOrReversedVideoTimestampIsNeverQuietGap() {
        assertFalse(StreamClient.isLongVideoGap(0L, 7_000_000_000L))
        assertFalse(StreamClient.isLongVideoGap(7_000_000_000L, 4_000_000_000L))
    }
}
