package com.sidescreen.app

import android.os.SystemClock

/**
 * Predicts touch input position based on velocity to reduce perceived latency
 * Critical for FPS gaming where every millisecond counts
 */
class InputPredictor {
    // Primitive ring buffer: the touch path runs at up to 240 Hz on the UI
    // thread, so adding a sample must not allocate a wrapper object per event.
    private val xs = FloatArray(HISTORY_CAPACITY)
    private val ys = FloatArray(HISTORY_CAPACITY)
    private val timestamps = LongArray(HISTORY_CAPACITY)
    private var head = 0
    private var size = 0
    private val predictionScratch = FloatArray(2)
    private val minSamplesForPrediction = 2

    /**
     * Add a new touch sample to the history
     */
    fun addSample(
        x: Float,
        y: Float,
        timestampNs: Long = SystemClock.elapsedRealtimeNanos(),
    ) {
        val index = (head + size) % HISTORY_CAPACITY
        xs[index] = x
        ys[index] = y
        timestamps[index] = timestampNs
        if (size < HISTORY_CAPACITY) {
            size += 1
        } else {
            head = (head + 1) % HISTORY_CAPACITY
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
        predictInto(latencyMs, predictionScratch)
        return Pair(predictionScratch[0], predictionScratch[1])
    }

    /**
     * Allocation-free variant of [predictPosition] for the UI-thread touch hot
     * path. Writes the predicted normalized coordinates into [out][0] and
     * [out][1].
     */
    internal fun predictInto(
        latencyMs: Float,
        out: FloatArray,
    ) {
        if (size < minSamplesForPrediction) {
            // Not enough data, return last known position
            if (size == 0) {
                out[0] = 0f
                out[1] = 0f
            } else {
                val last = lastIndex()
                out[0] = xs[last]
                out[1] = ys[last]
            }
            return
        }

        // Calculate velocity from last 2 samples (most recent)
        val prev = previousIndex()
        val curr = lastIndex()

        // Time delta in milliseconds
        val dt = (timestamps[curr] - timestamps[prev]) / 1_000_000f

        if (dt < 0.1f) {
            // Samples too close together, might be noise
            out[0] = xs[curr]
            out[1] = ys[curr]
            return
        }

        // Velocity in normalized screen units per millisecond
        val vx = (xs[curr] - xs[prev]) / dt
        val vy = (ys[curr] - ys[prev]) / dt

        // Bound extrapolation delta and clamp to normalized display bounds [0, 1]
        // so fast flicks near an edge never send out-of-range coordinates or NaN.
        val clampedLatency = latencyMs.coerceIn(0f, MAX_LATENCY_MS)
        val dx = (vx * clampedLatency).coerceIn(-MAX_EXTRAPOLATION_DELTA, MAX_EXTRAPOLATION_DELTA)
        val dy = (vy * clampedLatency).coerceIn(-MAX_EXTRAPOLATION_DELTA, MAX_EXTRAPOLATION_DELTA)
        val currX = xs[curr]
        val currY = ys[curr]
        out[0] =
            (currX + dx).takeIf { it.isFinite() }?.coerceIn(0f, 1f)
                ?: currX.finiteOr(0f).coerceIn(0f, 1f)
        out[1] =
            (currY + dy).takeIf { it.isFinite() }?.coerceIn(0f, 1f)
                ?: currY.finiteOr(0f).coerceIn(0f, 1f)
    }

    private fun lastIndex(): Int = (head + size - 1) % HISTORY_CAPACITY

    private fun previousIndex(): Int = (head + size - 2) % HISTORY_CAPACITY

    companion object {
        private const val HISTORY_CAPACITY = 5
        private const val MAX_LATENCY_MS = 30f
        private const val MAX_EXTRAPOLATION_DELTA = 0.15f
    }

    /**
     * Get current velocity in units per second
     * Useful for debugging and adaptive latency compensation
     */
    fun getCurrentVelocity(): Pair<Float, Float> {
        if (size < 2) return Pair(0f, 0f)

        val prev = previousIndex()
        val curr = lastIndex()
        val dt = (timestamps[curr] - timestamps[prev]) / 1_000_000_000f // nanoseconds to seconds

        return if (dt > 0) {
            Pair(
                ((xs[curr] - xs[prev]) / dt).finiteOr(0f),
                ((ys[curr] - ys[prev]) / dt).finiteOr(0f),
            )
        } else {
            Pair(0f, 0f)
        }
    }

    /**
     * Reset predictor state (call when touch sequence ends)
     */
    fun reset() {
        head = 0
        size = 0
    }
}
