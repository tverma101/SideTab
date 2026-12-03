package com.sidescreen.app

import org.junit.Assert.assertTrue
import org.junit.Test

class WirelessTransportProfileTest {
    @Test
    fun `wireless receive buffer remains near one frame interval of latency`() {
        val bytesPerSecond = WirelessTransportProfile.WIRELESS_AVERAGE_BITRATE_MBPS * 1_000_000 / 8
        val oneFrameBytes = bytesPerSecond / WirelessTransportProfile.WIRELESS_TARGET_FPS
        val twoFrameBytes = oneFrameBytes * 2

        assertTrue(WirelessTransportProfile.VIDEO_SOCKET_RECEIVE_BUFFER_BYTES >= oneFrameBytes / 2)
        assertTrue(WirelessTransportProfile.VIDEO_SOCKET_RECEIVE_BUFFER_BYTES <= twoFrameBytes)
    }
}
