package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class InputPredictorTest {
    @Test
    fun clampsExtrapolatedCoordinatesInsideNormalizedBounds() {
        val predictor = InputPredictor()
        predictor.addSample(0.95f, 0.05f, timestampNs = 1_000_000L)
        predictor.addSample(0.99f, 0.01f, timestampNs = 2_000_000L)

        val (px, py) = predictor.predictPosition(12f)
        assertTrue("predicted x=$px out of [0,1]", px in 0f..1f)
        assertTrue("predicted y=$py out of [0,1]", py in 0f..1f)
    }

    @Test
    fun boundsWildVelocitySpikesToMaxExtrapolationDelta() {
        val predictor = InputPredictor()
        predictor.addSample(0.20f, 0.50f, timestampNs = 1_000_000L)
        predictor.addSample(0.50f, 0.50f, timestampNs = 1_500_000L)

        val (px, py) = predictor.predictPosition(20f)
        assertEquals(0.65f, px, 0.001f)
        assertEquals(0.50f, py, 0.001f)
    }

    @Test
    fun nonFiniteSamplesNeverProduceNaNCoordinatesOrVelocity() {
        val predictor = InputPredictor()
        predictor.addSample(Float.NaN, 0.5f, timestampNs = 1_000_000L)
        predictor.addSample(Float.NaN, 0.5f, timestampNs = 2_000_000L)

        val (px, py) = predictor.predictPosition(12f)
        assertEquals(0f, px, 0f)
        assertEquals(0.5f, py, 0f)
        val (vx, vy) = predictor.getCurrentVelocity()
        assertEquals(0f, vx, 0f)
        assertEquals(0f, vy, 0f)
    }

    @Test
    fun ignoresNearZeroDtAndResetsCleanly() {
        val predictor = InputPredictor()
        predictor.addSample(0.3f, 0.4f, timestampNs = 1_000_000L)
        predictor.addSample(0.4f, 0.5f, timestampNs = 1_010_000L) // 0.01ms < 0.1ms

        val (px, py) = predictor.predictPosition(12f)
        assertEquals(0.4f, px, 0.0001f)
        assertEquals(0.5f, py, 0.0001f)

        predictor.reset()
        val (rx, ry) = predictor.predictPosition(12f)
        assertEquals(0f, rx, 0.0001f)
        assertEquals(0f, ry, 0.0001f)
    }

    @Test
    fun ringBufferKeepsTheNewestFiveSamplesAcrossWrapAround() {
        val predictor = InputPredictor()
        // Six samples force the ring buffer to overwrite its oldest slot.
        predictor.addSample(0.0f, 0.0f, timestampNs = 1_000_000L)
        predictor.addSample(0.1f, 0.1f, timestampNs = 2_000_000L)
        predictor.addSample(0.2f, 0.2f, timestampNs = 3_000_000L)
        predictor.addSample(0.3f, 0.3f, timestampNs = 4_000_000L)
        predictor.addSample(0.4f, 0.4f, timestampNs = 5_000_000L)
        predictor.addSample(0.5f, 0.5f, timestampNs = 6_000_000L)

        // Velocity must come from the newest two samples (0.4 -> 0.5), not the
        // overwritten oldest slot.
        val (vx, vy) = predictor.getCurrentVelocity()
        assertEquals(100f, vx, 0.001f)
        assertEquals(100f, vy, 0.001f)
        val (px, py) = predictor.predictPosition(10f)
        // 100 units/s * 10 ms = 1.0, clamped to the 0.15 extrapolation bound.
        assertEquals(0.65f, px, 0.001f)
        assertEquals(0.65f, py, 0.001f)
    }

    @Test
    fun predictIntoMatchesPredictPositionWithoutAllocatingAPair() {
        val predictor = InputPredictor()
        predictor.addSample(0.20f, 0.50f, timestampNs = 1_000_000L)
        predictor.addSample(0.50f, 0.50f, timestampNs = 1_500_000L)

        val out = FloatArray(2)
        predictor.predictInto(20f, out)
        val (px, py) = predictor.predictPosition(20f)
        assertEquals(px, out[0], 0f)
        assertEquals(py, out[1], 0f)
        assertEquals(0.65f, out[0], 0.001f)
        assertEquals(0.50f, out[1], 0.001f)
    }
}
