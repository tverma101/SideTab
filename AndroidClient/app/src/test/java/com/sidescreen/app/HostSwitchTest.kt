package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException

class HostSwitchTest {
    private val magic = byteArrayOf(0x53, 0x53, 0x57, 0x52)

    @Test
    fun theMacCanExplainWhyItRefusedWiFi() {
        assertEquals(AuthHandshake.ResponseStatus.HOST_IN_USB_MODE, AuthHandshake.parseResponse(magic + 0x04))
        assertEquals(
            AuthHandshake.ResponseStatus.HOST_SWITCHING_TO_WIRELESS,
            AuthHandshake.parseResponse(magic + 0x05),
        )
    }

    @Test
    fun aRestartingMacIsWaitedForButNotForever() {
        var now = 1_000L
        val wait = HostSwitchWait(windowMs = 100, nowMs = { now })
        assertFalse(wait.isWaiting)

        wait.onAnnounced()
        now += 60
        wait.onAnnounced()
        assertTrue(wait.isWaiting)
        now += 40
        assertFalse("a repeated answer must not extend the wait", wait.isWaiting)
    }

    @Test
    fun aLiveSessionEndsTheWait() {
        val wait = HostSwitchWait(windowMs = 100, nowMs = { 0L })
        wait.onAnnounced()
        wait.onConnected()
        assertFalse(wait.isWaiting)
    }

    @Test
    fun aMacThatMovedToUsbDuringALiveSessionReportsItsReason() {
        assertEquals(
            StreamClient.Companion.WirelessLoopOutcome.THROW,
            StreamClient.wirelessLoopOutcome(
                cancelled = false,
                everConnected = true,
                terminal = StreamClient.WirelessConnectError.HostInUsbMode,
            ),
        )
    }

    @Test
    fun otherRoutesAreSkippedOnlyWhenTheyTakeTheSamePath() {
        assertTrue(StreamClient.routeFailureIsFinal(NoRouteToHostException(), wifiIsDefaultRoute = true))
        assertTrue(StreamClient.routeFailureIsFinal(SocketTimeoutException(), wifiIsDefaultRoute = true))
        // As logged by the tablet for a stale address of the Mac.
        val stale = ConnectException("failed to connect: isConnected failed: EHOSTUNREACH (No route to host)")
        assertTrue(StreamClient.routeFailureIsFinal(stale, wifiIsDefaultRoute = true))
        assertFalse(StreamClient.routeFailureIsFinal(stale, wifiIsDefaultRoute = false))
        assertFalse(StreamClient.routeFailureIsFinal(NoRouteToHostException(), wifiIsDefaultRoute = false))
        assertFalse(StreamClient.routeFailureIsFinal(ConnectException(), wifiIsDefaultRoute = true))
        assertFalse(StreamClient.routeFailureIsFinal(IOException("bind failed"), wifiIsDefaultRoute = true))
    }
}
