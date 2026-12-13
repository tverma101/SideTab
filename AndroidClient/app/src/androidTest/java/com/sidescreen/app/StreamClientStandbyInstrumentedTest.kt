package com.sidescreen.app

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class StreamClientStandbyInstrumentedTest {
    @Test
    fun wirelessUsesTheAlternateAddressAfterARejectedOrInterruptedHandshake() {
        for (firstReply in listOf(byteArrayOf(0x53, 0x53, 0x57, 0x52, 1), byteArrayOf(0x53, 0x53))) {
            runBlocking(Dispatchers.IO) {
                val firstHost = InetAddress.getByName("127.0.0.1")
                val secondHost = InetAddress.getByName("127.0.0.2")
                ServerSocket(0, 1, firstHost).use { primary ->
                    ServerSocket(primary.localPort, 1, secondHost).use { alternate ->
                        primary.soTimeout = 4_000
                        alternate.soTimeout = 4_000
                        val client = StreamClient(
                            "127.0.0.1", primary.localPort, alternateHosts = listOf("127.0.0.2"), isWirelessSession = true,
                        )
                        val ready = LinkedBlockingQueue<String>()
                        client.onConnectionStatus = { if (it) ready.add(client.connectedHost ?: "") }
                        val connection = launch { client.connectWireless(ByteArray(32), "Test") }
                        try {
                            primary.accept().use { peer ->
                                peer.soTimeout = 4_000
                                DataInputStream(peer.getInputStream()).readFully(ByteArray(41))
                                peer.getOutputStream().write(firstReply)
                                peer.shutdownOutput()
                            }
                            alternate.accept().use { peer ->
                                peer.soTimeout = 4_000
                                DataInputStream(peer.getInputStream()).readFully(ByteArray(41))
                                peer.getOutputStream().write(byteArrayOf(0x53, 0x53, 0x57, 0x52, 0, 17))
                                assertEquals("127.0.0.2", ready.poll(4, TimeUnit.SECONDS))
                            }
                        } finally {
                            client.disconnect()
                            connection.join()
                        }
                    }
                }
            }
        }
    }

    @Test
    fun acceptedUsbSocketThatClosesBeforeStartupNeverReportsConnected() {
        runBlocking(Dispatchers.IO) {
            val loopback = InetAddress.getByName("127.0.0.1")
            ServerSocket(0, 1, loopback).use { listener ->
                ServerSocket(0, 1, loopback).use { control ->
                    listener.soTimeout = 3_000
                    val client = StreamClient(loopback.hostAddress!!, listener.localPort, controlPort = control.localPort)
                    val statuses = LinkedBlockingQueue<Boolean>()
                    client.onConnectionStatus = { statuses.add(it) }
                    val result = async { runCatching { client.connect() } }
                    try {
                        listener.accept().use { peer ->
                            peer.soTimeout = 3_000
                            assertEquals(16, DataInputStream(peer.getInputStream()).readUnsignedByte())
                            // Keep the read half open so the unread capability
                            // bytes do not turn this early EOF into a reset.
                            peer.shutdownOutput()
                            val failure = result.await().exceptionOrNull()
                            assertTrue("Expected early EOF, got $failure", failure is EOFException)
                        }
                        assertEquals(listOf(false), statuses.toList())
                    } finally {
                        client.disconnect()
                        result.join()
                    }
                }
            }
        }
    }

    @Test
    fun standbyAndWakeRequireAFreshSyncFrame() {
        runBlocking(Dispatchers.IO) {
            val loopback = InetAddress.getByName("127.0.0.1")
            ServerSocket(0, 1, loopback).use { listener ->
                ServerSocket(0, 1, loopback).use { control ->
                    listener.soTimeout = 3_000
                    val client = StreamClient(loopback.hostAddress!!, listener.localPort, controlPort = control.localPort)
                    val events = LinkedBlockingQueue<String>()
                    client.onConnectionStatus = { events.add("connected:$it") }
                    client.onHostVideoStandbyChanged = { events.add("idle:$it") }
                    client.onFrameReceived = { data, _, _, keyframe -> events.add("frame:${data[0]}:$keyframe") }
                    val connection = launch { client.connect() }
                    try {
                        listener.accept().use { peer ->
                            peer.soTimeout = 3_000
                            assertEquals(16, DataInputStream(peer.getInputStream()).readUnsignedByte())
                            DataOutputStream(peer.getOutputStream()).run {
                                writeByte(17)
                                writeFrame(0x11, sync = true)
                                writeByte(18)
                                writeFrame(0x22, sync = false)
                                writeFrame(0x33, sync = true)
                                flush()
                            }
                            val expected = listOf("connected:true", "idle:true", "idle:false", "frame:51:true")
                            val actual = List(expected.size) { events.poll(3, TimeUnit.SECONDS) }
                            assertEquals(expected, actual)
                        }
                    } finally {
                        client.disconnect()
                        connection.join()
                    }
                }
            }
        }
    }

    private fun DataOutputStream.writeFrame(value: Int, sync: Boolean) {
        writeByte(6)
        writeInt(1)
        writeByte(if (sync) 1 else 0)
        writeLong(0)
        writeByte(value)
    }
}
