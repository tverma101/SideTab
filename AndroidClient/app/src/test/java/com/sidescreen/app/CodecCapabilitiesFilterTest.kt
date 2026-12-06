package com.sidescreen.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CodecCapabilitiesFilterTest {
    @Test
    fun rejectsSecureTunneledAndBrokenHardwareHevcDecoders() {
        assertFalse(
            CodecCapabilities.isEligibleDecoder(
                isHardware = true,
                isBrokenHevc = false,
                requiresSecure = true,
                requiresTunneled = false,
            ),
        )
        assertFalse(
            CodecCapabilities.isEligibleDecoder(
                isHardware = true,
                isBrokenHevc = false,
                requiresSecure = false,
                requiresTunneled = true,
            ),
        )
        assertFalse(
            CodecCapabilities.isEligibleDecoder(
                isHardware = true,
                isBrokenHevc = true,
                requiresSecure = false,
                requiresTunneled = false,
            ),
        )
    }

    @Test
    fun acceptsWorkingHardwareAndSoftwareDecoders() {
        assertTrue(
            CodecCapabilities.isEligibleDecoder(
                isHardware = true,
                isBrokenHevc = false,
                requiresSecure = false,
                requiresTunneled = false,
            ),
        )
        assertTrue(
            CodecCapabilities.isEligibleDecoder(
                isHardware = false,
                isBrokenHevc = false,
                requiresSecure = false,
                requiresTunneled = false,
            ),
        )
    }
}
