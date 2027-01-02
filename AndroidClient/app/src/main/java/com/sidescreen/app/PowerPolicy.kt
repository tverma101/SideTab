package com.sidescreen.app

/** Inputs used to choose the Android client's app-scoped power policy. */
internal data class PowerPolicyInput(
    val streaming: Boolean,
    val foreground: Boolean,
    val interactive: Boolean,
    val externallyPowered: Boolean,
    val powerSaveMode: Boolean,
    val maxRefreshRateHz: Float,
    /** Wireless streams are bounded at [WirelessFreshnessPolicy.TARGET_FRAME_RATE]. */
    val wireless: Boolean = false,
    /** Refresh rate advertised by a capable host (Hz), used to avoid 120 Hz panel churn on 60 Hz streams. */
    val hostRefreshRateHz: Float? = null,
)

/** The display and keep-awake requests that SideTab is allowed to make. */
internal data class PowerPolicyDecision(
    val requestedRefreshRateHz: Float,
    val keepScreenOn: Boolean,
    val reason: String,
    /**
     * Only switch panel modes when Android can do it without a visible blank.
     * Wireless keeps its existing seamless-only hint; a USB request is
     * allowed to force the mode change.
     */
    val seamlessOnly: Boolean = false,
    /**
     * Hold Android's low-latency Wi-Fi lock. Without it the tablet's radio
     * stays in 802.11 power save between beacons, which measured 10-170 ms
     * round trips on the home LAN instead of single digits. Android only
     * honours the lock for a foreground app with the screen on, so it is
     * requested for exactly that wireless state.
     */
    val wifiLowLatency: Boolean = false,
) {
    val requestsHighRefreshRate: Boolean
        get() = requestedRefreshRateHz >= PowerPolicy.HIGH_REFRESH_RATE_HZ
}

/**
 * Keeps SideTab responsive without changing the power policy of Android's
 * other apps. Battery Saver is deliberately not disabled here: when the
 * tablet is externally powered, the video surface can still request 120 Hz;
 * on battery, an active stream is limited to a 60 Hz request. A wireless
 * stream never carries more than 60 FPS, so it never asks for more.
 */
internal object PowerPolicy {
    const val HIGH_REFRESH_RATE_HZ = 120f
    const val BATTERY_REFRESH_RATE_HZ = 60f

    /** Default for `settings put system sidescreen_auto_disconnect_secs`. */
    const val DEFAULT_IDLE_DISCONNECT_SECS = 300

    /** On battery an unattended session gives up this quickly at most. */
    const val BATTERY_IDLE_DISCONNECT_CAP_SECS = 30

    /** Lower bound applied to any configured idle window. */
    const val MIN_IDLE_DISCONNECT_SECS = 10

    fun decide(input: PowerPolicyInput): PowerPolicyDecision {
        if (!input.streaming) {
            return PowerPolicyDecision(
                requestedRefreshRateHz = 0f,
                keepScreenOn = false,
                reason = "idle",
            )
        }

        if (!input.foreground || !input.interactive) {
            return PowerPolicyDecision(
                requestedRefreshRateHz = 0f,
                keepScreenOn = false,
                reason = "background-or-screen-off",
            )
        }

        val hostCapHz =
            input.hostRefreshRateHz
                ?.takeIf { it.isFinite() && it > 0f }
                ?.coerceIn(BATTERY_REFRESH_RATE_HZ, HIGH_REFRESH_RATE_HZ)
        val maxRefreshRate =
            input.maxRefreshRateHz
                .takeIf { it.isFinite() && it > 0f }
                ?: BATTERY_REFRESH_RATE_HZ
        val effectiveMaxRefreshRate =
            if (hostCapHz != null) minOf(maxRefreshRate, hostCapHz) else maxRefreshRate

        if (input.wireless) {
            return PowerPolicyDecision(
                requestedRefreshRateHz =
                    minOf(WirelessFreshnessPolicy.TARGET_FRAME_RATE.toFloat(), effectiveMaxRefreshRate),
                keepScreenOn = true,
                reason = "wireless",
                seamlessOnly = true,
                wifiLowLatency = true,
            )
        }

        val poweredTarget = minOf(HIGH_REFRESH_RATE_HZ, effectiveMaxRefreshRate)
        if (input.externallyPowered && poweredTarget >= 90f) {
            return PowerPolicyDecision(
                requestedRefreshRateHz = poweredTarget,
                keepScreenOn = true,
                reason = if (input.powerSaveMode) "powered-battery-saver" else "powered",
            )
        }

        val hostCapped = hostCapHz != null && hostCapHz < minOf(HIGH_REFRESH_RATE_HZ, maxRefreshRate)
        return PowerPolicyDecision(
            requestedRefreshRateHz = minOf(BATTERY_REFRESH_RATE_HZ, effectiveMaxRefreshRate),
            keepScreenOn = true,
            reason =
                when {
                    input.powerSaveMode -> "battery-saver"
                    hostCapped && input.externallyPowered -> "powered-host-rate"
                    else -> "battery"
                },
        )
    }

    /**
     * How long an unattended (backgrounded or screen-off) session may stay
     * connected. External power keeps the configured window; on battery it is
     * capped so an unused tablet can reach Android's normal idle/Doze path.
     */
    fun idleDisconnectSecs(
        configuredSecs: Int,
        externallyPowered: Boolean,
    ): Int {
        val configured = configuredSecs.coerceAtLeast(MIN_IDLE_DISCONNECT_SECS)
        return if (externallyPowered) configured else minOf(configured, BATTERY_IDLE_DISCONNECT_CAP_SECS)
    }
}

/** Tracks one uninterrupted idle interval using Android's sleep-inclusive elapsed time. */
internal class IdleDisconnectDeadline {
    private var idleSinceMs: Long? = null
    private var deadlineMs: Long? = null

    fun schedule(nowMs: Long, timeoutSecs: Int): Long {
        val sinceMs = idleSinceMs ?: nowMs
        idleSinceMs = sinceMs
        val deadline = sinceMs + timeoutSecs * 1000L
        deadlineMs = deadline
        return (deadline - nowMs).coerceAtLeast(0L)
    }

    fun hasExpired(nowMs: Long): Boolean = deadlineMs?.let { nowMs >= it } == true

    fun clear() {
        idleSinceMs = null
        deadlineMs = null
    }
}
