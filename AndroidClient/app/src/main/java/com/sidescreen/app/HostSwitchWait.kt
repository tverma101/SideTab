package com.sidescreen.app

/**
 * Tracks a Mac that said it is restarting in wireless mode.
 *
 * Its listener is down while it restarts, so "unreachable" is the expected
 * answer until [windowMs] has passed and must not end the attempt.
 */
internal class HostSwitchWait(
    private val windowMs: Long = DEFAULT_WINDOW_MS,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private var startedAtMs: Long? = null

    /** The Mac announced the switch. Repeats do not extend the window. */
    fun onAnnounced() {
        if (startedAtMs == null) startedAtMs = nowMs()
    }

    fun onConnected() {
        startedAtMs = null
    }

    val isWaiting: Boolean
        get() = startedAtMs?.let { nowMs() - it < windowMs } == true

    companion object {
        const val DEFAULT_WINDOW_MS = 40_000L
        const val RETRY_DELAY_MS = 1_500L
    }
}
