package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Test

class EndpointFormatTest {
    @Test
    fun formatsIpv4AndHostnamePlainly() {
        assertEquals("192.168.1.42:54321", EndpointFormat.of("192.168.1.42", 54321))
        assertEquals("my-mac.local:54321", EndpointFormat.of("  my-mac.local  ", 54321))
    }

    @Test
    fun bracketsBareIpv6LiteralsWithoutDoubleBracketing() {
        assertEquals("[fe80::1]:54321", EndpointFormat.of("fe80::1", 54321))
        assertEquals("[2603:1020::17e7]:54321", EndpointFormat.of("[2603:1020::17e7]", 54321))
    }
}
