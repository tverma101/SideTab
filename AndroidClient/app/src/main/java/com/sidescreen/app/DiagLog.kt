package com.sidescreen.app

import android.content.Context
import android.os.Process
import android.util.Log
import java.io.BufferedWriter
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStreamWriter
import java.util.ArrayDeque
import java.util.concurrent.Executors

/**
 * Shared diagnostic file logger for debugging on devices that suppress logcat.
 * File I/O is asynchronous, batched, and keeps a persistent append writer open
 * on [logExecutor] so normal logging does not pay an open/stat/close syscall
 * sequence per batch.
 */
object DiagLog {
    private const val TAG = "DiagLog"
    private const val LOG_FILE = "diag.log"
    private const val MAX_LOG_SIZE = 1_048_576L // 1MB
    private const val MAX_PENDING_LINES = 1024
    private const val MAX_BATCH_LINES = 256
    private const val FLUSH_INTERVAL_NS = 5_000_000_000L
    private const val EXISTS_CHECK_BATCH_INTERVAL = 32
    private const val EXISTS_CHECK_INTERVAL_NS = 5_000_000_000L

    /** Shared cadence for healthy periodic telemetry (matches MacHost's 15 s pipeline log). */
    const val PERIODIC_STATS_INTERVAL_NS = 15_000_000_000L

    /** Log slow control/video pongs immediately even inside the periodic window. */
    const val SLOW_PONG_THRESHOLD_MS = 25.0

    internal fun shouldLogPeriodic(
        nowNs: Long,
        lastLogNs: Long,
        intervalNs: Long = PERIODIC_STATS_INTERVAL_NS,
        force: Boolean = false,
    ): Boolean = force || lastLogNs == 0L || nowNs - lastLogNs >= intervalNs

    @Volatile
    private var logFile: File? = null

    private val queueLock = Any()
    private val pendingLines = ArrayDeque<String>()
    private var drainScheduled = false

    // Accessed exclusively on logExecutor.
    private var openFile: File? = null
    private var openWriter: BufferedWriter? = null
    private var openFileBytes = 0L
    private val drainBatch = ArrayList<String>(MAX_BATCH_LINES)
    private var batchesSinceExistsCheck = 0
    private var lastExistsCheckNs = 0L
    private var lastFlushNs = 0L

    private val logExecutor =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(
                {
                    runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND) }
                    runnable.run()
                },
                "DiagLogWriter",
            ).apply {
                isDaemon = true
                priority = Thread.MIN_PRIORITY
            }
        }

    /** Initialize with app context. File diagnostics are enabled in debug builds only. */
    fun init(context: Context) {
        logFile = if (BuildConfig.DEBUG) File(context.filesDir, LOG_FILE) else null
    }

    fun log(
        tag: String,
        msg: String,
    ) {
        if (!BuildConfig.DEBUG) return
        Log.d(tag, msg)
        if (logFile == null) return

        val line = "[${System.currentTimeMillis()}] $tag: $msg\n"
        val shouldSchedule =
            synchronized(queueLock) {
                // Diagnostics must never become an unbounded producer queue.
                // Preserve the newest context during a pathological burst.
                while (pendingLines.size >= MAX_PENDING_LINES) {
                    pendingLines.removeFirst()
                }
                pendingLines.addLast(line)
                if (drainScheduled) {
                    false
                } else {
                    drainScheduled = true
                    true
                }
            }
        if (shouldSchedule) {
            logExecutor.execute(::drainLoop)
        }
    }

    private fun drainLoop() {
        while (true) {
            drainBatch.clear()
            val queueDrainedEmpty: Boolean
            synchronized(queueLock) {
                if (pendingLines.isEmpty()) {
                    drainScheduled = false
                    return
                }
                val count = minOf(MAX_BATCH_LINES, pendingLines.size)
                repeat(count) { drainBatch.add(pendingLines.removeFirst()) }
                queueDrainedEmpty = pendingLines.isEmpty()
            }

            val file = logFile
            if (file == null) {
                drainBatch.clear()
                closeWriter()
                continue
            }
            try {
                val batchSize = drainBatch.size
                val nowNs = System.nanoTime()
                val writer = ensureWriter(file, nowNs)
                for (i in 0 until batchSize) {
                    val line = drainBatch[i]
                    writer.write(line)
                    openFileBytes += line.length.toLong()
                }
                val shouldRotate = openFileBytes > MAX_LOG_SIZE
                // Flush on idle (queue drained empty) so tail errors/state transitions
                // are persisted promptly and never lost in BufferedWriter, while still
                // batching up to MAX_BATCH_LINES during sustained bursts.
                if (shouldRotate ||
                    queueDrainedEmpty ||
                    batchSize >= MAX_BATCH_LINES ||
                    lastFlushNs == 0L ||
                    nowNs - lastFlushNs >= FLUSH_INTERVAL_NS
                ) {
                    writer.flush()
                    lastFlushNs = nowNs
                }
                if (shouldRotate) {
                    closeWriter()
                    rotateFile(file)
                }
            } catch (_: Exception) {
                // Diagnostics are best-effort and must never affect streaming.
                closeWriter()
            } finally {
                drainBatch.clear()
            }
        }
    }

    private fun ensureWriter(file: File, nowNs: Long): BufferedWriter {
        val existing = openWriter
        if (existing != null && openFile == file) {
            val withinBatchLimit = batchesSinceExistsCheck < EXISTS_CHECK_BATCH_INTERVAL
            val withinTimeLimit = lastExistsCheckNs != 0L && nowNs - lastExistsCheckNs < EXISTS_CHECK_INTERVAL_NS
            if (withinBatchLimit && withinTimeLimit) {
                batchesSinceExistsCheck++
                return existing
            }
            batchesSinceExistsCheck = 0
            lastExistsCheckNs = nowNs
            if (file.exists()) {
                return existing
            }
        }
        closeWriter()
        if (file.exists() && file.length() > MAX_LOG_SIZE) {
            rotateFile(file)
        }
        val writer = BufferedWriter(OutputStreamWriter(FileOutputStream(file, true), Charsets.UTF_8))
        openFile = file
        openWriter = writer
        openFileBytes = if (file.exists()) file.length() else 0L
        batchesSinceExistsCheck = 0
        lastExistsCheckNs = nowNs
        return writer
    }

    private fun closeWriter() {
        runCatching { openWriter?.close() }
        openWriter = null
        openFile = null
        openFileBytes = 0L
        batchesSinceExistsCheck = 0
        lastExistsCheckNs = 0L
        lastFlushNs = 0L
    }

    private fun rotateFile(file: File) {
        val backup = File(file.parentFile, "diag.log.old")
        backup.delete()
        file.renameTo(backup)
    }
}
