package com.sidescreen.app

import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.IOException
import java.net.Socket
import java.net.SocketTimeoutException

internal enum class VideoStartupSignal { SYNC_FRAME, HOST_IDLE, HOST_ACTIVE }

private enum class VideoStartupState { AWAITING_SYNC, STREAMING, HOST_IDLE, EXPIRED, CLOSED }

/** A host standby suspends the keyframe deadline; wake starts a fresh one. */
internal suspend fun <T> withStandbyAwareVideoStartupDeadline(
    socket: Socket,
    timeoutMs: Long,
    onTimeout: () -> Unit,
    read: suspend (onSignal: (VideoStartupSignal) -> Boolean) -> T,
): T = coroutineScope {
    val lock = Any()
    var state = VideoStartupState.AWAITING_SYNC
    var revision = 0L
    var deadline: Job? = null

    // The caller holds lock. The revision also fences a cancelled timer that
    // has already returned from delay and is waiting to acquire the lock.
    fun arm() {
        val armedRevision = ++revision
        deadline = launch(start = CoroutineStart.UNDISPATCHED) {
            delay(timeoutMs)
            val expired = synchronized(lock) {
                if (state != VideoStartupState.AWAITING_SYNC || revision != armedRevision) {
                    false
                } else {
                    state = VideoStartupState.EXPIRED
                    true
                }
            }
            if (expired) {
                runCatching { socket.close() }
                onTimeout()
            }
        }
    }

    synchronized(lock) { arm() }
    try {
        read { signal ->
            synchronized(lock) {
                if (state == VideoStartupState.EXPIRED || state == VideoStartupState.CLOSED) {
                    return@synchronized false
                }
                when (signal) {
                    VideoStartupSignal.SYNC_FRAME -> {
                        if (state == VideoStartupState.HOST_IDLE) return@synchronized false
                        state = VideoStartupState.STREAMING
                        deadline?.cancel()
                    }
                    VideoStartupSignal.HOST_IDLE -> {
                        state = VideoStartupState.HOST_IDLE
                        deadline?.cancel()
                    }
                    VideoStartupSignal.HOST_ACTIVE -> {
                        if (state == VideoStartupState.HOST_IDLE) {
                            state = VideoStartupState.AWAITING_SYNC
                            arm()
                        }
                    }
                }
                true
            }
        }
    } catch (error: IOException) {
        if (synchronized(lock) { state == VideoStartupState.EXPIRED }) {
            throw SocketTimeoutException("Video startup timed out waiting for a sync frame").apply {
                initCause(error)
            }
        }
        throw error
    } finally {
        synchronized(lock) {
            state = VideoStartupState.CLOSED
            deadline?.cancel()
        }
    }
}
