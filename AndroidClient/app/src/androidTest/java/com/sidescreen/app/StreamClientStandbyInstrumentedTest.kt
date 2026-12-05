package com.sidescreen.app

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class StreamClientStandbyInstrumentedTest {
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
