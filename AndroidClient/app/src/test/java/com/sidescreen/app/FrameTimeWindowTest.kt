package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Test

class FrameTimeWindowTest {
    @Test
    fun emptyWindowSummarizesToZero() {
        val window = FrameTimeWindow(capacity = 4)
        val summary = window.summarize()
        assertEquals(0.0, summary.avgMs, 0.0)
        assertEquals(0.0, summary.p95Ms, 0.0)
    }

    @Test
    fun averageAndP95UseTheRecordedSamples() {
        val window = FrameTimeWindow(capacity = 10)
        for (ms in 1..10) window.record(ms * 1_000_000L)
        val summary = window.summarize()
        assertEquals(5.5, summary.avgMs, 1e-9)
        // (10 * 0.95).toInt() == 9 -> 10th sorted sample = 10 ms
        assertEquals(10.0, summary.p95Ms, 1e-9)
    }

    @Test
    fun ringKeepsOnlyTheMostRecentCapacitySamples() {
        val window = FrameTimeWindow(capacity = 4)
        for (ms in 1..6) window.record(ms * 1_000_000L)
        // Last four are 3, 4, 5, 6 ms.
        val summary = window.summarize()
        assertEquals(4.5, summary.avgMs, 1e-9)
        // (4 * 0.95).toInt() == 3 -> largest sample = 6 ms
        assertEquals(6.0, summary.p95Ms, 1e-9)
    }

    @Test
    fun partialWindowUsesOnlyRecordedSamples() {
        val window = FrameTimeWindow(capacity = 600)
        window.record(2_000_000L)
        window.record(4_000_000L)
        val summary = window.summarize()
        assertEquals(3.0, summary.avgMs, 1e-9)
        // (2 * 0.95).toInt() == 1 -> 4 ms
        assertEquals(4.0, summary.p95Ms, 1e-9)
    }
}
