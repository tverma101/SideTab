package com.sidescreen.app

import org.junit.Assert.assertNotEquals
import org.junit.Test

class MainActivityChecklistTest {
    @Test
    fun checklistSignatureChangesWhenAnyDisplayedPrerequisiteChanges() {
        val base =
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = null,
                readiness = ConnectionReadinessState.SERVER_UNCHECKED,
            )
        assertNotEquals(
            base,
            checklistUiSignature(
                developerModeEnabled = false,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = null,
                readiness = ConnectionReadinessState.LOCAL_SETUP_REQUIRED,
            ),
        )
        assertNotEquals(
            base,
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = false,
                usbConnected = true,
                macServerAvailable = null,
                readiness = ConnectionReadinessState.LOCAL_SETUP_REQUIRED,
            ),
        )
        assertNotEquals(
            base,
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = false,
                macServerAvailable = null,
                readiness = ConnectionReadinessState.LOCAL_SETUP_REQUIRED,
            ),
        )
        assertNotEquals(
            base,
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = true,
                readiness = ConnectionReadinessState.READY,
            ),
        )
        assertNotEquals(
            base,
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = false,
                readiness = ConnectionReadinessState.SERVER_UNAVAILABLE,
            ),
        )
    }

    @Test
    fun identicalChecklistStateProducesTheSameSignature() {
        val first =
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = true,
                readiness = ConnectionReadinessState.READY,
            )
        val second =
            checklistUiSignature(
                developerModeEnabled = true,
                adbEnabled = true,
                usbConnected = true,
                macServerAvailable = true,
                readiness = ConnectionReadinessState.READY,
            )
        org.junit.Assert.assertEquals(first, second)
    }
}
