package com.sidescreen.app

import android.annotation.SuppressLint
import android.app.ActivityManager
import android.app.Dialog
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.graphics.drawable.ColorDrawable
import android.hardware.usb.UsbManager
import android.media.MediaFormat
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.view.Display
import android.view.MotionEvent
import android.view.Surface
import android.view.SurfaceHolder
import android.view.TextureView
import android.view.View
import android.view.Window
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.constraintlayout.widget.ConstraintLayout
import androidx.constraintlayout.widget.ConstraintSet
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.google.android.material.button.MaterialButton
import com.google.android.material.button.MaterialButtonToggleGroup
import com.google.android.material.slider.Slider
import com.google.android.material.switchmaterial.SwitchMaterial
import com.sidescreen.app.databinding.ActivityMainBinding
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.nio.ByteBuffer
import java.nio.ByteOrder

private fun mainDiag(msg: String) = DiagLog.log("MA", msg)

// Debug A/B hook action: adb shell am broadcast -a com.sidescreen.app.VSR_CMD
//   --ez enabled true --es mode sgsr [--ef sharpness 0.8] [--ef edge_threshold 0.03]
//   --ez enabled true --es mode cfl [--ef cfl_strength 0.15]
private const val VSR_CMD_ACTION = "com.sidescreen.app.VSR_CMD"
private const val LEGACY_E3_HOST = "10.77.0.1"
private const val LEGACY_E3_PORT = 54326

/**
 * Bounded wait for the Mac's codec selection on a device that cannot decode
 * HEVC. Long enough for a congested wireless connect, short enough that a
 * negotiation the host never sends cannot hold the screen black.
 */
private const val CODEC_NEGOTIATION_GRACE_MS = 1_500L

/**
 * Grace before a bounded wired resume. One known host-side cause of a dropped
 * wired session is the Mac repairing its own crashed ADB server / torn-down
 * `adb reverse` bridge, which takes about two seconds; dialing sooner can just
 * reproduce the same failure.
 */

class MainActivity : AppCompatActivity() {
    private lateinit var wirelessController: WirelessTabController
    private val pairedHostStorage by lazy { PairedHostStorage(this) }
    private val cameraPerm by lazy { CameraPermissionManager(this) }
    private lateinit var binding: ActivityMainBinding
    private lateinit var prefs: PreferencesManager
    @Volatile private var videoDecoder: VideoDecoder? = null
    private var sgsrRenderer: SgsrRenderer? = null
    private var cflRenderer: CflRenderer? = null
    @Volatile private var streamClient: StreamClient? = null
    private var currentSurfaceHolder: SurfaceHolder? = null
    private var currentTextureSurface: Surface? = null
    private var decoderUsingTextureView = false
    private var displayWidth = 0 // 0 = no config received yet
    private var displayHeight = 0 // 0 = no config received yet
    private var displayRotation = 0 // 0, 90, 180, 270 degrees
    private var displayFlipHorizontal = false
    private var displayFlipVertical = false
    private var pingJob: kotlinx.coroutines.Job? = null

    // All callbacks from an old StreamClient become inert as soon as a newer
    // connect starts. Without this generation fence, a sender restart can
    // leave several clients reconnecting at once and starve the decoder.
    private val connectionGenerationFence = ConnectionGenerationFence()
    private val activeConnectionGeneration: Long
        get() = connectionGenerationFence.currentGeneration

    /**
     * Fence for the asynchronous video-pipeline build. Every path that retires
     * the current pipeline (disconnect, new connection, surface recreation)
     * advances it, so a build that finishes afterwards is discarded instead of
     * publishing a decoder for a dead surface.
     */
    @Volatile private var videoPipelineGeneration = 0L

    /**
     * Main-thread only: the parameters of the decoder build now running off
     * the main thread, until it publishes, fails or is retired. The host sends
     * the display config twice on connect (again once it has read the client's
     * capabilities), and each copy reached initializeDecoderForCurrentSurface
     * before the first build had published. The second call retired the first
     * build, which had already taken the surface, so the second one's
     * low-latency configure failed and it fell back to a slower config.
     */
    private var inFlightPipelineKey: VideoPipelineKey? = null

    /** Bounded wait for the Mac's codec selection on an AVC-only device. */
    @Volatile private var codecNegotiationJob: Job? = null
    private var displayConfigReceivedAtMs = 0L

    /**
     * Decoder-pipeline recovery. A published pipeline reports its own fatal
     * failures (codec error, oversized frames, no output) through a callback
     * captured against the exact [VideoDecoder] instance it was published with.
     * Retired decoders keep firing their callbacks after release, so every
     * recovery decision is identity- and generation-fenced; without that fence a
     * late callback from a dead pipeline tears down the healthy replacement.
     */
    private val videoRecoveryPolicy = VideoPipelineRecoveryPolicy()
    private var videoRecoveryJob: Job? = null

    /**
     * One-shot-per-pipeline toast guard so a flapping codec cannot spam the UI.
     * Written from the UI thread (see [handleDecoderFailure]).
     */
    private var videoFailureNotified = false

    /**
     * USB sessions are terminal in [StreamClient] by design, so a dropped wired
     * session that the tablet itself did not end has no in-app path back. This
     * resumes only a previously live, foreground, interactive session, and only
     * within a finite budget, so an unplugged tablet stops instead of retrying
     * forever and a user Disconnect never fights the retry.
     */
    private val usbReconnectPolicy = USBReconnectPolicy()
    private var usbReconnectJob: Job? = null

    /**
     * Identity of a wired session plus whether it actually reached "connected".
     * A connect that never established has nothing to resume.
     */
    private data class UsbSession(
        val host: String,
        val port: Int,
        val controlHost: String,
        val controlPort: Int,
        var everConnected: Boolean = false,
    )

    private var lastUsbSession: UsbSession? = null

    // For dragging stats overlay
    private var isDraggingOverlay = false
    private var overlayDx = 0f
    private var overlayDy = 0f

    // Input prediction for low-latency gaming
    private val inputPredictor = InputPredictor()
    // S Pen contact is a drawing stroke, not a touch gesture. Keep its
    // pointer id across ACTION_MOVE/ACTION_POINTER_UP because Android may
    // reorder pointer indexes when a finger is also on the panel.
    private var activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
    private var regularTouchActive = false

    // Which input sources reach the Mac, cached rather than read from
    // SharedPreferences per MotionEvent: this is read on the UI thread at up to
    // 240 Hz, and the mode must be able to change mid-stream without a
    // reconnect. Seeded from prefs at connect and on every settings change.
    @Volatile
    private var inputMode: InputMode = InputMode.BOTH

    // Last coordinates actually sent on each channel, in the same normalized
    // space the wire uses. Needed to emit a terminating UP when the mode
    // changes mid-gesture: without it the Mac is left holding a mouse button
    // down, which then blocks *all* further finger input.
    @Volatile
    private var lastSentTouchX = 0f

    @Volatile
    private var lastSentTouchY = 0f

    @Volatile
    private var lastSentStylusX = 0f

    @Volatile
    private var lastSentStylusY = 0f

    // Checklist status handler
    private val checklistHandler = Handler(Looper.getMainLooper())
    private var checklistRunnable: Runnable? = null
    private var isConnected = false // Track connection state to prevent checklist conflicts
    private var hostIdle = false // Main-thread state for the current connection
    private var settingsDialog: Dialog? = null
    // A server status is only learned from an explicit stream attempt. Keeping
    // this as a local last-known value prevents the idle checklist from opening
    // a socket every few seconds and looking like a reconnect loop.
    private var macServerKnownAvailable: Boolean? = null

    // Auto-disconnect: if the app stays backgrounded or the screen stays off
    // past the configured window (default 5 min; adb-tunable via
    //   adb shell settings put system sidescreen_auto_disconnect_secs <N>)
    // the session tears itself down. On battery the window is capped (see
    // PowerPolicy.idleDisconnectSecs) so an unused tablet reaches Android's
    // normal idle/Doze path. A killed process needs no timer — its sockets die
    // and the host's idle-sleep takes over.
    private var backgroundedAtMs = 0L
    private var autoDisconnectJob: Job? = null
    private var autoDisconnectReason = ""

    // Power policy state is app-scoped: it chooses SideTab's own surface rate
    // and screen-on request, and never changes Android's global policy.
    // Foreground is tracked explicitly because the Lifecycle state is not yet
    // STARTED while onStart() itself runs.
    private var powerStateReceiver: BroadcastReceiver? = null
    private var activityInForeground = false
    private var externallyPowered = false
    private var powerSaveMode = false
    private var lastPowerPolicySignature: String? = null
    private val wifiLowLatencyLock by lazy { WifiLowLatencyLock(applicationContext) }

    // The low-latency Wi-Fi lock disables 802.11 power save, which is only
    // worth its battery cost while the desktop is moving. The base request
    // comes from PowerPolicy; this gate adds the idle window and is refreshed
    // from the socket thread on every frame without posting to the UI thread.
    @Volatile
    private var wifiLockRequested = false
    @Volatile
    private var lastWifiActivityNs = 0L
    @Volatile
    private var wifiIdleTickerRunning = false
    private val wifiIdleHandler = Handler(Looper.getMainLooper())
    private val wifiIdleTicker =
        object : Runnable {
            override fun run() {
                updateWifiLowLatencyLock()
                if (wifiLockRequested && isConnected) {
                    wifiIdleHandler.postDelayed(this, WifiIdlePolicy.TICK_MS)
                } else {
                    wifiIdleTickerRunning = false
                }
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        DiagLog.init(applicationContext)
        prefs = PreferencesManager(this)

        // Allow rotation based on device sensor when not connected
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR

        // Enable edge-to-edge display (draw behind system bars and cutout)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }

        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)

        registerPowerStateReceiver()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Documented for latency-sensitive games and video conferencing.
            // Panel behaviour is device-defined and the system may ignore it.
            window.attributes = window.attributes.also { it.preferMinimalPostProcessing = true }
        }

        // Apply fullscreen mode immediately
        enableFullscreenMode()

        setupSurface()
        setupUI()
        setupDraggableOverlay()
        setupSettingsButton()
        restoreOverlayPosition()
        restoreSettingsButtonPosition()
        startChecklistUpdates()
        setupModeToggle()
        setupWirelessController()
        setupVsrCommandReceiver()

        // The Mac only re-runs codec negotiation for a client that advertises
        // inside a fixed window after connect, and a MediaCodecList walk can
        // take longer than that. Resolve the device's codec capabilities now,
        // off the main thread, so the first connect is a cache hit.
        lifecycleScope.launch(Dispatchers.Default) {
            CodecCapabilities.warmUp()
        }

