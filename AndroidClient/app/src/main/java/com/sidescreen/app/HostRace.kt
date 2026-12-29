package com.sidescreen.app

import java.io.Closeable
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Opens a connection to the first of several addresses that answers.
 *
 * A paired Mac is remembered under every address it has had. Trying them in
 * turn cost about 2.3 s per dead address and route, so one failed round took
 * 13 s. Here the next address starts as soon as the previous one fails, or
 * after [staggerMs] if it is merely slow. The head start matters: a healthy
 * first address wins before a second connection to the same Mac is opened.
 */
internal object HostRace {
    class Outcome<S>(
        val winnerIndex: Int?,
        val connection: S?,
        val failed: Set<Int>,
    )

    /**
     * [attempt] blocks, and throws when its address does not answer. It should
     * give up early once `abandoned` returns true. A connection that arrives
     * after the race is settled is passed to [discard].
     */
    fun <S : Closeable> run(
        count: Int,
        staggerMs: Long,
        isCancelled: () -> Boolean,
        discard: (S) -> Unit = { it.close() },
        attempt: (index: Int, abandoned: () -> Boolean) -> S,
    ): Outcome<S> {
        val lock = Any()
        var settled = false
        val results = LinkedBlockingQueue<Pair<Int, S?>>()
        val failed = mutableSetOf<Int>()
        var started = 0

        fun startNext() {
            val index = started++
            thread(isDaemon = true, name = "HostRace-$index") {
                val connection =
                    runCatching { attempt(index) { synchronized(lock) { settled } } }.getOrNull()
                val delivered =
                    synchronized(lock) {
                        if (!settled) results.add(index to connection)
                        !settled
                    }
                if (!delivered && connection != null) runCatching { discard(connection) }
            }
        }

        fun settle(winnerIndex: Int?, connection: S?): Outcome<S> {
            val late =
                synchronized(lock) {
                    settled = true
                    results.mapNotNull { it.second }.also { results.clear() }
                }
            late.forEach { runCatching { discard(it) } }
            return Outcome(winnerIndex, connection, failed)
        }

        if (count <= 0) return settle(null, null)
        startNext()
        while (true) {
            val moreToStart = started < count
            val result = results.poll(if (moreToStart) staggerMs else CANCEL_POLL_MS, TimeUnit.MILLISECONDS)
            if (isCancelled()) {
                result?.second?.let { runCatching { discard(it) } }
                return settle(null, null)
            }
            if (result == null) {
                if (moreToStart) startNext()
                continue
            }
            val (index, connection) = result
            if (connection != null) return settle(index, connection)
            failed += index
            if (moreToStart) {
                startNext()
            } else if (failed.size == count) {
                return settle(null, null)
            }
        }
    }

    private const val CANCEL_POLL_MS = 100L
}
