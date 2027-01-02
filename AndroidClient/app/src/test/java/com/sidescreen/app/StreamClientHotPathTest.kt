package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamClientHotPathTest {
    @Test
    fun usbBufferSizingExceedsBoundedWirelessProfile() {
        assertEquals(512 * 1024, StreamClient.USB_VIDEO_SOCKET_RECEIVE_BUFFER_BYTES)
        assertEquals(128 * 1024, StreamClient.USB_VIDEO_STREAM_BUFFER_BYTES)
        assertTrue(
            StreamClient.USB_VIDEO_SOCKET_RECEIVE_BUFFER_BYTES >
                WirelessTransportProfile.VIDEO_SOCKET_RECEIVE_BUFFER_BYTES,
        )
        assertTrue(
            StreamClient.USB_VIDEO_STREAM_BUFFER_BYTES >
                WirelessTransportProfile.VIDEO_STREAM_BUFFER_BYTES,
        )
    }

    @Test
    fun usbKeyframeStaleWindowMatchesThirtySecondHostSafetyGop() {
        assertEquals(35_000_000_000L, StreamClient.KEYFRAME_STALE_INTERVAL_NS)
        assertEquals(StreamClient.WIRELESS_KEYFRAME_STALE_INTERVAL_NS, StreamClient.KEYFRAME_STALE_INTERVAL_NS)
    }

    @Test
    fun fullyClearProbeStateSkipsTheLockOnTheHealthyFramePath() {
        // No outstanding probe and no miss run: noteVideoRead and
        // receiveVideoFrame must not pay for videoProbeLock per frame.
        assertFalse(
            StreamClient.shouldClearProbeState(
                hasOutstandingProbe = false,
                unansweredProbes = 0,
                firstUnansweredProbeNs = 0L,
            ),
        )
    }

    @Test
    fun anyProbeEvidenceStillDemandsTheClearingPath() {
        assertTrue(
            StreamClient.shouldClearProbeState(
                hasOutstandingProbe = true,
                unansweredProbes = 0,
                firstUnansweredProbeNs = 0L,
            ),
        )
        assertTrue(
            StreamClient.shouldClearProbeState(
                hasOutstandingProbe = false,
                unansweredProbes = 1,
                firstUnansweredProbeNs = 0L,
            ),
        )
        assertTrue(
            StreamClient.shouldClearProbeState(
                hasOutstandingProbe = false,
                unansweredProbes = 0,
                firstUnansweredProbeNs = 123L,
            ),
        )
        assertTrue(
            StreamClient.shouldClearProbeState(
                hasOutstandingProbe = false,
                unansweredProbes = 0,
                firstUnansweredProbeNs = -500L,
            ),
        )
    }

    @Test
    fun frameHeaderBigEndianHelpersDecodeSizeAndTimestamp() {
        val bytes =
            byteArrayOf(
                0x00,
                0x81.toByte(),
                0xFE.toByte(),
                0x45,
                0x01,
                0x81.toByte(),
                0x02,
                0x93.toByte(),
                0x04,
                0xA5.toByte(),
                0x06,
                0xF7.toByte(),
                0xFF.toByte(),
            )

        assertEquals(0x0081FE45, StreamClient.readIntBE(bytes, 0))
        assertEquals(0x81029304A506F7FFUL.toLong(), StreamClient.readLongBE(bytes, 5))
    }

    @Test
    fun decodeHostRefreshRateValidatesWireBounds() {
        assertEquals(19, StreamClient.MESSAGE_CLIENT_SUPPORTS_REFRESH_RATE)
        assertEquals(20, StreamClient.MESSAGE_HOST_REFRESH_RATE)
        assertEquals(60, StreamClient.decodeHostRefreshRateHz(0x00, 0x3C))
        assertEquals(120, StreamClient.decodeHostRefreshRateHz(0x00, 0x78))
        assertEquals(128, StreamClient.decodeHostRefreshRateHz(0x00, 0x80))
        assertEquals(240, StreamClient.decodeHostRefreshRateHz(0x00, 0xF0))
        assertEquals(null, StreamClient.decodeHostRefreshRateHz(0x00, 0x00))
        assertEquals(null, StreamClient.decodeHostRefreshRateHz(0x00, 0xF1))
        assertEquals(null, StreamClient.decodeHostRefreshRateHz(0x01, 0x00))
        assertEquals(null, StreamClient.decodeHostRefreshRateHz(0xFF, 0xFF))
    }

    @Test
    fun periodicDiagLogGateRespectsIntervalAndForce() {
        assertTrue(DiagLog.shouldLogPeriodic(nowNs = 1_000L, lastLogNs = 0L))
        assertFalse(DiagLog.shouldLogPeriodic(nowNs = 14_999_999_999L, lastLogNs = 1L))
        assertTrue(DiagLog.shouldLogPeriodic(nowNs = 15_000_000_001L, lastLogNs = 1L))
        assertTrue(DiagLog.shouldLogPeriodic(nowNs = 2_000L, lastLogNs = 1_000L, force = true))
        // Negative/wrapping nanoTime origin must still measure elapsed interval cleanly.
        assertFalse(DiagLog.shouldLogPeriodic(nowNs = -1L, lastLogNs = -10_000_000_000L))
        assertTrue(DiagLog.shouldLogPeriodic(nowNs = 5_000_000_001L, lastLogNs = -10_000_000_000L))
    }
}
