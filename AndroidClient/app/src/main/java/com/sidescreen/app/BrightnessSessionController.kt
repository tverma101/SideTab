package com.sidescreen.app

import android.content.Context
import android.provider.Settings
import android.view.Window
import android.view.WindowManager

internal data class SystemBrightnessSnapshot(
    val mode: Int,
    val brightness: Int,
)

/**
 * Pure ownership state machine for host-driven tablet brightness.
 *
 * Captures the tablet's pre-session system brightness mode and level once
 * before mutating `Settings.System`, and restores them when streaming stops,
 * backgrounds, enters standby, or destroys. Without `WRITE_SETTINGS`, falls
 * back to window-local brightness without mutating global settings.
 */
internal class BrightnessOwnershipState {
    enum class Target {
        IGNORE,
        SYSTEM,
        WINDOW,
    }

    var capturedSystemSnapshot: SystemBrightnessSnapshot? = null
        private set
    var windowOverrideActive: Boolean = false
        private set

    private var generation = 0L

    val currentGeneration: Long
        get() = generation

    fun isCurrentGeneration(candidate: Long): Boolean = candidate == generation

    fun chooseTarget(
        canApply: Boolean,
        canWriteSystemSettings: Boolean,
    ): Target =
        when {
            !canApply -> Target.IGNORE
            canWriteSystemSettings -> Target.SYSTEM
            else -> Target.WINDOW
        }

    fun recordSystemBaselineIfNeeded(snapshot: SystemBrightnessSnapshot?) {
        if (capturedSystemSnapshot == null && snapshot != null) {
            capturedSystemSnapshot = snapshot
        }
    }

    fun markWindowOverrideApplied(): Long {
        windowOverrideActive = true
        generation += 1
        return generation
    }

    fun consumeRestore(): Pair<SystemBrightnessSnapshot?, Boolean> {
        val snapshot = capturedSystemSnapshot
        val hadWindow = windowOverrideActive
        capturedSystemSnapshot = null
        windowOverrideActive = false
        generation += 1
        return snapshot to hadWindow
    }

    companion object {
        fun windowBrightnessFor(level: Int): Float {
            val clamped = level.coerceIn(0, 255)
            return (clamped / 255f).coerceIn(0.01f, 1.0f)
        }
    }
}

/**
 * Coordinates host BRIGHT commands with Android system/window brightness while
 * ensuring pre-session settings are always restored when SideTab is no longer
 * actively presenting a foreground stream.
 */
internal class BrightnessSessionController(
    private val context: Context,
    private val windowProvider: () -> Window?,
    private val runOnMain: (() -> Unit) -> Unit,
) {
    private val lock = Any()
    private val state = BrightnessOwnershipState()

    fun applyHostBrightness(
        value: Int,
        canApply: () -> Boolean,
    ) {
        if (!canApply()) return
        val level = value.coerceIn(0, 255)
        val canWriteSystem = runCatching { Settings.System.canWrite(context) }.getOrDefault(false)
        var windowGeneration: Long? = null
        synchronized(lock) {
            if (!canApply()) return
            when (state.chooseTarget(canApply = true, canWriteSystemSettings = canWriteSystem)) {
                BrightnessOwnershipState.Target.IGNORE -> return
                BrightnessOwnershipState.Target.SYSTEM -> {
                    if (!applySystemBrightnessLocked(level)) {
                        windowGeneration = state.markWindowOverrideApplied()
                    }
                }
                BrightnessOwnershipState.Target.WINDOW -> {
                    windowGeneration = state.markWindowOverrideApplied()
                }
            }
        }
        val generation = windowGeneration ?: return
        applyWindowBrightness(level, generation)
    }

    /** Returns true when the system backlight was written; false falls back to window brightness. */
    private fun applySystemBrightnessLocked(level: Int): Boolean {
        val resolver = context.contentResolver
        return try {
            if (state.capturedSystemSnapshot == null) {
                val priorMode =
                    Settings.System.getInt(
                        resolver,
                        Settings.System.SCREEN_BRIGHTNESS_MODE,
                        Settings.System.SCREEN_BRIGHTNESS_MODE_AUTOMATIC,
                    )
                val priorLevel =
                    Settings.System.getInt(
                        resolver,
                        Settings.System.SCREEN_BRIGHTNESS,
                        128,
                    )
                state.recordSystemBaselineIfNeeded(SystemBrightnessSnapshot(priorMode, priorLevel))
            }
            Settings.System.putInt(
                resolver,
                Settings.System.SCREEN_BRIGHTNESS_MODE,
                Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
            )
            Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, level)
            DiagLog.log("BRT", "system backlight applied value=$level")
            true
        } catch (e: Exception) {
            DiagLog.log("BRT", "system backlight failed (${e.message}) — falling back to window brightness")
            false
        }
    }

    private fun applyWindowBrightness(
        level: Int,
        generation: Long,
    ) {
        val normalized = BrightnessOwnershipState.windowBrightnessFor(level)
        runOnMain {
            val window =
                synchronized(lock) {
                    if (!state.isCurrentGeneration(generation) || !state.windowOverrideActive) {
                        return@runOnMain
                    }
                    windowProvider()
                } ?: return@runOnMain
            val attrs = window.attributes
            if (attrs.screenBrightness != normalized) {
                attrs.screenBrightness = normalized
                window.attributes = attrs
            }
        }
        DiagLog.log("BRT", "window brightness applied value=$level (${"%.2f".format(normalized)})")
    }

    fun restore() {
        val hadWindow =
            synchronized(lock) {
                val (snapshot, hadWindow) = state.consumeRestore()
                if (snapshot != null && runCatching { Settings.System.canWrite(context) }.getOrDefault(false)) {
                    val resolver = context.contentResolver
                    runCatching {
                        Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, snapshot.brightness)
                        Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS_MODE, snapshot.mode)
                        DiagLog.log(
                            "BRT",
                            "restored system backlight mode=${snapshot.mode} value=${snapshot.brightness}",
                        )
                    }.onFailure { e ->
                        DiagLog.log("BRT", "system backlight restore failed: ${e.message}")
                    }
                }
                hadWindow
            }
        if (hadWindow) {
            runOnMain {
                val window =
                    synchronized(lock) {
                        // A newer host brightness command owns the window now.
                        if (state.windowOverrideActive) return@runOnMain
                        windowProvider()
                    } ?: return@runOnMain
                val attrs = window.attributes
                if (attrs.screenBrightness != WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE) {
                    attrs.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    window.attributes = attrs
                }
            }
        }
    }
}
