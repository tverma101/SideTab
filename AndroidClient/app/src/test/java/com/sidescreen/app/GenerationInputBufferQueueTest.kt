package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class GenerationInputBufferQueueTest {
    @Test
    fun preservesFifoOrderingAndGrowsPastInitialCapacityAcrossWrapAround() {
        val queue = GenerationInputBufferQueue(initialCapacity = 4)
        queue.reset(1L)

        // Advance head to exercise ring wrap-around before growth.
        assertTrue(queue.offer(1L, 10))
        assertTrue(queue.offer(1L, 11))
        assertEquals(10, queue.pollNow(1L))
        assertEquals(11, queue.pollNow(1L))

        // Offer 10 entries to force wrap-around + multiple ring growths.
        for (i in 0 until 10) {
            assertTrue(queue.offer(1L, 100 + i))
        }
        assertEquals(10, queue.size)
        assertEquals(10, queue.sizeForGeneration(1L))
        assertTrue(queue.hasAvailable(1L))

        for (i in 0 until 10) {
            assertEquals(100 + i, queue.pollNow(1L))
        }
        assertEquals(GenerationInputBufferQueue.NO_BUFFER, queue.pollNow(1L))
        assertFalse(queue.hasAvailable(1L))
        assertEquals(0, queue.size)
    }

    @Test
    fun rejectsStaleGenerationOffersAndPolls() {
        val queue = GenerationInputBufferQueue()
        queue.reset(2L)

        assertFalse(queue.offer(1L, 7))
        assertEquals(0, queue.size)

        assertTrue(queue.offer(2L, 3))
        assertFalse(queue.hasAvailable(1L))
        assertEquals(0, queue.sizeForGeneration(1L))
        assertEquals(GenerationInputBufferQueue.NO_BUFFER, queue.pollNow(1L))

        assertTrue(queue.hasAvailable(2L))
        assertEquals(3, queue.pollNow(2L))
    }

    @Test
    fun resetImmediatelyWakesBlockedPollAwait() {
        val queue = GenerationInputBufferQueue()
        queue.reset(5L)

        val started = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val result = AtomicInteger(-99)
        val elapsedMs = AtomicLong(-1L)

        val waiter =
            Thread {
                started.countDown()
                val t0 = System.nanoTime()
                result.set(queue.pollAwait(5L, TimeUnit.SECONDS.toNanos(5)))
                elapsedMs.set(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0))
                finished.countDown()
            }
        waiter.start()
        assertTrue(started.await(1, TimeUnit.SECONDS))
        Thread.sleep(30)

        queue.reset(6L)
        assertTrue(finished.await(1, TimeUnit.SECONDS))
        assertEquals(GenerationInputBufferQueue.NO_BUFFER, result.get())
        assertTrue("reset must wake blocked poll promptly (took ${elapsedMs.get()}ms)", elapsedMs.get() < 500L)
    }

    @Test
    fun pollAwaitReceivesLateOfferAndTimesOutCleanlyWhenEmpty() {
        val queue = GenerationInputBufferQueue()
        queue.reset(9L)

        assertEquals(
            GenerationInputBufferQueue.NO_BUFFER,
            queue.pollAwait(9L, TimeUnit.MILLISECONDS.toNanos(15)),
        )

        val result = AtomicInteger(-99)
        val done = CountDownLatch(1)
        val waiter =
            Thread {
                result.set(queue.pollAwait(9L, TimeUnit.SECONDS.toNanos(2)))
                done.countDown()
            }
        waiter.start()
        Thread.sleep(25)
        assertTrue(queue.offer(9L, 42))

        assertTrue(done.await(1, TimeUnit.SECONDS))
        assertEquals(42, result.get())
    }

    @Test
    fun ignoresStaleOrDuplicateResetSoRebuiltGenerationCannotRegress() {
        val queue = GenerationInputBufferQueue()
        queue.reset(3L)
        assertTrue(queue.offer(3L, 11))

        // Out-of-order reset from an earlier generation (e.g., delayed
        // signalFailure racing a rebuild) or duplicate reset must be a no-op.
        queue.reset(2L)
        queue.reset(3L)

        assertTrue(queue.offer(3L, 12))
        assertEquals(2, queue.sizeForGeneration(3L))
        assertEquals(11, queue.pollNow(3L))
        assertEquals(12, queue.pollNow(3L))
        assertFalse(queue.offer(2L, 99))
    }
}
