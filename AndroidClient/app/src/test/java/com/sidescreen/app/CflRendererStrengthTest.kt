package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Test

class CflRendererStrengthTest {
    @Test
    fun strengthIsClampedToTheUnitRange() {
        assertEquals(0f, sanitizeCflStrength(-1f), 0f)
        assertEquals(0f, sanitizeCflStrength(0f), 0f)
        assertEquals(0.5f, sanitizeCflStrength(0.5f), 0f)
        assertEquals(1f, sanitizeCflStrength(1f), 0f)
        assertEquals(1f, sanitizeCflStrength(2f), 0f)
    }

    @Test
    fun nonFiniteStrengthFallsBackToTheDefault() {
        assertEquals(0.15f, sanitizeCflStrength(Float.NaN), 0f)
        assertEquals(0.15f, sanitizeCflStrength(Float.POSITIVE_INFINITY), 0f)
        assertEquals(0.15f, sanitizeCflStrength(Float.NEGATIVE_INFINITY), 0f)
    }
}
