package com.sidescreen.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WifiIdlePolicyTest {
    @Test
    fun `releases when the power policy no longer requests the lock`() {
        assertFalse(
            WifiIdlePolicy.shouldHold(
                nowNs = 1_000_000_000L,
                lastActivityNs = 1_000_000_000L,
                requested = false,
            ),
        )
    }

    @Test
    fun `holds for a fresh session with no timestamp yet`() {
        assertTrue(
            WifiIdlePolicy.shouldHold(
                nowNs = 5_000_000_000L,
                lastActivityNs = 0L,
                requested = true,
            ),
        )
    }

    @Test
    fun `holds while frames are arriving`() {
        assertTrue(
            WifiIdlePolicy.shouldHold(
                nowNs = 10_100_000_000L,
                lastActivityNs = 10_000_000_000L,
                requested = true,
            ),
        )
    }

    @Test
    fun `holds through the tail then releases on a still desktop`() {
        val last = 10_000_000_000L
        assertTrue(
            WifiIdlePolicy.shouldHold(
                nowNs = last + WifiIdlePolicy.IDLE_RELEASE_NS - 1,
                lastActivityNs = last,
                requested = true,
            ),
        )
        assertFalse(
            WifiIdlePolicy.shouldHold(
                nowNs = last + WifiIdlePolicy.IDLE_RELEASE_NS,
                lastActivityNs = last,
                requested = true,
            ),
        )
    }

    @Test
    fun `a backwards clock never releases a live stream`() {
        assertTrue(
            WifiIdlePolicy.shouldHold(
                nowNs = 1_000_000_000L,
                lastActivityNs = 9_000_000_000L,
                requested = true,
            ),
        )
    }
}
