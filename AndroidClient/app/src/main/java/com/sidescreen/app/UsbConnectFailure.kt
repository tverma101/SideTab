package com.sidescreen.app

import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException

/**
 * Classification of a failed USB-mode connect attempt.
 *
 * A refused USB loopback socket cannot distinguish a stopped Mac listener
 * from a mode mismatch or missing ADB reverse mapping. The Mac app owns
 * `adb reverse` setup and repairs it automatically, so user guidance should
 * cover those causes without sending a tablet user to a Mac Terminal.
 */
enum class UsbConnectFailure {
    USB_BRIDGE_NOT_READY,
    USB_BRIDGE_UNREACHABLE,
    TIMED_OUT,
    OTHER;

    companion object {
        fun from(e: Exception): UsbConnectFailure =
            when (e) {
                // A refused loopback connection can mean either that the host
                // listener is stopped or that the Mac is in Wireless mode and
                // therefore did not install the USB reverse mapping.
                is ConnectException -> USB_BRIDGE_NOT_READY
                is NoRouteToHostException, is UnknownHostException -> USB_BRIDGE_UNREACHABLE
                is SocketTimeoutException -> TIMED_OUT
                else -> OTHER
            }
    }
}
