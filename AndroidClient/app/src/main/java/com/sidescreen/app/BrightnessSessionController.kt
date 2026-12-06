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

    fun markWindowOverrideApplied() {
        windowOverrideActive = true
    }

    fun consumeRestore(): Pair<SystemBrightnessSnapshot?, Boolean> {
        val snapshot = capturedSystemSnapshot
        val hadWindow = windowOverrideActive
        capturedSystemSnapshot = null
        windowOverrideActive = false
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
        canApply: Boolean,
    ) {
        val level = value.coerceIn(0, 255)
        val canWriteSystem = runCatching { Settings.System.canWrite(context) }.getOrDefault(false)
        val target = synchronized(lock) { state.chooseTarget(canApply, canWriteSystem) }
        when (target) {
            BrightnessOwnershipState.Target.IGNORE -> return
            BrightnessOwnershipState.Target.SYSTEM -> applySystemBrightness(level)
            BrightnessOwnershipState.Target.WINDOW -> applyWindowBrightness(level)
        }
    }

    private fun applySystemBrightness(level: Int) {
        val resolver = context.contentResolver
        try {
            synchronized(lock) {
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
            }
            Settings.System.putInt(
                resolver,
                Settings.System.SCREEN_BRIGHTNESS_MODE,
                Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
            )
            Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, level)
            DiagLog.log("BRT", "system backlight applied value=$level")
        } catch (e: Exception) {
            DiagLog.log("BRT", "system backlight failed (${e.message}) — falling back to window brightness")
            applyWindowBrightness(level)
        }
    }

    private fun applyWindowBrightness(level: Int) {
        val normalized = BrightnessOwnershipState.windowBrightnessFor(level)
        synchronized(lock) { state.markWindowOverrideApplied() }
        runOnMain {
            val window = windowProvider() ?: return@runOnMain
            val attrs = window.attributes
            if (attrs.screenBrightness != normalized) {
                attrs.screenBrightness = normalized
                window.attributes = attrs
            }
        }
        DiagLog.log("BRT", "window brightness applied value=$level (${"%.2f".format(normalized)})")
    }

    fun restore() {
        val (snapshot, hadWindow) = synchronized(lock) { state.consumeRestore() }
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
        if (hadWindow) {
            runOnMain {
                val window = windowProvider() ?: return@runOnMain
                val attrs = window.attributes
                if (attrs.screenBrightness != WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE) {
                    attrs.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    window.attributes = attrs
                }
            }
        }
    }
}
