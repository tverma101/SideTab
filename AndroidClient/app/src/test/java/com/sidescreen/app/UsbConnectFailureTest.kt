package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.UnknownHostException

class UsbConnectFailureTest {
    @Test
    fun refusedConnectionIsMacServerNotRunning() {
        val failure = UsbConnectFailure.from(ConnectException("Connection refused"))

        assertEquals(UsbConnectFailure.MAC_SERVER_NOT_RUNNING, failure)
        // adb reverse can accept locally, then close before the Mac replies.
        assertEquals(UsbConnectFailure.MAC_SERVER_NOT_RUNNING, UsbConnectFailure.from(EOFException()))
    }

    @Test
    fun unroutableOrUnknownHostIsCannotReachMac() {
        assertEquals(
            UsbConnectFailure.CANNOT_REACH_MAC,
            UsbConnectFailure.from(NoRouteToHostException("no route to host")),
        )
        assertEquals(
            UsbConnectFailure.CANNOT_REACH_MAC,
            UsbConnectFailure.from(UnknownHostException("host")),
        )
    }

    @Test
    fun readTimeoutIsTimedOut() {
        val failure = UsbConnectFailure.from(SocketTimeoutException("Read timed out"))

        assertEquals(UsbConnectFailure.TIMED_OUT, failure)
    }

    @Test
    fun aSilentTunnelIsNotReportedAsAStoppedMacServer() {
        assertEquals(UsbConnectFailure.TUNNEL_STUCK, UsbConnectFailure.from(UsbTunnelSilentException()))
    }

    @Test
    fun anyOtherFailureIsOther() {
        assertEquals(UsbConnectFailure.OTHER, UsbConnectFailure.from(IOException("reset by peer")))
    }

    @Test
    fun createBoundSocketClosesSocketOnBindFailure() {
        var created: Socket? = null
        val error =
            runCatching {
                createBoundSocket { socket ->
                    created = socket
                    throw IOException("retired network")
                }
            }.exceptionOrNull()

        assertTrue(error is IOException)
        assertNotNull(created)
        assertTrue(created!!.isClosed)
    }
}
