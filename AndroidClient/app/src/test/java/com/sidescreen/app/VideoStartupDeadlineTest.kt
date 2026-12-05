package com.sidescreen.app

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.EOFException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.util.concurrent.atomic.AtomicBoolean

class VideoStartupDeadlineTest {
    @Test(timeout = 5000)
    fun controlBytesDoNotPreventClosingAStreamThatNeverStarts() {
        runBlocking {
            withContext(Dispatchers.IO) {
                ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { listener ->
                    Socket(listener.inetAddress, listener.localPort).use { client ->
                        listener.accept().use { peer ->
                            peer.getOutputStream().write(byteArrayOf(1, 5))
                            peer.getOutputStream().flush()

                            val timedOut = AtomicBoolean()
                            val readControlBytes = AtomicBoolean()
                            val failure =
                                runCatching {
                                    withVideoStartupDeadline(client, 750, { timedOut.set(true) }) {
                                        val input = client.getInputStream()
                                        assertTrue(input.read() == 1 && input.read() == 5)
                                        readControlBytes.set(true)
                                        if (input.read() == -1) throw EOFException()
                                    }
                                }.exceptionOrNull()

                            assertTrue(readControlBytes.get())
                            assertTrue(timedOut.get())
                            assertTrue(client.isClosed)
                            assertTrue(failure is SocketException || failure is EOFException)
                        }
                    }
                }
            }
        }
    }

    @Test(timeout = 5000)
    fun aSyncFrameDisarmsTheDeadlineForAnIdleStream() {
        runBlocking {
            withContext(Dispatchers.IO) {
                ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { listener ->
                    Socket(listener.inetAddress, listener.localPort).use { client ->
                        listener.accept().use { peer ->
                            val peerOutput = peer.getOutputStream()
                            peerOutput.write(1)
                            peerOutput.flush()

                            val timedOut = AtomicBoolean()
                            withVideoStartupDeadline(client, 750, { timedOut.set(true) }) { markStarted ->
                                val input = client.getInputStream()
                                assertTrue(input.read() == 1)
                                assertTrue(markStarted())
                                delay(950)
                                assertFalse(client.isClosed)
                                assertFalse(timedOut.get())

                                peerOutput.write(6)
                                peerOutput.flush()
                                assertTrue(input.read() == 6)
                            }
                        }
                    }
                }
            }
        }
    }
}
