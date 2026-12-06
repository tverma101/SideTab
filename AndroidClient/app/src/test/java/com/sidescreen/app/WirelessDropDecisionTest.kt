package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Test

class WirelessDropDecisionTest {
    @Test
    fun choosesActionBasedOnPairingAndRecoveryState() {
        assertEquals(
            WirelessDropDecision.Action.NO_PAIRING,
            WirelessDropDecision.forDrop(hasPairing = false, recoveryArmed = true, recoveryInFlight = false),
        )
        assertEquals(
            WirelessDropDecision.Action.AWAIT_PENDING_RECOVERY,
            WirelessDropDecision.forDrop(hasPairing = true, recoveryArmed = false, recoveryInFlight = true),
        )
        assertEquals(
            WirelessDropDecision.Action.START_RECOVERY,
            WirelessDropDecision.forDrop(hasPairing = true, recoveryArmed = true, recoveryInFlight = false),
        )
        assertEquals(
            WirelessDropDecision.Action.SHOW_REPAIR,
            WirelessDropDecision.forDrop(hasPairing = true, recoveryArmed = false, recoveryInFlight = false),
        )
    }
}
