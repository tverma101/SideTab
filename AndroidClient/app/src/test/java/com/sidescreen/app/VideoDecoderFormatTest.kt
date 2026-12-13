package com.sidescreen.app

import android.media.MediaFormat
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VideoDecoderFormatTest {
    @Test
    fun absentColorRangeMeansTheHostsLimitedRangeDefault() {
        // KEY_COLOR_RANGE is optional: AOSP only writes "color-range" when the
        // codec reported a value, and the Mac captures in studio swing.
        assertEquals(
            MediaFormat.COLOR_RANGE_LIMITED,
            VideoDecoder.resolveColorRange(null),
        )
    }

    @Test
    fun unknownColorRangeValuesDoNotBecomeFullRange() {
        assertEquals(
            MediaFormat.COLOR_RANGE_LIMITED,
            VideoDecoder.resolveColorRange(0),
        )
        assertEquals(
            MediaFormat.COLOR_RANGE_LIMITED,
            VideoDecoder.resolveColorRange(MediaFormat.COLOR_RANGE_LIMITED),
        )
        assertEquals(
            MediaFormat.COLOR_RANGE_LIMITED,
            VideoDecoder.resolveColorRange(99),
        )
    }

    @Test
    fun onlyAnExplicitFullRangeSelectsTheFullRangeMatrix() {
        assertEquals(
            MediaFormat.COLOR_RANGE_FULL,
            VideoDecoder.resolveColorRange(MediaFormat.COLOR_RANGE_FULL),
        )
    }

    @Test
    fun attemptOneCarriesFrameRateAndOperatingRateHintsAtTheSessionRate() {
        // Attempt 1 is the DVFS hint: KEY_FRAME_RATE beside KEY_OPERATING_RATE
        // at the session target rate, plus the low-latency key.
        val keys = VideoDecoder.lowLatencyFormatKeys(120)
        assertEquals(120, keys[MediaFormat.KEY_FRAME_RATE])
        assertEquals(120, keys[MediaFormat.KEY_OPERATING_RATE])
        assertEquals(1, keys["low-latency"])
        assertEquals(0, keys[MediaFormat.KEY_PRIORITY])
        assertEquals(0, keys["max-bframes"])
    }

    @Test
    fun fallbackAttemptsDropTheFrameRateHint() {
        // A codec that rejects attempt 1 lands here; the frame-rate DVFS
        // hint (and low-latency) must be gone so the retry can succeed,
        // while attempt 2 keeps operating-rate provisioning.
        val attempt2 = VideoDecoder.operatingRateFormatKeys(120)
        assertNull(attempt2[MediaFormat.KEY_FRAME_RATE])
        assertNull(attempt2["low-latency"])
        assertEquals(120, attempt2[MediaFormat.KEY_OPERATING_RATE])

        val attempt3 = VideoDecoder.basicFormatKeys()
        assertNull(attempt3[MediaFormat.KEY_FRAME_RATE])
        assertNull(attempt3[MediaFormat.KEY_OPERATING_RATE])
        assertNull(attempt3["low-latency"])
    }

    @Test
    fun surfaceOutputIsUsedWheneverBufferOutputIsOff() {
        // Default path: hardware decoder -> display surface, zero CPU copies.
        // Buffer (CfL) mode is the only no-surface configuration.
        assertTrue(VideoDecoder.usesSurfaceOutput(bufferOutput = false))
        assertFalse(VideoDecoder.usesSurfaceOutput(bufferOutput = true))
    }

    @Test
    fun inputBufferBudgetCoversAWholeRawFrameWithoutExceedingTheHostCap() {
        // KEY_MAX_INPUT_SIZE sizes getInputBuffer(); the host never sends more
        // than 5 MB, so the budget must stay at or below that.
        assertEquals(256 * 1024, VideoDecoder.maxInputSizeBytes(0, 0))
        assertEquals(256 * 1024, VideoDecoder.maxInputSizeBytes(320, 240))
        assertEquals(1920 * 1200 * 3 / 2, VideoDecoder.maxInputSizeBytes(1920, 1200))
        assertEquals(5 * 1024 * 1024, VideoDecoder.maxInputSizeBytes(7680, 4320))
    }
}
