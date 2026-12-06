package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WirelessFreshnessPolicyTest {
    @Test
    fun targetsSixtyFramesPerSecondWithTwoIntervalAgeBudget() {
        assertEquals(60, WirelessFreshnessPolicy.TARGET_FRAME_RATE)
        assertEquals(16_666_666L, WirelessFreshnessPolicy.FRAME_INTERVAL_NS)
        assertEquals(33_333_332L, WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS)
    }

    @Test
    fun firstOutputAlwaysRendersAndFreshOutputRenders() {
        assertTrue(WirelessFreshnessPolicy.shouldRender(10_000_000L, isFirstFrame = true))
        assertTrue(
            WirelessFreshnessPolicy.shouldRender(
                WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS,
                isFirstFrame = false,
            ),
        )
    }

    @Test
    fun outputOlderThanTwoIntervalsIsDropped() {
        assertFalse(
            WirelessFreshnessPolicy.shouldRender(
                WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS + 1,
                isFirstFrame = false,
            ),
        )
    }

    // MARK: - The caller's contract
    //
    // The policy above was always correct. The defect was in the decoder, which
    // never called it for the stalest frames: `!hasValidLatency` short-circuited
    // to "render". These pin the decision the decoder actually makes, which was
    // previously untestable because it lived inline in a MediaCodec callback.

    private val reasonable = 2_000_000_000L
    private val usbRender = 250_000_000L

    /**
     * The regression: an output older than the decoder's own "reasonable"
     * ceiling — roughly sixty times the wireless budget — was the one case that
     * guaranteed a render. It is now the case that guarantees a drop.
     */
    @Test
    fun wirelessOutputOlderThanTheDecoderCeilingIsDroppedWhenNewerQueued() {
        assertFalse(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = reasonable + 1,
                hasValidLatency = false,
                isFirstOutput = false,
                wireless = true,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
    }

    @Test
    fun wirelessOutputWithinBudgetStillRenders() {
        assertTrue(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = true,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
    }

    @Test
    fun wirelessOutputJustOverBudgetIsDroppedWhenNewerQueued() {
        assertFalse(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS + 1,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = true,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
    }

    @Test
    fun newestFrameOfStillDesktopStillRendersEvenOverBudget() {
        assertTrue(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = WirelessFreshnessPolicy.MAX_DECODED_FRAME_AGE_NS * 3,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = true,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = false,
            ),
        )
        assertTrue(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = usbRender + 10_000_000L,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = false,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = false,
            ),
        )
    }

    /** The first output must render regardless, or a session never starts. */
    @Test
    fun firstOutputRendersEvenWhenWildlyStale() {
        for (wireless in listOf(true, false)) {
            assertTrue(
                WirelessFreshnessPolicy.shouldRenderOutput(
                    decodedLatencyNs = Long.MAX_VALUE,
                    hasValidLatency = false,
                    isFirstOutput = true,
                    wireless = wireless,
                    maxRenderLatencyNs = usbRender,
                    newerFrameQueued = true,
                ),
            )
        }
    }

    /** USB keeps its looser ceiling; that is intentional, not the same bug. */
    @Test
    fun usbKeepsItsLooserLatencyCeiling() {
        assertTrue(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = usbRender,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = false,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
        assertFalse(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = usbRender + 1,
                hasValidLatency = true,
                isFirstOutput = false,
                wireless = false,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
    }

    /** An age past the comparable range is not a looser ceiling. It is stale. */
    @Test
    fun usbDropsAnAgeTheDecoderCannotInterpret() {
        assertFalse(
            WirelessFreshnessPolicy.shouldRenderOutput(
                decodedLatencyNs = reasonable + 1,
                hasValidLatency = false,
                isFirstOutput = false,
                wireless = false,
                maxRenderLatencyNs = usbRender,
                newerFrameQueued = true,
            ),
        )
    }
}
