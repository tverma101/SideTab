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
}
