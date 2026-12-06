package com.sidescreen.app

/**
 * Receiver half of the wireless freshness contract. The decoder may keep one
 * presentation interval of scheduling slack, but it must not put visibly old
 * desktop frames on the panel.
 */
object WirelessFreshnessPolicy {
    const val TARGET_FRAME_RATE = 60
    const val FRAME_INTERVAL_NS = 1_000_000_000L / TARGET_FRAME_RATE
    const val MAX_DECODED_FRAME_AGE_NS = FRAME_INTERVAL_NS * 2

    fun shouldRender(decodedLatencyNs: Long, isFirstFrame: Boolean): Boolean {
        return isFirstFrame || decodedLatencyNs <= MAX_DECODED_FRAME_AGE_NS
    }

    /**
     * Whether a decoded output buffer belongs on the panel, given the transport,
     * whether a newer frame is already queued behind it, and whether its
     * latency is interpretable.
     *
     * Over budget drops old frames only when a newer frame is already queued
     * behind them (or when the latency is uninterpretable on USB): dropping the
     * newest frame of a still desktop leaves an even older picture stuck on
     * screen until something else moves.
     *
     * @param newerFrameQueued whether the decoder has been fed a frame newer
     *   than this output.
     * @param maxRenderLatencyNs the looser ceiling applied to USB sessions.
     */
    fun shouldRenderOutput(
        decodedLatencyNs: Long,
        hasValidLatency: Boolean,
        isFirstOutput: Boolean,
        wireless: Boolean,
        maxRenderLatencyNs: Long,
        newerFrameQueued: Boolean = true,
    ): Boolean {
        if (isFirstOutput) return true
        if (wireless) {
            if (!newerFrameQueued) return true
            // An uninterpretable latency is not permission to draw a stale
            // frame when a newer one is queued. Treat it as arbitrarily old.
            val effective = if (hasValidLatency) decodedLatencyNs else Long.MAX_VALUE
            return shouldRender(effective, isFirstFrame = false)
        }
        // USB's looser ceiling is maxRenderLatencyNs. An uninterpretable age
        // still drops; a valid newest frame renders even after a brief stall.
        return hasValidLatency && (!newerFrameQueued || decodedLatencyNs <= maxRenderLatencyNs)
    }
}
