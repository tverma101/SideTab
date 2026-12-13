package com.sidescreen.app

import android.media.MediaFormat
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
        assertEquals(
            mapOf(
                "low-latency" to 1,
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_FRAME_RATE to 120,
                MediaFormat.KEY_OPERATING_RATE to 120,
                "max-bframes" to 0,
            ),
            VideoDecoder.lowLatencyFormatKeys(120),
        )
    }

    @Test
    fun attemptOneBPreservesLowLatencyWhenFrameRateHintIsRejected() {
        assertEquals(
            mapOf(
                "low-latency" to 1,
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_OPERATING_RATE to 120,
                "max-bframes" to 0,
            ),
            VideoDecoder.lowLatencyWithoutFrameRateFormatKeys(120),
        )
    }

    @Test
    fun fallbackAttemptsDropTheFrameRateHint() {
        // A codec that rejects low-latency lands here; attempt 2 keeps
        // operating-rate provisioning and attempt 3 drops rate hints.
        assertEquals(
            mapOf(
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_OPERATING_RATE to 120,
                "max-bframes" to 0,
            ),
            VideoDecoder.operatingRateFormatKeys(120),
        )
        assertEquals(
            mapOf(
                MediaFormat.KEY_PRIORITY to 0,
                "max-bframes" to 0,
            ),
            VideoDecoder.basicFormatKeys(),
        )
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
