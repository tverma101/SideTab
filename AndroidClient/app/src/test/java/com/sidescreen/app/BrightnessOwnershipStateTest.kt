package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BrightnessOwnershipStateTest {
    @Test
    fun ignoresCommandsWhenNotPresentingForegroundStream() {
        val state = BrightnessOwnershipState()
        assertEquals(
            BrightnessOwnershipState.Target.IGNORE,
            state.chooseTarget(canApply = false, canWriteSystemSettings = true),
        )
        assertEquals(
            BrightnessOwnershipState.Target.IGNORE,
            state.chooseTarget(canApply = false, canWriteSystemSettings = false),
        )
    }

    @Test
    fun selectsSystemWhenWriteSettingsGrantedAndWindowOtherwise() {
        val state = BrightnessOwnershipState()
        assertEquals(
            BrightnessOwnershipState.Target.SYSTEM,
            state.chooseTarget(canApply = true, canWriteSystemSettings = true),
        )
        assertEquals(
            BrightnessOwnershipState.Target.WINDOW,
            state.chooseTarget(canApply = true, canWriteSystemSettings = false),
        )
    }

    @Test
    fun capturesBaselineOnlyOnceAndClearsOnRestore() {
        val state = BrightnessOwnershipState()
        val initial = SystemBrightnessSnapshot(mode = 1, brightness = 180)
        state.recordSystemBaselineIfNeeded(initial)
        state.recordSystemBaselineIfNeeded(SystemBrightnessSnapshot(mode = 0, brightness = 40))
        state.markWindowOverrideApplied()

        assertEquals(initial, state.capturedSystemSnapshot)
        assertTrue(state.windowOverrideActive)

        val (restoredSnapshot, hadWindow) = state.consumeRestore()
        assertEquals(initial, restoredSnapshot)
        assertTrue(hadWindow)
        assertNull(state.capturedSystemSnapshot)
        assertFalse(state.windowOverrideActive)

        val (secondSnapshot, secondWindow) = state.consumeRestore()
        assertNull(secondSnapshot)
        assertFalse(secondWindow)
    }

    @Test
    fun restoreInvalidatesAnInFlightWindowApply() {
        val state = BrightnessOwnershipState()
        val applyGeneration = state.markWindowOverrideApplied()
        assertTrue(state.isCurrentGeneration(applyGeneration))

        state.consumeRestore()

        assertFalse(state.isCurrentGeneration(applyGeneration))
        assertFalse(state.windowOverrideActive)
    }

    @Test
    fun aNewWindowApplySupersedesAPendingRestore() {
        val state = BrightnessOwnershipState()
        state.markWindowOverrideApplied()
        state.consumeRestore()

        val newGeneration = state.markWindowOverrideApplied()

        assertTrue(state.isCurrentGeneration(newGeneration))
        assertTrue(state.windowOverrideActive)
    }

    @Test
    fun windowBrightnessClampsIntoSafePositiveRange() {
        assertEquals(0.01f, BrightnessOwnershipState.windowBrightnessFor(-10), 0.0001f)
        assertEquals(0.01f, BrightnessOwnershipState.windowBrightnessFor(0), 0.0001f)
        assertEquals(1.0f, BrightnessOwnershipState.windowBrightnessFor(255), 0.0001f)
        assertEquals(1.0f, BrightnessOwnershipState.windowBrightnessFor(500), 0.0001f)
    }
}
