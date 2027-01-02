package com.sidescreen.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Process
import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.NoRouteToHostException
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.Locale
import javax.net.SocketFactory
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit

/** Own the socket even if Android rejects binding it to a retired network. */
internal fun createBoundSocket(bind: (Socket) -> Unit): Socket {
    val socket = SocketFactory.getDefault().createSocket()
    try {
        bind(socket)
        return socket
    } catch (error: Exception) {
        runCatching { socket.close() }
        throw error
    }
}

class StreamClient(
    private val host: String,
    private val port: Int,
    private val context: Context? = null,
    private val controlHost: String = host,
    private val controlPort: Int = port + 1,
    alternateHosts: List<String> = emptyList(),
    /** Fixed for the lifetime of this client, including before a connection attempt starts. */
    val isWirelessSession: Boolean = false,
) {
    private val hostCandidates =
        (listOf(host) + alternateHosts)
            .map(String::trim)
            .filter { it.isNotEmpty() }
            .distinct()
    private val controlHostFollowsVideo = controlHost == host
    private var lastReadyHost: String? = null
    private data class TransportSnapshot(
        val generation: Long,
        val socket: Socket,
        val output: DataOutputStream,
    )

    private data class RetiredTransport(
        val generation: Long,
        val output: DataOutputStream?,
        val input: DataInputStream?,
        val socket: Socket?,
        val pendingSockets: List<Socket>,
    )

    private data class VideoProbe(
        val generation: Long,
        val sentAtNs: Long,
    )

    private data class TouchWrite(
        val transport: TransportSnapshot,
        val x: Float,
        val y: Float,
        val action: Int,
        val pointerCount: Int,
        val x2: Float,
        val y2: Float,
    )

    private data class StylusWrite(
        val transport: TransportSnapshot,
        val event: StylusInputEvent,
    )

    private val transportLock = Any()
    @Volatile
    private var socket: Socket? = null
    private var inputStream: DataInputStream? = null
    @Volatile
    private var outputStream: DataOutputStream? = null

    /** Every installed/retired video TCP transport gets a different identity. */
    @Volatile
    private var transportGeneration = 0L

    /**
     * Sockets that are connecting or authenticating. More than one while
     * several addresses of the same Mac are raced. Guarded by [transportLock].
     */
    private val pendingSockets = mutableSetOf<Socket>()

    @Volatile
    private var connectionAttemptCancelled = false

    /** True only after the capability preamble for this transport is complete. */
    @Volatile
    private var isConnected = false

    @Volatile
    private var hostVideoIdle = false

    private val controlChannelHolder = lazy { ControlChannel(controlHost, controlPort) }

    /**
     * Dedicated out-of-band control channel (ping/pong + keyframe/input).
     * It self-heals independently and falls back in-band while unavailable.
     */
    private val controlChannel: ControlChannel
        get() = controlChannelHolder.value

    /** Frame bytes are borrowed only for the duration of this synchronous callback. */
    @Volatile var onFrameReceived: ((ByteArray, Int, Long, Boolean) -> Unit)? = null
    @Volatile var onConnectionStatus: ((Boolean) -> Unit)? = null
    @Volatile var onHostVideoStandbyChanged: ((Boolean) -> Unit)? = null
    @Volatile internal var onWirelessRetrying: ((attempt: Int, maxAttempts: Int) -> Unit)? = null
    @Volatile internal var onWirelessHostSwitching: (() -> Unit)? = null
    @Volatile var onDisplaySize: ((Int, Int, Int, Boolean, Boolean) -> Unit)? = null
    @Volatile var onHostRefreshRate: ((Int) -> Unit)? = null
    @Volatile var onStats: ((Double, Double) -> Unit)? = null
    @Volatile var onCodecSelected: ((Boolean) -> Unit)? = null
    @Volatile var onBrightness: ((Int) -> Unit)? = null
    @Volatile var onLatencyMeasured: ((Double) -> Unit)? = null

    @Volatile
    var streamCodecIsHevc = true
        private set

    @Volatile
    var codecNegotiated = false
        private set

    @Volatile
    var stylusSupported = false
        private set

    /** Address that completed the most recent video handshake, if any. */
    @Volatile
    var connectedHost: String? = null
        private set

    private var bytesReceived = 0L
    private var framesReceived = 0L
    private var diagFrameCount = 0L
    private var frameCallbackAccumNs = 0L
    private var frameCallbackSamples = 0
    private var lastStatsTimeNs = System.nanoTime()
    private var hostCaptureSeen = false
    private var hostCaptureSampleCount = 0L
    private var hostCaptureAgeSumNs = 0L
    private var hostCaptureAgeSamples = 0L
    private var lastFrameStatsLogNs = 0L
    private var lastCaptureArrivalLogNs = 0L
    private var lastStaleClockLogNs = 0L
    private var lastVideoPingLogNs = 0L
    private var lastVideoPongLogNs = 0L

    private val keyframeRequestLock = Any()
    @Volatile
    private var lastKeyframeRequestNs = 0L
    private var lastKeyframeReceivedNs = 0L

    @Volatile
    private var lastVideoFrameReceivedNs = 0L

    /**
     * Last instant the read loop consumed *any* byte on the video socket, not
     * just a video frame. Display-config re-sends, codec selection and stylus
     * advertisements are all proof of life, and the probe watchdog must not
     * treat them as silence.
     */
    @Volatile
    private var lastVideoReadNs = 0L

    /** Diagnostic count of video-stream framing desyncs in this session. */
    @Volatile
    private var desyncedMessageCount = 0

    private val videoProbeLock = Any()

    // Volatile so the per-frame fast path in [clearProbeStateIfNeeded] can
    // observe "nothing to clear" without taking [videoProbeLock] on the
    // read loop. All writes still happen under the lock.
    @Volatile
    private var videoProbeOutstanding: VideoProbe? = null
    private var lastVideoProbeSentNs = 0L

    /**
     * Consecutive probes the video path has failed to answer, and the instant
     * the first of the current run was sent. A single miss is not evidence —
     * a pong queued behind video data, a clean-frame gap on an idle desktop, or
     * a decoder stall all produce one. Retirement needs corroboration.
     */
    @Volatile
    private var unansweredVideoProbes = 0
    @Volatile
    private var firstUnansweredProbeNs = 0L

    /** Activity backgrounding pauses timeout enforcement without retiring TCP. */
    @Volatile
    private var livenessPaused = false

    private val touchExecutor =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(
                {
                    try {
                        Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY)
                    } catch (_: Exception) {
                    }
                    runnable.run()
                },
                "TouchThread",
            ).apply {
                priority = Thread.MAX_PRIORITY
            }
        }

    /**
     * Queue a short non-suspending write/drain task on the single TouchThread.
     * A direct executor task avoids allocating a coroutine + continuation for
     * every 120-240 Hz touch/S Pen sample; the executor's queue is bounded by
     * the coalescer and is dropped on shutdown.
     */
    private fun executeOnTouchThread(block: () -> Unit) {
        if (touchExecutor.isShutdown) return
        try {
            touchExecutor.execute { block() }
        } catch (_: RejectedExecutionException) {
        }
    }

    // High-rate MOVE/HOVER samples are replaceable; boundary events are not.
    // A blocked Wi-Fi write therefore retains at most one future finger move
    // and one future S Pen motion sample instead of queuing stale cursor replay.
    private val touchMoveCoalescer = LatestSampleCoalescer<TouchWrite>()
    private val stylusMotionCoalescer = LatestSampleCoalescer<StylusWrite>()

    // Fallback writes are serialized by touchExecutor. Reuse packet storage so
    // a temporary control-channel outage does not turn 120 Hz input into a GC
    // allocation storm on the video socket.
    private val inBandTouchPacket = ByteArray(22)
    private val inBandStylusPacket = ByteArray(StylusProtocol.EVENT_SIZE)
    private val inBandKeyframePacket = ByteArray(2)
    private val inBandPingPacket = ByteArray(9)

    /**
     * A video-socket write blocks until the peer drains it and cannot be
     * interrupted, so the watchdog — not the writer — has to notice. It runs on
     * its own scheduler thread and closes the exact socket it captured, which is
     * what releases the writer parked inside [touchExecutor] and, through it,
     * every later touch, stylus, keyframe and liveness packet.
     *
     * A blocked write is only half the evidence, though: an actively receiving
     * socket means the host is still talking to us and the peer has merely gone
     * quiet in the other direction. Inbound bytes outrank the timer, so that
     * case keeps the transport and is re-checked instead of torn down.
     */
    private val videoWriteWatchdog =
        SocketWriteWatchdog(
            budgetMs = TimeUnit.NANOSECONDS.toMillis(VideoLivenessPolicy.WRITE_BLOCKED_NS),
        ) { socket, _ ->
            val generation = currentVideoGeneration(socket)
            if (generation < 0L) {
                // Retired or replaced while the write was blocked. Whatever
                // retired it already closed this socket, which is what released
                // the writer; nothing here may touch the newer generation.
                false
            } else {
                val readPathAlive =
                    VideoLivenessPolicy.isReadPathAlive(
                        lastReadNs = lastVideoReadNs,
                        nowNs = System.nanoTime(),
                        staleAfterNs = VIDEO_PROBE_INTERVAL_NS,
                    )
                if (readPathAlive) {
                    diagLog {
                        "Video write blocked but inbound bytes are still arriving on generation=" +
                            "$generation — holding the transport and re-checking"
                    }
                    true
                } else {
                    diagLog {
                        "Video write blocked with no inbound bytes on generation=$generation — " +
                            "closing the socket to release the writer"
                    }
                    try {
                        socket.close()
                    } catch (_: Exception) {
                    }
                    false
                }
            }
        }

    /**
     * Identity check for the watchdog callback. Deliberately does not require
     * `isConnected`: the capability preamble writes before the transport is
     * published as connected and must be covered too.
     *
     * Returns the transport's current generation when [socket] is the live one,
     * or -1 when it has been retired or replaced.
     */
    private fun currentVideoGeneration(socket: Socket): Long =
        synchronized(transportLock) {
            if (this.socket === socket) transportGeneration else -1L
        }

    /**
     * Every in-band write goes through here so the deadline is armed before the
     * bytes can block and cleared the moment they drain. Callers keep their own
     * failure policy; this only owns the bounded-write contract.
     */
    private fun writeInBand(
        transport: TransportSnapshot,
        bytes: ByteArray,
        offset: Int,
        length: Int,
    ) {
        val writeToken = videoWriteWatchdog.arm(transport.socket)
        try {
            transport.output.write(bytes, offset, length)
        } finally {
            videoWriteWatchdog.disarm(writeToken)
        }
    }

    /** USB/E3 connection. A dropped session remains terminal for this client. */
    suspend fun connect() =
        withContext(Dispatchers.IO) {
            if (connectionAttemptCancelled) return@withContext
            connectedHost = host
            controlChannel.setAuthToken(null)
            controlChannel.setNetwork(null)
            controlChannel.setHost(controlHost)
            var connectionEstablished = false
            var awaitingFirstByte = false
            try {
                val s = Socket()
                if (!registerPendingSocket(s)) {
                    runCatching { s.close() }
                    return@withContext
                }
                s.tcpNoDelay = true
                s.keepAlive = true
                runCatching {
                    s.receiveBufferSize = USB_VIDEO_SOCKET_RECEIVE_BUFFER_BYTES
                }.onFailure { error ->
                    Log.w(TAG, "connect: USB receive buffer hint unavailable: ${error.message}")
                }
                s.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
                val generation = installConnectedSocket(s)
                diagLog { "USB socket opened to $host:$port control=$controlPort generation=$generation" }
                connectControlChannel(generation)
                // The local adb reverse listener can accept TCP even when
                // nothing is listening on the Mac. Wait for video or HOST_IDLE
                // so an early EOF is reported as a failed connection.
                awaitingFirstByte = true
                s.soTimeout = USB_FIRST_BYTE_TIMEOUT_MS
                receiveData(
                    generation,
                    onFirstByte = {
                        awaitingFirstByte = false
                        s.soTimeout = 0
                    },
                ) {
                    connectionEstablished = true
                    onConnectionStatus?.invoke(true)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (caught: Exception) {
                val e =
                    if (awaitingFirstByte && caught is SocketTimeoutException) {
                        UsbTunnelSilentException()
                    } else {
                        caught
                    }
                if (!connectionAttemptCancelled) {
                    Log.e(TAG, "❌ Connection error", e)
                    // The caller owns initial-connect failure reporting. Once a
                    // session was announced, the status callback handles drops.
                    if (!connectionEstablished) throw e
                }
            } finally {
                cleanupTransport()
                shutdownTouchExecutor()
                if (!connectionAttemptCancelled) {
                    onConnectionStatus?.invoke(false)
                }
            }
        }

    sealed class WirelessConnectError(msg: String) : Exception(msg) {
        object NetworkUnreachable : WirelessConnectError("Mac unreachable — check both on same WiFi")

        object TokenRejected : WirelessConnectError("Token rejected — re-pair required")

        object ProtocolError : WirelessConnectError("Connection error, please rescan QR")

        object HostInUsbMode : WirelessConnectError("The Mac is set to USB")

        object HostSwitching : WirelessConnectError("The Mac is switching to wireless")
    }

    /**
     * The video stream stopped being parseable. Distinct from a transport
     * failure so a framing bug is never mistaken for a dropped connection.
     */
    class VideoStreamDesyncException(val messageType: Int) :
        IOException("Video stream desynchronised on message type $messageType")

    /**
     * Wireless connection with session-level recovery. The first user-requested
     * connect keeps generous timeouts. Once a session has existed, LAN retries
     * are deliberately short: if the cached endpoint is stale, token-bound
     * Bonjour recovery is more useful than repeatedly waiting on the same IP.
     */
    suspend fun connectWireless(
        token: ByteArray,
        deviceName: String,
        preferredNetwork: Network? = null,
    ) = withContext(Dispatchers.IO) {
        if (connectionAttemptCancelled) return@withContext
        if (token.size != PAIRING_TOKEN_SIZE) {
            throw WirelessConnectError.ProtocolError
        }
        connectedHost = null
        controlChannel.setAuthToken(token)

        var everConnected = false
        var reconnectAttempt = 0
        var terminalError: WirelessConnectError? = null
        val hostSwitch = HostSwitchWait()

        try {
            while (!connectionAttemptCancelled) {
                try {
                    val reconnecting = everConnected
                    // A reconnect immediately after a live session dropped is
                    // the common case for a Wi-Fi blip, and it races the host's
                    // own bookkeeping: the Mac still considers the old client
                    // live for a moment, so the new socket is held as a
                    // contender that must prove itself inside
                    // `authenticatedContenderWindow` (5 s). Budgeting less than
                    // that made every one of those reconnects give up before the
                    // host had finished deciding, and the short sequence of
                    // attempts is what the user saw as a random disconnect.
                    //
                    // Later attempts stay short on purpose: by then a cached IP
                    // is probably stale and failing over to the next candidate
                    // quickly is more useful than waiting on it again.
                    // The counter is incremented after a drop, so the first
                    // retry enters as 1, not 0. Comparing with zero made the
                    // 8 s budget unreachable and every blip gave up inside the
                    // host's 5 s contender window.
                    val budget = wirelessReconnectBudget(reconnecting, reconnectAttempt)
                    val connectTimeout =
                        when (budget) {
                            WirelessReconnectBudget.INITIAL -> CONNECT_TIMEOUT_MS
                            WirelessReconnectBudget.PATIENT -> RECONNECT_PATIENT_CONNECT_TIMEOUT_MS
                            WirelessReconnectBudget.SHORT -> RECONNECT_CONNECT_TIMEOUT_MS
                        }
                    val handshakeTimeout =
                        when (budget) {
                            WirelessReconnectBudget.INITIAL -> HANDSHAKE_TIMEOUT_MS
                            WirelessReconnectBudget.PATIENT -> RECONNECT_PATIENT_HANDSHAKE_TIMEOUT_MS
                            WirelessReconnectBudget.SHORT -> RECONNECT_HANDSHAKE_TIMEOUT_MS
                        }
                    val generation =
                        openWirelessTransport(
                            token,
                            deviceName,
                            connectTimeout,
                            handshakeTimeout,
                            preferredNetwork,
                        )
                    if (connectionAttemptCancelled) break

                    val wasReconnect = everConnected
                    diagLog {
                        if (wasReconnect) {
                            "Wireless retry transport opened to ${connectedHost ?: host}:$port control=$controlPort generation=$generation"
                        } else {
                            "Wireless connected to ${connectedHost ?: host}:$port control=$controlPort generation=$generation"
                        }
                    }
                    connectControlChannel(generation)

                    var receivedSyncFrame = false
                    try {
                        receiveData(generation, onSync = { receivedSyncFrame = true }) {
                            everConnected = true
                            hostSwitch.onConnected()
                            lastReadyHost = connectedHost
                            onConnectionStatus?.invoke(true)
                        }
                    } finally {
                        reconnectAttempt = reconnectAttemptAfterSession(reconnectAttempt, receivedSyncFrame)
                    }
                    if (!connectionAttemptCancelled) {
                        throw IOException("Wireless stream ended")
                    }
                } catch (e: WirelessConnectError) {
                    cleanupTransport()
                    if (e is WirelessConnectError.HostSwitching) hostSwitch.onAnnounced()
                    val restarting =
                        e is WirelessConnectError.HostSwitching || e is WirelessConnectError.NetworkUnreachable
                    // The caller has no "switching" outcome: once the wait is
                    // over, a Mac that never came back is simply unreachable.
                    terminalError = if (restarting) WirelessConnectError.NetworkUnreachable else e
                    if (restarting && hostSwitch.isWaiting) {
                        onWirelessHostSwitching?.invoke()
                        delay(HostSwitchWait.RETRY_DELAY_MS)
                        continue
                    }
                    // Stop retrying a rejected token or a framing mismatch, and
                    // stop retrying a host we never reached. Identity/protocol
                    // outcomes only throw below; MainActivity's catch owns the
                    // cleanup and the specific repair panel.
                    if (!everConnected ||
                        e is WirelessConnectError.TokenRejected ||
                        e is WirelessConnectError.ProtocolError ||
                        e is WirelessConnectError.HostInUsbMode
                    ) {
                        break
                    }
                } catch (e: VideoStreamDesyncException) {
                    // Reachable and recoverable, but not a network problem. It
                    // gets its own arm so the user-facing message and the logs
                    // stop claiming the Mac was unreachable when the truth is
                    // that the two ends disagreed about framing.
                    cleanupTransport()
                    terminalError = WirelessConnectError.ProtocolError
                    if (!everConnected) {
                        break
                    }
                    Log.w(TAG, "Video stream desynchronised on type ${e.messageType} — reconnecting")
                } catch (e: IOException) {
                    cleanupTransport()
                    terminalError = WirelessConnectError.NetworkUnreachable
                    if (hostSwitch.isWaiting) {
                        delay(HostSwitchWait.RETRY_DELAY_MS)
                        continue
                    }
                    if (!everConnected) {
                        break
                    }
                    Log.w(TAG, "Wireless stream lost: ${e.javaClass.simpleName}: ${e.message}")
                }

                if (connectionAttemptCancelled) break
                reconnectAttempt += 1
                if (reconnectAttempt > MAX_WIRELESS_RECONNECT_ATTEMPTS) {
                    Log.e(TAG, "Wireless reconnect exhausted after $MAX_WIRELESS_RECONNECT_ATTEMPTS attempts")
                    break
                }
                onWirelessRetrying?.invoke(reconnectAttempt, MAX_WIRELESS_RECONNECT_ATTEMPTS)
                val delayMs = reconnectDelayMs(reconnectAttempt)
                Log.w(
                    TAG,
                    "Wireless reconnect attempt $reconnectAttempt/$MAX_WIRELESS_RECONNECT_ATTEMPTS in ${delayMs}ms",
                )
                delay(delayMs)
            }
        } finally {
            cleanupTransport()
            shutdownTouchExecutor()
        }

        when (
            wirelessLoopOutcome(
                cancelled = connectionAttemptCancelled,
                everConnected = everConnected,
                terminal = terminalError,
            )
        ) {
            WirelessLoopOutcome.CANCELLED -> return@withContext
            // Network exhaustion reports only the terminal stream loss. The
            // status callback is the handoff to Bonjour recovery; throwing too
            // made MainActivity replace that recovery with the repair panel.
            WirelessLoopOutcome.REPORT_DISCONNECT -> onConnectionStatus?.invoke(false)
            WirelessLoopOutcome.THROW ->
                throw terminalError ?: WirelessConnectError.NetworkUnreachable
        }
    }

    private fun openWirelessTransport(
        token: ByteArray,
        deviceName: String,
        connectTimeoutMs: Int,
        handshakeTimeoutMs: Int,
        preferredNetwork: Network?,
    ): Long {
        Log.i(
            TAG,
            "connectWireless: trying ${hostCandidates.joinToString()} port=$port " +
                "(device=$deviceName, connect=${connectTimeoutMs}ms, auth=${handshakeTimeoutMs}ms)",
        )
        val retryHosts = (listOfNotNull(lastReadyHost) + hostCandidates).distinct()
        val wifiNetwork = preferredNetwork ?: selectWifiNetwork()
        controlChannel.setNetwork(wifiNetwork)
        var anyUnreachable = false
        var anyTokenRejected = false
        val remaining = retryHosts.toMutableList()
        while (remaining.isNotEmpty() && !connectionAttemptCancelled) {
            val racing = remaining.toList()
            val outcome =
                HostRace.run<Socket>(
                    count = racing.size,
                    staggerMs = WIRELESS_HOST_STAGGER_MS,
                    isCancelled = { connectionAttemptCancelled },
                    discard = ::closePending,
                ) { index, abandoned ->
                    connectWirelessSocket(racing[index], wifiNetwork, connectTimeoutMs, abandoned)
                }
            if (outcome.failed.isNotEmpty()) anyUnreachable = true
            outcome.failed.forEach { remaining.remove(racing[it]) }
            val connectingSocket = outcome.connection ?: break
            val targetHost = racing[checkNotNull(outcome.winnerIndex)]
            remaining.remove(targetHost)
            closePendingExcept(connectingSocket)
            try {
                val generation =
                    authenticateWirelessSocket(connectingSocket, token, deviceName, handshakeTimeoutMs)
                connectedHost = targetHost
                if (controlHostFollowsVideo) {
                    controlChannel.setHost(targetHost)
                }
                Log.i(TAG, "connectWireless: video handshake succeeded on $targetHost")
                return generation
            } catch (error: WirelessConnectError) {
                if (connectionAttemptCancelled) throw error
                when (error) {
                    is WirelessConnectError.NetworkUnreachable -> anyUnreachable = true
                    is WirelessConnectError.TokenRejected -> anyTokenRejected = true
                    is WirelessConnectError.ProtocolError -> Unit
                    // Only the paired Mac can send these, so this is the right host.
                    is WirelessConnectError.HostInUsbMode,
                    is WirelessConnectError.HostSwitching,
                    -> throw error
                }
                Log.w(TAG, "connectWireless: $targetHost failed; ${remaining.size} candidates left")
            }
        }
        // A stale address can belong to a different host now. Only offer
        // re-pairing when no candidate was merely unreachable (which should
        // still trigger Bonjour discovery to find the real Mac).
        throw when {
            anyUnreachable || connectionAttemptCancelled -> WirelessConnectError.NetworkUnreachable
            anyTokenRejected -> WirelessConnectError.TokenRejected
            else -> WirelessConnectError.ProtocolError
        }
    }

    private fun authenticateWirelessSocket(
        connectingSocket: Socket,
        token: ByteArray,
        deviceName: String,
        handshakeTimeoutMs: Int,
    ): Long {
        if (connectionAttemptCancelled) {
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        }

        connectingSocket.soTimeout = handshakeTimeoutMs
        val request =
            try {
                AuthHandshake.encodeRequest(token, deviceName)
            } catch (_: IllegalArgumentException) {
                closePending(connectingSocket)
                throw WirelessConnectError.ProtocolError
            }

        try {
            val socketOutput = connectingSocket.getOutputStream()
            socketOutput.write(request)
            socketOutput.flush()
        } catch (_: IOException) {
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        }

        val responseBuf = ByteArray(AUTH_RESPONSE_SIZE)
        var read = 0
        try {
            while (read < responseBuf.size) {
                val count = connectingSocket.getInputStream().read(responseBuf, read, responseBuf.size - read)
                if (count <= 0) break
                read += count
            }
        } catch (_: SocketTimeoutException) {
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        } catch (_: IOException) {
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        }

        if (connectionAttemptCancelled) {
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        }
        if (read != responseBuf.size) {
            // An incomplete response can be a restart mid-handshake. Only a
            // complete response can establish a protocol or token failure.
            closePending(connectingSocket)
            throw WirelessConnectError.NetworkUnreachable
        }

        val status = AuthHandshake.parseResponse(responseBuf) ?: run {
            closePending(connectingSocket)
            throw WirelessConnectError.ProtocolError
        }
        Log.i(TAG, "connectWireless: handshake response status=$status")

        return when (status) {
            AuthHandshake.ResponseStatus.OK -> {
                if (connectionAttemptCancelled) {
                    closePending(connectingSocket)
                    throw WirelessConnectError.NetworkUnreachable
                }
                connectingSocket.soTimeout = 0
                try {
                    installConnectedSocket(connectingSocket)
                } catch (_: IOException) {
                    closePending(connectingSocket)
                    throw WirelessConnectError.NetworkUnreachable
                }
            }

            AuthHandshake.ResponseStatus.INVALID_TOKEN -> {
                closePending(connectingSocket)
                throw WirelessConnectError.TokenRejected
            }

            AuthHandshake.ResponseStatus.HOST_IN_USB_MODE -> {
                closePending(connectingSocket)
                throw WirelessConnectError.HostInUsbMode
            }

            AuthHandshake.ResponseStatus.HOST_SWITCHING_TO_WIRELESS -> {
                closePending(connectingSocket)
                throw WirelessConnectError.HostSwitching
            }

            else -> {
                closePending(connectingSocket)
                throw WirelessConnectError.ProtocolError
            }
        }
    }

    /**
     * Use the Android per-network socket factory before the process-default
     * route. Android documents the factory as the supported way to create a
     * socket whose traffic is guaranteed to use that Network. Keep both the
     * default route and the older bindSocket form as compatibility fallbacks
     * for OEMs that expose a Network handle with incomplete factory support.
     */
    private fun connectWirelessSocket(
        targetHost: String,
        wifiNetwork: Network?,
        connectTimeoutMs: Int,
        abandoned: () -> Boolean,
    ): Socket {
        val wifiIsDefaultRoute = wifiNetwork != null && isActiveNetwork(wifiNetwork)
        val routes: List<Pair<String, () -> Socket>> = buildList {
            if (wifiNetwork != null) {
                add("WiFi-factory" to { wifiNetwork.socketFactory.createSocket() })
            }
            add("default" to { SocketFactory.getDefault().createSocket() })
            if (wifiNetwork != null) {
                add(
                    "WiFi-bind" to {
                        createBoundSocket(wifiNetwork::bindSocket)
                    },
                )
            }
        }
        var lastError: IOException? = null

        for ((index, route) in routes.withIndex()) {
            if (connectionAttemptCancelled || abandoned()) {
                throw WirelessConnectError.NetworkUnreachable
            }
            var candidate: Socket? = null
            try {
                val socket = route.second()
                candidate = socket
                if (!registerPendingSocket(candidate)) {
                    runCatching { candidate.close() }
                    throw WirelessConnectError.NetworkUnreachable
                }
                socket.tcpNoDelay = true
                socket.keepAlive = true
                runCatching {
                    socket.receiveBufferSize =
                        WirelessTransportProfile.VIDEO_SOCKET_RECEIVE_BUFFER_BYTES
                }.onFailure { error ->
                    Log.w(TAG, "connectWireless: receive buffer hint unavailable: ${error.message}")
                }
                Log.i(TAG, "connectWireless: trying video socket on ${route.first} route")
                socket.connect(InetSocketAddress(targetHost, port), connectTimeoutMs)
                Log.i(
                    TAG,
                    "connectWireless: video socket connected on ${route.first} " +
                        "from ${socket.localAddress?.hostAddress}:${socket.localPort}",
                )
                return socket
            } catch (e: IOException) {
                lastError = e
                candidate?.let(::closePending)
                Log.w(
                    TAG,
                    "connectWireless: TCP ${route.first} route ${index + 1}/${routes.size} failed: " +
                        "${e.javaClass.simpleName}: ${e.message}",
                )
                if (routeFailureIsFinal(e, wifiIsDefaultRoute)) break
            }
        }

        if (lastError is SocketTimeoutException) {
            Log.e(TAG, "connectWireless: TCP connect timeout to $targetHost:$port")
        } else {
            Log.e(TAG, "connectWireless: TCP connect failed to $targetHost:$port", lastError)
        }
        throw WirelessConnectError.NetworkUnreachable
    }

    private fun isActiveNetwork(network: Network): Boolean =
        context?.getSystemService(ConnectivityManager::class.java)?.activeNetwork == network

    @Suppress("DEPRECATION") // Include available WiFi when cellular is the active default route.
    private fun selectWifiNetwork(): Network? {
        val ctx = context ?: return null
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
        cm.activeNetwork?.let { active ->
            val caps = cm.getNetworkCapabilities(active)
            if (caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
                return active
            }
        }
        return cm.allNetworks.firstOrNull { network ->
            cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        }
    }

    /**
     * Two-phase install: publish a new generation as non-writable, send the
     * capability preamble from this thread only, then mark it connected. This
     * prevents the still-running ping/input loop from interleaving bytes with
     * codec/decoder/stylus negotiation during an internal reconnect.
     */
    private fun installConnectedSocket(s: Socket): Long {
        val inputBufferSize =
            if (isWirelessSession) {
                WirelessTransportProfile.VIDEO_STREAM_BUFFER_BYTES
            } else {
                USB_VIDEO_STREAM_BUFFER_BYTES
            }
        val input = DataInputStream(java.io.BufferedInputStream(s.getInputStream(), inputBufferSize))
        val output = DataOutputStream(s.getOutputStream())
        val generation =
            synchronized(transportLock) {
                if (connectionAttemptCancelled || !pendingSockets.remove(s)) {
                    throw IOException("Transport retired before protocol startup")
                }
                transportGeneration += 1
                socket = s
                inputStream = input
                outputStream = output
                isConnected = false
                hostVideoIdle = false
                transportGeneration
            }

        controlChannel.setSessionGeneration(generation)
        resetVideoProbeState()

        // A reconnect to the same Mac re-negotiates from scratch, and the host
        // only answers within a fixed window after connect. Default to what
        // this device can actually decode so a decoder exists even if
        // codecSelected never arrives: the host sends H.264 to exactly the
        // clients that advertised clientAvcOnly, and we advertise it on every
        // transport.
        streamCodecIsHevc = CodecCapabilities.hasHevcDecoder
        codecNegotiated = false
        stylusSupported = false
        lastKeyframeReceivedNs = 0L
        lastVideoFrameReceivedNs = 0L
        lastVideoReadNs = 0L
        synchronized(keyframeRequestLock) {
            lastKeyframeRequestNs = 0L
        }
        bytesReceived = 0L
        framesReceived = 0L
        diagFrameCount = 0L
        frameCallbackAccumNs = 0L
        frameCallbackSamples = 0
        hostCaptureSeen = false
        hostCaptureSampleCount = 0L
        hostCaptureAgeSumNs = 0L
        hostCaptureAgeSamples = 0L
        lastStatsTimeNs = System.nanoTime()
        lastFrameStatsLogNs = 0L
        lastCaptureArrivalLogNs = 0L
        lastStaleClockLogNs = 0L
        lastVideoPingLogNs = 0L
        lastVideoPongLogNs = 0L

        // Covered by the same bounded-write contract as steady-state traffic: a
        // host that has accepted the TCP connection but stopped reading would
        // otherwise park this connect coroutine inside the preamble forever.
        val preambleWriteToken = videoWriteWatchdog.arm(s)
        try {
            advertiseCapabilities(output)
        } finally {
            videoWriteWatchdog.disarm(preambleWriteToken)
        }

        synchronized(transportLock) {
            if (transportGeneration != generation || socket !== s || connectionAttemptCancelled) {
                throw IOException("Transport retired during protocol startup")
            }
            isConnected = true
        }
        return generation
    }

    /**
     * One write, in the order the host needs it: the decoder limit changes the
     * size the host encodes at, so a late limit would make the host re-publish
     * the display config and force a second decoder. The host arms the codec
     * decision from clientAvcOnly and re-runs the whole plan on each advert, so
     * a single write settles everything at once.
     *
     * MediaCodecList enumeration used to sit in the middle of this path. It is
     * cached now and warmed at app start (CodecCapabilities.warmUp), because the
     * host gives a client a fixed window after connect to finish this preamble.
     */
    private fun advertiseCapabilities(out: DataOutputStream) {
        val startedNs = System.nanoTime()
        val packet = ByteArray(10)
        var size = 0
        packet[size++] = MESSAGE_CLIENT_SUPPORTS_HOST_IDLE.toByte()
        val avcOnly = !CodecCapabilities.hasHevcDecoder
        if (avcOnly) {
            packet[size++] = MESSAGE_CLIENT_AVC_ONLY.toByte()
        }

        val decoderLimit = CodecCapabilities.maxDecodeSize(CodecCapabilities.streamMime)
        if (decoderLimit != null) {
            val w = decoderLimit.first.coerceAtMost(16383)
            val h = decoderLimit.second.coerceAtMost(16383)
            if (w >= 256 && h >= 256) {
                packet[size++] = MESSAGE_CLIENT_DECODER_LIMITS.toByte()
                packet[size++] = (0x80 or ((w shr 7) and 0x7F)).toByte()
                packet[size++] = (0x80 or (w and 0x7F)).toByte()
                packet[size++] = (0x80 or ((h shr 7) and 0x7F)).toByte()
                packet[size++] = (0x80 or (h and 0x7F)).toByte()
            }
        }

        packet[size++] = MESSAGE_CLIENT_SUPPORTS_STYLUS.toByte()
        packet[size++] = MESSAGE_CLIENT_SUPPORTS_FRAME_METADATA.toByte()
        packet[size++] = MESSAGE_CLIENT_SUPPORTS_REFRESH_RATE.toByte()
        out.write(packet, 0, size)
        out.flush()

        diagLog {
            String.format(
                Locale.US,
                "Advertised capabilities in one write: bytes=%d avcOnly=%s decoder=%s " +
                    "stylus=true metadata=true refreshRate=true tookMs=%.2f",
                size,
                avcOnly,
                decoderLimit != null,
                (System.nanoTime() - startedNs) / 1e6,
            )
        }
    }

    /**
     * Lock-free transport snapshot for the per-event input path. The socket,
     * output stream, and generation are published before the volatile
     * `isConnected` write in [installConnectedSocket], and the generation is
     * re-checked after reading them so a concurrent retire cannot hand back a
     * stale transport.
     */
    private fun currentTransport(): TransportSnapshot? {
        if (!isConnected) return null
        val generation = transportGeneration
        val activeSocket = socket ?: return null
        val activeOutput = outputStream ?: return null
        if (!isConnected || transportGeneration != generation) return null
        return TransportSnapshot(generation, activeSocket, activeOutput)
    }

    private fun isTransportCurrent(snapshot: TransportSnapshot): Boolean =
        isConnected && transportGeneration == snapshot.generation

    private fun isTransportGenerationCurrent(generation: Long): Boolean =
        isConnected && transportGeneration == generation

    private fun registerPendingSocket(candidate: Socket): Boolean =
        synchronized(transportLock) {
            if (connectionAttemptCancelled) {
                false
            } else {
                pendingSockets += candidate
                true
            }
        }

    private fun clearPendingSocket(expected: Socket) {
        synchronized(transportLock) { pendingSockets -= expected }
    }

    /** Ends the addresses that lost the race without waiting for their timeout. */
    private fun closePendingExcept(winner: Socket) {
        val losers = synchronized(transportLock) { pendingSockets.filter { it !== winner } }
        losers.forEach(::closePending)
    }

    private fun closePending(expected: Socket) {
        clearPendingSocket(expected)
        try {
            expected.close()
        } catch (_: IOException) {
        }
    }

    private fun connectControlChannel(generation: Long) {
        controlChannel.onLatencyMeasured = { rttMs -> onLatencyMeasured?.invoke(rttMs) }
        controlChannel.onBrightnessCommand = { value -> onBrightness?.invoke(value) }
        synchronized(transportLock) {
            if (transportGeneration == generation && isConnected && !connectionAttemptCancelled) {
                controlChannel.connect()
            }
        }
    }

    private suspend fun receiveData(
        generation: Long,
        onSync: () -> Unit = {},
        onFirstByte: () -> Unit = {},
        onReady: () -> Unit,
    ) =
        withContext(Dispatchers.IO) {
            val (input, videoSocket) = synchronized(transportLock) {
                if (transportGeneration != generation) return@synchronized null
                val activeInput = inputStream ?: return@synchronized null
                val activeSocket = socket ?: return@synchronized null
                activeInput to activeSocket
            } ?: throw IOException("Missing stream input")
            withStandbyAwareVideoStartupDeadline(videoSocket, VIDEO_START_TIMEOUT_MS, onTimeout = {
                diagLog { "Video startup timed out waiting for a sync frame (generation=$generation)" }
            }) { onStartupSignal ->
                readVideoMessages(input, generation, onStartupSignal, onSync, onFirstByte, onReady)
            }
        }

    private fun readVideoMessages(
        input: DataInputStream,
        generation: Long,
        onStartupSignal: (VideoStartupSignal) -> Boolean,
        onSync: () -> Unit,
        onFirstByte: () -> Unit,
        onReady: () -> Unit,
    ) {
        val pongBuffer = ByteArray(8)
        val frameHeaderBuffer = ByteArray(FRAME_METADATA_HEADER_BYTES)
        val refreshRateBuffer = ByteArray(2)
        val videoBuffer = VideoReceiveBuffer()
        var idle = false
        var waitingForSync = true
        var readyAnnounced = false
        var sawFirstByte = false
        fun announceReady() {
            if (!readyAnnounced && isTransportGenerationCurrent(generation) && !connectionAttemptCancelled) {
                readyAnnounced = true
                onReady()
            }
        }
        val acceptFrame: (Boolean) -> Boolean = accept@ { isKeyframe ->
            if (idle || !isTransportGenerationCurrent(generation) || connectionAttemptCancelled) return@accept false
            if (waitingForSync) {
                if (!isKeyframe) return@accept false
                if (!onStartupSignal(VideoStartupSignal.SYNC_FRAME)) throw SocketTimeoutException("Video startup timed out")
                waitingForSync = false
                onSync()
                announceReady()
            }
            true
        }

        val previousThreadPriority =
            runCatching {
                val tid = Process.myTid()
                val prev = Process.getThreadPriority(tid)
                Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY)
                prev
            }.getOrNull()
        try {
            while (isTransportGenerationCurrent(generation) && !connectionAttemptCancelled) {
                val type = input.readByte()
                if (!sawFirstByte) {
                    sawFirstByte = true
                    onFirstByte()
                }
                // Any byte off the video socket is proof the host is alive, not
                // just video frames. The probe watchdog used to watch frame
                // arrivals only, so a stream that was demonstrably alive but
                // between clean frames looked identical to a dead one.
                noteVideoRead()
                when (type.toInt()) {
                    MESSAGE_VIDEO_FRAME ->
                        receiveVideoFrame(input, videoBuffer, frameHeaderBuffer, hasMetadata = false, acceptFrame = acceptFrame)
                    MESSAGE_VIDEO_FRAME_WITH_METADATA ->
                        receiveVideoFrame(input, videoBuffer, frameHeaderBuffer, hasMetadata = true, acceptFrame = acceptFrame)

                    MESSAGE_DISPLAY_CONFIG -> {
                        val width = input.readInt()
                        val height = input.readInt()
                        val transform = input.readInt()
                        val config = DisplayConfig.fromWire(width, height, transform)
                            ?: throw IOException("Invalid display config ${width}x$height transform=$transform")
                        diagLog {
                            "Display config: ${config.width}x${config.height} @ ${config.rotation}°, " +
                                "h=${config.flipHorizontal}, v=${config.flipVertical}"
                        }
                        onDisplaySize?.invoke(
                            config.width,
                            config.height,
                            config.rotation,
                            config.flipHorizontal,
                            config.flipVertical,
                        )
                    }

                    MESSAGE_PONG -> {
                        input.readFully(pongBuffer)
                        val sentTime = readLongLE(pongBuffer, 0)
                        val pongNowNs = System.nanoTime()
                        val rtt = (pongNowNs - sentTime) / 1_000_000.0
                        // noteVideoRead() already retired the outstanding probe
                        // and its miss run when this pong's type byte arrived,
                        // so only report whether it answers the latest probe.
                        val matchedProbe =
                            synchronized(videoProbeLock) {
                                sentTime == lastVideoProbeSentNs
                            }
                        if (BuildConfig.DEBUG &&
                            DiagLog.shouldLogPeriodic(
                                nowNs = pongNowNs,
                                lastLogNs = lastVideoPongLogNs,
                                force = !matchedProbe || rtt >= DiagLog.SLOW_PONG_THRESHOLD_MS,
                            )
                        ) {
                            lastVideoPongLogNs = pongNowNs
                            diagLog { String.format(Locale.US, "VIDEO PONG rtt=%.2fms matched=%s", rtt, matchedProbe) }
                        }
                        if (!controlChannel.isConnected) {
                            onLatencyMeasured?.invoke(rtt)
                        }
                    }

                    MESSAGE_HOST_REFRESH_RATE -> {
                        input.readFully(refreshRateBuffer)
                        val hz =
                            decodeHostRefreshRateHz(refreshRateBuffer[0].toInt(), refreshRateBuffer[1].toInt())
                                ?: throw IOException("Invalid host refresh rate")
                        diagLog { "Host refresh rate: ${hz}Hz" }
                        onHostRefreshRate?.invoke(hz)
                    }

                    MESSAGE_CODEC_SELECTED -> {
                        val codecId = input.readByte().toInt()
                        streamCodecIsHevc = codecId == 0
                        codecNegotiated = true
                        diagLog { "Server selected codec: ${if (streamCodecIsHevc) "HEVC" else "H.264"}" }
                        onCodecSelected?.invoke(streamCodecIsHevc)
                    }

                    MESSAGE_HOST_IDLE, MESSAGE_HOST_ACTIVE -> {
                        val nextIdle = type.toInt() == MESSAGE_HOST_IDLE
                        if (nextIdle == idle) continue
                        val signal = if (nextIdle) VideoStartupSignal.HOST_IDLE else VideoStartupSignal.HOST_ACTIVE
                        if (!onStartupSignal(signal)) throw SocketTimeoutException("Video startup timed out")
                        val updated = synchronized(transportLock) {
                            if (!isConnected || transportGeneration != generation || connectionAttemptCancelled) {
                                false
                            } else {
                                hostVideoIdle = nextIdle
                                true
                            }
                        }
                        if (!updated) return
                        idle = nextIdle
                        waitingForSync = true
                        if (idle) {
                            videoBuffer.clear()
                            touchMoveCoalescer.advanceBoundary()
                            stylusMotionCoalescer.advanceBoundary()
                            announceReady()
                        }
                        onHostVideoStandbyChanged?.invoke(idle)
                    }

                    MESSAGE_SERVER_SUPPORTS_STYLUS -> {
                        stylusSupported = true
                        diagLog { "Mac host accepted S Pen stylus events" }
                    }

                    else -> {
                        // The video stream is a byte-exact framing with no
                        // resynchronisation marker, so a single lost, duplicated
                        // or short byte — or a message type a newer host sends
                        // that this build predates — lands here, and every
                        // later field is read from the wrong offset. There is no
                        // way to recover in place.
                        //
                        // What was wrong before was not the teardown, it was the
                        // attribution: this was reported as a transport error
                        // indistinguishable from a dead socket, so a protocol
                        // desync and a real disconnect were conflated in the
                        // field. It is now a distinct error type so the two are
                        // separable in diagnostics, and the reconnect path
                        // re-establishes a cleanly framed stream.
                        desyncedMessageCount += 1
                        diagLog {
                            "Video stream desync on message type ${type.toInt()} " +
                                "(occurrence $desyncedMessageCount) — reconnecting for a clean frame"
                        }
                        throw VideoStreamDesyncException(type.toInt())
                    }
                }
            }
        } finally {
            if (previousThreadPriority != null) {
                runCatching { Process.setThreadPriority(previousThreadPriority) }
            }
        }
    }

    fun sendTouch(
        x: Float,
        y: Float,
        action: Int,
        pointerCount: Int = 1,
        x2: Float = 0f,
        y2: Float = 0f,
    ) {
        if (hostVideoIdle || touchExecutor.isShutdown) return
        val transport = currentTransport() ?: return
        val write = TouchWrite(transport, x, y, action, pointerCount, x2, y2)

        if (action == TOUCH_ACTION_MOVE) {
            touchMoveCoalescer.offer(write)?.let { epoch ->
                scheduleTouchMoveDrain(epoch)
            }
            return
        }

        // The boundary packet carries current/final coordinates. Advancing the
        // epoch both discards obsolete motion and makes any already-queued drain
        // unable to consume samples from the next gesture.
        touchMoveCoalescer.advanceBoundary()
        executeOnTouchThread { sendTouchNow(write) }
    }

    private fun scheduleTouchMoveDrain(epoch: Long) {
        if (touchExecutor.isShutdown) return
        executeOnTouchThread {
            // An explicit loop, not `repeat`: a null take means this epoch's
            // motion is exhausted and the burst is over. `return@repeat` in the
            // old form fell through to the next iteration and burned a slot
            // instead, and `break` cannot target `repeat` at all.
            var sent = 0
            while (sent < COALESCED_INPUT_BURST) {
                val write = touchMoveCoalescer.takeLatest(epoch) ?: break
                sendTouchNow(write)
                sent += 1
            }
            if (touchMoveCoalescer.finishBurst(epoch) && !touchExecutor.isShutdown) {
                scheduleTouchMoveDrain(epoch)
            }
        }
    }

    private fun sendTouchNow(write: TouchWrite) {
        val transport = write.transport
        if (hostVideoIdle || !isTransportCurrent(transport)) return
        if (
            controlChannel.sendTouch(
                write.x,
                write.y,
                write.action,
                write.pointerCount,
                write.x2,
                write.y2,
                expectedSessionGeneration = transport.generation,
            )
        ) {
            return
        }
        if (hostVideoIdle || !isTransportCurrent(transport)) return

        try {
            val count = write.pointerCount.coerceIn(1, 2)
            inBandTouchPacket[0] = MESSAGE_TOUCH.toByte()
            inBandTouchPacket[1] = count.toByte()
            putFloatLE(inBandTouchPacket, 2, write.x)
            putFloatLE(inBandTouchPacket, 6, write.y)
            var offset = 10
            if (count == 2) {
                putFloatLE(inBandTouchPacket, offset, write.x2)
                putFloatLE(inBandTouchPacket, offset + 4, write.y2)
                offset += 8
            }
            putIntLE(inBandTouchPacket, offset, write.action)
            writeInBand(transport, inBandTouchPacket, 0, 6 + count * 8)
        } catch (e: Exception) {
            failVideoTransportIfReadPathDead(transport, "in-band touch write failed", e)
        }
    }

    fun sendStylus(event: StylusInputEvent) {
        if (hostVideoIdle || !stylusSupported || touchExecutor.isShutdown) return
        val transport = currentTransport() ?: return
        val write = StylusWrite(transport, event)
        val replaceable =
            event.action == StylusProtocol.ACTION_MOVE ||
                event.action == StylusProtocol.ACTION_HOVER

        if (replaceable) {
            stylusMotionCoalescer.offer(write)?.let { epoch ->
                scheduleStylusMotionDrain(epoch)
            }
            return
        }

        stylusMotionCoalescer.advanceBoundary()
        executeOnTouchThread { sendStylusNow(write) }
    }

    private fun scheduleStylusMotionDrain(epoch: Long) {
        if (touchExecutor.isShutdown) return
        executeOnTouchThread {
            var sent = 0
            while (sent < COALESCED_INPUT_BURST) {
                val write = stylusMotionCoalescer.takeLatest(epoch) ?: break
                sendStylusNow(write)
                sent += 1
            }
            if (stylusMotionCoalescer.finishBurst(epoch) && !touchExecutor.isShutdown) {
                scheduleStylusMotionDrain(epoch)
            }
        }
    }

    private fun sendStylusNow(write: StylusWrite) {
        val transport = write.transport
        if (hostVideoIdle || !isTransportCurrent(transport)) return
        if (controlChannel.sendStylus(write.event, expectedSessionGeneration = transport.generation)) {
            return
        }
        if (hostVideoIdle || !isTransportCurrent(transport)) return

        try {
            val size = StylusProtocol.encodeInto(write.event, inBandStylusPacket)
            writeInBand(transport, inBandStylusPacket, 0, size)
        } catch (e: Exception) {
            failVideoTransportIfReadPathDead(transport, "in-band stylus write failed", e)
        }
    }

    fun requestKeyframe(
        force: Boolean = false,
        reason: String = "client request",
    ) {
        if (hostVideoIdle || livenessPaused || touchExecutor.isShutdown) return
        val transport = currentTransport() ?: return
        val now = System.nanoTime()
        val shouldSend =
            synchronized(keyframeRequestLock) {
                if (!force &&
                    lastKeyframeRequestNs > 0L &&
                    now - lastKeyframeRequestNs < KEYFRAME_REQUEST_INTERVAL_NS
                ) {
                    false
                } else {
                    lastKeyframeRequestNs = now
                    true
                }
            }
        if (!shouldSend) return

        val flags = if (force) KEYFRAME_REQUEST_FLAG_FORCE else 0
        diagLog { "Requesting keyframe: reason=$reason, force=$force" }
        executeOnTouchThread {
            if (hostVideoIdle || livenessPaused || !isTransportCurrent(transport)) return@executeOnTouchThread
            if (
                controlChannel.requestKeyframe(
                    force,
                    expectedSessionGeneration = transport.generation,
                )
            ) {
                return@executeOnTouchThread
            }
            if (hostVideoIdle || livenessPaused || !isTransportCurrent(transport)) return@executeOnTouchThread

            try {
                inBandKeyframePacket[0] = MESSAGE_KEYFRAME_REQUEST.toByte()
                inBandKeyframePacket[1] = flags.toByte()
                writeInBand(transport, inBandKeyframePacket, 0, inBandKeyframePacket.size)
            } catch (e: Exception) {
                failVideoTransportIfReadPathDead(transport, "in-band keyframe request failed", e)
            }
        }
    }

    fun sendPing() {
        if (livenessPaused) return
        if (touchExecutor.isShutdown) return
        val transport = currentTransport() ?: return
        val now = System.nanoTime()

        val outstanding = synchronized(videoProbeLock) { videoProbeOutstanding }
        if (outstanding != null) {
            val transportFailed = synchronized(videoProbeLock) {
                if (videoProbeOutstanding !== outstanding || livenessPaused) {
                    false
                } else if (outstanding.generation != transport.generation) {
                    videoProbeOutstanding = null
                    resetUnansweredProbesLocked()
                    false
                } else {
                    // Any inbound byte — a matched pong, a video frame, a
                    // display-config re-send — clears the probe and the
                    // accumulated misses together.
                    val readPathAlive = VideoLivenessPolicy.isReadPathAlive(
                        lastReadNs = lastVideoReadNs,
                        nowNs = now,
                        staleAfterNs = VIDEO_PROBE_INTERVAL_NS,
                    )
                    val probeExpired = LivenessProbePolicy.isExpired(
                        sentAtNs = outstanding.sentAtNs,
                        nowNs = now,
                        timeoutNs = VideoLivenessPolicy.PROBE_TIMEOUT_NS,
                        paused = false,
                    )
                    when {
                        readPathAlive -> {
                            videoProbeOutstanding = null
                            resetUnansweredProbesLocked()
                            false
                        }
                        !probeExpired -> false
                        else -> {
                            // This probe's budget ran out. Record the miss and
                            // free the slot so the next probe can go out and
                            // either corroborate or clear the suspicion.
                            videoProbeOutstanding = null
                            unansweredVideoProbes += 1
                            val shouldRetire = VideoLivenessPolicy.shouldRetireTransport(
                                unansweredProbes = unansweredVideoProbes,
                                readPathAlive = false,
                                nowNs = now,
                                firstProbeNs = firstUnansweredProbeNs,
                                timeoutNs = VideoLivenessPolicy.PROBE_TIMEOUT_NS,
                            )
                            if (shouldRetire) {
                                resetUnansweredProbesLocked()
                                failVideoTransport(transport, "video path unresponsive", null)
                            }
                            shouldRetire
                        }
                    }
                }
            }
            if (transportFailed) return
        }

        controlChannel.sendPing()

        val videoRecentlyActive = VideoLivenessPolicy.isReadPathAlive(
            lastReadNs = lastVideoReadNs,
            nowNs = now,
            staleAfterNs = VIDEO_PROBE_INTERVAL_NS,
        )
        // The in-band probe is the video socket's own liveness check, so it
        // runs on its own cadence and its own evidence. The control channel's
        // success or failure must not change whether it is armed: `controlSent`
        // used to short-circuit the videoRecentlyActive guard, so any control
        // hiccup armed the probe every second regardless of whether video was
        // flowing. That is what made the old timeout fire at random.
        val shouldProbeVideo =
            synchronized(videoProbeLock) {
                !livenessPaused &&
                    videoProbeOutstanding == null &&
                    !videoRecentlyActive &&
                    now - lastVideoProbeSentNs >= VIDEO_PROBE_INTERVAL_NS
            }
        if (!shouldProbeVideo) return

        val queuedAt = now
        executeOnTouchThread {
            if (livenessPaused || !isTransportCurrent(transport)) return@executeOnTouchThread
            val writeTime = System.nanoTime()
            val probeWasReserved = synchronized(videoProbeLock) {
                if (livenessPaused || videoProbeOutstanding != null) {
                    false
                } else {
                    videoProbeOutstanding = VideoProbe(transport.generation, writeTime)
                    lastVideoProbeSentNs = writeTime
                    if (unansweredVideoProbes == 0) {
                        firstUnansweredProbeNs = writeTime
                    }
                    true
                }
            }
            if (!probeWasReserved) return@executeOnTouchThread

            try {
                if (BuildConfig.DEBUG && DiagLog.shouldLogPeriodic(writeTime, lastVideoPingLogNs)) {
                    lastVideoPingLogNs = writeTime
                    diagLog { String.format(Locale.US, "VIDEO PING dispatch=%.2fms", (writeTime - queuedAt) / 1e6) }
                }
                inBandPingPacket[0] = MESSAGE_PING.toByte()
                putLongLE(inBandPingPacket, 1, writeTime)
                writeInBand(transport, inBandPingPacket, 0, inBandPingPacket.size)
                // A write that blocks this long means the send buffer is wedged.
                // That is a transport fault in its own right, not an ambiguity
                // the silence counter has to resolve.
                val writeDurationNs = System.nanoTime() - writeTime
                if (VideoLivenessPolicy.isWriteBlocked(writeDurationNs)) {
                    synchronized(videoProbeLock) {
                        videoProbeOutstanding = null
                    }
                    // Same rule as the watchdog: a write that returned after a
                    // long block is only evidence of a dead transport when the
                    // read path has gone quiet as well. Inbound bytes outrank it.
                    failVideoTransportIfReadPathDead(transport, "video-path ping write blocked", null)
                }
            } catch (e: Exception) {
                synchronized(videoProbeLock) {
                    val probe = videoProbeOutstanding
                    if (probe?.generation == transport.generation && probe.sentAtNs == writeTime) {
                        videoProbeOutstanding = null
                    }
                }
                failVideoTransportIfReadPathDead(transport, "video-path ping write failed", e)
            }
        }
    }

    /**
     * Stop timeout clocks while Android has backgrounded the stream UI. Old
     * probes are discarded so delayed pongs cannot retire a healthy socket
     * after the Activity returns to the foreground.
     */
    fun setLivenessPaused(paused: Boolean) {
        if (paused) {
            livenessPaused = true
            synchronized(videoProbeLock) {
                videoProbeOutstanding = null
                lastVideoProbeSentNs = 0L
            }
            controlChannel.setPingsPaused(true)
        } else {
            controlChannel.setPingsPaused(false)
            livenessPaused = false
        }
    }

    /**
     * Clears the accumulated unanswered-probe run. Caller must hold
     * [videoProbeLock]. Any positive liveness evidence on the read path routes
     * here, so a single good byte is enough to give the client a clean slate.
     */
    private fun resetUnansweredProbesLocked() {
        unansweredVideoProbes = 0
        firstUnansweredProbeNs = 0L
    }

    /**
     * A write failed on the in-band socket. The read side of that same
     * full-duplex socket may be perfectly healthy and actively delivering
     * video, and a single transient failure — a probe, a keyframe request, a
     * stylus event — is not proof the session is over. Retiring the transport
     * here used to kill streams that were visibly working, because
     * `requestKeyframe` alone fires from the read loop and from the decoder on
     * every backpressure timeout.
     *
     * So: if the read path is still delivering, log and drop the packet, and
     * let the probe watchdog (which has real corroboration) decide. Only a
     * write failure on a read path that has itself gone quiet retires.
     */
    private fun noteVideoRead() {
        val now = System.nanoTime()
        lastVideoReadNs = now
        // Positive liveness evidence wipes the accumulated unanswered-probe
        // run, so one good byte gives the client a clean slate.
        clearProbeStateIfNeeded()
    }

    /**
     * Clear the outstanding probe and miss run, but only when there is
     * something to clear. This runs on every video type byte, so the common
     * case (no probe outstanding, no accumulated misses) must not pay for
     * [videoProbeLock] twice per frame.
     */
    private fun clearProbeStateIfNeeded() {
        val observedProbe = videoProbeOutstanding
        val observedUnanswered = unansweredVideoProbes
        val observedFirstUnansweredNs = firstUnansweredProbeNs
        if (
            !shouldClearProbeState(
                hasOutstandingProbe = observedProbe != null,
                unansweredProbes = observedUnanswered,
                firstUnansweredProbeNs = observedFirstUnansweredNs,
            )
        ) {
            return
        }
        synchronized(videoProbeLock) {
            // Re-check against the unlocked observation so a newly armed probe
            // or newly recorded miss that raced ahead of this lock acquisition
            // is not silently discarded.
            if (observedProbe != null && videoProbeOutstanding === observedProbe) {
                videoProbeOutstanding = null
            }
            if (
                unansweredVideoProbes == observedUnanswered &&
                firstUnansweredProbeNs == observedFirstUnansweredNs
            ) {
                resetUnansweredProbesLocked()
            }
        }
    }

    private fun failVideoTransportIfReadPathDead(
        transport: TransportSnapshot,
        reason: String,
        error: Exception?,
    ) {
        val readPathAlive = VideoLivenessPolicy.isReadPathAlive(
            lastReadNs = lastVideoReadNs,
            nowNs = System.nanoTime(),
            staleAfterNs = VIDEO_PROBE_INTERVAL_NS,
        )
        if (readPathAlive) {
            diagLog {
                "Video transport write failed: $reason — read path still alive, " +
                    "dropping packet instead of reconnecting"
            }
            return
        }
        failVideoTransport(transport, "$reason (read path also idle)", error)
    }

    private fun failVideoTransport(
        transport: TransportSnapshot,
        reason: String,
        error: Exception?,
    ) {
        if (!isTransportCurrent(transport)) return
        if (error == null) {
            diagLog { "Video transport unhealthy: $reason — forcing reconnect" }
        } else {
            diagLog {
                "Video transport unhealthy: $reason " +
                    "(${error.javaClass.simpleName}: ${error.message}) — forcing reconnect"
            }
        }
        try {
            transport.socket.close()
        } catch (_: Exception) {
        }
    }

    private fun resetVideoProbeState() {
        synchronized(videoProbeLock) {
            videoProbeOutstanding = null
            lastVideoProbeSentNs = 0L
            resetUnansweredProbesLocked()
        }
    }

    private fun updateStats(
        bytes: Int,
        nowNs: Long,
    ) {
        bytesReceived += bytes
        framesReceived++

        val elapsedNs = nowNs - lastStatsTimeNs
        if (elapsedNs >= 1_000_000_000L) {
            val elapsedSeconds = elapsedNs / 1_000_000_000.0
            val mbps = (bytesReceived * 8.0) / elapsedSeconds / 1_000_000.0
            val fps = framesReceived / elapsedSeconds
            onStats?.invoke(fps, mbps)
            bytesReceived = 0
            framesReceived = 0
            lastStatsTimeNs = nowNs
        }
    }

    private fun receiveVideoFrame(
        input: DataInputStream,
        videoBuffer: VideoReceiveBuffer,
        frameHeaderBuffer: ByteArray,
        hasMetadata: Boolean,
        acceptFrame: (Boolean) -> Boolean,
    ) {
        val frameSize: Int
        var isKeyframe = false
        if (hasMetadata) {
            input.readFully(frameHeaderBuffer, 0, FRAME_METADATA_HEADER_BYTES)
            frameSize = readIntBE(frameHeaderBuffer, 0)
            if (frameSize <= 0 || frameSize > MAX_FRAME_SIZE) {
                throw IOException("Invalid frame size: $frameSize")
            }
            val flags = frameHeaderBuffer[4].toInt() and 0xFF
            // macOS uptime nanoseconds (DispatchTime.uptimeNanoseconds) in
            // network byte order: a DIFFERENT clock domain from the
            // System.nanoTime() this device uses for the decoder PTS. It is only
            // meaningful through the control-channel clock offset.
            val hostCaptureUptimeNs = readLongBE(frameHeaderBuffer, 5)
            isKeyframe = (flags and FRAME_FLAG_KEYFRAME) != 0
            if (BuildConfig.DEBUG) {
                recordHostCaptureTiming(hostCaptureUptimeNs)
            }
        } else {
            input.readFully(frameHeaderBuffer, 0, LEGACY_FRAME_HEADER_BYTES)
            frameSize = readIntBE(frameHeaderBuffer, 0)
            if (frameSize <= 0 || frameSize > MAX_FRAME_SIZE) {
                throw IOException("Invalid frame size: $frameSize")
            }
        }

        val frameData = videoBuffer.acquire(frameSize)
        input.readFully(frameData, 0, frameSize)

        if (!hasMetadata && !isKeyframe) {
            isKeyframe = isSyncFrame(frameData, frameSize, streamCodecIsHevc)
        }
        // Process framing and startup while hidden so the connection can still
        // resume, but skip delivery and per-frame work until playback returns.
        if (!acceptFrame(isKeyframe) || livenessPaused) return

        val receiveTimestamp = System.nanoTime()
        val previousFrameReceivedNs = lastVideoFrameReceivedNs
        lastVideoFrameReceivedNs = receiveTimestamp

        // Receiving actual frame bytes is stronger liveness evidence than a
        // separate video ping. Do not reconnect an actively delivering stream
        // merely because its pong is queued behind video data. The read loop
        // already cleared the probe when it consumed the frame's type byte;
        // this also covers the miss counter — via the same fast path, so the
        // healthy frame rate does not take videoProbeLock a second time.
        clearProbeStateIfNeeded()

        checkKeyframeFreshness(receiveTimestamp, isKeyframe, previousFrameReceivedNs)
        if (BuildConfig.DEBUG) {
            diagFrameCount++
            if (diagFrameCount == 1L) {
                diagLog {
                    "First video frame: size=$frameSize, keyframe=$isKeyframe, " +
                        "metadata=$hasMetadata, callback=${onFrameReceived != null}"
                }
            }
            if (diagFrameCount % 60L == 0L && DiagLog.shouldLogPeriodic(receiveTimestamp, lastFrameStatsLogNs)) {
                lastFrameStatsLogNs = receiveTimestamp
                diagLog {
                    val avgCallbackMs =
                        if (frameCallbackSamples > 0) {
                            frameCallbackAccumNs / 1e6 / frameCallbackSamples
                        } else {
                            0.0
                        }
                    "Frames received: $diagFrameCount, readLoop callback avg=" +
                        String.format(Locale.US, "%.2fms", avgCallbackMs)
                }
                frameCallbackAccumNs = 0
                frameCallbackSamples = 0
            }

            val cbStart = System.nanoTime()
            onFrameReceived?.invoke(frameData, frameSize, receiveTimestamp, isKeyframe)
            frameCallbackAccumNs += System.nanoTime() - cbStart
            frameCallbackSamples++
        } else {
            onFrameReceived?.invoke(frameData, frameSize, receiveTimestamp, isKeyframe)
        }
        updateStats(frameSize, receiveTimestamp)
    }

    /**
     * Measure how long a frame waited between host capture and arrival. The
     * two clocks only relate through the offset estimated from the control
     * channel's pong, so this stays null until that sample exists, and an
     * estimate that lands in the future is reported as unavailable rather than
     * as negative latency.
     */
    private fun recordHostCaptureTiming(hostCaptureUptimeNs: Long) {
        if (!hostCaptureSeen) {
            hostCaptureSeen = true
            diagLog {
                val offsetNs = controlChannel.hostClockOffsetNs
                "Frame timestamps are host uptime ns; clock offset " +
                    "${if (offsetNs == null) "not estimated yet" else "${offsetNs / 1_000_000}ms"}"
            }
            return
        }
        hostCaptureSampleCount++
        if (hostCaptureSampleCount % 60L != 0L) return
        val offsetNs = controlChannel.hostClockOffsetNs ?: return
        val nowNs = System.nanoTime()
        val captureToArrivalNs = nowNs - (hostCaptureUptimeNs - offsetNs)
        if (captureToArrivalNs < 0L) {
            if (DiagLog.shouldLogPeriodic(nowNs, lastStaleClockLogNs)) {
                lastStaleClockLogNs = nowNs
                diagLog { "Host capture timestamp is ahead of the local clock by ${-captureToArrivalNs / 1_000_000}ms; offset estimate is stale" }
            }
            return
        }
        hostCaptureAgeSumNs += captureToArrivalNs
        hostCaptureAgeSamples++
        if (!DiagLog.shouldLogPeriodic(nowNs, lastCaptureArrivalLogNs)) return
        lastCaptureArrivalLogNs = nowNs
        // Formatting lives in the lazy supplier; the reset below is
        // unconditional so release builds keep the same sampling cadence.
        diagLog {
            String.format(
                Locale.US,
                "Capture-to-arrival avg=%.1fms over %d frames (hostSendTs offset %.0fms, rtt %.2fms)",
                hostCaptureAgeSumNs / hostCaptureAgeSamples / 1e6,
                hostCaptureAgeSamples,
                offsetNs / 1e6,
                controlChannel.hostClockSampleRttMs,
            )
        }
        hostCaptureAgeSumNs = 0
        hostCaptureAgeSamples = 0
    }

    private fun checkKeyframeFreshness(
        receiveTimestamp: Long,
        isKeyframe: Boolean,
        previousFrameReceivedNs: Long,
    ) {
        if (isKeyframe) {
            lastKeyframeReceivedNs = receiveTimestamp
            return
        }

        val staleIntervalNs =
            if (isWirelessSession) WIRELESS_KEYFRAME_STALE_INTERVAL_NS else KEYFRAME_STALE_INTERVAL_NS
        // A long frame-silent interval is expected when the Mac dirty-rect gate
        // suppresses an unchanged desktop. TCP preserved the encoded reference
        // chain; the first frame after that quiet period must not be mistaken for
        // a lost-keyframe condition and trigger an unnecessary large IDR burst.
        if (isLongVideoGap(previousFrameReceivedNs, receiveTimestamp, staleIntervalNs)) {
            lastKeyframeReceivedNs = receiveTimestamp
            return
        }

        val lastKeyframeNs = lastKeyframeReceivedNs
        if (lastKeyframeNs <= 0L) return

        val keyframeAgeNs = receiveTimestamp - lastKeyframeNs
        if (keyframeAgeNs > staleIntervalNs) {
            // Peek at the throttle before interpolating the reason string:
            // on a stale stream this check runs per frame, and
            // requestKeyframe's own interval gate would discard the string
            // on almost every one. The authoritative gate stays inside
            // requestKeyframe; this unsynchronized read is only a peek.
            val lastRequestNs = lastKeyframeRequestNs
            if (lastRequestNs <= 0L || receiveTimestamp - lastRequestNs >= KEYFRAME_REQUEST_INTERVAL_NS) {
                requestKeyframe(reason = "last keyframe ${keyframeAgeNs / 1_000_000L}ms ago")
            }
        }
    }

    fun disconnect() {
        connectionAttemptCancelled = true
        cleanupTransport()
        shutdownTouchExecutor()
        onConnectionStatus?.invoke(false)
        Log.d(TAG, "Disconnected")
    }

    private fun cleanupTransport() {
        // Advance both motion epochs so an already-scheduled drain from the
        // retired socket cannot consume or retain samples from a future session.
        touchMoveCoalescer.advanceBoundary()
        stylusMotionCoalescer.advanceBoundary()

        val retired =
            synchronized(transportLock) {
                transportGeneration += 1
                val generation = transportGeneration
                val state =
                    RetiredTransport(
                        generation = generation,
                        output = outputStream,
                        input = inputStream,
                        socket = socket,
                        pendingSockets = pendingSockets.toList(),
                    )
                outputStream = null
                inputStream = null
                socket = null
                pendingSockets.clear()
                isConnected = false
                hostVideoIdle = false
                state
            }

        // A client that never connected has no control channel, and forcing one
        // here would run the port resolution (SharedPreferences + KeyStore) on
        // whichever thread called disconnect().
        resetVideoProbeState()

        // Close sockets before wrappers so a pending read or write can leave.
        runCatching { retired.socket?.close() }
        retired.pendingSockets.forEach { runCatching { it.close() } }
        try {
            retired.output?.close()
        } catch (_: Exception) {
        }
        try {
            retired.input?.close()
        } catch (_: Exception) {
        }
        if (controlChannelHolder.isInitialized()) {
            // Control belongs to the same video attempt, even during retries.
            controlChannel.disconnect()
            controlChannel.setSessionGeneration(retired.generation)
        }
    }

    private fun shutdownTouchExecutor() {
        // This client is terminal, so stop the write deadline. Any writer still
        // parked inside a blocked write has already been released by the socket
        // close in cleanupTransport(); the watchdog must not outlive the client.
        videoWriteWatchdog.shutdown()
        if (touchExecutor.isShutdown) return
        touchExecutor.shutdownNow()
    }

    private fun putFloatLE(
        target: ByteArray,
        offset: Int,
        value: Float,
    ) = putIntLE(target, offset, value.toRawBits())

    private fun putIntLE(
        target: ByteArray,
        offset: Int,
        value: Int,
    ) {
        target[offset] = value.toByte()
        target[offset + 1] = (value ushr 8).toByte()
        target[offset + 2] = (value ushr 16).toByte()
        target[offset + 3] = (value ushr 24).toByte()
    }

    private fun putLongLE(
        target: ByteArray,
        offset: Int,
        value: Long,
    ) {
        for (i in 0 until 8) {
            target[offset + i] = (value ushr (i * 8)).toByte()
        }
    }

    private fun readLongLE(
        source: ByteArray,
        offset: Int,
    ): Long {
        var value = 0L
        for (i in 0 until 8) {
            value = value or ((source[offset + i].toLong() and 0xFFL) shl (i * 8))
        }
        return value
    }

    /**
     * Lazy diagnostic logger: the supplier only runs in debug builds, so
     * per-frame interpolation and `String.format` costs are skipped entirely
     * in release instead of being built and discarded.
     */
    private inline fun diagLog(msg: () -> String) {
        if (BuildConfig.DEBUG) DiagLog.log("SC", msg())
    }

    companion object {
        private const val TAG = "StreamClient"
        private const val MAX_FRAME_SIZE = 5 * 1024 * 1024
        private const val CONNECT_TIMEOUT_MS = 5_000
        private const val RECONNECT_CONNECT_TIMEOUT_MS = 1_000
        private const val HANDSHAKE_TIMEOUT_MS = 5_000
        private const val RECONNECT_HANDSHAKE_TIMEOUT_MS = 2_000
        // Must exceed the host's `authenticatedContenderWindow` (5 s), which is
        // how long the Mac will hold a new socket while the previous client is
        // still recorded as live. One extra socket hop plus slack.
        private const val RECONNECT_PATIENT_CONNECT_TIMEOUT_MS = 8_000
        private const val RECONNECT_PATIENT_HANDSHAKE_TIMEOUT_MS = 8_000
        private const val AUTH_RESPONSE_SIZE = 5
        // Allow short Wi-Fi/AP interruptions to recover while retaining a
        // bounded retry window; delays still cap at five seconds per attempt.
        internal const val MAX_WIRELESS_RECONNECT_ATTEMPTS = 8
        private const val WIRELESS_RECONNECT_INITIAL_MS = 250L
        private const val WIRELESS_RECONNECT_MAX_MS = 5_000L
        private const val VIDEO_PROBE_INTERVAL_NS = 3_000_000_000L
        private const val KEYFRAME_REQUEST_INTERVAL_NS = 500_000_000L
        private const val VIDEO_START_TIMEOUT_MS = 20_000L
        // The host sends its display config about 250 ms after a real connect.
        private const val USB_FIRST_BYTE_TIMEOUT_MS = 5_000
        // Long enough for a healthy address to win alone, short enough that a
        // dead one is not waited for.
        private const val WIRELESS_HOST_STAGGER_MS = 300L
        // Both USB and wireless use a 30-second safety GOP on MacHost over
        // lossless TCP; give 5s of scheduling/decode slack before requesting an
        // unsolicited keyframe refresh.
        internal const val KEYFRAME_STALE_INTERVAL_NS = 35_000_000_000L
        internal const val WIRELESS_KEYFRAME_STALE_INTERVAL_NS = 35_000_000_000L
        // Larger receive and read-ahead buffers for high-bitrate USB streams
        // (up to 100–150 Mbps bursts) to cut kernel-to-user read syscalls.
        internal const val USB_VIDEO_SOCKET_RECEIVE_BUFFER_BYTES = 512 * 1024
        internal const val USB_VIDEO_STREAM_BUFFER_BYTES = 128 * 1024
        private const val COALESCED_INPUT_BURST = 2
        private const val TOUCH_ACTION_MOVE = 1

        /**
         * True when probe state carries anything a read must clear: an
         * outstanding probe, or a non-empty unanswered-probe miss run.
         * The per-frame fast path skips [videoProbeLock] entirely when false.
         */
        internal fun shouldClearProbeState(
            hasOutstandingProbe: Boolean,
            unansweredProbes: Int,
            firstUnansweredProbeNs: Long,
        ): Boolean = hasOutstandingProbe || unansweredProbes != 0 || firstUnansweredProbeNs != 0L

        private const val MESSAGE_VIDEO_FRAME = 0
        private const val MESSAGE_DISPLAY_CONFIG = 1
        private const val MESSAGE_TOUCH = 2
        private const val MESSAGE_PING = 4
        private const val MESSAGE_PONG = 5
        private const val MESSAGE_VIDEO_FRAME_WITH_METADATA = 6
        private const val MESSAGE_KEYFRAME_REQUEST = 7
        private const val MESSAGE_CLIENT_SUPPORTS_FRAME_METADATA = 8
        private const val MESSAGE_CLIENT_AVC_ONLY = 9
        private const val MESSAGE_CODEC_SELECTED = 10

        // 11 is the host's server→client `bright`, and the client dispatches on
        // the tag alone, so one value can name only one message per direction.
        // The host's byte-at-a-time unknown-tag skip would then eat one of the
        // four payload bytes and desync the rest of the stream.
        internal const val MESSAGE_CLIENT_DECODER_LIMITS = 15
        private const val MESSAGE_CLIENT_SUPPORTS_HOST_IDLE = 16
        private const val MESSAGE_HOST_IDLE = 17
        private const val MESSAGE_HOST_ACTIVE = 18
        internal const val MESSAGE_CLIENT_SUPPORTS_REFRESH_RATE = 19
        internal const val MESSAGE_HOST_REFRESH_RATE = 20
        internal const val MIN_WIRE_REFRESH_RATE_HZ = 1
        internal const val MAX_WIRE_REFRESH_RATE_HZ = 240
        private const val LEGACY_FRAME_HEADER_BYTES = 4
        private const val FRAME_METADATA_HEADER_BYTES = 13
        private const val MESSAGE_CLIENT_SUPPORTS_STYLUS = StylusProtocol.CLIENT_SUPPORTS_STYLUS
        private const val MESSAGE_SERVER_SUPPORTS_STYLUS = StylusProtocol.SERVER_SUPPORTS_STYLUS
        private const val FRAME_FLAG_KEYFRAME = 1
        private const val KEYFRAME_REQUEST_FLAG_FORCE = 1
        private const val PAIRING_TOKEN_SIZE = 32

        internal fun readIntBE(
            source: ByteArray,
            offset: Int,
        ): Int =
            ((source[offset].toInt() and 0xFF) shl 24) or
                ((source[offset + 1].toInt() and 0xFF) shl 16) or
                ((source[offset + 2].toInt() and 0xFF) shl 8) or
                (source[offset + 3].toInt() and 0xFF)

        internal fun readLongBE(
            source: ByteArray,
            offset: Int,
        ): Long =
            ((source[offset].toLong() and 0xFFL) shl 56) or
                ((source[offset + 1].toLong() and 0xFFL) shl 48) or
                ((source[offset + 2].toLong() and 0xFFL) shl 40) or
                ((source[offset + 3].toLong() and 0xFFL) shl 32) or
                ((source[offset + 4].toLong() and 0xFFL) shl 24) or
                ((source[offset + 5].toLong() and 0xFFL) shl 16) or
                ((source[offset + 6].toLong() and 0xFFL) shl 8) or
                (source[offset + 7].toLong() and 0xFFL)

        internal fun decodeHostRefreshRateHz(
            highByte: Int,
            lowByte: Int,
        ): Int? {
            val raw = ((highByte and 0xFF) shl 8) or (lowByte and 0xFF)
            return raw.takeIf { it in MIN_WIRE_REFRESH_RATE_HZ..MAX_WIRE_REFRESH_RATE_HZ }
        }

        /**
         * Timeouts for one wireless connect attempt.
         *
         * [INITIAL] is the first try, before any session has existed.
         * [PATIENT] is the first retry after a live drop: it has to outlast
         * the host's 5 s authenticated-contender window.
         * [SHORT] is every later retry, so a stale cached address fails over.
         */
        internal enum class WirelessReconnectBudget {
            INITIAL,
            PATIENT,
            SHORT,
        }

        internal fun wirelessReconnectBudget(
            reconnecting: Boolean,
            reconnectAttempt: Int,
        ): WirelessReconnectBudget {
            if (!reconnecting) return WirelessReconnectBudget.INITIAL
            return if (reconnectAttempt <= 1) {
                WirelessReconnectBudget.PATIENT
            } else {
                WirelessReconnectBudget.SHORT
            }
        }

        /**
         * Attempt count to keep after a transport that opened.
         * Only a complete sync frame makes the new transport usable, so the
         * next drop gets a fresh budget. A handshake that never delivered one
         * does not.
         */
        internal fun reconnectAttemptAfterSession(
            reconnectAttempt: Int,
            receivedKeyframe: Boolean,
        ): Int = if (receivedKeyframe) 0 else reconnectAttempt

        /**
         * How [connectWireless] finishes.
         *
         * Cancellation suppresses every terminal signal. A connect that never
         * succeeded, and identity/protocol failure even after a live session,
         * only throw: MainActivity's catch owns cleanup and the specific repair.
         * Exhausted network recovery after a live session reports only
         * `onConnectionStatus(false)`, whose callback owns the Bonjour handoff.
         */
        internal enum class WirelessLoopOutcome {
            CANCELLED,
            REPORT_DISCONNECT,
            THROW,
        }

        internal fun wirelessLoopOutcome(
            cancelled: Boolean,
            everConnected: Boolean,
            terminal: WirelessConnectError?,
        ): WirelessLoopOutcome {
            if (cancelled) return WirelessLoopOutcome.CANCELLED
            if (!everConnected ||
                terminal is WirelessConnectError.TokenRejected ||
                terminal is WirelessConnectError.ProtocolError ||
                terminal is WirelessConnectError.HostInUsbMode
            ) {
                return WirelessLoopOutcome.THROW
            }
            return WirelessLoopOutcome.REPORT_DISCONNECT
        }

        /**
         * Whether another route to the same address can still help. When Wi-Fi
         * is already the default route they all take the same path, so an
         * address nobody answers at is dead on every one of them. Android wraps
         * that case in a plain ConnectException that names the errno.
         */
        internal fun routeFailureIsFinal(
            error: IOException,
            wifiIsDefaultRoute: Boolean,
        ): Boolean =
            wifiIsDefaultRoute &&
                (
                    error is SocketTimeoutException ||
                        error is NoRouteToHostException ||
                        error.message?.contains("EHOSTUNREACH") == true
                )

        internal fun reconnectDelayMs(attempt: Int): Long {
            val shift = (attempt - 1).coerceIn(0, 20)
            return (WIRELESS_RECONNECT_INITIAL_MS shl shift).coerceAtMost(WIRELESS_RECONNECT_MAX_MS)
        }

        internal fun isLongVideoGap(
            previousFrameNs: Long,
            currentFrameNs: Long,
            staleIntervalNs: Long = KEYFRAME_STALE_INTERVAL_NS,
        ): Boolean =
            previousFrameNs > 0L &&
                currentFrameNs >= previousFrameNs &&
                currentFrameNs - previousFrameNs > staleIntervalNs

        internal fun isSyncFrame(
            data: ByteArray,
            size: Int,
            isHevc: Boolean,
        ): Boolean {
            var i = 0
            while (i + 5 < size) {
                var start = -1
                var startCodeLength = 0

                while (i + 3 < size) {
                    if (data[i] == 0.toByte() && data[i + 1] == 0.toByte()) {
                        if (data[i + 2] == 1.toByte()) {
                            start = i
                            startCodeLength = 3
                            break
                        }
                        if (i + 3 < size && data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte()) {
                            start = i
                            startCodeLength = 4
                            break
                        }
                    }
                    i++
                }

                if (start < 0) return false

                val nalStart = start + startCodeLength
                if (nalStart + 1 >= size) return false

                val header = data[nalStart].toInt()
                val isSync =
                    if (isHevc) {
                        ((header and 0x7E) shr 1) in 16..21
                    } else {
                        (header and 0x1F) == 5
                    }
                if (isSync) return true

                i = nalStart + 2
            }
            return false
        }
    }
}
