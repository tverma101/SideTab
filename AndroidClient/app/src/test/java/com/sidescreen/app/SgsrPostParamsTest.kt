package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SgsrPostParamsTest {
    @Test
    fun defaultsMatchTheRendererDefaults() {
        val params = SgsrPostParams()
        assertEquals(SgsrRenderer.Mode.SGSR1, params.mode)
        assertEquals(0.8f, params.sharpness, 0f)
        assertEquals(8.0f / 255.0f, params.edgeThreshold, 1e-6f)
        assertFalse(params.consumePendingIfDirty())
    }

    @Test
    fun modeAndSgsrParamsAreAppliedTogetherOnConsume() {
        val params = SgsrPostParams()
        params.setMode(SgsrRenderer.Mode.SGSR1)
        assertTrue(params.isDirty)
        assertTrue(params.setSharpness(0.7f))
        assertTrue(params.setEdgeThreshold(0.05f))
        assertTrue(params.consumePendingIfDirty())
        assertFalse(params.isDirty)
        assertEquals(SgsrRenderer.Mode.SGSR1, params.mode)
        assertEquals(0.7f, params.sharpness, 0f)
        assertEquals(0.05f, params.edgeThreshold, 0f)
        assertFalse(params.consumePendingIfDirty())
    }

    @Test
    fun casSharpnessIsAUniformUpdateWithoutRecompile() {
        val params = SgsrPostParams()
        params.setMode(SgsrRenderer.Mode.CAS)
        assertTrue(params.consumePendingIfDirty())
        assertTrue(params.setSharpness(0.4f))
        assertEquals(0.4f, params.sharpness, 0f)
        assertFalse(params.isDirty)
        assertFalse(params.consumePendingIfDirty())
        assertFalse(params.setEdgeThreshold(0.02f))
        assertEquals(0.02f, params.edgeThreshold, 0f)
        assertFalse(params.consumePendingIfDirty())
    }

    @Test
    fun bridgeSharpnessDoesNotRequestARedraw() {
        val params = SgsrPostParams()
        params.setMode(SgsrRenderer.Mode.BRIDGE_ONLY)
        assertTrue(params.consumePendingIfDirty())
        assertFalse(params.setSharpness(0.3f))
        assertEquals(0.3f, params.sharpness, 0f)
        assertFalse(params.setEdgeThreshold(0.01f))
        assertEquals(0.01f, params.edgeThreshold, 0f)
        assertFalse(params.consumePendingIfDirty())
    }

    @Test
    fun nonFiniteValuesAreIgnored() {
        val params = SgsrPostParams()
        assertFalse(params.setSharpness(Float.NaN))
        assertFalse(params.setSharpness(Float.POSITIVE_INFINITY))
        assertFalse(params.setEdgeThreshold(Float.NaN))
        assertEquals(0.8f, params.sharpness, 0f)
        assertEquals(8.0f / 255.0f, params.edgeThreshold, 1e-6f)
        assertFalse(params.consumePendingIfDirty())
    }

    @Test
    fun pendingModeSelectsWhichSetterPathIsUsed() {
        val params = SgsrPostParams()
        // Current mode is SGSR1, but a pending switch to CAS makes sharpness a
        // uniform update and edge threshold a plain field update.
        params.setMode(SgsrRenderer.Mode.CAS)
        assertTrue(params.setSharpness(0.25f))
        assertFalse(params.setEdgeThreshold(0.04f))
        assertTrue(params.consumePendingIfDirty())
        assertEquals(SgsrRenderer.Mode.CAS, params.mode)
        assertEquals(0.25f, params.sharpness, 0f)
        assertEquals(0.04f, params.edgeThreshold, 0f)
    }

    @Test
    fun repeatedSgsrUpdatesCoalesceToTheLatestValue() {
        val params = SgsrPostParams()
        assertTrue(params.setSharpness(0.2f))
        assertTrue(params.isDirty)
        assertTrue(params.setSharpness(0.9f))
        assertTrue(params.setEdgeThreshold(0.01f))
        assertTrue(params.setEdgeThreshold(0.09f))
        assertTrue(params.consumePendingIfDirty())
        assertFalse(params.isDirty)
        assertEquals(0.9f, params.sharpness, 0f)
        assertEquals(0.09f, params.edgeThreshold, 0f)
    }
}
