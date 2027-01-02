package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PowerPolicyTest {
    @Test
    fun poweredStreamingKeeps120HzRequestDuringBatterySaver() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = true,
                    maxRefreshRateHz = 120f,
                ),
            )

        assertEquals(120f, decision.requestedRefreshRateHz, 0f)
        assertTrue(decision.keepScreenOn)
        assertTrue(decision.requestsHighRefreshRate)
        assertEquals("powered-battery-saver", decision.reason)
    }

    @Test
    fun batteryStreamingFallsBackTo60Hz() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = false,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                ),
            )

        assertEquals(60f, decision.requestedRefreshRateHz, 0f)
        assertTrue(decision.keepScreenOn)
        assertFalse(decision.requestsHighRefreshRate)
    }

    @Test
    fun idleOrBackgroundActivityReleasesPowerRequests() {
        val idle =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = false,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                ),
            )
        val background =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = false,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                ),
            )

        assertEquals(0f, idle.requestedRefreshRateHz, 0f)
        assertFalse(idle.keepScreenOn)
        assertEquals(0f, background.requestedRefreshRateHz, 0f)
        assertFalse(background.keepScreenOn)
    }

    @Test
    fun screenOffStreamingReleasesPowerRequests() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = false,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                ),
            )

        assertEquals(0f, decision.requestedRefreshRateHz, 0f)
        assertFalse(decision.keepScreenOn)
        assertEquals("background-or-screen-off", decision.reason)
    }

    @Test
    fun poweredStreamingRespectsLowerPanelLimit() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = true,
                    maxRefreshRateHz = 90f,
                ),
            )

        assertEquals(90f, decision.requestedRefreshRateHz, 0f)
        assertFalse(decision.requestsHighRefreshRate)
    }

    @Test
    fun wirelessStreamingKeepsTheSeamless60HzHintEvenWhenPowered() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    wireless = true,
                ),
            )

        assertEquals(WirelessFreshnessPolicy.TARGET_FRAME_RATE.toFloat(), decision.requestedRefreshRateHz, 0f)
        assertTrue(decision.keepScreenOn)
        assertTrue(decision.seamlessOnly)
        assertTrue(decision.wifiLowLatency)
        assertEquals("wireless", decision.reason)
    }

    @Test
    fun wifiLowLatencyLockIsHeldOnlyForForegroundInteractiveWirelessStreams() {
        val usb =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    wireless = false,
                ),
            )
        val backgroundWireless =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = false,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    wireless = true,
                ),
            )
        val idleWireless =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = false,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    wireless = true,
                ),
            )
        assertFalse(usb.wifiLowLatency)
        assertFalse(backgroundWireless.wifiLowLatency)
        assertFalse(idleWireless.wifiLowLatency)
    }

    @Test
    fun wiredRequestsMayForceAModeChange() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                ),
            )

        assertFalse(decision.seamlessOnly)
    }

    @Test
    fun unknownPanelLimitFallsBackTo60Hz() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = Float.NaN,
                ),
            )

        assertEquals(60f, decision.requestedRefreshRateHz, 0f)
    }

    @Test
    fun poweredStreamingCapsRefreshRateToHost60Hz() {
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    hostRefreshRateHz = 60f,
                ),
            )

        assertEquals(60f, decision.requestedRefreshRateHz, 0f)
        assertTrue(decision.keepScreenOn)
        assertFalse(decision.requestsHighRefreshRate)
        assertEquals("powered-host-rate", decision.reason)
    }

    @Test
    fun poweredStreamingHonorsHost90HzAnd120Hz() {
        val ninety =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    hostRefreshRateHz = 90f,
                ),
            )
        val oneTwenty =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    hostRefreshRateHz = 120f,
                ),
            )
        val lowHost =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = true,
                    foreground = true,
                    interactive = true,
                    externallyPowered = true,
                    powerSaveMode = false,
                    maxRefreshRateHz = 120f,
                    hostRefreshRateHz = 30f,
                ),
            )

        assertEquals(90f, ninety.requestedRefreshRateHz, 0f)
        assertEquals(120f, oneTwenty.requestedRefreshRateHz, 0f)
        assertEquals(60f, lowHost.requestedRefreshRateHz, 0f)
    }

    @Test
    fun invalidOrUnboundedHostRefreshRateFallsBackOrClamps() {
        val base =
            PowerPolicyInput(
                streaming = true,
                foreground = true,
                interactive = true,
                externallyPowered = true,
                powerSaveMode = false,
                maxRefreshRateHz = 120f,
            )
        assertEquals(120f, PowerPolicy.decide(base.copy(hostRefreshRateHz = null)).requestedRefreshRateHz, 0f)
        assertEquals(120f, PowerPolicy.decide(base.copy(hostRefreshRateHz = Float.NaN)).requestedRefreshRateHz, 0f)
        assertEquals(120f, PowerPolicy.decide(base.copy(hostRefreshRateHz = Float.POSITIVE_INFINITY)).requestedRefreshRateHz, 0f)
        assertEquals(120f, PowerPolicy.decide(base.copy(hostRefreshRateHz = 0f)).requestedRefreshRateHz, 0f)
        assertEquals(120f, PowerPolicy.decide(base.copy(hostRefreshRateHz = 240f)).requestedRefreshRateHz, 0f)
        assertEquals(
            60f,
            PowerPolicy.decide(base.copy(wireless = true, hostRefreshRateHz = 120f)).requestedRefreshRateHz,
            0f,
        )
        val powerSaveCapped = PowerPolicy.decide(base.copy(powerSaveMode = true, hostRefreshRateHz = 60f))
        assertEquals(60f, powerSaveCapped.requestedRefreshRateHz, 0f)
        assertEquals("battery-saver", powerSaveCapped.reason)
    }

    @Test
    fun idleDisconnectKeepsTheConfiguredWindowOnExternalPower() {
        assertEquals(300, PowerPolicy.idleDisconnectSecs(300, externallyPowered = true))
    }

    @Test
    fun idleDisconnectIsCappedOnBattery() {
        assertEquals(30, PowerPolicy.idleDisconnectSecs(300, externallyPowered = false))
        // A shorter configured window is never lengthened by the cap.
        assertEquals(15, PowerPolicy.idleDisconnectSecs(15, externallyPowered = false))
    }

    @Test
    fun idleDisconnectHasAFloor() {
        assertEquals(10, PowerPolicy.idleDisconnectSecs(0, externallyPowered = true))
        assertEquals(10, PowerPolicy.idleDisconnectSecs(-5, externallyPowered = false))
    }

    @Test
    fun idleDeadlineCanExpireWhileTheDeviceIsAsleep() {
        val deadline = IdleDisconnectDeadline()
        assertEquals(10_000L, deadline.schedule(nowMs = 0L, timeoutSecs = 10))

        // The first check after the device wakes can be later than the timer.
        assertFalse(deadline.hasExpired(nowMs = 9_999L))
        assertTrue(deadline.hasExpired(nowMs = 65_000L))

        deadline.clear()
        assertFalse(deadline.hasExpired(nowMs = 65_000L))
        assertEquals(10_000L, deadline.schedule(nowMs = 70_000L, timeoutSecs = 10))
        assertFalse(deadline.hasExpired(nowMs = 79_999L))
    }

    @Test
    fun powerChangeKeepsTheOriginalIdleStartTime() {
        val deadline = IdleDisconnectDeadline()
        deadline.schedule(nowMs = 1_000L, timeoutSecs = 300)

        assertEquals(10_000L, deadline.schedule(nowMs = 21_000L, timeoutSecs = 30))
        assertTrue(deadline.hasExpired(nowMs = 31_000L))
        assertEquals(0L, deadline.schedule(nowMs = 32_000L, timeoutSecs = 30))
    }
}
