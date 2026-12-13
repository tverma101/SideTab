package com.sidescreen.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamClientHotPathTest {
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