        // Connections are user initiated. Keep the last-session preference
        // out of startup so a stale host, a sleeping Mac, or a transport
        // blip cannot make the tablet reconnect without a button press.
    }

    private fun setupModeToggle() {
        // Restore previous mode and reflect in toggle.
        val saved = prefs.connectionMode
        binding.modeToggleGroup.check(if (saved == ConnectionMode.WIRELESS) R.id.modeWireless else R.id.modeUSB)
        applyModeVisibility(saved)

        binding.modeToggleGroup.addOnButtonCheckedListener { _, checkedId, isChecked ->
            if (!isChecked) return@addOnButtonCheckedListener
            val mode = if (checkedId == R.id.modeWireless) ConnectionMode.WIRELESS else ConnectionMode.USB
            prefs.connectionMode = mode
            applyModeVisibility(mode)
            if (mode == ConnectionMode.WIRELESS) wirelessController.show()
        }
    }

    private fun applyModeVisibility(mode: ConnectionMode) {
        binding.usbModeContent.visibility = if (mode == ConnectionMode.USB) View.VISIBLE else View.GONE
        binding.wirelessModeContent.visibility = if (mode == ConnectionMode.WIRELESS) View.VISIBLE else View.GONE
        if (mode == ConnectionMode.WIRELESS) {
            // Wired recovery must never outlive the mode it belongs to: the
            // resume target is a wired endpoint, and switching to Wireless means
            // the user is no longer asking for a USB session.
            usbReconnectJob?.cancel()
            usbReconnectJob = null
            usbReconnectPolicy.onSessionEnded()
        }
        // USB checklist polls 127.0.0.1:port every 2s via adb-reverse to verify Mac
        // server reachability. While in Wireless mode that probe creates loopback
        // connections that fight the wireless session for the Mac's single client
        // slot — kicking the wireless client off seconds after it auths. Pause
        // checklist updates whenever Wireless is the active tab.
        if (mode == ConnectionMode.WIRELESS) {
            stopChecklistUpdates()
        } else {
            startChecklistUpdates()
        }
    }

    private fun setupWirelessController() {
        wirelessController =
            WirelessTabController(
                activity = this,
                views =
                    WirelessTabController.Views(
                        connecting = binding.wirelessConnecting,
                        firstTime = binding.wirelessFirstTime,
                        connected = binding.wirelessConnected,
                        pairedIdle = binding.wirelessPairedIdle,
                        repair = binding.wirelessTokenMismatch,
                        permDenied = binding.wirelessPermDenied,
                        scanButton = binding.wirelessScanButton,
                        rescanButton = binding.wirelessRescanButton,
                        disconnectButton = binding.wirelessDisconnectButton,
                        forgetButton = binding.wirelessForgetButton,
                        reconnectButton = binding.wirelessReconnectButton,
                        repairReconnectButton = binding.wirelessRepairReconnectButton,
                        idleForgetButton = binding.wirelessIdleForgetButton,
                        openSettingsButton = binding.wirelessOpenSettingsButton,
                        connectedMacName = binding.connectedMacName,
                        connectedMacIp = binding.connectedMacIp,
                        connectingLabel = binding.connectingLabel,
                        connectingSubtitle = binding.connectingSubtitle,
                        idleMacName = binding.idleMacName,
                        idleMacIp = binding.idleMacIp,
                        repairTitle = binding.repairTitle,
                        repairMessage = binding.repairMessage,
                    ),
                storage = pairedHostStorage,
                cameraPerm = cameraPerm,
                onConnectRequested = { host, port, token, deviceName, _, controlPort, alternateHosts ->
                    connectWireless(host, port, token, deviceName, controlPort, alternateHosts)
                },
            )
        wirelessController.bind()
        binding.wirelessDisconnectButton.setOnClickListener {
            disconnect()
            // The generation fence intentionally suppresses the stale client's
            // disconnected callback. Update the wireless state explicitly so a
            // user-initiated disconnect returns to the paired-idle screen with
            // its Reconnect action visible.
            wirelessController.onUserDisconnected()
        }
        if (prefs.connectionMode == ConnectionMode.WIRELESS) {
            wirelessController.show()
        }
    }

    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: android.content.Intent?,
    ) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == WirelessTabController.REQ_SCAN && resultCode == RESULT_OK) {
            val url = data?.getStringExtra(QRScannerActivity.EXTRA_URL) ?: return
            wirelessController.onScanResult(url)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == WirelessTabController.REQ_CAMERA) {
            val granted = grantResults.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED
            wirelessController.onCameraPermissionResult(granted)
        }
    }

    private fun registerPowerStateReceiver() {
        if (powerStateReceiver != null) return
        val filter =
            IntentFilter().apply {
                addAction(Intent.ACTION_BATTERY_CHANGED)
                addAction(Intent.ACTION_POWER_CONNECTED)
                addAction(Intent.ACTION_POWER_DISCONNECTED)
                addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
            }
        val receiver =
            object : BroadcastReceiver() {
                override fun onReceive(
                    context: Context?,
                    intent: Intent?,
                ) {
                    updatePowerState(intent)
                }
            }
        // BATTERY_CHANGED is sticky, so registration also delivers the
        // current plug state.
        ContextCompat.registerReceiver(this, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        powerStateReceiver = receiver
    }

    private fun updatePowerState(intent: Intent?) {
        val wasPowered = externallyPowered
        when (intent?.action) {
            Intent.ACTION_POWER_CONNECTED -> externallyPowered = true
            Intent.ACTION_POWER_DISCONNECTED -> externallyPowered = false
            Intent.ACTION_BATTERY_CHANGED ->
                if (intent.hasExtra(BatteryManager.EXTRA_PLUGGED)) {
                    externallyPowered = isExternalPower(intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0))
                }
        }
        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        powerSaveMode = powerManager.isPowerSaveMode
        applyPowerPolicy()

        // Screen-off is terminal for automatic wired recovery. Otherwise a
        // resume timer can fire in the dark, consume budget, and leave no job
        // pending when the user turns the screen back on.
        if (!powerManager.isInteractive && usbReconnectJob != null) {
            usbReconnectJob?.cancel()
            usbReconnectJob = null
            usbReconnectPolicy.onSessionEnded()
            lastUsbSession?.everConnected = false
        }

        if (!isConnected || hostIdle) return
        if (!powerManager.isInteractive) {
            // A screen-off broadcast does not always stop a fullscreen
            // activity. Stop latency pings now and arm the same bounded idle
            // teardown so the decoder cannot run indefinitely in the dark.
            streamClient?.setLivenessPaused(true)
            stopPingTimer()
            if (autoDisconnectJob?.isActive != true) scheduleAutoDisconnect("screen-off")
        } else if (activityInForeground && intent?.action == Intent.ACTION_SCREEN_ON) {
            cancelAutoDisconnect()
            streamClient?.setLivenessPaused(false)
            startPingTimer()
            initializeDecoderForCurrentSurface()
        }
        // Plugging in or unplugging changes the idle budget of a countdown
        // already running; the idle start time is kept.
        if (wasPowered != externallyPowered && autoDisconnectJob?.isActive == true) {
            scheduleAutoDisconnect(autoDisconnectReason)
        }
    }

    // BATTERY_PLUGGED_DOCK is API 33; older releases never set that bit, so
    // the inlined constant is inert there.
    @SuppressLint("InlinedApi")
    private fun isExternalPower(plugged: Int): Boolean {
        val externalSources =
            BatteryManager.BATTERY_PLUGGED_AC or
                BatteryManager.BATTERY_PLUGGED_USB or
                BatteryManager.BATTERY_PLUGGED_WIRELESS or
                BatteryManager.BATTERY_PLUGGED_DOCK
        return plugged and externalSources != 0
    }

    private fun displayForPowerPolicy(): Display? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }

    private fun maxSupportedRefreshRate(display: Display?): Float =
        display?.supportedModes?.maxOfOrNull { it.refreshRate }
            ?: display?.refreshRate
            ?: PowerPolicy.BATTERY_REFRESH_RATE_HZ

    /**
     * Apply the app-scoped power policy: the screen-on flag, the window's
     * preferred refresh rate, and the frame-rate request on each video
     * surface. The surface request is a SurfaceFlinger scheduling hint only;
     * it does not alter decoded pixels or the stream's frame rate.
     */
    private fun applyPowerPolicy() {
        if (!::binding.isInitialized) return
        val displayObj = displayForPowerPolicy()
        val panelMax = maxSupportedRefreshRate(displayObj)
        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        val decision =
            PowerPolicy.decide(
                PowerPolicyInput(
                    streaming = isConnected && streamClient != null,
                    foreground = activityInForeground,
                    interactive = powerManager.isInteractive,
                    externallyPowered = externallyPowered,
                    powerSaveMode = powerSaveMode,
                    maxRefreshRateHz = panelMax,
                    wireless = streamClient?.isWirelessSession == true,
                    hostIdle = hostIdle,
                ),
            )

        if (decision.keepScreenOn) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }

        // A window-level preference can force a non-seamless mode switch, so
        // a seamless-only request leaves it unset and relies on the surface.
        val preferredWindowRate =
            if (decision.seamlessOnly || decision.requestedRefreshRateHz == 0f) {
                0f
            } else {
                windowRateFor(displayObj, decision.requestedRefreshRateHz)
            }
        val attributes = window.attributes
        val brightness =
            if (decision.dimWindow) WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_OFF
            else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        if (attributes.preferredRefreshRate != preferredWindowRate || attributes.screenBrightness != brightness) {
            attributes.preferredRefreshRate = preferredWindowRate
            attributes.screenBrightness = brightness
            window.attributes = attributes
        }

        listOfNotNull(
            currentSurfaceHolder?.surface?.takeIf { it.isValid },
            currentTextureSurface?.takeIf { it.isValid },
        ).forEach { applyFrameRateRequest(it, decision) }

        wifiLockRequested = decision.wifiLowLatency
        updateWifiLowLatencyLock()
        if (decision.wifiLowLatency) scheduleWifiIdleTicker()

        val signature =
            "${decision.reason}:${decision.requestedRefreshRateHz}:powered=$externallyPowered," +
                "saver=$powerSaveMode,foreground=$activityInForeground"
        if (signature != lastPowerPolicySignature) {
            lastPowerPolicySignature = signature
            mainDiag(
                "Power policy: ${decision.reason}, requested=${decision.requestedRefreshRateHz}Hz, " +
                    "panelMax=${panelMax}Hz, powered=$externallyPowered, saver=$powerSaveMode, " +
                    "foreground=$activityInForeground, seamlessOnly=${decision.seamlessOnly}",
            )
        }
    }

    /**
     * Android 14+ accepts any intended rate for the window. Before that the
     * value must be an advertised same-resolution mode, or it is ignored.
     */
    private fun windowRateFor(
        display: Display?,
        requested: Float,
    ): Float {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE || display == null) return requested
        val current = display.mode
        val sameResolutionRates =
            display.supportedModes
                .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
                .map { it.refreshRate }
        return DisplayRefreshPolicy.chooseLegacyPreferredRate(sameResolutionRates, current.refreshRate, requested)
    }

    private fun applyFrameRateRequest(
        surface: Surface,
        decision: PowerPolicyDecision,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val rate = decision.requestedRefreshRateHz
        try {
            when {
                rate == 0f ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) surface.clearFrameRate()
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
                    surface.setFrameRate(
                        rate,
                        Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
                        if (decision.seamlessOnly) {
                            Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS
                        } else {
                            Surface.CHANGE_FRAME_RATE_ALWAYS
                        },
                    )
                else -> surface.setFrameRate(rate, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
            }
        } catch (e: IllegalArgumentException) {
            mainDiag("Frame-rate request rejected: ${e.message}")
        }
    }

    /**
     * Enable fullscreen immersive mode
     * Uses modern WindowInsets API on Android R+ for better system compatibility
     * Also handles display cutout (notch) to use full screen area
     */
    private fun enableFullscreenMode() {
        // Ensure we draw behind the cutout
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
            )
        }
    }

    /**
     * Disable fullscreen mode (when disconnected)
     */
    private fun disableFullscreenMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.show(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_VISIBLE
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun setupSurface() {
        binding.surfaceView.holder.addCallback(
            object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) {
                    mainDiag("surfaceCreated")
                    log("Surface created")
                }

                override fun surfaceChanged(
                    holder: SurfaceHolder,
                    format: Int,
                    width: Int,
                    height: Int,
                ) {
                    mainDiag(
                        "surfaceChanged: ${width}x$height connected=$isConnected " +
                            "display=${displayWidth}x$displayHeight client=${streamClient != null}",
                    )
                    log("Surface changed: ${width}x$height")
                    currentSurfaceHolder = holder
                    applyPowerPolicy()
                    initializeDecoderForCurrentSurface()
                }

                override fun surfaceDestroyed(holder: SurfaceHolder) {
                    mainDiag("surfaceDestroyed")
                    log("Surface destroyed")
                    if (!decoderUsingTextureView) {
                        releaseVideoPipeline()
                    }
                    currentSurfaceHolder = null
                }
            },
        )

        binding.textureView.surfaceTextureListener =
            object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(
                    surface: SurfaceTexture,
                    width: Int,
                    height: Int,
                ) {
                    mainDiag("textureAvailable: ${width}x$height")
                    currentTextureSurface = Surface(surface)
                    applyPowerPolicy()
                    initializeDecoderForCurrentSurface()
                }

                override fun onSurfaceTextureSizeChanged(
                    surface: SurfaceTexture,
                    width: Int,
                    height: Int,
                ) {
                    mainDiag("textureSizeChanged: ${width}x$height")
                    applyTextureTransform()
                }

                override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
                    mainDiag("textureDestroyed")
                    if (decoderUsingTextureView) {
                        releaseVideoPipeline()
                    }
                    currentTextureSurface?.release()
                    currentTextureSurface = null
                    return true
                }

                override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
            }

        if (binding.textureView.isAvailable && currentTextureSurface == null) {
            binding.textureView.surfaceTexture?.let { currentTextureSurface = Surface(it) }
        }

        binding.surfaceView.setOnTouchListener { view, event ->
            handleTouch(view, event)
            true
        }
        binding.textureView.setOnTouchListener { view, event ->
            handleTouch(view, event)
            true
        }
        binding.surfaceView.setOnHoverListener { view, event ->
            handleStylusHover(view, event)
        }
        binding.textureView.setOnHoverListener { view, event ->
            handleStylusHover(view, event)
        }
    }

    private fun setupUI() {
        binding.connectButton.setOnClickListener {
            when (val result = UsbConnectionTarget.parse(
                binding.hostInput.text.toString(),
                binding.portInput.text.toString(),
            )) {
                is UsbConnectionTarget.ParseResult.Valid -> {
                    updateStatus(getString(R.string.connecting_status))
                    connect(result.target.host, result.target.port)
                }
                UsbConnectionTarget.ParseResult.InvalidHost -> showError(getString(R.string.usb_host_invalid))
                UsbConnectionTarget.ParseResult.InvalidPort -> showError(getString(R.string.usb_port_invalid))
            }
        }

        binding.disconnectButton.setOnClickListener {
            disconnect()
        }

        // Advanced settings toggle
        var advancedVisible = false
        binding.showAdvanced.setOnClickListener {
            advancedVisible = !advancedVisible
            binding.advancedSettings.visibility = if (advancedVisible) View.VISIBLE else View.GONE
            binding.showAdvanced.text = if (advancedVisible) "Hide Advanced Settings" else "Advanced Settings"
        }

        // Initial status
        updateStatus("Ready to connect")
    }

    private fun showError(message: String) {
        runOnUiThread {
            // Callers fence on the connection generation, but this is a second
            // post: the Activity can finish or be destroyed between the fence
            // and here, and show() on a dead window throws
            // WindowManager$BadTokenException (seen in the field, turning a
            // dropped stream into an app death).
            if (isFinishing || isDestroyed) return@runOnUiThread
            android.app.AlertDialog
                .Builder(this)
                .setTitle(getString(R.string.connection_error_title))
                .setMessage(message)
                .setPositiveButton(R.string.connection_error_ok, null)
                    .show()
        }
    }

    /** Short, non-blocking feedback that renders above the streaming SurfaceView. */
    private fun toast(message: String) {
        runOnUiThread {
            if (isFinishing || isDestroyed) return@runOnUiThread
            android.widget.Toast
                .makeText(
                    this,
                    message,
                    android.widget.Toast.LENGTH_LONG,
                ).show()
        }
    }

    private fun updateStatus(status: String) {
        runOnUiThread {
            binding.statusText.text = status
        }
    }

    /**
     * Surface an in-progress reconnect in the panel status text and the
     * overlay's link cell. During an in-client wireless retry the tablet shows
     * a frozen frame with no other signal, so the overlay is force-shown for
     * the duration even when the stats overlay preference is off; the
     * connected branch restores the preference via updateOverlayVisibility.
     */
    private fun showReconnectProgress(message: String, attempt: Int, maxAttempts: Int) {
        updateStatus(message)
        binding.streamStatusBarBinding.linkStateText.text =
            getString(R.string.link_state_reconnecting, attempt, maxAttempts)
        binding.streamStatusBarBinding.linkStateText.setTextColor(
            ContextCompat.getColor(this, R.color.ss_warning),
        )
        if (streamClient != null) {
            binding.streamStatusBarBinding.statusBar.visibility = View.VISIBLE
        }
    }

    @SuppressLint("ClickableViewAccessibility", "InflateParams")
    private fun setupDraggableOverlay() {
        binding.streamStatusBarBinding.statusBar.setOnTouchListener { view, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    isDraggingOverlay = true
                    overlayDx = view.x - event.rawX
                    overlayDy = view.y - event.rawY
                    true
                }

                MotionEvent.ACTION_MOVE -> {
                    if (isDraggingOverlay) {
                        // Calculate new position
                        var newX = event.rawX + overlayDx
                        var newY = event.rawY + overlayDy

                        // Get screen bounds
                        val parent = view.parent as View
                        val maxX = parent.width - view.width.toFloat()
                        val maxY = parent.height - view.height.toFloat()

                        // Constrain to screen bounds
                        newX = newX.coerceIn(0f, maxX)
                        newY = newY.coerceIn(0f, maxY)

                        view
                            .animate()
                            .x(newX)
                            .y(newY)
                            .setDuration(0)
                            .start()
                    }
                    true
                }

                MotionEvent.ACTION_UP -> {
                    if (isDraggingOverlay) {
                        // Save position
                        prefs.overlayX = view.x
                        prefs.overlayY = view.y
                        isDraggingOverlay = false
                    }
                    true
                }

                else -> {
                    false
                }
            }
        }
    }

    private fun restoreOverlayPosition() {
        val x = prefs.overlayX
        val y = prefs.overlayY

        if (x >= 0 && y >= 0) {
            binding.streamStatusBarBinding.statusBar.post {
                binding.streamStatusBarBinding.statusBar.x = x
                binding.streamStatusBarBinding.statusBar.y = y
            }
        }

        // Apply opacity to both overlay and settings button
        val opacity = prefs.overlayOpacity
        updateOverlayOpacity(opacity)
        updateSettingsButtonOpacity(opacity)

        // Apply visibility
        updateOverlayVisibility(prefs.showStatsOverlay)
    }

    private fun updateOverlayOpacity(opacity: Float) {
        binding.streamStatusBarBinding.statusBar.alpha = opacity
    }

    private fun updateOverlayVisibility(show: Boolean) {
        if (streamClient != null && show && !hostIdle) {
            binding.streamStatusBarBinding.statusBar.visibility = View.VISIBLE
            // Restore position when showing
            val x = prefs.overlayX
            val y = prefs.overlayY
            if (x >= 0 && y >= 0) {
                binding.streamStatusBarBinding.statusBar.post {
                    binding.streamStatusBarBinding.statusBar.x = x
                    binding.streamStatusBarBinding.statusBar.y = y
                }
            }
        } else {
            binding.streamStatusBarBinding.statusBar.visibility = View.GONE
        }
    }

    @SuppressLint("InflateParams", "SetTextI18n")
    private fun showSettingsDialog() {
        if (hostIdle) return
        val dialog = Dialog(this)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        dialog.setContentView(R.layout.dialog_settings)
        dialog.window?.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))

        val view = dialog.findViewById<View>(android.R.id.content)
        val showStatsSwitch = view.findViewById<SwitchMaterial>(R.id.showStatsSwitch)
        val hideSettingsSwitch = view.findViewById<SwitchMaterial>(R.id.hideSettingsSwitch)
        val opacitySlider = view.findViewById<Slider>(R.id.opacitySlider)
        val opacityValue = view.findViewById<TextView>(R.id.opacityValue)
        val resetButton = view.findViewById<View>(R.id.resetPositionButton)
        val resetSettingsBtn = view.findViewById<View>(R.id.resetSettingsButton)
        val disconnectButton = view.findViewById<View>(R.id.disconnectSettingsButton)
        val closeButton = view.findViewById<View>(R.id.closeButton)
        val inputModeToggleGroup =
            view.findViewById<MaterialButtonToggleGroup>(R.id.inputModeToggleGroup)

        // Only show Disconnect when actually streaming. Otherwise the button is
        // a no-op and confuses users into clicking it twice.
        disconnectButton.visibility = if (isConnected) View.VISIBLE else View.GONE

        // Position buttons (8 directions)
        val cornerTopLeft = view.findViewById<MaterialButton>(R.id.cornerTopLeft)
        val cornerTopRight = view.findViewById<MaterialButton>(R.id.cornerTopRight)
        val cornerBottomLeft = view.findViewById<MaterialButton>(R.id.cornerBottomLeft)
        val cornerBottomRight = view.findViewById<MaterialButton>(R.id.cornerBottomRight)
        val positionTopCenter = view.findViewById<MaterialButton>(R.id.positionTopCenter)
        val positionBottomCenter = view.findViewById<MaterialButton>(R.id.positionBottomCenter)
        val positionCenterLeft = view.findViewById<MaterialButton>(R.id.positionCenterLeft)
        val positionCenterRight = view.findViewById<MaterialButton>(R.id.positionCenterRight)

        // Load current settings
        showStatsSwitch.isChecked = prefs.showStatsOverlay
        hideSettingsSwitch.isChecked = prefs.hideSettingsButton
        opacitySlider.value = prefs.overlayOpacity
        opacityValue.text = "${(prefs.overlayOpacity * 100).toInt()}%"

        // Highlight current position selection (8 positions)
        // 0=BottomRight, 1=BottomLeft, 2=TopRight, 3=TopLeft
        // 4=TopCenter, 5=BottomCenter, 6=CenterLeft, 7=CenterRight
        fun updatePositionSelection(selectedPosition: Int) {
            val buttons =
                listOf(
                    cornerBottomRight,
                    cornerBottomLeft,
                    cornerTopRight,
                    cornerTopLeft,
                    positionTopCenter,
                    positionBottomCenter,
                    positionCenterLeft,
                    positionCenterRight,
                )
            buttons.forEachIndexed { index, button ->
                if (index == selectedPosition) {
                    button.backgroundTintList =
                        android.content.res.ColorStateList
                            .valueOf(0x334CAF50)
                } else {
                    button.backgroundTintList = null
                }
            }
        }
        updatePositionSelection(prefs.settingsButtonCorner)

        // Seed the selector before attaching the listener: check() fires
        // onButtonChecked, which would otherwise write the default back over a
        // previously chosen mode.
        inputModeToggleGroup.check(inputModeButtonId(prefs.inputMode))
        inputModeToggleGroup.addOnButtonCheckedListener { _, checkedId, isChecked ->
            if (!isChecked) return@addOnButtonCheckedListener
            val mode = inputModeFromButtonId(checkedId) ?: return@addOnButtonCheckedListener
            if (mode == inputMode) return@addOnButtonCheckedListener
            prefs.inputMode = mode
            // Applies live, including while streaming. This terminates any
            // gesture the Mac still believes is in progress, because the host
            // only ever learns a gesture ended from a terminating event and
            // otherwise blocks all further input on the stuck button.
            applyInputMode(mode)
        }

        // Setup listeners
        showStatsSwitch.setOnCheckedChangeListener { _, isChecked ->
            prefs.showStatsOverlay = isChecked
            updateOverlayVisibility(isChecked)
        }

        hideSettingsSwitch.setOnCheckedChangeListener { _, isChecked ->
            prefs.hideSettingsButton = isChecked
            if (isConnected) {
                applySettingsButtonVisibility()
            }
            if (isChecked) {
                android.widget.Toast
                    .makeText(
                        this,
                        "Settings icon hidden — use the back gesture to reveal it",
                        android.widget.Toast.LENGTH_LONG,
                    ).show()
            }
        }

        // ---- Video Super Resolution ----
        val vsrSwitch = view.findViewById<SwitchMaterial>(R.id.vsrSwitch)
        val vsrModeBridge = view.findViewById<MaterialButton>(R.id.vsrModeBridge)
        val vsrModeSgsr = view.findViewById<MaterialButton>(R.id.vsrModeSgsr)
        val vsrModeCas = view.findViewById<MaterialButton>(R.id.vsrModeCas)
        val vsrStatus = view.findViewById<TextView>(R.id.vsrStatus)

        vsrSwitch.isChecked = prefs.vsrEnabled
        vsrSwitch.isEnabled = supportsGles31()
        if (!supportsGles31()) {
            vsrStatus.text = "Requires OpenGL ES 3.1"
        }

        fun updateVsrModeSelection() {
            val current = SgsrRenderer.Mode.from(prefs.vsrMode)
            val map =
                mapOf(
                    vsrModeBridge to SgsrRenderer.Mode.BRIDGE_ONLY,
                    vsrModeSgsr to SgsrRenderer.Mode.SGSR1,
                    vsrModeCas to SgsrRenderer.Mode.CAS,
                )
            map.forEach { (btn, m) ->
                btn.backgroundTintList =
                    if (m == current) android.content.res.ColorStateList.valueOf(0x334CAF50) else null
            }
        }
        updateVsrModeSelection()

        vsrSwitch.setOnCheckedChangeListener { _, isChecked ->
            prefs.vsrEnabled = isChecked
            restartVideoPath()
        }
        vsrModeBridge.setOnClickListener {
            prefs.vsrMode = SgsrRenderer.Mode.BRIDGE_ONLY.name
            updateVsrModeSelection()
            restartVideoPath()
        }
        vsrModeSgsr.setOnClickListener {
            prefs.vsrMode = SgsrRenderer.Mode.SGSR1.name
            updateVsrModeSelection()
            restartVideoPath()
        }
        vsrModeCas.setOnClickListener {
            prefs.vsrMode = SgsrRenderer.Mode.CAS.name
            updateVsrModeSelection()
            restartVideoPath()
        }

        // Live VSR param sliders — no restart needed (renderer recompiles shader on the fly)
        val vsrSharpnessSlider = view.findViewById<Slider>(R.id.vsrSharpnessSlider)
        val vsrSharpnessValue = view.findViewById<TextView>(R.id.vsrSharpnessValue)
        val vsrEdgeSlider = view.findViewById<Slider>(R.id.vsrEdgeSlider)
        val vsrEdgeValue = view.findViewById<TextView>(R.id.vsrEdgeValue)

        vsrSharpnessSlider.value = prefs.vsrSharpness
        vsrSharpnessValue.text = "%.2f".format(prefs.vsrSharpness)
        vsrEdgeSlider.value = prefs.vsrEdgeThreshold
        vsrEdgeValue.text = "%.3f".format(prefs.vsrEdgeThreshold)

        vsrSharpnessSlider.addOnChangeListener { _, value, _ ->
            prefs.vsrSharpness = value
            vsrSharpnessValue.text = "%.2f".format(value)
            sgsrRenderer?.setSharpness(value)
        }
        vsrEdgeSlider.addOnChangeListener { _, value, _ ->
            prefs.vsrEdgeThreshold = value
            vsrEdgeValue.text = "%.3f".format(value)
            sgsrRenderer?.setEdgeThreshold(value)
        }

        opacitySlider.addOnChangeListener { _, value, _ ->
            prefs.overlayOpacity = value
            updateOverlayOpacity(value)
            updateSettingsButtonOpacity(value)
            opacityValue.text = "${(value * 100).toInt()}%"
        }

        resetButton.setOnClickListener {
            prefs.overlayX = -1f
            prefs.overlayY = -1f
            // Use displayMetrics for reliable positioning
            val dm = resources.displayMetrics
            binding.streamStatusBarBinding.statusBar
                .animate()
                .x(dm.widthPixels - binding.streamStatusBarBinding.statusBar.width - 48f)
                .y(48f)
                .setDuration(300)
                .start()
        }

        // Position button listeners (8 directions)
        cornerBottomRight.setOnClickListener {
            prefs.settingsButtonCorner = 0
            updatePositionSelection(0)
            updateSettingsButtonPosition(0)
        }

        cornerBottomLeft.setOnClickListener {
            prefs.settingsButtonCorner = 1
            updatePositionSelection(1)
            updateSettingsButtonPosition(1)
        }

        cornerTopRight.setOnClickListener {
            prefs.settingsButtonCorner = 2
            updatePositionSelection(2)
            updateSettingsButtonPosition(2)
        }

        cornerTopLeft.setOnClickListener {
            prefs.settingsButtonCorner = 3
            updatePositionSelection(3)
            updateSettingsButtonPosition(3)
        }

        positionTopCenter.setOnClickListener {
            prefs.settingsButtonCorner = 4
            updatePositionSelection(4)
            updateSettingsButtonPosition(4)
        }

        positionBottomCenter.setOnClickListener {
            prefs.settingsButtonCorner = 5
            updatePositionSelection(5)
            updateSettingsButtonPosition(5)
        }

        positionCenterLeft.setOnClickListener {
            prefs.settingsButtonCorner = 6
            updatePositionSelection(6)
            updateSettingsButtonPosition(6)
        }

        positionCenterRight.setOnClickListener {
            prefs.settingsButtonCorner = 7
            updatePositionSelection(7)
            updateSettingsButtonPosition(7)
        }

        resetSettingsBtn.setOnClickListener {
            prefs.settingsButtonCorner = 0
            updatePositionSelection(0)
            updateSettingsButtonPosition(0)
        }

        disconnectButton.setOnClickListener {
            dialog.dismiss()
            disconnect()
        }

        closeButton.setOnClickListener {
            dialog.dismiss()
        }

        settingsDialog = dialog
        dialog.setOnDismissListener {
            if (settingsDialog === dialog) settingsDialog = null
        }
        dialog.show()

        // Cap dialog height to 85% of screen so content scrolls on smaller screens / landscape
        dialog.window?.let { win ->
            val maxH = (resources.displayMetrics.heightPixels * 0.85).toInt()
            win.setLayout(WindowManager.LayoutParams.MATCH_PARENT, maxH)
        }
    }

    private fun updateSettingsButtonOpacity(opacity: Float) {
        binding.settingsButton.alpha = opacity
    }

    private fun setupSettingsButton() {
        // Simple click to show settings dialog
        // Position can be changed via corner buttons in settings
        binding.settingsButton.setOnClickListener {
            showSettingsDialog()
        }

        // Escape hatch for the hidden icon: the back gesture briefly reveals it
        // instead of leaving the app. Back is not forwarded to the Mac, so this
        // cannot conflict with streamed touch input.
        onBackPressedDispatcher.addCallback(
            this,
            object : androidx.activity.OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    if (!hostIdle && isConnected && prefs.hideSettingsButton &&
                        binding.settingsButton.visibility != View.VISIBLE
                    ) {
                        revealSettingsButtonTemporarily()
                    } else {
                        isEnabled = false
                        onBackPressedDispatcher.onBackPressed()
                        isEnabled = true
                    }
                }
            },
        )
    }

    /** Streaming-time visibility of the settings icon, honoring the hide preference. */
    private fun applySettingsButtonVisibility() {
        binding.settingsButton.visibility =
            if (prefs.hideSettingsButton || hostIdle) View.GONE else View.VISIBLE
    }

    private val revealHandler = Handler(Looper.getMainLooper())
    private val hideSettingsButtonRunnable =
        Runnable {
            if (isConnected && prefs.hideSettingsButton) {
                binding.settingsButton.visibility = View.GONE
            }
        }

    private fun revealSettingsButtonTemporarily() {
        binding.settingsButton.visibility = View.VISIBLE
        revealHandler.removeCallbacks(hideSettingsButtonRunnable)
        revealHandler.postDelayed(hideSettingsButtonRunnable, 5_000L)
    }

    private fun restoreSettingsButtonPosition() {
        updateSettingsButtonPosition(prefs.settingsButtonCorner)
    }

    /**
     * Use ConstraintSet to position settings button - most reliable method
     * Works correctly with orientation changes
     * Supports 8 positions: 4 corners + 4 edges
     */
    private fun updateSettingsButtonPosition(position: Int) {
        val constraintLayout = binding.root
        val constraintSet = ConstraintSet()
        constraintSet.clone(constraintLayout)

        val buttonId = binding.settingsButton.id
        val marginDp = (24 * resources.displayMetrics.density).toInt()

        // Clear all constraints first
        constraintSet.clear(buttonId, ConstraintSet.TOP)
        constraintSet.clear(buttonId, ConstraintSet.BOTTOM)
        constraintSet.clear(buttonId, ConstraintSet.START)
        constraintSet.clear(buttonId, ConstraintSet.END)

        when (position) {
            0 -> { // Bottom Right (default)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            1 -> { // Bottom Left
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            2 -> { // Top Right
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            3 -> { // Top Left
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            4 -> { // Top Center
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(buttonId, ConstraintSet.START, ConstraintSet.PARENT_ID, ConstraintSet.START, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, 0)
            }

            5 -> { // Bottom Center
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.START, ConstraintSet.PARENT_ID, ConstraintSet.START, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, 0)
            }

            6 -> { // Center Left
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, 0)
                constraintSet.connect(buttonId, ConstraintSet.BOTTOM, ConstraintSet.PARENT_ID, ConstraintSet.BOTTOM, 0)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            7 -> { // Center Right
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, 0)
                constraintSet.connect(buttonId, ConstraintSet.BOTTOM, ConstraintSet.PARENT_ID, ConstraintSet.BOTTOM, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            else -> { // Default to bottom right
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }
        }

        // Reset any absolute positioning that might have been set
        binding.settingsButton.translationX = 0f
        binding.settingsButton.translationY = 0f

        constraintSet.applyTo(constraintLayout)
    }

    /**
     * Display config from a new Mac arrives AFTER codecSelected, so a missing
     * negotiation means the Mac never selected a codec: either its app predates
     * H.264 support, or this client missed the host's post-connect window.
     * Either way the client can still stream H.264, so say what is happening
     * instead of leaving a silent black screen.
     */
    private fun warnIfAvcOnlyWithoutNegotiation() {
        if (!CodecCapabilities.hasHevcDecoder && streamClient?.codecNegotiated != true) {
            mainDiag("AVC-only device but Mac did not negotiate codec (old Mac app, or the negotiation window was missed)")
            runOnUiThread {
                updateStatus("This device has no HEVC decoder and the Mac selected no codec - trying H.264")
            }
        }
    }

    /**
     * How long an AVC-only device waits for the Mac's codecSelected before
     * building the H.264 decoder itself. The host's negotiation is single-shot:
     * it arms a fixed timer after connect and only a later capability advert
     * re-runs it, so codecSelected can legitimately never arrive. Waiting for it
     * forever is a permanent black screen, so the wait is bounded.
     */
    private fun codecNegotiationGraceMs(): Long {
        val configuredAt = displayConfigReceivedAtMs
        if (configuredAt <= 0L) return 0L
        return (configuredAt + CODEC_NEGOTIATION_GRACE_MS) - System.currentTimeMillis()
    }

    private fun awaitCodecNegotiation() {
        val remainingMs = codecNegotiationGraceMs()
        if (remainingMs <= 0L) {
            mainDiag("AVC-only device with no codec negotiation — using H.264")
            warnIfAvcOnlyWithoutNegotiation()
            return
        }
        codecNegotiationJob?.cancel()
        codecNegotiationJob = lifecycleScope.launch {
            delay(remainingMs)
            if (streamClient?.codecNegotiated != true &&
                !CodecCapabilities.hasHevcDecoder &&
                videoDecoder == null
            ) {
                mainDiag("codecSelected never arrived after ${CODEC_NEGOTIATION_GRACE_MS}ms — initializing H.264")
                initializeDecoderForCurrentSurface()
            }
        }
    }

    /**
     * Recreate the decoder when the negotiated stream codec doesn't match the
     * decoder's mime. Display config and codecSelected can arrive in either
     * order on reconnect; without this, a decoder created with the default
     * HEVC mime keeps consuming the H.264 stream and never outputs a frame —
     * a permanent black screen on AVC-only devices (e.g. Unisoc tablets).
     */
    private fun onStreamCodecSelected(client: StreamClient, generation: Long, isHevc: Boolean) {
        runOnUiThread {
            connectionGenerationFence.runIfCurrent(
                generation,
                predicate = { streamClient === client },
            ) {
                val expectedMime =
                    if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
                codecNegotiationJob?.cancel()
                codecNegotiationJob = null
                val dec = videoDecoder
                when {
                    dec == null -> {
                        mainDiag("Codec selected ($expectedMime) — initializing deferred decoder")
                        initializeDecoderForCurrentSurface()
                    }
                    dec.mime != expectedMime -> {
                        mainDiag("Stream codec is $expectedMime but decoder is ${dec.mime} — recreating")
                        releaseVideoPipeline()
                        initializeDecoderForCurrentSurface()
                    }
                }
            }
        }
    }

    private fun shouldUseTextureView(): Boolean = displayFlipHorizontal || displayFlipVertical

    private fun supportsGles31(): Boolean {
        val am = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        return am.deviceConfigurationInfo.reqGlEsVersion >= 0x30001
    }

    /** Recreate the video path (decoder + optional VSR renderer) with current prefs. */
    private fun restartVideoPath() {
        if (!isConnected) return
        releaseVideoPipeline()
        applyDirectPixelMapping(displayWidth, displayHeight)
        initializeDecoderForCurrentSurface()
    }

    /** Release codec and post-process resources before replacing their surface. */
    private fun releaseVideoPipeline() {
        videoRecoveryJob?.cancel()
        videoRecoveryJob = null
        videoPipelineGeneration += 1L
        inFlightPipelineKey = null
        codecNegotiationJob?.cancel()
        codecNegotiationJob = null
        videoDecoder?.release()
        videoDecoder = null
        sgsrRenderer?.release()
        sgsrRenderer = null
        cflRenderer?.release()
        cflRenderer = null
        decoderUsingTextureView = false
    }

    /**
     * Preserve a one-stream-pixel-to-one-panel-pixel mapping for near-native
     * direct streams. Stretching a 98-99% stream across the whole panel makes
     * SurfaceFlinger resample every pixel and visibly softens text. Centering
     * the surface at its encoded size leaves only a tiny black border while
     * keeping the decoded image pixel exact. Lower-resolution streams and VSR
     * modes continue filling the panel as before.
     */
    private fun applyDirectPixelMapping(
        streamWidth: Int,
        streamHeight: Int,
    ) {
        binding.surfaceView.post {
            val panelWidth = binding.root.width
            val panelHeight = binding.root.height
            val nearNative =
                !prefs.vsrEnabled &&
                    !shouldUseTextureView() &&
                    streamWidth in 1..panelWidth &&
                    streamHeight in 1..panelHeight &&
                    streamWidth.toFloat() / panelWidth >= DIRECT_PIXEL_MIN_SCALE &&
                    streamHeight.toFloat() / panelHeight >= DIRECT_PIXEL_MIN_SCALE
            val targetWidth = if (nearNative) streamWidth else 0
            val targetHeight = if (nearNative) streamHeight else 0
            val params = binding.surfaceView.layoutParams as ConstraintLayout.LayoutParams
            if (params.width != targetWidth || params.height != targetHeight) {
                params.width = targetWidth
                params.height = targetHeight
                binding.surfaceView.layoutParams = params
            }
            mainDiag(
                "Surface mapping: ${if (nearNative) "1:1" else "fill"} " +
                    "stream=${streamWidth}x$streamHeight panel=${panelWidth}x$panelHeight",
            )
        }
    }

    private var vsrCmdReceiver: BroadcastReceiver? = null

    /** Debug-only A/B hook; never registers an externally reachable receiver in release builds. */
    private fun setupVsrCommandReceiver() {
        if (!BuildConfig.DEBUG || vsrCmdReceiver != null) return
        val receiver =
            object : BroadcastReceiver() {
                override fun onReceive(
                    context: Context?,
                    intent: Intent?,
                ) {
                    val i = intent ?: return
                    if (i.action != VSR_CMD_ACTION) return
                    val mode = i.getStringExtra("mode")
                    val enabled =
                        if (i.hasExtra("enabled")) {
                            i.getBooleanExtra("enabled", false)
                        } else {
                            mode != null || prefs.vsrEnabled
                        }
                    mode?.let { prefs.vsrMode = it }
                    i.getFloatExtra("sharpness", -1f).takeIf { it >= 0f }?.let { prefs.vsrSharpness = it }
                    i.getFloatExtra("cfl_strength", -1f).takeIf { it >= 0f }?.let { prefs.cflStrength = it }
                    i.getFloatExtra("edge_threshold", -1f).takeIf { it >= 0f }?.let { prefs.vsrEdgeThreshold = it }
                    prefs.vsrEnabled = enabled
                    mainDiag("VSR_CMD: enabled=$enabled mode=${prefs.vsrMode}")
                    restartVideoPath()
                }
            }
        val filter = IntentFilter(VSR_CMD_ACTION)
        ContextCompat.registerReceiver(this, receiver, filter, ContextCompat.RECEIVER_EXPORTED)
        vsrCmdReceiver = receiver
    }

    private fun activeVideoSurface(): Pair<Surface, Boolean>? {
        return if (shouldUseTextureView()) {
            currentTextureSurface?.takeIf { it.isValid }?.let { it to true }
        } else {
            currentSurfaceHolder?.surface?.takeIf { it.isValid }?.let { it to false }
        }
    }

    /**
     * Main-thread entry point. Everything expensive — MediaCodec construction
     * (which enumerates the codec list) and the VSR renderers' EGL setup — runs
     * on a background dispatcher, because this is reached from surfaceChanged,
     * onDisplaySize, onStreamCodecSelected, onStart and the settings toggles,
     * and each of those used to stall the UI thread for hundreds of
     * milliseconds. The result is published back here behind the
     * videoPipelineGeneration fence, so a build whose pipeline was retired
     * while it ran is released instead of published.
     */
    private fun initializeDecoderForCurrentSurface() {
        if (streamClient == null || hostIdle || !activityInForeground ||
            !(getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        ) return
        if (displayWidth <= 0 || displayHeight <= 0) {
            mainDiag("initializeDecoder skipped — no display config yet")
            return
        }
        // AVC-only device: an HEVC decoder can never decode the H.264 stream
        // the Mac will send, so wait for codecSelected — but only for a bounded
        // time. The host arms its negotiation once after connect and a client
        // that misses the window is never told which codec to expect, so
        // waiting for that message forever is a permanent black screen.
        if (!CodecCapabilities.hasHevcDecoder && streamClient?.codecNegotiated != true) {
            val graceRemainingMs = codecNegotiationGraceMs()
            if (graceRemainingMs > 0L) {
                mainDiag("initializeDecoder deferred — AVC-only device awaiting codec negotiation (${graceRemainingMs}ms left)")
                awaitCodecNegotiation()
                return
            }
            mainDiag("initializeDecoder proceeding with H.264 — the Mac never sent codecSelected")
        }

        val (surface, useTextureView) =
            activeVideoSurface() ?: run {
                val kind = if (shouldUseTextureView()) "TextureView" else "SurfaceView"
                mainDiag("initializeDecoder skipped — no valid $kind surface")
                return
            }

        val reusable = videoDecoder
        if (reusable != null && decoderUsingTextureView == useTextureView && sgsrRenderer == null && cflRenderer == null) {
            if (!reusable.needsResolutionUpdate(displayWidth, displayHeight)) return
            val decoder = reusable
            val width = displayWidth
            val height = displayHeight
            val generation = videoPipelineGeneration
            lifecycleScope.launch(Dispatchers.Default) {
                decoder.updateResolution(width, height)
                if (generation != videoPipelineGeneration) return@launch
                mainDiag("Decoder resolution updated to ${width}x$height")
            }
            return
        }

        val request =
            VideoPipelineRequest(
                surface = surface,
                surfaceIsValid = surface.isValid,
                width = displayWidth,
                height = displayHeight,
                display =
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        display
                    } else {
                        @Suppress("DEPRECATION")
                        windowManager.defaultDisplay
                    },
                mime =
                    if (streamClient?.streamCodecIsHevc == false) {
                        MediaFormat.MIMETYPE_VIDEO_AVC
                    } else {
                        MediaFormat.MIMETYPE_VIDEO_HEVC
                    },
                useTextureView = useTextureView,
                gles31 = supportsGles31(),
                vsrEnabled = prefs.vsrEnabled,
                vsrMode = prefs.vsrMode,
                cflStrength = prefs.cflStrength,
                vsrSharpness = prefs.vsrSharpness,
                vsrEdgeThreshold = prefs.vsrEdgeThreshold,
                wirelessSession = streamClient?.isWirelessSession == true,
            )
        val key = request.key()
        if (key == inFlightPipelineKey) {
            mainDiag("initializeDecoder skipped — an identical decoder build is already running")
            return
        }

        releaseVideoPipeline()
        decoderUsingTextureView = useTextureView
        val generation = videoPipelineGeneration
        inFlightPipelineKey = key

        mainDiag(
            "initializeDecoder called, surface=$surface, valid=${request.surfaceIsValid}, " +
                "res=${request.width}x${request.height}, texture=$useTextureView",
        )

        lifecycleScope.launch(Dispatchers.Default) {
            val startedNs = System.nanoTime()
            val pipeline =
                try {
                    buildVideoPipeline(request)
                } catch (e: Exception) {
                    mainDiag("Decoder init FAILED: ${e.message}")
                    log("❌ Failed to initialize decoder: ${e.message}")
                    withContext(Dispatchers.Main) {
                        if (generation != videoPipelineGeneration) return@withContext
                        inFlightPipelineKey = null
                        updateStatus("Video decoder failed: ${e.message}")
                    }
                    return@launch
                }
            mainDiag(
                "Decoder pipeline built in ${"%.0f".format((System.nanoTime() - startedNs) / 1e6)}ms " +
                    "(mime=${request.mime}, bufferOutput=${pipeline.decoder.bufferOutputMode})",
            )
            var handedOver = false
            try {
                withContext(Dispatchers.Main) {
                    if (generation != videoPipelineGeneration) {
                        mainDiag("Discarding stale decoder build (surface or connection changed)")
                        pipeline.release()
                    } else {
                        inFlightPipelineKey = null
                        publishVideoPipeline(pipeline, request)
                    }
                    handedOver = true
                }
            } finally {
                // A destroyed Activity cancels this coroutine mid-handover; a
                // codec nobody ever published still has to be released.
                if (!handedOver) pipeline.release()
            }
        }
    }

    /** Everything the background build needs, read on the main thread. */
    private class VideoPipelineRequest(
        val surface: Surface,
        val surfaceIsValid: Boolean,
        val width: Int,
        val height: Int,
        val display: Display?,
        val mime: String,
        val useTextureView: Boolean,
        val gles31: Boolean,
        val vsrEnabled: Boolean,
        val vsrMode: String,
        val cflStrength: Float,
        val vsrSharpness: Float,
        val vsrEdgeThreshold: Float,
        val wirelessSession: Boolean,
    ) {
        fun key() =
            VideoPipelineKey(
                surface = surface,
                width = width,
                height = height,
                mime = mime,
                useTextureView = useTextureView,
                vsrEnabled = vsrEnabled,
                vsrMode = vsrMode,
                cflStrength = cflStrength,
                vsrSharpness = vsrSharpness,
                vsrEdgeThreshold = vsrEdgeThreshold,
                wirelessSession = wirelessSession,
            )
    }

    /** What makes two builds interchangeable. Surface compares by identity. */
    private data class VideoPipelineKey(
        val surface: Surface,
        val width: Int,
        val height: Int,
        val mime: String,
        val useTextureView: Boolean,
        val vsrEnabled: Boolean,
        val vsrMode: String,
        val cflStrength: Float,
        val vsrSharpness: Float,
        val vsrEdgeThreshold: Float,
        val wirelessSession: Boolean,
    )

    /**
     * One-shot latch for the "a rendered output proves this pipeline works"
     * signal. Set from the codec callback thread on the first output of each
     * published decoder and cleared when a new pipeline is published, so the
     * policy is reset once per healthy pipeline rather than once per frame.
     */
    @Volatile private var outputProgressPosted = false

    private class VideoPipeline(
        val decoder: VideoDecoder,
        val sgsr: SgsrRenderer?,
        val cfl: CflRenderer?,
    ) {
        fun release() {
            decoder.release()
            sgsr?.release()
            cfl?.release()
        }
    }

    /** Background thread: renderer creation + decoder construction. */
    private fun buildVideoPipeline(request: VideoPipelineRequest): VideoPipeline {
        var sgsr: SgsrRenderer? = null
        var cfl: CflRenderer? = null
        var decoderSurface = request.surface
        val cflOn =
            request.vsrEnabled && request.vsrMode.equals("cfl", true) &&
                request.gles31 && !request.useTextureView
        val vsrOn = request.vsrEnabled && request.gles31 && !request.useTextureView && !cflOn

        if (cflOn) {
            // CfL chroma reconstruction via ByteBuffer-mode decode: the
            // decoder is configured WITHOUT a surface and hands
            // plane-accessible Images to the renderer (the ImageReader
            // route is dead on this SoC — opaque UBWC buffers whose
            // plane access is a fatal JNI abort).
            try {
                val renderer = CflRenderer()
                cfl = renderer
                renderer.onStats = { s ->
                    mainDiag("VSR stats: ${s.summary()}")
                    runOnUiThread { binding.streamStatusBarBinding.vsrText.text = s.summary() }
                }
                renderer.onUnavailable = { reason ->
                    mainDiag("CfL unavailable ($reason) — disabling, direct path")
                    runOnUiThread {
                        prefs.vsrEnabled = false
                        binding.streamStatusBarBinding.vsrText.text = getString(R.string.vsr_cfl_fallback)
                        restartVideoPath()
                    }
                }
                renderer.setStrength(request.cflStrength)
                renderer.initialize(request.surface, request.width, request.height)
                mainDiag("CfL active (luma-guided chroma reconstruction, buffer decode)")
            } catch (e: Exception) {
                mainDiag("CfL init failed (${e.message}) — falling back to direct surface")
                cfl?.release()
                cfl = null
                runOnUiThread { binding.streamStatusBarBinding.vsrText.text = getString(R.string.vsr_fallback) }
            }
        } else if (vsrOn) {
            try {
                val renderer = SgsrRenderer(applicationContext)
                sgsr = renderer
                renderer.onStats = { s ->
                    mainDiag(
                        "VSR stats: ${s.summary()} " +
                            "p95=${"%.1f".format(s.cpuP95Ms)}ms",
                    )
                    runOnUiThread { binding.streamStatusBarBinding.vsrText.text = s.summary() }
                }
                renderer.setMode(SgsrRenderer.Mode.from(request.vsrMode))
                renderer.setSharpness(request.vsrSharpness)
                renderer.setEdgeThreshold(request.vsrEdgeThreshold)
                renderer.initialize(request.surface, request.width, request.height)
                decoderSurface = renderer.decoderSurfaceRef ?: request.surface
                mainDiag("VSR active: mode=${request.vsrMode} sharpness=${request.vsrSharpness}")
            } catch (e: Exception) {
                mainDiag("VSR init failed (${e.message}) — falling back to direct surface")
                sgsr?.release()
                sgsr = null
                runOnUiThread { binding.streamStatusBarBinding.vsrText.text = getString(R.string.vsr_fallback) }
            }
        } else {
            runOnUiThread {
                binding.streamStatusBarBinding.vsrText.text =
                    if (request.vsrEnabled) getString(R.string.vsr_not_available) else getString(R.string.ui_off)
            }
        }

        val decoder =
            try {
                VideoDecoder(
                    decoderSurface,
                    request.display,
                    request.width,
                    request.height,
                    request.mime,
                    bufferOutput = cfl != null,
                    wireless = request.wirelessSession,
                    targetFrameRate =
                        if (request.wirelessSession) WirelessFreshnessPolicy.TARGET_FRAME_RATE else null,
                )
            } catch (e: Exception) {
                // The renderers are not published yet, so this is the only
                // reference that can release them.
                sgsr?.release()
                cfl?.release()
                throw e
            }
        return VideoPipeline(decoder, sgsr, cfl)
    }

    /** Main thread: wire callbacks and hand the pipeline to the frame path. */
    private fun publishVideoPipeline(
        pipeline: VideoPipeline,
        request: VideoPipelineRequest,
    ) {
        val decoder = pipeline.decoder
        videoDecoder = decoder
        // A fresh pipeline gets its own chance to prove output progression.
        outputProgressPosted = false
        sgsrRenderer = pipeline.sgsr
        cflRenderer = pipeline.cfl

        streamClient?.let { client -> bindDecoderCallbacks(client, activeConnectionGeneration) }
        pipeline.cfl?.let { renderer ->
            // Every renderer-bound callback below is identity-gated. MediaCodec
            // and EGL callbacks can both arrive after release(), and an ungated
            // late callback would push frames into, or resize, the *replacement*
            // pipeline using the retired codec's state.
            decoder.onDecodedImage = { img, done -> renderer.submitImage(img, done) }
            decoder.onColorRange = { range ->
                if (videoDecoder === decoder) renderer.setFullRange(range == MediaFormat.COLOR_RANGE_FULL)
            }
            decoder.onImageOutputUnavailable = {
                runOnUiThread {
                    if (videoDecoder !== decoder) return@runOnUiThread
                    prefs.vsrEnabled = false
                    binding.streamStatusBarBinding.vsrText.text = getString(R.string.vsr_cfl_fallback)
                    restartVideoPath()
                }
            }
        }
        decoder.onDecodedFormat = { w, h, cl, cr, ct, cb ->
            mainDiag("decoder output format ${w}x$h crop=$cl,$cr,$ct,$cb")
            if (DisplayConfig.fromWire(w, h, 0) == null) {
                mainDiag("ignored unsafe decoder output size ${w}x$h")
            } else if (videoDecoder === decoder) {
                // CfL self-sizes from each Image; SGSR needs the coded output size.
                sgsrRenderer?.resizeStream(w, h)
            }
        }
        decoder.onFrameRendered = rendered@{
            // A real rendered output is the only proof that a pipeline works, and
            // it is only returned ONCE per published decoder: this fires on the
            // codec's own callback thread for every output frame, so mutating the
            // policy from it would race the UI thread and touching views would
            // churn the UI on every frame. Post a single guarded reset.
            if (videoDecoder !== decoder || outputProgressPosted) return@rendered
            outputProgressPosted = true
            runOnUiThread {
                if (videoDecoder !== decoder) return@runOnUiThread
                videoRecoveryPolicy.onOutputProgress()
                videoFailureNotified = false
                if (isConnected && streamClient?.isWirelessSession == false) {
                    lastUsbSession?.everConnected = true
                    usbReconnectPolicy.onConnected()
                }
            }
        }
        decoder.onDecoderStalled = {
            // Superseded by the decoder's own 4s output-progress watchdog, which
            // reports through onDecoderFailure with a stable reason prefix. Keep
            // this as a diagnostic-only breadcrumb so a stall is still visible in
            // logs even though recovery is driven from the newer signal.
            mainDiag("decoder reported stall (recovery is driven by onDecoderFailure)")
        }
        decoder.onDecoderFailure = { reason -> handleDecoderFailure(decoder, reason) }
        streamClient?.requestKeyframe(force = true, reason = "decoder initialized")
        mainDiag("Decoder initialized OK ${request.width}x${request.height} mime=${request.mime}, texture=${request.useTextureView}")
        log(
            "✅ Decoder initialized ${request.width}x${request.height} ${request.mime} " +
                "(${request.display?.refreshRate ?: 60f}Hz)",
        )
    }

    /**
     * One entry point for every fatal video-pipeline signal: codec onError,
     * oversized frames the codec cannot accept, and the no-output watchdog.
     *
     * [decoder] must be the instance the callback was captured on. A released
     * decoder can still deliver queued callbacks; without the identity check a
     * late failure from a retired pipeline would tear down its healthy
     * replacement and start a rebuild loop that never terminates.
     */
    private fun handleDecoderFailure(
        decoder: VideoDecoder,
        reason: String,
    ) {
        runOnUiThread {
            if (videoDecoder !== decoder) return@runOnUiThread
            if (!videoRecoveryPolicy.shouldRecover()) {
                mainDiag("Video pipeline failed permanently: $reason (attempts=${videoRecoveryPolicy.attemptCount})")
                val cap = CodecCapabilities.maxDecodeSize(decoder.mime)
                // Tear the whole session down, not just the codec. While
                // isConnected stays true the connection card stays hidden, so a
                // terminal decoder failure would leave the user staring at a
                // black screen with no visible Connect action. disconnect()
                // restores the UI (Connect re-enabled, status/indicator reset),
                // releases the dead pipeline, and ends any wired recovery.
                disconnect()
                showTerminalVideoFailure(reason, cap)
                return@runOnUiThread
            }
            videoRecoveryJob?.cancel()
            // Capture the attempt number *before* recording, or the first
            // failure would be labelled attempt 2 and the backoff would be off
            // by one step.
            val attempt = videoRecoveryPolicy.nextAttemptNumber()
            videoRecoveryPolicy.recordFailure()
            val delayMs = videoRecoveryPolicy.delayForAttempt(attempt)
            mainDiag("Video pipeline failure '$reason' — rebuild #$attempt in ${delayMs}ms")
            if (!videoFailureNotified) {
                videoFailureNotified = true
                toast("Video decoder stopped — recovering")
            }
            videoRecoveryJob =
                lifecycleScope.launch {
                    delay(delayMs)
                    // Surface, session, and connection can all change during the
                    // backoff; only rebuild the still-current, still-live one.
                    if (videoDecoder === decoder && isConnected) restartVideoPath()
                }
        }
    }

    /**
     * The bounded rebuild budget is spent. Tell the user what to do instead of
     * leaving the tablet a black SurfaceView with a green "connected" status.
     */
    private fun showTerminalVideoFailure(
        reason: String,
        cap: Pair<Int, Int>?,
    ) {
        val capText = cap?.let { " (max ~${it.first}x${it.second})" } ?: ""
        // An oversize stream is a resolution problem, so name it explicitly
        // instead of telling the user a generic decoder "stopped".
        val hint =
            if (reason.startsWith(DecoderRecoveryPolicy.REASON_INPUT_TOO_LARGE)) {
                "This tablet cannot decode the Mac's current stream resolution. " +
                    "Lower the Mac's display resolution or disable HiDPI, then tap Connect."
            } else {
                "Lower the Mac's resolution or disable HiDPI, then tap Connect to try again."
            }
        toast(
            "Video stopped and did not recover$capText. $hint",
        )
        updateStatus("Video decoder failed — reconnect to retry")
    }

    /**
     * Deliver frames from the socket thread without losing the first sync frame
     * to the UI-thread decoder startup race. The Mac stream can begin sending
     * immediately after display config; if the decoder is still being created,
     * release the bytes and ask for a throttled refresh so the next frame is an
     * IDR instead of leaving the decoder waiting on a P-frame forever.
     */
    private fun deliverFrame(
        client: StreamClient,
        generation: Long,
        frameData: ByteArray,
        frameSize: Int,
        timestamp: Long,
        isKeyframe: Boolean,
    ) {
        // Frames are the strongest activity signal there is, and this runs on
        // the socket thread: only the idle clock and possibly the Wi-Fi lock
        // are touched, never the UI.
        noteWifiActivity()

        var decoder: VideoDecoder? = null
        var shouldRequestKeyframe = false
        val current = connectionGenerationFence.runIfCurrent(
            generation,
            predicate = { streamClient === client },
        ) {
            decoder = videoDecoder?.takeIf { it.isReady }
            shouldRequestKeyframe = decoder == null && displayWidth > 0 && displayHeight > 0
        }
        if (!current) return
        val readyDecoder = decoder
        if (readyDecoder != null) {
            // MediaCodec input-slot waits can last tens of milliseconds. They
            // must not hold the global connection fence: disconnect and
            // replacement-connect paths need that monitor on the UI thread.
            // VideoDecoder generations/isRunning make a concurrent release
            // inert for this handoff.
            readyDecoder.decode(frameData, frameSize, timestamp, isKeyframe)
        } else {
            if (shouldRequestKeyframe) client.requestKeyframe(reason = "decoder not ready")
            mainDiag("FRAME DROPPED: decoder not ready; requested refresh=$isKeyframe")
        }
    }

    /** Wire all stream callbacks through the same client and generation fence. */
    private fun setupStreamClientCallbacks(
        client: StreamClient,
        generation: Long,
        host: String,
    ) {
        client.onFrameReceived = { frameData, frameSize, timestamp, isKeyframe ->
            deliverFrame(client, generation, frameData, frameSize, timestamp, isKeyframe)
        }

        bindDecoderCallbacks(client, generation)

        client.onLatencyMeasured = { rttMs ->
            if (isCurrentConnection(client, generation)) {
                runOnUiThread {
                    if (isCurrentConnection(client, generation)) {
                        binding.streamStatusBarBinding.latencyText.text = getString(R.string.metric_latency_ms, rttMs)
                    }
                }
            }
        }

        client.onHostIdle = { idle ->
            runOnUiThread {
                if (isCurrentConnection(client, generation) && isConnected) applyHostIdle(idle)
            }
        }

        // Real panel backlight from the host (BRIGHT over control channel).
        client.onBrightness = { v ->
            connectionGenerationFence.runIfCurrent(
                generation,
                predicate = { streamClient === client },
            ) {
                applyBacklight(v)
            }
        }

        client.onWirelessRetry = { attempt, maxAttempts ->
            runOnUiThread {
                if (isCurrentConnection(client, generation)) {
                    showReconnectProgress(
                        getString(R.string.reconnect_wireless_progress, attempt, maxAttempts),
                        attempt,
                        maxAttempts,
                    )
                }
            }
        }

        client.onConnectionStatus = { connected ->
            runOnUiThread {
                if (!isCurrentConnection(client, generation)) {
                    if (connected) client.disconnect()
                    return@runOnUiThread
                }

                isConnected = connected
                macServerKnownAvailable = connected
                updateStatus(if (connected) "Connected - Streaming active" else "Disconnected")
                if (connected) {
                    binding.streamStatusBarBinding.linkStateText.text = getString(R.string.link_state_live)
                    binding.streamStatusBarBinding.linkStateText.setTextColor(
                        ContextCompat.getColor(this, R.color.ss_accent),
                    )
                }
                binding.connectButton.isEnabled = !connected
                binding.disconnectButton.isEnabled = connected
                binding.statusIndicator.setBackgroundResource(
                    if (connected) android.R.color.holo_green_light else android.R.color.holo_red_light,
                )
                if (connected) {
                    // TCP acceptance alone does not prove video works. Keep
                    // outage budgets until this session renders real output.
                    usbReconnectJob?.cancel()
                    usbReconnectJob = null
                    val isForeground =
                        lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)
                    client.setLivenessPaused(!isForeground)
                    applyPowerPolicy()
                    // A reconnect that lands while backgrounded is still an
                    // unattended session and gets the same bounded lifetime.
                    if (!isForeground && autoDisconnectJob?.isActive != true) {
                        scheduleAutoDisconnect("backgrounded")
                    }
                    if (isForeground) startPingTimer() else stopPingTimer()
                    stopChecklistUpdates()
                    enableFullscreenMode()
                    binding.settingsPanel.visibility = View.GONE
                    applySettingsButtonVisibility()
                    // Seed the live input mode. Nothing is in flight at connect,
                    // so this bypasses the gesture-abort path deliberately.
                    inputMode = prefs.inputMode
                    restoreSettingsButtonPosition()
                    updateOverlayVisibility(prefs.showStatsOverlay)
                    if (client.isWirelessSession) {
                        val entry = pairedHostStorage.load()
                        wirelessController.onConnectSuccess(
                            entry?.macName ?: "Mac",
                            client.connectedHost ?: entry?.host ?: host,
                        )
                    }
                } else {
                    clearHostIdle()
                    applyPowerPolicy()
                    // Captured before the field is cleared: the resume path has to
                    // prove this drop belongs to the client that just died, and
                    // isCurrentConnection only holds while the field still
                    // points at that client.
                    val dropBelongsToCurrentSession = connectionGenerationFence.runIfCurrent(
                        generation,
                        predicate = { streamClient === client },
                    ) {
                        streamClient = null
                    }
                    stopPingTimer()
                    releaseVideoPipeline()
                    displayWidth = 0
                    displayHeight = 0
                    displayFlipHorizontal = false
                    displayFlipVertical = false
                    displayConfigReceivedAtMs = 0L
                    applyDirectPixelMapping(0, 0)
                    disableFullscreenMode()
                    resetOrientationToSensor()
                    binding.settingsPanel.visibility = View.VISIBLE
                    binding.settingsButton.visibility = View.GONE
                    binding.streamStatusBarBinding.statusBar.visibility = View.GONE
                    if (client.isWirelessSession) {
                        // Wireless reconnection uses token-bound discovery and does
                        // not depend on the USB loopback checklist.
                        wirelessController.onStreamDisconnected()
                    } else {
                        startChecklistUpdates()
                        handleUsbSessionDropped(generation, dropBelongsToCurrentSession)
                        log("Connection lost — resuming the USB session if the Mac bridge recovers")
                    }
                }
            }
        }

        client.onCodecSelected = { isHevc ->
            if (isCurrentConnection(client, generation)) onStreamCodecSelected(client, generation, isHevc)
        }

        client.onDisplaySize = { width, height, rotation, flipHorizontal, flipVertical ->
            val accepted = connectionGenerationFence.runIfCurrent(
                generation,
                predicate = { streamClient === client },
            ) {
                // Commit dimensions while this client still owns the current
                // generation, so a retired callback cannot overwrite the next
                // session's display configuration.
                displayWidth = width
                displayHeight = height
                displayRotation = rotation
                displayFlipHorizontal = flipHorizontal
                displayFlipVertical = flipVertical
                displayConfigReceivedAtMs = System.currentTimeMillis()
            }
            if (accepted) {
                mainDiag("onDisplaySize: ${width}x$height @ $rotation°, h=$flipHorizontal, v=$flipVertical")
                warnIfAvcOnlyWithoutNegotiation()
                runOnUiThread {
                    connectionGenerationFence.runIfCurrent(
                        generation,
                        predicate = { streamClient === client },
                    ) {
                        binding.streamStatusBarBinding.resolutionText.text = getString(R.string.stream_resolution, width, height)
                        applyPowerPolicy()
                        applyRotation(rotation, flipHorizontal, flipVertical)
                        applyDirectPixelMapping(width, height)
                        initializeDecoderForCurrentSurface()
                    }
                }
                log("Display: ${width}x$height @ $rotation°")
            }
        }

        client.onStats = { fps, mbps ->
            if (isCurrentConnection(client, generation)) {
                runOnUiThread {
                    if (isCurrentConnection(client, generation)) {
                        binding.streamStatusBarBinding.fpsText.text = getString(R.string.metric_fps_value, fps)
                        binding.streamStatusBarBinding.bitrateText.text = getString(R.string.metric_bitrate_mbps, mbps)
                    }
                }
            }
        }
    }

    /** Route decoder keyframe requests to the client that owns this pipeline. */
    private fun bindDecoderCallbacks(client: StreamClient, generation: Long) {
        videoDecoder?.onKeyframeRequired = { force, reason ->
            if (isCurrentConnection(client, generation)) {
                client.requestKeyframe(force = force, reason = reason)
            }
        }
    }

    /**
     * A previously live USB session dropped. Wired recovery inside
     * [StreamClient] is terminal by design. One known host-side cause is the Mac
     * repairing its own crashed ADB server / torn-down `adb reverse` bridge,
     * which takes about two seconds, so a resume can recover a transient fault
     * the tablet itself cannot fix. Resume only a session that actually reached
     * "connected", only while the app is foreground and the screen interactive,
     * and only inside a finite budget. A user Disconnect, a background
     * transition, and a screen-off each end recovery, so an unplugged tablet
     * stops retrying instead of looping forever.
     *
     * [dropBelongsToCurrentSession] is computed before the status callback
     * nulls `streamClient`; that capture is the only point where the fence can
     * still prove the drop belongs to the session that just died.
     */
    private fun handleUsbSessionDropped(
        droppedGeneration: Long,
        dropBelongsToCurrentSession: Boolean,
    ) {
        val session = lastUsbSession?.takeIf { it.everConnected } ?: return
        val now = SystemClock.elapsedRealtime()
        usbReconnectPolicy.onSessionDropped(now)
        val eligible =
            // [dropBelongsToCurrentSession] is computed before streamClient is
            // cleared; a newer connect/disconnect would have advanced the
            // generation, so the drop belongs to a session the user replaced.
            dropBelongsToCurrentSession &&
                activeConnectionGeneration == droppedGeneration &&
                activityInForeground &&
                (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive &&
                prefs.connectionMode == ConnectionMode.USB
        if (!usbReconnectPolicy.shouldAttemptResume(eligible, now)) {
            // Only a genuinely eligible drop that ran out of budget earns a
            // prompt; a user Disconnect, background, or screen-off stays silent.
            if (eligible && usbReconnectPolicy.spent()) {
                usbReconnectPolicy.onSessionEnded()
                session.everConnected = false
                showError(getString(R.string.usb_fail_bridge_not_ready))
            }
            return
        }

        usbReconnectJob?.cancel()
        scheduleUsbResumeAttempt(droppedGeneration, dropBelongsToCurrentSession)
    }

    /**
     * Arm one resume attempt after the grace period. Each armed attempt consumes
     * exactly one unit of the finite budget, whether it succeeds or fails, so a
     * Mac that never returns exhausts the budget and then stops.
     */
    private fun scheduleUsbResumeAttempt(
        expectedGeneration: Long,
        dropBelongsToCurrentSession: Boolean,
    ) {
        val session = lastUsbSession?.takeIf { it.everConnected } ?: return
        usbReconnectJob =
            lifecycleScope.launch {
                // Let the Mac finish repairing adb reverse or relaunching;
                // fast local accept/close failures back off instead of burning
                // the whole recovery budget in the first seconds of the outage.
                val graceMs = usbReconnectPolicy.nextDelayMs()
                delay(graceMs)
                val stillEligible =
                    dropBelongsToCurrentSession &&
                        activeConnectionGeneration == expectedGeneration &&
                        activityInForeground &&
                        (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive &&
                        prefs.connectionMode == ConnectionMode.USB &&
                        streamClient == null
                if (!stillEligible) return@launch
                if (!usbReconnectPolicy.recordAttempt(SystemClock.elapsedRealtime())) return@launch
                mainDiag(
                    "USB session resume attempt ${usbReconnectPolicy.attemptCount} " +
                        "(grace ${graceMs}ms)",
                )
                showReconnectProgress(
                    getString(
                        R.string.reconnect_usb_progress,
                        usbReconnectPolicy.attemptCount,
                        usbReconnectPolicy.maxAttempts,
                    ),
                    usbReconnectPolicy.attemptCount,
                    usbReconnectPolicy.maxAttempts,
                )
                connectUsb(session)
            }
    }

    /**
     * Rebuild the wired client for one automatic resume. Mirrors [connect]'s
     * teardown so every attempt starts from exactly the state a user-initiated
     * Connect would. A failure here schedules another bounded attempt until the
     * policy's finite window closes, then prompts the user.
     */
    private fun connectUsb(
        session: UsbSession,
    ) {
        val (generation, retiredClient) = retireCurrentStreamForNewGeneration()
        // session.everConnected stays true on purpose: this IS the resume of a
        // previously live session, so if this attempt also fails to establish, the
        // resulting status(false) drop must still be eligible for the next
        // bounded attempt. The recovery budget is intentionally not reset here.
        retiredClient?.disconnect()
        releaseVideoPipeline()
        isConnected = false
        clearHostIdle()
        applyPowerPolicy()
        displayWidth = 0
        displayHeight = 0
        displayFlipHorizontal = false
        displayFlipVertical = false
        displayConfigReceivedAtMs = 0L
        val client =
            StreamClient(
                session.host,
                session.port,
                applicationContext,
                controlHost = session.controlHost,
                controlPort = session.controlPort,
            )
        if (!connectionGenerationFence.runIfCurrent(generation) { streamClient = client }) {
            client.disconnect()
            return
        }
        setupStreamClientCallbacks(client, generation, session.host)

        lifecycleScope.launch(Dispatchers.IO) {
            try {
                log("Resuming USB session to ${EndpointFormat.of(session.host, session.port)}...")
                client.connect()
            } catch (e: kotlinx.coroutines.CancellationException) {
                // Lifecycle teardown cancels this coroutine; swallowing the
                // cancellation would count as a clean completion of structured
                // concurrency work that was asked to stop.
                throw e
            } catch (e: Exception) {
                // Recovery is owned by the onConnectionStatus(false) callback
                // above, which StreamClient emits from its `finally` even for a
                // never-established attempt. Doing anything here would race that
                // callback: clearing streamClient first would make the status
                // handler's drop fence fail and silently skip the next attempt.
                log("USB resume attempt did not establish: ${e.message}")
            }
        }
    }

    private fun connectWireless(
        host: String,
        port: Int,
        token: ByteArray,
        deviceName: String,
        controlPort: Int? = null,
        alternateHosts: List<String> = emptyList(),
    ) {
        videoRecoveryPolicy.reset()
        videoFailureNotified = false
        val (generation, retiredClient) = retireCurrentStreamForNewGeneration()
        // Switching to a wireless session retires the remembered wired endpoint
        // so a later wireless drop can never resume a stale USB session.
        lastUsbSession?.everConnected = false
        usbReconnectJob?.cancel()
        usbReconnectJob = null
        usbReconnectPolicy.onSessionEnded()
        retiredClient?.disconnect()
        releaseVideoPipeline()
        isConnected = false
        clearHostIdle()
        applyPowerPolicy()
        displayWidth = 0
        displayHeight = 0
        displayFlipHorizontal = false
        displayFlipVertical = false
        displayConfigReceivedAtMs = 0L

        val client =
            StreamClient(
                host,
                port,
                applicationContext,
                controlPort = controlPort ?: port + 1,
                alternateHosts = alternateHosts,
            )
        if (!connectionGenerationFence.runIfCurrent(generation) { streamClient = client }) {
            client.disconnect()
            return
        }
        setupStreamClientCallbacks(client, generation, host)

        lifecycleScope.launch(Dispatchers.IO) {
            try {
                log("Connecting wirelessly to ${EndpointFormat.of(host, port)}...")
                client.connectWireless(token, deviceName)
                // NOTE: onConnectSuccess is fired from the onConnectionStatus(true)
                // listener (above) right after handshake OK — not here. This line
                // would otherwise run AFTER the receive loop exits, i.e. AFTER
                // disconnect, incorrectly transitioning back to CONNECTED.
            } catch (e: StreamClient.WirelessConnectError) {
                if (!isCurrentConnection(client, generation)) return@launch
                runOnUiThread {
                    if (isCurrentConnection(client, generation)) wirelessController.onConnectError(e)
                }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                if (!isCurrentConnection(client, generation)) return@launch
                log("Wireless connect failed: ${e.message}")
                runOnUiThread {
                    if (isCurrentConnection(client, generation)) {
                        wirelessController.onConnectError(StreamClient.WirelessConnectError.NetworkUnreachable)
                    }
                }
            }
        }
    }

    private fun connect(
        host: String,
        port: Int,
    ) {
        // Invalidate and close the previous client before creating its
        // replacement. Older callbacks are fenced by this generation.
        usbReconnectJob?.cancel()
        usbReconnectJob = null
        usbReconnectPolicy.onSessionEnded()
        videoRecoveryPolicy.reset()
        videoFailureNotified = false
        val (generation, retiredClient) = retireCurrentStreamForNewGeneration()
        retiredClient?.disconnect()
        releaseVideoPipeline()
        isConnected = false
        clearHostIdle()
        applyPowerPolicy()
        displayWidth = 0
        displayHeight = 0
        displayFlipHorizontal = false
        displayFlipVertical = false
        displayConfigReceivedAtMs = 0L

        // E3 carries bulk video through 10.77.0.1:54326. Keep tiny
        // latency/control packets on their dedicated adb-reverse port
        // so they cannot sit behind raw video frames in the E3 pipe.
        val usesE3VideoPath = host == LEGACY_E3_HOST && port == LEGACY_E3_PORT
        val controlHost = if (usesE3VideoPath) "127.0.0.1" else host
        val controlPort = if (usesE3VideoPath) 54322 else port + 1
        val client =
            StreamClient(
                host,
                port,
                applicationContext,
                controlHost = controlHost,
                controlPort = controlPort,
            )
        if (!connectionGenerationFence.runIfCurrent(generation) { streamClient = client }) {
            client.disconnect()
            return
        }
        // Remember the wired endpoint while the user is asking for it, so a drop
        // of a session that actually reached "connected" can be resumed without
        // requiring the connection card to be visible again.
        lastUsbSession = UsbSession(host, port, controlHost, controlPort)
        setupStreamClientCallbacks(client, generation, host)

        lifecycleScope.launch(Dispatchers.IO) {
            try {
                log("Connecting to ${EndpointFormat.of(host, port)}...")
                client.connect()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                if (activeConnectionGeneration != generation) return@launch
                log("USB connect failed: ${e.javaClass.simpleName}: ${e.message}")
                // The Mac app owns adb reverse and repairs the bridge on its
                // own; these messages must never send a tablet user to a
                // Mac Terminal.
                val errorMessage =
                    when (UsbConnectFailure.from(e)) {
                        UsbConnectFailure.USB_BRIDGE_NOT_READY ->
                            getString(R.string.usb_fail_bridge_not_ready)

                        UsbConnectFailure.USB_BRIDGE_UNREACHABLE ->
                            getString(R.string.usb_fail_bridge_unreachable)

                        UsbConnectFailure.TIMED_OUT ->
                            getString(R.string.usb_fail_timed_out)

                        UsbConnectFailure.OTHER -> getString(R.string.usb_fail_generic)
                    }
                runOnUiThread {
                    if (activeConnectionGeneration != generation) return@runOnUiThread
                    updateStatus(getString(R.string.connection_failed_status))
                    showError(errorMessage)
                }
            }
        }
    }

    private fun isCurrentConnection(
        client: StreamClient,
        generation: Long,
    ): Boolean = connectionGenerationFence.runIfCurrent(
        generation,
        predicate = { streamClient === client },
    ) {}

    private fun retireCurrentStreamForNewGeneration(): Pair<Long, StreamClient?> =
        connectionGenerationFence.withLock {
            val generation = connectionGenerationFence.advance()
            val retiredClient = streamClient
            streamClient = null
            generation to retiredClient
        }

    private fun applyHostIdle(idle: Boolean) {
        if (hostIdle == idle) return
        hostIdle = idle
        if (idle) settingsDialog?.dismiss()
        binding.hostIdleOverlay.visibility = if (idle) View.VISIBLE else View.GONE
        updateVideoSurfaceVisibility()
        applySettingsButtonVisibility()
        updateOverlayVisibility(prefs.showStatsOverlay)
        applyPowerPolicy()
        val interactive = (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        val active = !idle && activityInForeground && interactive
        streamClient?.setLivenessPaused(!active)
        if (idle) {
            stopPingTimer()
            cancelAutoDisconnect()
            releaseVideoPipeline()
            activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
            regularTouchActive = false
            inputPredictor.reset()
        } else if (active) {
            startPingTimer()
            initializeDecoderForCurrentSurface()
        } else {
            scheduleAutoDisconnect(if (interactive) "backgrounded" else "screen-off")
        }
    }

    private fun clearHostIdle() {
        if (!hostIdle) return
        hostIdle = false
        binding.hostIdleOverlay.visibility = View.GONE
        updateVideoSurfaceVisibility()
    }

    private fun updateVideoSurfaceVisibility() {
        binding.surfaceView.visibility = if (hostIdle) View.INVISIBLE else View.VISIBLE
        binding.textureView.visibility = if (!hostIdle && shouldUseTextureView()) View.VISIBLE else View.GONE
    }

    private fun disconnect(restoreUi: Boolean = true) {
        val retiredClient = connectionGenerationFence.withLock {
            connectionGenerationFence.advance()
            streamClient.also { streamClient = null }
        }
        // An explicit Disconnect (or teardown) ends automatic USB recovery. The
        // generation bump below makes the dropped client's status callback inert,
        // so this is the single place that has to cancel the pending resume.
        usbReconnectJob?.cancel()
        usbReconnectJob = null
        usbReconnectPolicy.onSessionEnded()
        // The remembered endpoint must not auto-resume later: recovery is for a
        // drop the user did not ask for, and an explicit Disconnect must not be
        // undone by a backgrounded status callback from the dead client.
        lastUsbSession?.everConnected = false
        stopPingTimer()
        retiredClient?.disconnect()
        releaseVideoPipeline()
        isConnected = false
        clearHostIdle()
        cancelAutoDisconnect()
        applyPowerPolicy()
        // The server was reachable for this session; a user-initiated local
        // disconnect says nothing about its current availability.
        macServerKnownAvailable = null
        activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
        regularTouchActive = false
        // The Mac's input state is gone with the transport, so a mid-gesture
        // abort is neither needed nor possible here. Re-seed the mode from prefs
        // so a setting changed while disconnected takes effect on next connect.
        inputPredictor.reset()
        inputMode = prefs.inputMode
        // Reset display config so next connect defers decoder init until config arrives
        displayWidth = 0
        displayHeight = 0
        displayFlipHorizontal = false
        displayFlipVertical = false
        displayConfigReceivedAtMs = 0L
        if (!restoreUi) {
            log("Disconnected")
            return
        }
        runOnUiThread {
            updateStatus("Disconnected")
            binding.connectButton.isEnabled = true
            binding.disconnectButton.isEnabled = false
            binding.statusIndicator.setBackgroundResource(R.drawable.status_indicator_neutral)
            disableFullscreenMode()
            resetOrientationToSensor()
            binding.settingsPanel.visibility = View.VISIBLE
            binding.settingsButton.visibility = View.GONE
            binding.streamStatusBarBinding.statusBar.visibility = View.GONE
            applyDirectPixelMapping(0, 0)
            binding.textureView.visibility = View.GONE
            applyTextureTransform()
            if (prefs.connectionMode == ConnectionMode.USB) {
                startChecklistUpdates()
            }
        }
        log("Disconnected")
    }

    private fun startPingTimer() {
        stopPingTimer()
        pingJob =
            lifecycleScope.launch(Dispatchers.IO) {
                while (true) {
                    kotlinx.coroutines.delay(1000) // Ping every 1 second
                    streamClient?.sendPing()
                }
            }
    }

    private fun stopPingTimer() {
        pingJob?.cancel()
        pingJob = null
    }

    private fun cleanup() {
        try {
            // The activity is going away: do not resurrect checklist polling or
            // touch views that are being torn down.
            disconnect(restoreUi = false)
            currentTextureSurface?.release()
            currentTextureSurface = null

            applyPowerPolicy()
        } catch (e: Exception) {
            log("⚠️ Cleanup error: ${e.message}")
        }
    }

    private fun handleTouch(
        view: View,
        event: MotionEvent,
    ) {
        val action = event.actionMasked

        // Resolve the input mode against this event BEFORE any classification or
        // ownership work. Deciding "is this the pen?" first is what made a
        // disabled pen an input blocker: the pen still claimed the sequence and
        // the ownership branch below then discarded every companion finger for
        // the whole contact, so a pen resting on the tablet silenced touch.
        if (!InputFilterPolicy.shouldForward(
                mode = inputMode,
                hasStylusPointer = eventHasStylusPointer(event),
                stylusOwnsGesture = activeStylusPointerId != MotionEvent.INVALID_POINTER_ID,
            )
        ) {
            // Consume rather than ignore: the surface listener already returns
            // true for every event, and consuming keeps a filtered gesture from
            // leaking into system edge gestures.
            return
        }

        val stylusIndex = findStylusPointerIndex(event)

        // A pen touching the display must start a direct mouse stroke. If a
        // finger gesture was already pending, close that gesture before
        // handing ownership to the pen so the Mac never sees two active input
        // modes at once.
        if ((action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) && stylusIndex >= 0) {
            if (regularTouchActive) {
                val touchIndex = findNonStylusPointerIndex(event)
                if (touchIndex >= 0) {
                    sendTouchSample(view, event, touchIndex, 2)
                }
                regularTouchActive = false
            }
            if (activeStylusPointerId == MotionEvent.INVALID_POINTER_ID) {
                activeStylusPointerId = event.getPointerId(stylusIndex)
                sendStylusSample(view, event, stylusIndex, StylusProtocol.ACTION_DOWN)
            }
            return
        }

        // Once the pen owns the sequence, ignore any companion finger
        // pointers. This keeps an S Pen stroke continuous when the heel of a
        // hand rests on the tablet.
        if (activeStylusPointerId != MotionEvent.INVALID_POINTER_ID) {
            val activeIndex = event.findPointerIndex(activeStylusPointerId)
            when {
                action == MotionEvent.ACTION_CANCEL -> {
                    if (activeIndex >= 0) {
                        sendStylusSample(view, event, activeIndex, StylusProtocol.ACTION_UP)
                    }
                    activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
                }

                activeIndex >= 0 &&
                    (action == MotionEvent.ACTION_MOVE ||
                        (action == MotionEvent.ACTION_POINTER_UP && event.getPointerId(event.actionIndex) == activeStylusPointerId) ||
                        (action == MotionEvent.ACTION_UP && event.getPointerId(0) == activeStylusPointerId)) -> {
                    val stylusAction =
                        if (action == MotionEvent.ACTION_MOVE) StylusProtocol.ACTION_MOVE else StylusProtocol.ACTION_UP
                    sendStylusSample(view, event, activeIndex, stylusAction)
                    if (stylusAction == StylusProtocol.ACTION_UP) {
                        activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
                    }
                }
            }
            return
        }

        // If a device reports a stylus move without delivering its initial
        // ACTION_DOWN (seen after a surface recreation on some Samsung
        // firmware), recover the stroke instead of feeding it into touch
        // prediction.
        if (action == MotionEvent.ACTION_MOVE && stylusIndex >= 0) {
            activeStylusPointerId = event.getPointerId(stylusIndex)
            sendStylusSample(view, event, stylusIndex, StylusProtocol.ACTION_DOWN)
            return
        }

        // A SurfaceView reports width/height 0 before its first layout, and
        // 0/0 is NaN: coerceIn returns NaN unchanged, and the host's touch
        // parser has no finiteness guard. Normalise through the shared helper so
        // touch and stylus cannot disagree.
        if (!PointerCoordinates.isUsable(view.width, view.height)) {
            mainDiag("touch ignored — surface has no measured size (${view.width}x${view.height})")
            return
        }
        val x = PointerCoordinates.normalize(event.x, view.width, displayFlipHorizontal)
        val y = PointerCoordinates.normalize(event.y, view.height, displayFlipVertical)
        val pointerCount = event.pointerCount.coerceAtMost(2)

        var x2 = 0f
        var y2 = 0f
        if (pointerCount >= 2) {
            x2 = PointerCoordinates.normalize(event.getX(1), view.width, displayFlipHorizontal)
            y2 = PointerCoordinates.normalize(event.getY(1), view.height, displayFlipVertical)
        }

        when (action) {
            MotionEvent.ACTION_DOWN -> {
                regularTouchActive = true
                inputPredictor.reset()
                inputPredictor.addSample(x, y)
                sendTouchToHost(x, y, TOUCH_ACTION_DOWN, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                sendTouchToHost(x, y, TOUCH_ACTION_DOWN, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_MOVE -> {
                if (pointerCount == 1) {
                    inputPredictor.addSample(x, y)
                    val (px, py) = inputPredictor.predictPosition(12f)
                    sendTouchToHost(px, py, TOUCH_ACTION_MOVE, 1)
                } else {
                    sendTouchToHost(x, y, TOUCH_ACTION_MOVE, pointerCount, x2, y2)
                }
            }

            MotionEvent.ACTION_UP -> {
                regularTouchActive = false
                inputPredictor.reset()
                sendTouchToHost(x, y, TOUCH_ACTION_UP, 1)
            }

            MotionEvent.ACTION_POINTER_UP -> {
                sendTouchToHost(x, y, TOUCH_ACTION_UP, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_CANCEL -> {
                regularTouchActive = false
                inputPredictor.reset()
                sendTouchToHost(x, y, TOUCH_ACTION_UP, 1)
            }
        }
    }

    private fun handleStylusHover(
        view: View,
        event: MotionEvent,
    ): Boolean {
        val action = event.actionMasked
        if (action != MotionEvent.ACTION_HOVER_ENTER &&
            action != MotionEvent.ACTION_HOVER_MOVE &&
            action != MotionEvent.ACTION_HOVER_EXIT
        ) {
            return false
        }
        val stylusIndex = findStylusPointerIndex(event)
        if (stylusIndex < 0) return false
        if (!InputFilterPolicy.sendsStylusHover(inputMode)) return true
        sendStylusSample(view, event, stylusIndex, StylusProtocol.ACTION_HOVER)
        return true
    }

    /** Whether any pointer in this event is a pen or eraser. */
    private fun eventHasStylusPointer(event: MotionEvent): Boolean {
        for (index in 0 until event.pointerCount) {
            if (isStylusTool(event.getToolType(index))) return true
        }
        return false
    }

    private fun inputModeButtonId(mode: InputMode): Int =
        when (mode) {
            InputMode.BOTH -> R.id.inputModeBoth
            InputMode.TOUCH_ONLY -> R.id.inputModeTouch
            InputMode.PEN_ONLY -> R.id.inputModePen
            InputMode.OFF -> R.id.inputModeOff
        }

    private fun inputModeFromButtonId(id: Int): InputMode? =
        when (id) {
            R.id.inputModeBoth -> InputMode.BOTH
            R.id.inputModeTouch -> InputMode.TOUCH_ONLY
            R.id.inputModePen -> InputMode.PEN_ONLY
            R.id.inputModeOff -> InputMode.OFF
            else -> null
        }

    /**
     * Abort any gesture the Mac currently believes is in progress, then adopt
     * [mode].
     *
     * The host only ever learns a gesture ended from a terminating event:
     * `StreamingServer` keeps a mouse button logically down until one arrives,
     * and `AppDelegate.handleTouch` then refuses *all* finger input while
     * `stylusIsDown`. So changing the mode mid-gesture without this would leave
     * the Mac with a stuck button and a cursor that ignores the tablet.
     *
     * Both channels are terminated at the last coordinates actually sent, in the
     * same normalized space as the wire, and the predictor is reset so the next
     * enabled gesture is not extrapolated from the aborted one's samples.
     */
    private fun applyInputMode(mode: InputMode) {
        if (inputMode == mode && !regularTouchActive &&
            activeStylusPointerId == MotionEvent.INVALID_POINTER_ID
        ) {
            return
        }
        val client = streamClient
        if (client != null) {
            if (regularTouchActive) {
                client.sendTouch(lastSentTouchX, lastSentTouchY, TOUCH_ACTION_UP, 1)
            }
            if (activeStylusPointerId != MotionEvent.INVALID_POINTER_ID) {
                if (client.stylusSupported) {
                    client.sendStylus(
                        StylusInputEvent(
                            x = lastSentStylusX,
                            y = lastSentStylusY,
                            action = StylusProtocol.ACTION_UP,
                            toolType = MotionEvent.TOOL_TYPE_STYLUS,
                            pressure = 0f,
                            tilt = 0f,
                            orientation = 0f,
                            buttonState = 0,
                        ),
                    )
                } else {
                    client.sendTouch(lastSentStylusX, lastSentStylusY, TOUCH_ACTION_UP, 1)
                }
            }
        }
        regularTouchActive = false
        activeStylusPointerId = MotionEvent.INVALID_POINTER_ID
        inputPredictor.reset()
        inputMode = mode
    }

    private fun findStylusPointerIndex(event: MotionEvent): Int {
        val active = activeStylusPointerId
        if (active != MotionEvent.INVALID_POINTER_ID) {
            val activeIndex = event.findPointerIndex(active)
            if (activeIndex >= 0 && isStylusTool(event.getToolType(activeIndex))) {
                return activeIndex
            }
        }
        for (index in 0 until event.pointerCount) {
            if (isStylusTool(event.getToolType(index))) return index
        }
        return -1
    }

    private fun findNonStylusPointerIndex(event: MotionEvent): Int {
        for (index in 0 until event.pointerCount) {
            if (!isStylusTool(event.getToolType(index))) return index
        }
        return -1
    }

    private fun isStylusTool(toolType: Int): Boolean =
        toolType == MotionEvent.TOOL_TYPE_STYLUS || toolType == MotionEvent.TOOL_TYPE_ERASER

    private fun sendTouchSample(
        view: View,
        event: MotionEvent,
        pointerIndex: Int,
        action: Int,
    ) {
        if (!PointerCoordinates.isUsable(view.width, view.height)) return
        if (pointerIndex !in 0 until event.pointerCount) return
        val x = PointerCoordinates.normalize(event.getX(pointerIndex), view.width)
        val y = PointerCoordinates.normalize(event.getY(pointerIndex), view.height)
        sendTouchToHost(x, y, action, 1)
    }

    private fun sendStylusSample(
        view: View,
        event: MotionEvent,
        pointerIndex: Int,
        action: Int,
    ) {
        if (!PointerCoordinates.isUsable(view.width, view.height)) return
        if (pointerIndex !in 0 until event.pointerCount) return

        val x = PointerCoordinates.normalize(event.getX(pointerIndex), view.width, displayFlipHorizontal)
        val y = PointerCoordinates.normalize(event.getY(pointerIndex), view.height, displayFlipVertical)
        val pressure = if (action == StylusProtocol.ACTION_HOVER) 0f else event.getPressure(pointerIndex)
        val sample =
            StylusInputEvent(
                x = x,
                y = y,
                action = action,
                toolType = event.getToolType(pointerIndex),
                pressure = pressure,
                tilt = event.getAxisValue(MotionEvent.AXIS_TILT, pointerIndex),
                orientation = event.getAxisValue(MotionEvent.AXIS_ORIENTATION, pointerIndex),
                buttonState = event.buttonState,
            )

        val client = streamClient ?: return
        // Hover is still user interaction: the Mac may redraw the cursor or a
        // hover state, so the radio should already be out of power save.
        noteWifiActivity()
        // Recorded before the send so applyInputMode() can terminate a stroke at
        // the position the Mac last actually saw.
        lastSentStylusX = x
        lastSentStylusY = y
        if (client.stylusSupported) {
            client.sendStylus(sample)
        } else if (action != StylusProtocol.ACTION_HOVER) {
            // Older hosts do not acknowledge the extension. Preserve basic
            // touch compatibility until the host is updated.
            lastSentTouchX = x
            lastSentTouchY = y
            client.sendTouch(x, y, action.coerceAtMost(2), 1)
        }
    }

    /**
     * Any frame or user input proves the stream is active. Called on the socket
     * thread for frames, so this deliberately does no UI work and only touches
     * volatile state plus the thread-safe Wi-Fi lock.
     */
    private fun noteWifiActivity() {
        lastWifiActivityNs = System.nanoTime()
        if (!wifiLockRequested) return
        wifiLowLatencyLock.set(true)
        scheduleWifiIdleTicker()
    }

    /**
     * Apply the idle gate to the policy's base request. Called from the power
     * policy (lifecycle changes) and from the 500 ms ticker, so the lock is
     * released exactly once after the idle window and reacquired by the next
     * frame or input event.
     */
    private fun updateWifiLowLatencyLock() {
        val hold =
            wifiLockRequested &&
                WifiIdlePolicy.shouldHold(
                    nowNs = System.nanoTime(),
                    lastActivityNs = lastWifiActivityNs,
                    requested = true,
                )
        if (wifiLowLatencyLock.set(hold)) {
            mainDiag("Wi-Fi low-latency lock ${if (hold) "acquired" else "released (idle)"}")
        }
    }

    private fun scheduleWifiIdleTicker() {
        // Frames arrive on the socket thread. Marshal the check-and-set onto
        // the main loop so two callers cannot both start a self-rescheduling
        // ticker instance.
        wifiIdleHandler.post {
            if (wifiIdleTickerRunning) return@post
            wifiIdleTickerRunning = true
            wifiIdleHandler.postDelayed(wifiIdleTicker, WifiIdlePolicy.TICK_MS)
        }
    }

    /**
     * Send a touch sample and remember where it went, so a mid-gesture input
     * mode change can emit a terminating UP at the right coordinates.
     */
    private fun sendTouchToHost(
        x: Float,
        y: Float,
        action: Int,
        pointerCount: Int,
        x2: Float = 0f,
        y2: Float = 0f,
    ) {
        lastSentTouchX = x
        lastSentTouchY = y
        // Wake the radio before the Mac answers: a static desktop has had the
        // low-latency lock released, and the input-driven frame arrives within
        // a frame or two of this call.
        noteWifiActivity()
        streamClient?.sendTouch(x, y, action, pointerCount, x2, y2)
    }

    private fun applyRotation(
        rotation: Int,
        flipHorizontal: Boolean,
        flipVertical: Boolean,
    ) {
        requestedOrientation =
            when (rotation) {
                90 -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                180 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
                270 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT
                else -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            }

        binding.surfaceView.rotation = 0f
        updateVideoSurfaceVisibility()
        applyTextureTransform()

        log(
            "🔄 Orientation: ${when (rotation) {
                90 -> "Portrait"
                180 -> "Landscape (flipped)"
                270 -> "Portrait (flipped)"
                else -> "Landscape"
            }}${if (flipHorizontal || flipVertical) " mirrored" else ""}",
        )
    }

    private fun applyTextureTransform() {
        val view = binding.textureView
        val matrix = Matrix()
        val centerX = view.width / 2f
        val centerY = view.height / 2f
        matrix.postScale(
            if (displayFlipHorizontal) -1f else 1f,
            if (displayFlipVertical) -1f else 1f,
            centerX,
            centerY,
        )
        view.setTransform(matrix)
    }

    /**
     * Reset orientation to follow device sensor (when disconnected)
     */
    private fun resetOrientationToSensor() {
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
    }

    // Local diagnostic text is intentionally not translated.
    @SuppressLint("SetTextI18n")
    private fun log(message: String) {
        runOnUiThread {
            val current = binding.logText.text.toString()
            val lines = current.split("\n").takeLast(5)
            binding.logText.text = (lines + message).joinToString("\n")
        }
    }

    override fun onStart() {
        super.onStart()
        activityInForeground = true
        applyPowerPolicy()
        mainDiag(
            "onStart connected=$isConnected display=${displayWidth}x$displayHeight " +
                "client=${streamClient != null}",
        )
        val interactive = (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        if (interactive) {
            // Back in the foreground with the screen on — cancel any pending
            // background/screen-off auto-disconnect.
            cancelAutoDisconnect()
        } else if (isConnected) {
            // A fullscreen activity can restart while the screen is still off.
            scheduleAutoDisconnect("screen-off")
        }
        if (isConnected && !hostIdle) {
            // Samsung firmware can defer background socket delivery. Do not
            // queue pings while stopped; resume fresh RTT samples only after
            // the activity and decoder surface are visible again.
            streamClient?.setLivenessPaused(!interactive)
            if (interactive) startPingTimer()
            // Some Android builds recreate the SurfaceView without delivering a
            // second display-config packet. Rebind the decoder to the new
            // surface using the last negotiated stream dimensions.
            binding.surfaceView.post {
                if (isConnected) initializeDecoderForCurrentSurface()
            }
        }
    }

    override fun onStop() {
        super.onStop()
        // Android may turn the screen off after this Activity leaves the
        // foreground, so the screen-on and frame-rate requests go now.
        activityInForeground = false
        applyPowerPolicy()
        mainDiag(
            "onStop connected=$isConnected display=${displayWidth}x$displayHeight " +
                "client=${streamClient != null}",
        )
        // Do not queue pings while the activity is backgrounded. If Android
        // delays delivery, those pongs would otherwise be measured as
        // multi-second latency after the next foreground transition.
        streamClient?.setLivenessPaused(true)
        stopPingTimer()
        // Backgrounding ends automatic USB recovery: a resume that lands while
        // the tablet is away is exactly the unattended session the auto-disconnect
        // timer exists to tear down.
        usbReconnectJob?.cancel()
        usbReconnectJob = null
        usbReconnectPolicy.onSessionEnded()
        // Backgrounded while streaming: arm the auto-disconnect timer.
        if (!isConnected) return
        scheduleAutoDisconnect("backgrounded")
    }

    /**
     * Arm (or re-arm) the idle teardown. The idle start time survives a
     * re-arm, so a power change mid-countdown moves the deadline rather than
     * restarting the clock.
     */
    private fun scheduleAutoDisconnect(reason: String) {
        if (!isConnected || hostIdle) return
        if (backgroundedAtMs == 0L) backgroundedAtMs = System.currentTimeMillis()
        val idleSinceMs = backgroundedAtMs
        autoDisconnectReason = reason
        val secs =
            PowerPolicy.idleDisconnectSecs(
                configuredSecs =
                    Settings.System.getInt(
                        contentResolver,
                        "sidescreen_auto_disconnect_secs",
                        PowerPolicy.DEFAULT_IDLE_DISCONNECT_SECS,
                    ),
                externallyPowered = externallyPowered,
            )
        autoDisconnectJob?.cancel()
        autoDisconnectJob =
            lifecycleScope.launch {
                delay((idleSinceMs + secs * 1000L - System.currentTimeMillis()).coerceAtLeast(0L))
                val interactive = (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
                if (isConnected && backgroundedAtMs == idleSinceMs && (!activityInForeground || !interactive)) {
                    DiagLog.log(
                        "MA",
                        "auto-disconnect: $reason > ${secs}s (powered=$externallyPowered) — tearing down session",
                    )
                    disconnect()
                }
            }
    }

    private fun cancelAutoDisconnect() {
        backgroundedAtMs = 0L
        autoDisconnectJob?.cancel()
        autoDisconnectJob = null
    }

    override fun onDestroy() {
        powerStateReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: IllegalArgumentException) {
                // The activity context already removed the receiver.
            }
            powerStateReceiver = null
        }
        vsrCmdReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: IllegalArgumentException) {
                // The activity context already removed the receiver.
            }
            vsrCmdReceiver = null
        }
        wirelessController.close()
        wifiLockRequested = false
        lastWifiActivityNs = 0L
        wifiIdleTickerRunning = false
        wifiIdleHandler.removeCallbacks(wifiIdleTicker)
        wifiLowLatencyLock.set(false)
        super.onDestroy()
        stopChecklistUpdates()
        cleanup()
    }

    // ==================== Connection Checklist ====================

    private fun startChecklistUpdates() {
        // Stop any existing runnable first to prevent duplicates. This loop
        // updates device-local prerequisites only; it never opens a network
        // socket. The Mac status is learned only from an explicit Connect.
        checklistRunnable?.let {
            checklistHandler.removeCallbacks(it)
        }

        checklistRunnable =
            object : Runnable {
                override fun run() {
                    updateChecklist()
                    checklistHandler.postDelayed(this, 2000) // Update local state every 2 seconds
                }
            }
        checklistHandler.post(checklistRunnable!!)
    }

    private fun stopChecklistUpdates() {
        checklistRunnable?.let {
            checklistHandler.removeCallbacks(it)
            checklistRunnable = null
        }
    }

    private fun updateChecklist() {
        // Skip while connected or while an explicit connection attempt is in
        // flight. There are no automatic network probes here: a Mac status is
        // known only after the user has pressed Connect/Reconnect.
        if (isConnected || streamClient != null) return

        // Check Developer Mode (if we can run this app with USB debugging, dev mode is enabled)
        val isDeveloperModeEnabled =
            Settings.Secure.getInt(
                contentResolver,
                Settings.Global.DEVELOPMENT_SETTINGS_ENABLED,
                0,
            ) == 1
        updateChecklistItem(binding.checkDeveloperMode, isDeveloperModeEnabled)

        // Check USB Debugging (ADB enabled)
        val isAdbEnabled =
            Settings.Secure.getInt(
                contentResolver,
                Settings.Global.ADB_ENABLED,
                0,
            ) == 1
        updateChecklistItem(binding.checkUsbDebugging, isAdbEnabled)

        // In device/peripheral mode Android does not expose the Mac as a
        // UsbManager device. Read the protected sticky USB-state broadcast so
        // a data-only ADB cable is not reported as disconnected just because
        // the tablet is not charging and has no USB host peripherals.
        val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        val usbState =
            runCatching {
                registerReceiver(null, IntentFilter("android.hardware.usb.action.USB_STATE"))
            }.getOrNull()
        val isUsbConnected =
            usbState?.getBooleanExtra("connected", false) == true ||
                usbState?.getBooleanExtra("configured", false) == true ||
                usbManager.deviceList.isNotEmpty() ||
                isCharging()
        updateChecklistItem(binding.checkUsbConnected, isUsbConnected)

        // Do not probe the Mac here. A short health-check socket is still an
        // unsolicited connection and can be mistaken for a reconnect by the
        // host or by a user watching its logs.
        updateChecklistItem(binding.checkMacServer, macServerKnownAvailable)
        binding.textMacServer.text =
            getString(
                when (macServerKnownAvailable) {
                    true -> R.string.ui_mac_server_running
                    false -> R.string.ui_mac_server_not_responding
                    null -> R.string.ui_mac_server_not_checked
                },
            )

        val localPrerequisitesReady = isDeveloperModeEnabled && isAdbEnabled && isUsbConnected
        updateMainStatus(
            ConnectionReadinessPolicy.evaluate(localPrerequisitesReady, macServerKnownAvailable),
        )
    }

    private fun updateMainStatus(state: ConnectionReadinessState) {
        val (indicator, statusText) =
            when (state) {
                ConnectionReadinessState.LOCAL_SETUP_REQUIRED ->
                    R.drawable.status_indicator_red to R.string.ui_not_ready_to_connect
                ConnectionReadinessState.SERVER_UNCHECKED ->
                    R.drawable.status_indicator_neutral to R.string.ui_tap_connect_to_check_server
                ConnectionReadinessState.SERVER_UNAVAILABLE ->
                    R.drawable.status_indicator_red to R.string.ui_mac_server_not_responding
                ConnectionReadinessState.READY ->
                    R.drawable.status_indicator_green to R.string.ui_ready_to_connect
            }
        binding.statusIndicator.setBackgroundResource(indicator)
        binding.statusText.setText(statusText)
    }

    private fun updateChecklistItem(
        indicator: View,
        isOk: Boolean?,
    ) {
        indicator.setBackgroundResource(
            when (isOk) {
                true -> R.drawable.status_indicator_green
                false -> R.drawable.status_indicator_red
                null -> R.drawable.status_indicator_neutral
            },
        )
    }

    private fun isCharging(): Boolean {
        val intentFilter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
        val batteryStatus = registerReceiver(null, intentFilter)
        val status = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1) ?: -1
        return status == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
            status == android.os.BatteryManager.BATTERY_STATUS_FULL
    }

    private companion object {
        // Wire action codes. Duplicated here rather than reaching into
        // StreamClient's private constants; the host's parser
        // (StreamingServer.handleTouchMessage) is the authority.
        private const val TOUCH_ACTION_DOWN = 0
        private const val TOUCH_ACTION_MOVE = 1
        private const val TOUCH_ACTION_UP = 2
        const val DIRECT_PIXEL_MIN_SCALE = 0.97f
    }

    /**
     * Apply a host-issued brightness (0..255) to the REAL panel backlight.
     * Settings.System.SCREEN_BRIGHTNESS requires WRITE_SETTINGS (appop,
     * granted via: adb shell appops set com.sidescreen.app WRITE_SETTINGS allow).
     * We force manual mode once per apply so the panel honors the value
     * (auto-brightness would otherwise override it). Runs on the control
     * thread — the writes are quick binder calls; no UI hop needed.
     */
    private fun applyBacklight(value: Int) {
        val v = value.coerceIn(0, 255)
        try {
            Settings.System.putInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS_MODE,
                Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
            )
            Settings.System.putInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, v)
            DiagLog.log("BRT", "backlight applied value=$v")
        } catch (e: Exception) {
            DiagLog.log("BRT", "backlight failed: ${e.message}")
        }
    }
}
