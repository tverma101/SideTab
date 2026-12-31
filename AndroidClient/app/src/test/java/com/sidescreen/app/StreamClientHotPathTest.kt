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
}
