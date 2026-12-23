package com.sidescreen.app

import android.os.SystemClock

/**
 * Predicts touch input position based on velocity to reduce perceived latency
 * Critical for FPS gaming where every millisecond counts
 */
class InputPredictor {
    private data class TouchSample(
        val x: Float,
        val y: Float,
        // Timestamp in nanoseconds
        val timestamp: Long,
    )

    private val history = ArrayDeque<TouchSample>(5)
    private val minSamplesForPrediction = 2

    /**
     * Add a new touch sample to the history
     */
    fun addSample(
        x: Float,
        y: Float,
        timestampNs: Long = SystemClock.elapsedRealtimeNanos(),
    ) {
        history.addLast(TouchSample(x, y, timestampNs))

        // Keep only last 5 samples for velocity calculation
        if (history.size > 5) {
            history.removeFirst()
        }
    }

    /**
     * Predict position after given latency in milliseconds
     * Uses linear extrapolation based on recent velocity
     *
     * @param latencyMs Expected latency in milliseconds (typically 10-20ms)
     * @return Pair of predicted (x, y) coordinates
     */
    fun predictPosition(latencyMs: Float): Pair<Float, Float> {
        if (history.size < minSamplesForPrediction) {
            // Not enough data, return last known position
            return if (history.isEmpty()) {
                Pair(0f, 0f)
            } else {
                Pair(history.last().x, history.last().y)
            }
        }

        // Calculate velocity from last 2 samples (most recent)
        val prev = history[history.size - 2]
        val curr = history.last()

        // Time delta in milliseconds
        val dt = (curr.timestamp - prev.timestamp) / 1_000_000f

        if (dt < 0.1f) {
            // Samples too close together, might be noise
            return Pair(curr.x, curr.y)
        }

        // Velocity in normalized screen units per millisecond
        val vx = (curr.x - prev.x) / dt
        val vy = (curr.y - prev.y) / dt

        // Bound extrapolation delta and clamp to normalized display bounds [0, 1]
        // so fast flicks near an edge never send out-of-range coordinates or NaN.
        val clampedLatency = latencyMs.coerceIn(0f, MAX_LATENCY_MS)
        val dx = (vx * clampedLatency).coerceIn(-MAX_EXTRAPOLATION_DELTA, MAX_EXTRAPOLATION_DELTA)
        val dy = (vy * clampedLatency).coerceIn(-MAX_EXTRAPOLATION_DELTA, MAX_EXTRAPOLATION_DELTA)
        val predictedX =
            (curr.x + dx).takeIf { it.isFinite() }?.coerceIn(0f, 1f)
                ?: curr.x.finiteOr(0f).coerceIn(0f, 1f)
        val predictedY =
            (curr.y + dy).takeIf { it.isFinite() }?.coerceIn(0f, 1f)
                ?: curr.y.finiteOr(0f).coerceIn(0f, 1f)

        return Pair(predictedX, predictedY)
    }

    companion object {
        private const val MAX_LATENCY_MS = 30f
        private const val MAX_EXTRAPOLATION_DELTA = 0.15f
    }

    /**
     * Get current velocity in units per second
     * Useful for debugging and adaptive latency compensation
     */
    fun getCurrentVelocity(): Pair<Float, Float> {
        if (history.size < 2) return Pair(0f, 0f)

        val prev = history[history.size - 2]
        val curr = history.last()
        val dt = (curr.timestamp - prev.timestamp) / 1_000_000_000f // nanoseconds to seconds

        return if (dt > 0) {
            Pair(
                ((curr.x - prev.x) / dt).finiteOr(0f),
                ((curr.y - prev.y) / dt).finiteOr(0f),
            )
        } else {
            Pair(0f, 0f)
        }
    }

    /**
     * Reset predictor state (call when touch sequence ends)
     */
    fun reset() {
        history.clear()
    }
}
