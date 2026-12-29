package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.Closeable
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class HostRaceTest {
    private class FakeConnection(val host: Int) : Closeable {
        val closed = CountDownLatch(1)

        override fun close() = closed.countDown()
    }

    @Test
    fun aHealthyFirstAddressWinsBeforeAnotherIsOpened() {
        val attempts = AtomicInteger()
        val outcome =
            HostRace.run(3, staggerMs = 2_000, isCancelled = { false }) { index, _ ->
                attempts.incrementAndGet()
                FakeConnection(index)
            }

        assertEquals(0, outcome.winnerIndex)
        assertEquals(1, attempts.get())
        assertFalse(outcome.connection!!.closed.await(50, TimeUnit.MILLISECONDS))
    }

    @Test
    fun aFailedAddressStartsTheNextOneAtOnce() {
        val startedAt = System.nanoTime()
        val outcome =
            HostRace.run(3, staggerMs = 10_000, isCancelled = { false }) { index, _ ->
                if (index < 2) throw IOException("dead address")
                FakeConnection(index)
            }

        assertEquals(2, outcome.winnerIndex)
        assertEquals(setOf(0, 1), outcome.failed)
        assertTrue(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt) < 5_000)
    }

    @Test
    fun aSlowDeadAddressDoesNotHoldUpALiveOne() {
        val release = CountDownLatch(1)
        val outcome =
            HostRace.run(2, staggerMs = 20, isCancelled = { false }) { index, _ ->
                if (index == 0) {
                    release.await(10, TimeUnit.SECONDS)
                    throw IOException("timed out")
                }
                FakeConnection(index)
            }
        release.countDown()

        assertEquals(1, outcome.winnerIndex)
        // The slow address was not proven dead, so the caller may still try it.
        assertTrue(outcome.failed.isEmpty())
    }

    @Test
    fun aConnectionThatArrivesAfterTheRaceIsClosed() {
        val release = CountDownLatch(1)
        val late = FakeConnection(0)
        val sawAbandoned = AtomicBoolean()
        val outcome =
            HostRace.run(2, staggerMs = 20, isCancelled = { false }) { index, abandoned ->
                if (index == 0) {
                    release.await(10, TimeUnit.SECONDS)
                    sawAbandoned.set(abandoned())
                    late
                } else {
                    FakeConnection(index)
                }
            }
        release.countDown()

        assertEquals(1, outcome.winnerIndex)
        assertTrue("the losing socket leaked", late.closed.await(5, TimeUnit.SECONDS))
        assertTrue(sawAbandoned.get())
        assertEquals(1L, outcome.connection!!.closed.count)
    }

    @Test
    fun everyAddressFailingEndsTheRace() {
        val outcome =
            HostRace.run<FakeConnection>(3, staggerMs = 5, isCancelled = { false }) { _, _ ->
                throw IOException("dead address")
            }

        assertNull(outcome.connection)
        assertEquals(setOf(0, 1, 2), outcome.failed)
    }

    @Test
    fun cancellingEndsTheRaceWithoutWaitingForTheSocket() {
        val release = CountDownLatch(1)
        val outcome =
            HostRace.run<FakeConnection>(1, staggerMs = 5, isCancelled = { true }) { _, _ ->
                release.await(10, TimeUnit.SECONDS)
                throw IOException("dead address")
            }
        release.countDown()

        assertNull(outcome.connection)
    }
}
