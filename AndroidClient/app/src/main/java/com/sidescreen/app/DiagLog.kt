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

    @Volatile
    private var logFile: File? = null

    private val queueLock = Any()
    private val pendingLines = ArrayDeque<String>()
    private var drainScheduled = false

    // Accessed exclusively on logExecutor.
    private var openFile: File? = null
    private var openWriter: BufferedWriter? = null
    private var openFileBytes = 0L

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
            val batch =
                synchronized(queueLock) {
                    if (pendingLines.isEmpty()) {
                        drainScheduled = false
                        return
                    }
                    val count = minOf(MAX_BATCH_LINES, pendingLines.size)
                    ArrayList<String>(count).also { lines ->
                        repeat(count) { lines.add(pendingLines.removeFirst()) }
                    }
                }

            val file = logFile
            if (file == null) {
                closeWriter()
                continue
            }
            try {
                val writer = ensureWriter(file)
                for (line in batch) {
                    writer.write(line)
                    openFileBytes += line.length.toLong()
                }
                writer.flush()
                if (openFileBytes > MAX_LOG_SIZE) {
                    closeWriter()
                    rotateFile(file)
                }
            } catch (_: Exception) {
                // Diagnostics are best-effort and must never affect streaming.
                closeWriter()
            }
        }
    }

    private fun ensureWriter(file: File): BufferedWriter {
        val existing = openWriter
        if (existing != null && openFile == file && file.exists()) {
            return existing
        }
        closeWriter()
        if (file.exists() && file.length() > MAX_LOG_SIZE) {
            rotateFile(file)
        }
        val writer = BufferedWriter(OutputStreamWriter(FileOutputStream(file, true), Charsets.UTF_8))
        openFile = file
        openWriter = writer
        openFileBytes = if (file.exists()) file.length() else 0L
        return writer
    }

    private fun closeWriter() {
        runCatching { openWriter?.close() }
        openWriter = null
        openFile = null
        openFileBytes = 0L
    }

    private fun rotateFile(file: File) {
        val backup = File(file.parentFile, "diag.log.old")
        backup.delete()
        file.renameTo(backup)
    }
}
