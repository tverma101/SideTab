package com.sidescreen.app

import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException

/**
 * The tablet's end of the ADB tunnel accepted the connection, but nothing
 * answered. The Mac sends its display config within a second of a real
 * connect, so silence means the tunnel no longer leads to the Mac: its ADB
 * server was restarted and the tablet still holds the old listeners.
 */
class UsbTunnelSilentException : IOException("The USB tunnel accepted the connection but the Mac never answered")

/**
 * Classification of a failed USB-mode connect attempt.
 *
 * USB failures are Mac-side lifecycle problems: the server is not running,
 * or the ADB bridge is momentarily down (after a USB-debugging crash, an
 * adbd restart, or a cable replug). The Mac app owns `adb reverse` setup and
 * re-establishes it automatically, so the messaging must never send a tablet
 * user to a Mac Terminal.
 */
enum class UsbConnectFailure {
    MAC_SERVER_NOT_RUNNING,
    CANNOT_REACH_MAC,
    TIMED_OUT,
    TUNNEL_STUCK,
    OTHER;

    companion object {
        fun from(e: Exception): UsbConnectFailure =
            when (e) {
                is UsbTunnelSilentException -> TUNNEL_STUCK
                is ConnectException, is EOFException -> MAC_SERVER_NOT_RUNNING
                is NoRouteToHostException, is UnknownHostException -> CANNOT_REACH_MAC
                is SocketTimeoutException -> TIMED_OUT
                else -> OTHER
            }
    }
}
