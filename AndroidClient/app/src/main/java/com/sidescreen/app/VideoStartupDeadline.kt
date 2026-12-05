package com.sidescreen.app

import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean

/** Bounds a new transport waiting for its first complete sync frame. */
internal suspend fun <T> withVideoStartupDeadline(
    socket: Socket,
    timeoutMs: Long,
    onTimeout: () -> Unit,
    read: suspend (markStarted: () -> Boolean) -> T,
): T = coroutineScope {
    val awaitingStartup = AtomicBoolean(true)
    val deadline = launch(start = CoroutineStart.UNDISPATCHED) {
        delay(timeoutMs)
        if (awaitingStartup.compareAndSet(true, false)) {
            runCatching { socket.close() }
            onTimeout()
        }
    }
    try {
        read {
            val started = awaitingStartup.compareAndSet(true, false)
            if (started) deadline.cancel()
            started
        }
    } finally {
        deadline.cancel()
    }
}
