package com.sidescreen.app

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test

class SgsrRendererModeTest {
    @Test
    fun modeParsingIsLocaleIndependent() {
        val previous = Locale.getDefault()
        try {
            Locale.setDefault(Locale.forLanguageTag("tr-TR"))
            assertEquals(SgsrRenderer.Mode.BRIDGE_ONLY, SgsrRenderer.Mode.from("bridge"))
            assertEquals(SgsrRenderer.Mode.SGSR1, SgsrRenderer.Mode.from("sgsr"))
            assertEquals(SgsrRenderer.Mode.CAS, SgsrRenderer.Mode.from("cas"))
            assertEquals(SgsrRenderer.Mode.BRIDGE_ONLY, SgsrRenderer.Mode.from("BRIDGE_ONLY"))
        } finally {
            Locale.setDefault(previous)
        }
    }

    @Test
    fun unknownAndMissingModesFallBackToSgsr() {
        assertEquals(SgsrRenderer.Mode.SGSR1, SgsrRenderer.Mode.from(null))
        assertEquals(SgsrRenderer.Mode.SGSR1, SgsrRenderer.Mode.from(""))
        assertEquals(SgsrRenderer.Mode.SGSR1, SgsrRenderer.Mode.from("unknown"))
    }
}
