package com.sidescreen.app

/**
 * Decides when the wireless stream should keep Android's low-latency Wi-Fi
 * lock held.
 *
 * `WIFI_MODE_FULL_LOW_LATENCY` disables 802.11 power save. That is the right
 * trade while the desktop is moving: it removes beacon-interval stalls from
 * the video path. It is pure battery drain on a still desktop, which is where
 * a paired tablet spends most of its time. The lock is therefore held only
 * while frames are arriving, plus a short tail so a pause between two scroll
 * gestures does not flap the radio mode.
 *
 * A touch or S Pen event counts as activity before the frame it produces, so
 * the radio is already out of power save when the Mac answers the input.
 */
internal object WifiIdlePolicy {
    /** Keep the lock this long after the last frame or input event. */
    const val IDLE_RELEASE_NS = 3_000_000_000L

    /** How often the activity ticker re-evaluates the idle window. */
    const val TICK_MS = 500L

    fun shouldHold(
        nowNs: Long,
        lastActivityNs: Long,
        requested: Boolean,
    ): Boolean {
        if (!requested) return false
        // A session that was just accepted has no timestamp yet; hold until
        // the first tick can prove it idle.
        if (lastActivityNs <= 0L) return true
        val idleNs = nowNs - lastActivityNs
        // A backwards clock jump must not release the lock: holding is the
        // safe direction for a live stream.
        if (idleNs < 0L) return true
        return idleNs < IDLE_RELEASE_NS
    }
}
