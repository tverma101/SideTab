package com.sidescreen.app

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.Surface
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock

private fun diagLog(msg: String) = DiagLog.log("VD", msg)

/**
 * Lazy overload for hot paths: the message supplier only runs in debug
 * builds, so per-frame interpolation and `String.format` costs disappear
 * entirely from release builds instead of being built and then discarded
 * by [DiagLog]'s own debug gate.
 */
private fun diagLog(msg: () -> String) {
    if (BuildConfig.DEBUG) DiagLog.log("VD", msg())
}

// Keep these optional codec hints as string keys so the app remains compatible
// with minSdk 26 without linking to newer MediaFormat fields.
private const val CODEC_KEY_LOW_LATENCY = "low-latency"
private const val CODEC_KEY_MAX_B_FRAMES = "max-bframes"

class VideoDecoder(
    private val surface: Surface,
    private val display: Display? = null,
    initialWidth: Int = 1920,
    initialHeight: Int = 1200,
    // Exposed so MainActivity can detect a codec-negotiation/decoder mismatch
    // and recreate the decoder (see MainActivity.onStreamCodecSelected).
    val mime: String = MediaFormat.MIMETYPE_VIDEO_HEVC,
    /** CfL path: configure with NO output surface and hand decoded Images
     *  to [onDecodedImage] via getOutputImage() — the only plane-accessible
     *  output on this SoC (ImageReader surfaces deliver opaque UBWC buffers
     *  whose plane access is a fatal JNI abort). */
    private val bufferOutput: Boolean = false,
    /** Wireless sessions use a tighter stale-output gate and a fixed 60 Hz
     *  operating-rate target. USB is provisioned for the maximum stream rate. */
    private val wireless: Boolean = false,
    private val targetFrameRate: Int? = null,
) {
    @Volatile private var decoder: MediaCodec? = null

    // Written by the constructing thread and read by a release() from any
    // thread; without volatile a racing release can miss the write and leak a
    // MediaCodec plus a hardware decoder instance.
    @Volatile private var initializingCodec: MediaCodec? = null
    private var decoderThread: HandlerThread? = null
    private var decoderHandler: Handler? = null

    private val droppedFrames = AtomicLong(0L)
    private var staleOutputDrops = 0L
    private var lastStatsTime = SystemClock.elapsedRealtime()
    private var inputFrameCount = 0L
    @Volatile private var outputFrameCount = 0L
    private val latestQueuedPtsUs = AtomicLong(0L)
    private val codecAccessLock = Any()

    // A MediaCodec input buffer can be returned just after the socket thread
    // checks the queue. Treating that normal hand-off race as frame loss is
    // especially destructive for HEVC: one discarded P-frame invalidates the
    // reference chain and the forced IDR used to recover creates another large
    // decode burst. USB waits long enough for post-IDR slots to return, while
    // wireless keeps its tighter latency bound. The wait also provides bounded
    // backpressure to the socket when a producer burst briefly outruns the
    // hardware decoder.
    private val inputBufferWaitCount = AtomicLong(0L)
    private val inputBufferWaitSumNs = AtomicLong(0L)
    private val inputBufferWaitMaxNs = AtomicLong(0L)
    private val inputBufferWaitTimeouts = AtomicLong(0L)

    // Decoder pipeline latency (input enqueue -> output buffer available),
    // accumulated over ~60 frames then logged. High values indicate the codec
    // is queuing frames internally (compose/present can't keep up downstream),
    // which surfaces to the user as input lag on the captured display.
    private var latencySumNs: Long = 0
    private var latencySamples: Int = 0
    private var latencyMaxNs: Long = 0
    private var lastDecodeStatsLogNs: Long = 0L
    private var lastOutputStatsLogNs: Long = 0L


    // Provision the decoder for the rate the host can send, not whatever
    // variable-refresh mode the panel happened to be in when this object was
    // created: the power policy may be holding the panel at 60 Hz while a USB
    // stream still carries 120 FPS, and every frame has to be decoded to keep
    // the reference chain intact. The configure ladder falls back cleanly if a
    // codec rejects the operating-rate hint.
    private val decoderTargetRate =
        (targetFrameRate?.toFloat() ?: DisplayRefreshPolicy.STREAM_INTENT_HZ).coerceAtLeast(30f)
    internal val effectiveTargetFrameRate: Int
        get() = decoderTargetRate.toInt()
    private val panelRefreshRate = display?.refreshRate ?: 60f

    @Volatile private var currentWidth = initialWidth
    @Volatile private var currentHeight = initialHeight

    @Volatile private var isRunning = false

    /**
     * True only after MediaCodec.start() has returned. [isRunning] flips first
     * so no input-buffer callback is lost, but frame callers must not treat the
     * decoder as usable until start() is done: an input buffer cannot be polled
     * before the codec reaches the Executing state, and the resulting "no input
     * buffer" path forces a keyframe request and drops the IDR that is already
     * in flight.
     */
    @Volatile private var codecStarted = false

    @Volatile private var needsKeyframe = true

    /** True only after the codec has started and is published to frame callers. */
    val isReady: Boolean
        get() = isRunning && codecStarted && decoder != null

    /** True when frames arrive as plane-accessible Images instead of Surface output. */
    val bufferOutputMode: Boolean
        get() = bufferOutput

    @Volatile private var lastKeyframeRequestNs = 0L

    var onFrameRendered: (() -> Unit)? = null
    var onKeyframeRequired: ((force: Boolean, reason: String) -> Unit)? = null

    // ByteBuffer-mode (CfL) hand-off. The sink consumes the Image on another
    // thread and invokes the returned callback (which releases the output
    // buffer) when done.
    var onDecodedImage: ((android.media.Image, () -> Unit) -> Unit)? = null
    var onImageOutputUnavailable: (() -> Unit)? = null
    private var imageUnavailableSignalled = false

    /** Decoded stream color range: 1 = full, 2 = limited (video swing). */
    var onColorRange: ((Int) -> Unit)? = null
    /** Actual decoded stream size + crop (from the codec output format — the TRUE frame
     *  geometry, which can differ from the configured size when the sender's display
     *  message carries logical dims while the SPS carries physical dims). */
    var onDecodedFormat: ((width: Int, height: Int, cropL: Int, cropR: Int, cropT: Int, cropB: Int) -> Unit)? = null

    /** Fired once when the decoder has accepted many frames but never output any —
     *  the black-screen-with-live-stats signature (stream above the device's
     *  decode limit, or an unusable decoder). Counts only frames actually queued
     *  to MediaCodec, so pre-keyframe drops on a slow start can't trigger it. */
    var onDecoderStalled: (() -> Unit)? = null
    private var stallReported = false
    private var queuedInputCount = 0L

    /**
     * Fired at most once per decoder generation for a condition this instance
     * cannot recover from by itself: an internal codec error, a frame the codec
     * cannot accept at the negotiated size, or a fed decoder that has stopped
     * producing output. Readiness is invalidated *before* this fires, so no
     * further frame can be handed to the failed codec.
     *
     * The callback is the hand-off to the owner, which owns rebuilding the
     * pipeline; nothing in here retries on its own. Reasons are
     * `DecoderRecoveryPolicy.REASON_*` prefixes followed by detail — match on
     * the prefix.
     *
     * The pipeline is built on a background thread and the owner attaches this
     * callback a moment later, so a failure raised during construction is held
     * and delivered on attach rather than dropped. Without that, a decoder that
     * died before the owner was listening would sit there permanently dead and
     * unreported — the same black screen this path exists to end.
     */
    var onDecoderFailure: ((String) -> Unit)?
        get() = failureSink.boundSink
        set(value) = failureSink.bind(value)

    /**
     * One-shot, hold-until-bound delivery for [onDecoderFailure]. Failures are
     * observed from the socket thread (oversize input, watchdog) and the codec
     * callback handler (onError), so the latch has to be atomic rather than a
     * plain flag.
     */
    private val failureSink = DecoderRecoveryPolicy.FailureSink()

    /**
     * Monotonic clock for the watchdog. `currentTimeMillis` can jump backwards
     * when NTP steps the wall clock, which would either suppress a real wedge
     * (a negative age never reaches the budget) or trip it instantly on a
     * forward jump — and a tablet left plugged in for days is exactly where a
     * clock step shows up.
     */
    private val watchdogNowMs = { @Suppress("SystemClockNow") SystemClock.elapsedRealtime() }

    /**
     * Feed pressure and last output progress, the watchdog's entire evidence
     * base. A wedged codec is only provable when the app *tried* to feed it and
     * nothing came back; both are touched by the socket thread and the codec
     * callback thread, so they are atomic.
     */
    private val feedPressure = FeedPressure()

    /**
     * Frame counter and timestamps for the no-output watchdog. Extracted so the
     * policy above can stay a total function over plain values and so the
     * same accounting runs on a JVM in the unit tests.
     */
    private class FeedPressure {
        /** Frames the codec actually accepted since the last decoded output. */
        val fedSinceOutput = AtomicLong(0L)

        /**
         * Frames offered to the codec since the last output, accepted or not.
         *
         * `fedSinceOutput` alone cannot prove a wedge on a codec with only a
         * handful of input buffers: it absorbs four frames, produces nothing,
         * and then every later `queueInputBuffer` is impossible, so the accepted
         * count freezes below any threshold while the screen is black. Attempts
         * are what keeps that case provable. Offers that never time out still
         * cannot trip the watchdog; repeated input-wait timeouts can, because
         * the output that preceded a hang zeroes the accepted count.
         */
        val attemptsSinceOutput = AtomicLong(0L)

        /** Input-wait timeouts since the last output: the codec offered nothing. */
        val inputWaitTimeouts = AtomicLong(0L)

        /** Monotonic time of the last decoded output, 0 before the first one. */
        val lastOutputAtMs = AtomicLong(0L)

        /** Monotonic time of the first frame offered since the last output. */
        val firstFedAtMs = AtomicLong(0L)

        fun reset() {
            fedSinceOutput.set(0L)
            attemptsSinceOutput.set(0L)
            inputWaitTimeouts.set(0L)
            lastOutputAtMs.set(0L)
            firstFedAtMs.set(0L)
        }

        fun onFeedAttempt(nowMs: Long) {
            attemptsSinceOutput.incrementAndGet()
            firstFedAtMs.compareAndSet(0L, nowMs)
        }

        fun onInputWaitTimeout() {
            inputWaitTimeouts.incrementAndGet()
        }

        fun onFrameFed(nowMs: Long) {
            fedSinceOutput.incrementAndGet()
            firstFedAtMs.compareAndSet(0L, nowMs)
        }

        fun onOutputDecoded(nowMs: Long) {
            fedSinceOutput.set(0L)
            attemptsSinceOutput.set(0L)
            inputWaitTimeouts.set(0L)
            lastOutputAtMs.set(nowMs)
            firstFedAtMs.set(0L)
        }
    }

    // Available input buffers — fed by onInputBufferAvailable callback.
    private val availableInputBuffers = GenerationInputBufferQueue()
    private val decoderGeneration = AtomicLong(0L)

    init {
        setupDecoder()
    }

    /**
     * Reconfigure for a new stream size. Serialized because a resolution
     * change can now arrive from a background dispatcher: two overlapping
     * rebuilds would interleave release() and setupDecoder() on one codec.
     * [release] takes the same monitor; otherwise a teardown that lands during
     * [setupDecoder] quits the new looper and publishes a codec nobody releases.
     */
    @Synchronized
    fun updateResolution(
        width: Int,
        height: Int,
    ) {
        if (width != currentWidth || height != currentHeight) {
            currentWidth = width
            currentHeight = height
            // Same instance, same owner. Detaching here dropped onDecoderFailure,
            // so a codec that wedged after a resolution change never asked the
            // activity to rebuild or disconnect and the panel stayed black.
            releaseCodec(detachFailureCallback = false)
            setupDecoder()
            requestKeyframe("resolution changed", force = true)
        }
    }

    /** True when the configured size differs — lets callers skip a rebuild
     *  without paying for one on the thread that only wants to ask. */
    fun needsResolutionUpdate(
        width: Int,
        height: Int,
    ): Boolean = width != currentWidth || height != currentHeight

    @Synchronized
    private fun setupDecoder() {
        val generation = decoderGeneration.incrementAndGet()
        availableInputBuffers.reset(generation)
        // A rebuild starts a fresh one-shot failure report, fresh watchdog,
        // and clean frame counters; nothing may carry over from the prior codec.
        failureSink.reset()
        feedPressure.reset()
        queuedInputCount = 0L
        outputFrameCount = 0L
        stallReported = false
        imageUnavailableSignalled = false
        latestQueuedPtsUs.set(0L)
        lastKeyframeRequestNs = 0L
        droppedFrames.set(0L)
        staleOutputDrops = 0L
        latencySumNs = 0L
        latencySamples = 0
        latencyMaxNs = 0L
        inputBufferWaitCount.set(0L)
        inputBufferWaitSumNs.set(0L)
        inputBufferWaitMaxNs.set(0L)
        inputBufferWaitTimeouts.set(0L)
        lastDecodeStatsLogNs = 0L
        lastOutputStatsLogNs = 0L
        val thread = HandlerThread("DecoderThread", Process.THREAD_PRIORITY_DISPLAY)
        decoderThread = thread
        try {
            thread.start()
            decoderHandler = Handler(thread.looper)

            // Find a decoder that supports our resolution (prefer HW, fallback to SW)
            val decoderName = findBestDecoder(currentWidth, currentHeight)
            diagLog("setupDecoder: ${currentWidth}x$currentHeight, decoder=$decoderName")

            val codec =
                if (decoderName != null) {
                    MediaCodec.createByCodecName(decoderName)
                } else {
                    MediaCodec.createDecoderByType(mime)
                }
            initializingCodec = codec

            val callback =
                object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(
                    codec: MediaCodec,
                    index: Int,
                ) {
                    if (decoderGeneration.get() == generation) {
                        availableInputBuffers.offer(generation, index)
                    }
                }

                override fun onOutputBufferAvailable(
                    codec: MediaCodec,
                    index: Int,
                    info: MediaCodec.BufferInfo,
                ) {
                    handleOutputBuffer(codec, index, info, generation)
                }

                override fun onError(
                    codec: MediaCodec,
                    e: MediaCodec.CodecException,
                ) {
                    if (decoderGeneration.get() != generation || decoder !== codec) return
                    diagLog("Codec error: ${e.diagnosticInfo}")
                    Log.e(TAG, "Codec error: ${e.diagnosticInfo}", e)
                    // A codec that reports an internal error does not resume on
                    // its own: the framework moves it out of Executing (back to
                    // Configured for a recoverable error, Uninitialized
                    // otherwise) and every later queueInputBuffer then fails
                    // with a sticky CodecException. Asking for a keyframe cannot
                    // revive it, so report the failure and let the owner build a
                    // replacement instead of feeding a dead codec forever.
                    signalFailure(DecoderRecoveryPolicy.codecErrorReason(e.diagnosticInfo), generation)
                }

                override fun onOutputFormatChanged(
                    codec: MediaCodec,
                    format: MediaFormat,
                ) {
                    if (decoderGeneration.get() != generation || decoder !== codec) return
                    diagLog("Output format changed: $format")
                    runCatching {
                        val w = format.getInteger(MediaFormat.KEY_WIDTH)
                        val h = format.getInteger(MediaFormat.KEY_HEIGHT)
                        val cl = runCatching { format.getInteger("crop-left") }.getOrDefault(0)
                        val cr = runCatching { format.getInteger("crop-right") }.getOrDefault(0)
                        val ct = runCatching { format.getInteger("crop-top") }.getOrDefault(0)
                        val cb = runCatching { format.getInteger("crop-bottom") }.getOrDefault(0)
                        onDecodedFormat?.invoke(w, h, cl, cr, ct, cb)
                    }
                    // color-range: full (COLOR_RANGE_FULL) or limited/video
                    // swing. The CfL renderer needs it to pick the right
                    // YUV→RGB matrix. KEY_COLOR_RANGE is documented as
                    // OPTIONAL and AOSP's ColorUtils only writes it when the
                    // codec reported a non-zero value, so on the decode path it
                    // can be absent — and the Mac's default capture is limited
                    // range, not full.
                    val range = resolveColorRange(runCatching { format.getInteger(MediaFormat.KEY_COLOR_RANGE) }.getOrNull())
                    diagLog("color-range=$range (${if (range == MediaFormat.COLOR_RANGE_LIMITED) "limited" else "full"})")
                    onColorRange?.invoke(range)
                }
            }
            codec.setCallback(callback, decoderHandler)

            val maxInputSize = maxInputSizeBytes(currentWidth, currentHeight)
            // Surface output whenever CfL buffer mode is off: frames go straight
            // from the hardware decoder to the display surface with zero CPU YUV
            // copies on the default path. Buffer mode (CfL only) configures with
            // no surface so decoded Images stay plane-accessible.
            val targetSurface: Surface? = if (usesSurfaceOutput(bufferOutput)) surface else null

            var configured = false

            // Attempt 1: Full low-latency config with KEY_FRAME_RATE beside
            // KEY_OPERATING_RATE so vendor hardware decoders that clock DVFS off
            // the frame-rate hint stay responsive at the session rate without
            // over-clocking.
            try {
                val format = videoFormat(maxInputSize)
                lowLatencyFormatKeys(decoderTargetRate.toInt()).forEach { (key, value) ->
                    format.setInteger(key, value)
                }
                codec.configure(format, targetSurface, null, 0)
                configured = true
                diagLog(
                    "Configured with full low-latency @ ${decoderTargetRate.toInt()}fps" +
                        if (bufferOutput) " (buffer output)" else "",
                )
            } catch (e: Exception) {
                diagLog("Full low-latency config failed: ${e.message}")
                codec.reset()
                codec.setCallback(callback, decoderHandler)
            }

            // Attempt 1b: Strict vendor decoders may reject KEY_FRAME_RATE as an
            // encoder hint while still supporting low-latency + operating-rate.
            // Retry low-latency without KEY_FRAME_RATE before dropping low-latency.
            if (!configured) {
                try {
                    val format = videoFormat(maxInputSize)
                    lowLatencyWithoutFrameRateFormatKeys(decoderTargetRate.toInt()).forEach { (key, value) ->
                        format.setInteger(key, value)
                    }
                    codec.configure(format, targetSurface, null, 0)
                    configured = true
                    diagLog(
                        "Configured with low-latency (no frame-rate hint) @ ${decoderTargetRate.toInt()}fps" +
                            if (bufferOutput) " (buffer output)" else "",
                    )
                } catch (e: Exception) {
                    diagLog("Low-latency config without frame-rate failed: ${e.message}")
                    codec.reset()
                    codec.setCallback(callback, decoderHandler)
                }
            }

            // Attempt 2: some decoders reject KEY_LOW_LATENCY but still accept
            // an operating-rate hint. Keep the rate provisioning before dropping it.
            if (!configured) {
                try {
                    val rateFormat = videoFormat(maxInputSize)
                    operatingRateFormatKeys(decoderTargetRate.toInt()).forEach { (key, value) ->
                        rateFormat.setInteger(key, value)
                    }
                    codec.configure(rateFormat, targetSurface, null, 0)
                    configured = true
                    diagLog("Configured without low-latency key @ ${decoderTargetRate.toInt()}fps")
                } catch (e: Exception) {
                    diagLog("Operating-rate config failed: ${e.message}")
                    codec.reset()
                    codec.setCallback(callback, decoderHandler)
                }
            }

            // Attempt 3: Without KEY_LOW_LATENCY or any rate hint
            if (!configured) {
                try {
                    val basicFormat = videoFormat(maxInputSize)
                    basicFormatKeys().forEach { (key, value) ->
                        basicFormat.setInteger(key, value)
                    }
                    codec.configure(basicFormat, targetSurface, null, 0)
                    configured = true
                    diagLog("Configured with basic format")
                } catch (e: Exception) {
                    diagLog("Basic config failed: ${e.message}")
                    codec.reset()
                    codec.setCallback(callback, decoderHandler)
                }
            }

            // Attempt 4: Minimal config (resolution + input size)
            if (!configured) {
                try {
                    codec.configure(videoFormat(maxInputSize), targetSurface, null, 0)
                    diagLog("Configured with minimal format")
            } catch (e: Exception) {
                diagLog("All configure attempts failed: ${e.message}")
                Log.e(TAG, "All configure attempts failed", e)
                codec.release()
                decoderThread?.quitSafely()
                decoderThread = null
                decoderHandler = null
                throw e
            }
        }

            if (targetSurface != null) {
                codec.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT)
            }
            needsKeyframe = true
            // isRunning first so no input-buffer callback is dropped, then
            // start(), and only publish the decoder once the codec is actually
            // executing — isReady gates frame callers on codecStarted.
            isRunning = true
            codec.start()
            synchronized(codecAccessLock) {
                if (decoderGeneration.get() == generation) {
                    codecStarted = true
                    initializingCodec = null
                    decoder = codec
                }
            }
            diagLog {
                "Decoder started: ${currentWidth}x$currentHeight, target=${decoderTargetRate.toInt()}fps " +
                    "panel=${"%.1f".format(panelRefreshRate)}Hz, " +
                    "maxInputSize=$maxInputSize, wireless=$wireless, " +
                    "surface=$surface, valid=${surface.isValid}"
            }
        } catch (failure: Throwable) {
            val nextGeneration = decoderGeneration.incrementAndGet()
            val codec: MediaCodec?
            synchronized(codecAccessLock) {
                isRunning = false
                codecStarted = false
                codec = decoder ?: initializingCodec
                decoder = null
                initializingCodec = null
            }
            availableInputBuffers.reset(nextGeneration)
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            thread.quitSafely()
            if (decoderThread === thread) {
                decoderThread = null
                decoderHandler = null
            }
            throw failure
        }
    }

    /**
     * MediaFormat for this decoder. KEY_MAX_INPUT_SIZE is the key a decoder
     * sizes getInputBuffer() from; without it the input buffers are sized for
     * an AVERAGE frame, and a full IDR (the host allows frames up to 5 MB at
     * 60 Mbps) throws BufferOverflowException, which triggers a keyframe
     * request that overflows again — a live-lock. It must therefore be on
     * every variant, including the reduced ones.
     */
    private fun videoFormat(maxInputSize: Int): MediaFormat =
        MediaFormat
            .createVideoFormat(mime, currentWidth, currentHeight)
            .also { it.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxInputSize) }

    /**
     * Find the best decoder for [mime] at the given resolution and target rate;
     * see [CodecCapabilities.bestDecoderName] for the ranking. Returns a codec
     * name for MediaCodec.createByCodecName(), or null for the default.
     */
    private fun findBestDecoder(
        width: Int,
        height: Int,
    ): String? {
        val chosen =
            runCatching {
                CodecCapabilities.bestDecoderName(mime, width, height, decoderTargetRate)
            }.getOrElse { error ->
                diagLog("Decoder search failed: ${error.message}")
                null
            }
        diagLog(
            if (chosen != null) {
                "Selected decoder: $chosen for ${width}x$height @${decoderTargetRate.toInt()}fps"
            } else {
                "No decoder advertises ${width}x$height — will use default"
            },
        )
        return chosen
    }

    /** Copies borrowed compressed bytes into MediaCodec before returning. */
    fun decode(
        frameData: ByteArray,
        frameSize: Int = frameData.size,
        frameTimestamp: Long = System.nanoTime(),
        isKeyframe: Boolean = false,
    ) {
        if (!isRunning) {
            diagLog("decode called but isRunning=false")
            return
        }

        inputFrameCount++
        if (inputFrameCount == 1L) {
            diagLog {
                val header =
                    frameData
                        .take(minOf(16, frameSize))
                        .joinToString(" ") { String.format("%02x", it) }
                "First frame: size=$frameSize, header=[$header], " +
                    "keyframe=$isKeyframe, surface=$surface, valid=${surface.isValid}"
            }
        }
        if (BuildConfig.DEBUG && inputFrameCount % 60L == 0L) {
            val nowNs = System.nanoTime()
            val dropped = droppedFrames.get()
            if (DiagLog.shouldLogPeriodic(nowNs, lastDecodeStatsLogNs, force = dropped > 0L)) {
                lastDecodeStatsLogNs = nowNs
                diagLog {
                    "Decode stats: input=$inputFrameCount, output=$outputFrameCount, " +
                        "dropped=$dropped, availBufs=${availableInputBuffers.size}"
                }
            }
        }
        val generation = decoderGeneration.get()
        val codec =
            decoder ?: run {
                diagLog("decoder is null in decode()")
                return
            }
        if (!isRunning || generation != decoderGeneration.get()) return

        if (needsKeyframe && !isKeyframe) {
            dropFrame(
                isKeyframe,
                "waiting for keyframe",
                waitForKeyframe = true,
                // Avoid asking the host for a large refresh while the wired
                // decoder still has no input slot to accept it.
                requestRefresh = wireless || availableInputBuffers.hasAvailable(generation),
            )
            // Waiting for an IDR looks like silence but is a normal state: the
            // host may take a few hundred ms to answer a forced keyframe, and
            // the host may also legitimately send nothing at all. Only a
            // decoder that was actually fed and has now stopped answering is a
            // wedge, so the watchdog runs here too — it is inert until real
            // feed pressure has accumulated, which is what stops a decoder that
            // is merely waiting for its next keyframe from being torn down.
            val attemptMs = watchdogNowMs()
            feedPressure.onFeedAttempt(attemptMs)
            evaluateNoOutputWatchdog(attemptMs, generation)
            return
        }

        // Wait only when the callback queue is empty. USB can briefly exhaust
        // its input slots after a large keyframe; Wi-Fi keeps its latency bound.
        val inputWaitMs = if (wireless) WIRELESS_INPUT_BUFFER_WAIT_MS else WIRED_INPUT_BUFFER_WAIT_MS
        val index = pollInputBuffer(generation, inputWaitMs)
        val stillCurrent = isRunning && generation == decoderGeneration.get() && decoder === codec
        if (!stillCurrent) return
        if (Thread.currentThread().isInterrupted) {
            DecoderRecoveryPolicy.polledInputAction(
                stillCurrent = true,
                interrupted = true,
                returnSlot = {
                    if (index != GenerationInputBufferQueue.NO_BUFFER) {
                        returnInputSlot(codec, index, frameTimestamp)
                    }
                },
            )
            return
        }
        if (index == GenerationInputBufferQueue.NO_BUFFER) {
            // This is genuine decoder pressure, not the callback race above.
            // Do not feed later P-frames against a missing reference: that is
            // the visible cursor tear/glitch. Pause until the requested IDR.
            val dropped = droppedFrames.incrementAndGet()
            inputBufferWaitTimeouts.incrementAndGet()
            needsKeyframe = true
            if (dropped <= 3L || dropped % 60L == 0L) {
                diagLog {
                    "Dropping frame (no input buffer after ${inputWaitMs}ms, " +
                        "dropped=$dropped, timeouts=${inputBufferWaitTimeouts.get()})"
                }
            }
            requestKeyframe("no input buffer", force = true)
            // A missing input buffer is the only signal a codec that has
            // already exhausted its slots can still produce: every queue
            // attempt from here on fails the same way, so the watchdog has to be
            // evaluated here as well. With no prior feed pressure this is inert,
            // which is what keeps an idle or still-warming decoder healthy.
            val timeoutMs = watchdogNowMs()
            feedPressure.onFeedAttempt(timeoutMs)
            feedPressure.onInputWaitTimeout()
            evaluateNoOutputWatchdog(timeoutMs, generation)
            return
        }

        queueFrame(codec, generation, index, frameData, frameSize, frameTimestamp, isKeyframe)
    }

    /**
     * Wait for an input buffer from this decoder generation only. Fast path
     * avoids clock reads and blocking when an input slot is already queued;
     * resets wake waiting callers immediately on release or rebuild.
     */
    private fun pollInputBuffer(
        generation: Long,
        waitMs: Long,
    ): Int {
        if (!isRunning || decoderGeneration.get() != generation) {
            return GenerationInputBufferQueue.NO_BUFFER
        }
        val immediate = availableInputBuffers.pollNow(generation)
        if (immediate != GenerationInputBufferQueue.NO_BUFFER) {
            return immediate
        }
        if (waitMs <= 0L) return GenerationInputBufferQueue.NO_BUFFER

        val waitStartedNs = System.nanoTime()
        return try {
            availableInputBuffers.pollAwait(generation, waitMs * 1_000_000L)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            GenerationInputBufferQueue.NO_BUFFER
        } finally {
            val waitedNs = System.nanoTime() - waitStartedNs
            inputBufferWaitCount.incrementAndGet()
            inputBufferWaitSumNs.addAndGet(waitedNs)
            inputBufferWaitMaxNs.accumulateAndGet(waitedNs) { current, candidate ->
                if (candidate > current) candidate else current
            }
        }
    }

    private fun queueFrame(
        codec: MediaCodec,
        generation: Long,
        index: Int,
        frameData: ByteArray,
        frameSize: Int,
        frameTimestamp: Long,
        isKeyframe: Boolean,
    ) {
        var triggerStall = false
        var oversizeCapacity = -1
        var nullInputBuffer = false
        var failedException: Exception? = null
        var fedAtMs = 0L

        synchronized(codecAccessLock) {
            if (!isRunning || decoderGeneration.get() != generation || decoder !== codec) return
            try {
                val inputBuffer = codec.getInputBuffer(index)
                if (inputBuffer == null) {
                    diagLog("Input buffer $index came back null")
                    returnInputSlot(codec, index, frameTimestamp)
                    nullInputBuffer = true
                    return@synchronized
                }
                val capacity = inputBuffer.capacity()
                // One monotonic read serves feed tracking and watchdog evaluation.
                fedAtMs = watchdogNowMs()
                feedPressure.onFeedAttempt(fedAtMs)
                if (DecoderRecoveryPolicy.inputFrameAction(frameSize, capacity) ==
                    DecoderRecoveryPolicy.InputFrameAction.REJECT
                ) {
                    diagLog {
                        "Frame exceeds the codec input buffer: frame=$frameSize " +
                            "capacity=$capacity ${currentWidth}x$currentHeight"
                    }
                    returnInputSlot(codec, index, frameTimestamp)
                    oversizeCapacity = capacity
                    return@synchronized
                }
                inputBuffer.clear()
                inputBuffer.put(frameData, 0, frameSize)
                val ptsUs = frameTimestamp / 1000L
                val flags = if (isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                codec.queueInputBuffer(index, 0, frameSize, ptsUs, flags)
                latestQueuedPtsUs.set(ptsUs)
                queuedInputCount++
                if (queuedInputCount == STALL_DETECT_INPUT_FRAMES && outputFrameCount == 0L && !stallReported) {
                    stallReported = true
                    triggerStall = true
                }
                if (isKeyframe) {
                    needsKeyframe = false
                }
                feedPressure.onFrameFed(fedAtMs)
            } catch (e: Exception) {
                failedException = e
            }
        }

        if (nullInputBuffer) {
            needsKeyframe = true
            requestKeyframe("input buffer unavailable", force = true)
            return
        }
        if (oversizeCapacity >= 0) {
            needsKeyframe = true
            requestKeyframe("frame exceeds input buffer", force = true)
            signalFailure(
                DecoderRecoveryPolicy.rejectOversizeInput(
                    frameSize = frameSize,
                    capacity = oversizeCapacity,
                    width = currentWidth,
                    height = currentHeight,
                    returnSlot = {},
                ),
                generation,
            )
            return
        }
        val err = failedException
        if (err != null) {
            // A concurrent release() or updateResolution() retires this generation;
            // do not let its expected IllegalStateException kill the replacement.
            if (!isRunning || decoderGeneration.get() != generation || decoder !== codec) return
            needsKeyframe = true
            requestKeyframe("queue input failed")
            Log.e(TAG, "decode direct feed error", err)
            if (err is IllegalStateException) {
                signalFailure(DecoderRecoveryPolicy.codecErrorReason(err.message), generation)
            }
            return
        }

        if (triggerStall) {
            diagLog("Decoder stalled: $queuedInputCount frames queued, none out")
            onDecoderStalled?.invoke()
        }
        evaluateNoOutputWatchdog(fedAtMs, generation)
    }

    /**
     * Hand a client-owned input index back to the codec without giving it any
     * data.
     *
     * The framework only ever returns an index to its input pool from
     * queueInputBuffer(), so a rejected frame still has to be submitted as an
     * empty access unit. An empty (offset 0, size 0) submission passes the
     * framework's own capacity guard and carries no codec-config or
     * end-of-stream flag, so it cannot start or end a stream. This runs on the
     * caller's thread, never holds the codec's buffer lock, and never touches
     * the input-buffer hand-off queue.
     */
    private fun returnInputSlot(
        codec: MediaCodec,
        index: Int,
        frameTimestampNs: Long,
    ) {
        try {
            codec.queueInputBuffer(index, 0, 0, frameTimestampNs / 1000, 0)
        } catch (e: Exception) {
            // The codec is already refusing work. The failure report that
            // follows tears the instance down, which reclaims the slot with it.
            Log.w(TAG, "could not return rejected input slot $index: ${e.message}")
        }
    }

    /**
     * Invalidate readiness and report an unrecoverable decoder condition
     * exactly once for this generation.
     *
     * Readiness is cleared *before* the callback so a frame already in flight
     * on another thread cannot be handed to a codec that is already dead, and
     * the generation is bumped so callbacks already queued for this codec are
     * ignored from here on.
     *
     * The codec is deliberately not released here. This can run on the codec's
     * own callback handler (onError), and both stop() and release() block
     * waiting for a reply from the codec's looper; the owner tears it down from
     * its own thread in response to the callback instead.
     *
     * The one-shot and the hold-until-bound behaviour both live in
     * [failureSink], so a failure raised before the owner attached
     * [onDecoderFailure] is delivered as soon as it attaches rather than being
     * consumed with nowhere to go.
     */
    private fun signalFailure(
        reason: String,
        expectedGeneration: Long,
    ) {
        val nextGeneration = expectedGeneration + 1L
        val advanced =
            synchronized(codecAccessLock) {
                if (!decoderGeneration.compareAndSet(expectedGeneration, nextGeneration)) {
                    false
                } else {
                    codecStarted = false
                    isRunning = false
                    true
                }
            }
        if (!advanced) return
        availableInputBuffers.reset(nextGeneration)
        if (decoderGeneration.get() != nextGeneration || failureSink.hasReported) return
        diagLog("Decoder failure: $reason")
        runCatching { failureSink.report(reason) }
            .onFailure { Log.e(TAG, "decoder failure callback failed", it) }
    }

    /**
     * Report a wedged decoder when the evidence is unambiguous: the codec was
     * fed real frames, produced nothing since, and enough time has passed that
     * this is no longer cold-start backpressure.
     *
     * Evaluated from the successful-feed path and the input-wait timeout path
     * alike, because a codec that has spent its input slots never reaches the
     * success path again.
     */
    private fun evaluateNoOutputWatchdog(
        nowMs: Long = watchdogNowMs(),
        generation: Long = decoderGeneration.get(),
    ) {
        if (failureSink.hasReported || decoderGeneration.get() != generation) return
        val fed = feedPressure.fedSinceOutput.get()
        val attempts = feedPressure.attemptsSinceOutput.get()
        val timeouts = feedPressure.inputWaitTimeouts.get()
        val lastOutput = feedPressure.lastOutputAtMs.get()
        val firstDemand = feedPressure.firstFedAtMs.get()
        if (firstDemand <= 0L) return
        val msSinceOutput = DecoderRecoveryPolicy.outputSilenceMs(nowMs, lastOutput, firstDemand)
        if (DecoderRecoveryPolicy.shouldReportNoOutput(
                inputFramesSinceOutput = fed,
                feedAttemptsSinceOutput = attempts,
                inputWaitTimeoutsSinceOutput = timeouts,
                msSinceLastOutput = msSinceOutput,
                alreadyReported = false,
            )
        ) {
            diagLog {
                "No output: fed=$fed attempts=$attempts timeouts=$timeouts " +
                    "idle=${msSinceOutput}ms"
            }
            if (feedPressure.lastOutputAtMs.get() == lastOutput) {
                signalFailure(DecoderRecoveryPolicy.noOutputReason(fed, msSinceOutput), generation)
            }
        }
    }

    private fun dropFrame(
        isKeyframe: Boolean,
        reason: String,
        waitForKeyframe: Boolean,
        requestRefresh: Boolean = waitForKeyframe,
    ) {
        val dropped = droppedFrames.incrementAndGet()
        if (dropped <= 3L || dropped % 60L == 0L) {
            diagLog { "Dropping frame ($reason, keyframe=$isKeyframe, dropped=$dropped)" }
        }
        if (waitForKeyframe) {
            needsKeyframe = true
        }
        if (requestRefresh) {
            requestKeyframe(reason)
        }
    }

    private fun requestKeyframe(
        reason: String,
        force: Boolean = false,
    ) {
        val now = System.nanoTime()
        val interval =
            when {
                force -> FORCE_KEYFRAME_REQUEST_INTERVAL_NS
                wireless -> KEYFRAME_REQUEST_INTERVAL_NS
                else -> WIRED_KEYFRAME_REQUEST_INTERVAL_NS
            }
        if (now - lastKeyframeRequestNs < interval) {
            return
        }
        lastKeyframeRequestNs = now
        diagLog("Requesting keyframe: reason=$reason, force=$force")
        onKeyframeRequired?.invoke(force, reason)
    }

    private fun handleOutputBuffer(
        codec: MediaCodec,
        index: Int,
        info: MediaCodec.BufferInfo,
        generation: Long,
    ) {
        if (generation != decoderGeneration.get() || !isRunning || decoder !== codec) {
            runCatching { codec.releaseOutputBuffer(index, false) }
            return
        }
        try {
            outputFrameCount++
            val isFirstOutput = outputFrameCount == 1L
            if (isFirstOutput) {
                diagLog("First output frame! size=${info.size}, flags=${info.flags}")
            }

            // Decoder PTS is the Android receive timestamp encoded when the
            // frame entered MediaCodec. Releasing an old output without
            // rendering it keeps the codec reference chain intact while
            // preventing Wi-Fi jitter from becoming visible input lag.
            val nowNs = System.nanoTime()
            val latencyNs = nowNs - info.presentationTimeUs * 1000L
            val hasValidLatency = latencyNs >= 0L && latencyNs <= MAX_REASONABLE_LATENCY_NS
            val newerFrameQueued = latestQueuedPtsUs.get() > info.presentationTimeUs
            val shouldRender =
                WirelessFreshnessPolicy.shouldRenderOutput(
                    decodedLatencyNs = latencyNs,
                    hasValidLatency = hasValidLatency,
                    isFirstOutput = isFirstOutput,
                    wireless = wireless,
                    maxRenderLatencyNs = MAX_RENDER_LATENCY_NS,
                    newerFrameQueued = newerFrameQueued,
                )

            // Decoder latency: time from queueInputBuffer (where we encoded
            // System.nanoTime()/1000 as PTS) to now. Captures how long the
            // frame spent inside the codec's input/reorder/output queues.
            if (hasValidLatency) {
                latencySumNs += latencyNs
                latencySamples++
                if (latencyNs > latencyMaxNs) latencyMaxNs = latencyNs
            }
            logOutputStatsIfDue()

            if (!shouldRender) {
                droppedFrames.incrementAndGet()
                staleOutputDrops++
                if (staleOutputDrops <= 3L || staleOutputDrops % 60L == 0L) {
                    diagLog {
                        "Dropping stale output frame: latency=${"%.1f".format(latencyNs / 1_000_000.0)}ms, " +
                            "wireless=$wireless, staleDrops=$staleOutputDrops"
                    }
                }
                codec.releaseOutputBuffer(index, false)
                val outputNowMs = watchdogNowMs()
                feedPressure.onOutputDecoded(outputNowMs)
                updateStats(outputNowMs)
                return
            }

            // ByteBuffer mode (CfL): hand the plane-accessible Image to the
            // renderer; it releases the buffer from its render thread via
            // the consumed callback.
            if (bufferOutput) {
                val sink = onDecodedImage
                val img =
                    try {
                        if (info.size > 0) codec.getOutputImage(index) else null
                    } catch (e: Exception) {
                        diagLog("getOutputImage failed: ${e.message}")
                        null
                    }
                if (sink != null && img != null) {
                    val outputNowMs = watchdogNowMs()
                    feedPressure.onOutputDecoded(outputNowMs)
                    updateStats(outputNowMs)
                    sink(img) {
                        try {
                            codec.releaseOutputBuffer(index, false)
                        } catch (_: Exception) {
                        }
                        onFrameRendered?.invoke()
                    }
                    return
                }
                if (img != null) runCatching { img.close() }
                if (img == null && !imageUnavailableSignalled) {
                    imageUnavailableSignalled = true
                    diagLog("getOutputImage unavailable — buffer-output CfL cannot run")
                    onImageOutputUnavailable?.invoke()
                }
                codec.releaseOutputBuffer(index, false)
                updateStats()
                return
            }

            codec.releaseOutputBuffer(index, true)
            val outputNowMs = watchdogNowMs()
            feedPressure.onOutputDecoded(outputNowMs)
            onFrameRendered?.invoke()
            updateStats(outputNowMs)
        } catch (e: Exception) {
            Log.e(TAG, "releaseOutputBuffer failed", e)
            try {
                codec.releaseOutputBuffer(index, false)
            } catch (_: Exception) {
            }
            // An abandoned surface or faulted codec throws IllegalStateException
            // on render. Report it so recovery rebuilds instead of staying black.
            if (e is IllegalStateException && generation == decoderGeneration.get() && isRunning && decoder === codec) {
                signalFailure(DecoderRecoveryPolicy.codecErrorReason(e.message), generation)
            }
        }
    }

    private fun logOutputStatsIfDue() {
        if (outputFrameCount % 60L != 0L) return
        if (!BuildConfig.DEBUG) {
            inputBufferWaitCount.set(0L)
            inputBufferWaitSumNs.set(0L)
            inputBufferWaitMaxNs.set(0L)
            inputBufferWaitTimeouts.set(0L)
            latencySumNs = 0
            latencySamples = 0
            latencyMaxNs = 0
            return
        }
        val dropped = droppedFrames.get()
        val waitTimeoutsNow = inputBufferWaitTimeouts.get()
        val nowNs = System.nanoTime()
        val force = dropped > 0L || staleOutputDrops > 0L || waitTimeoutsNow > 0L
        if (!DiagLog.shouldLogPeriodic(nowNs, lastOutputStatsLogNs, force = force)) return
        lastOutputStatsLogNs = nowNs
        val waitCount = inputBufferWaitCount.getAndSet(0L)
        val waitSumNs = inputBufferWaitSumNs.getAndSet(0L)
        val waitMaxNs = inputBufferWaitMaxNs.getAndSet(0L)
        val waitTimeouts = inputBufferWaitTimeouts.getAndSet(0L)
        diagLog {
            val avgMs = if (latencySamples > 0) latencySumNs / latencySamples / 1_000_000.0 else 0.0
            val maxMs = latencyMaxNs / 1_000_000.0
            val inputWaitAvgMs =
                if (waitCount > 0) {
                    waitSumNs / waitCount / 1_000_000.0
                } else {
                    0.0
                }
            val inputWaitMaxMs = waitMaxNs / 1_000_000.0
            "Output #$outputFrameCount: decoder latency avg=${"%.1f".format(avgMs)}ms " +
                "max=${"%.1f".format(maxMs)}ms over $latencySamples samples, " +
                "input bufs avail=${availableInputBuffers.size}, dropped=$dropped, " +
                "inputWait avg=${"%.2f".format(inputWaitAvgMs)}ms " +
                "max=${"%.2f".format(inputWaitMaxMs)}ms timeouts=$waitTimeouts"
        }
        latencySumNs = 0
        latencySamples = 0
        latencyMaxNs = 0
    }

    private fun updateStats(nowMs: Long = watchdogNowMs()) {
        val elapsed = nowMs - lastStatsTime
        if (elapsed >= 1000) {
            droppedFrames.set(0L)
            staleOutputDrops = 0L
            lastStatsTime = nowMs
        }
    }

    @Synchronized
    fun release() {
        releaseCodec(detachFailureCallback = true)
    }

    /**
     * @param detachFailureCallback full teardown drops the owner callback so a
     * late signal cannot reach a pipeline that has already been replaced.
     * An in-place resolution rebuild must pass false: the same instance keeps
     * the callback [MainActivity] bound at publish time, and [setupDecoder]
     * only re-arms the one-shot latch.
     */
    @Synchronized
    private fun releaseCodec(detachFailureCallback: Boolean) {
        val nextGeneration = decoderGeneration.incrementAndGet()
        val activeCodec: MediaCodec?
        val pendingCodec: MediaCodec?
        synchronized(codecAccessLock) {
            isRunning = false
            codecStarted = false
            activeCodec = decoder
            pendingCodec = initializingCodec
            decoder = null
            initializingCodec = null
        }
        availableInputBuffers.reset(nextGeneration)
        // Stop/release outside codecAccessLock: once decoder is null no new
        // queueFrame can use the codec, and holding the lock across stop()
        // would block the socket thread while MediaCodec waits on callbacks.
        runCatching { activeCodec?.stop() }
        runCatching { activeCodec?.release() }
        if (pendingCodec !== activeCodec) {
            runCatching { pendingCodec?.stop() }
            runCatching { pendingCodec?.release() }
        }
        decoderThread?.quitSafely()
        decoderThread = null
        decoderHandler = null
        if (detachFailureCallback) {
            failureSink.detach()
        }
    }

    companion object {
        private const val TAG = "VideoDecoder"
        private const val STALL_DETECT_INPUT_FRAMES = 120L
        private const val KEYFRAME_REQUEST_INTERVAL_NS = 1_000_000_000L
        private const val WIRED_KEYFRAME_REQUEST_INTERVAL_NS = 500_000_000L
        private const val FORCE_KEYFRAME_REQUEST_INTERVAL_NS = 200_000_000L
        private const val WIRELESS_INPUT_BUFFER_WAIT_MS = 25L
        private const val WIRED_INPUT_BUFFER_WAIT_MS = 120L
        private const val MAX_RENDER_LATENCY_NS = 100_000_000L
        private const val MAX_REASONABLE_LATENCY_NS = 2_000_000_000L
        private const val MIN_MAX_INPUT_SIZE = 256 * 1024
        private const val MAX_MAX_INPUT_SIZE = 5 * 1024 * 1024

        /**
         * KEY_MAX_INPUT_SIZE for [width] × [height]: one uncompressed 4:2:0
         * frame is the practical ceiling for a single compressed frame, and the
         * host never sends more than 5 MB. Input buffers are allocated from
         * this, so it is deliberately not larger than the host's own frame cap.
         */
        internal fun maxInputSizeBytes(
            width: Int,
            height: Int,
        ): Int {
            if (width <= 0 || height <= 0) return MIN_MAX_INPUT_SIZE
            val rawFrameBytes = width.toLong() * height.toLong() * 3L / 2L
            return rawFrameBytes.coerceIn(MIN_MAX_INPUT_SIZE.toLong(), MAX_MAX_INPUT_SIZE.toLong()).toInt()
        }

        /**
         * MediaFormat.KEY_COLOR_RANGE is OPTIONAL: AOSP's ColorUtils only adds
         * "color-range" to a format when the codec supplied a non-zero value,
         * so a decode-side read can legitimately fail. Absent means the Mac's
         * default capture, which is limited (studio) range.
         */
        internal fun resolveColorRange(raw: Int?): Int =
            if (raw == MediaFormat.COLOR_RANGE_FULL) MediaFormat.COLOR_RANGE_FULL else MediaFormat.COLOR_RANGE_LIMITED

        /**
         * Attempt-1 configure keys: full low-latency set plus both rate
         * hints. `KEY_FRAME_RATE` is the DVFS hint some vendor decoders
         * clock against; it is present ONLY here so the fallback ladder
         * stays clean when a codec rejects it.
         */
        internal fun lowLatencyFormatKeys(targetRate: Int): Map<String, Int> =
            linkedMapOf(
                CODEC_KEY_LOW_LATENCY to 1,
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_FRAME_RATE to targetRate,
                MediaFormat.KEY_OPERATING_RATE to targetRate,
                CODEC_KEY_MAX_B_FRAMES to 0,
            )

        /**
         * Attempt-1b keys: full low-latency set without `KEY_FRAME_RATE` so a
         * vendor decoder that rejects `KEY_FRAME_RATE` does not lose low-latency.
         */
        internal fun lowLatencyWithoutFrameRateFormatKeys(targetRate: Int): Map<String, Int> =
            linkedMapOf(
                CODEC_KEY_LOW_LATENCY to 1,
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_OPERATING_RATE to targetRate,
                CODEC_KEY_MAX_B_FRAMES to 0,
            )

        /** Attempt-2 keys: operating-rate provisioning, no low-latency or frame-rate hint. */
        internal fun operatingRateFormatKeys(targetRate: Int): Map<String, Int> =
            linkedMapOf(
                MediaFormat.KEY_PRIORITY to 0,
                MediaFormat.KEY_OPERATING_RATE to targetRate,
                CODEC_KEY_MAX_B_FRAMES to 0,
            )

        /** Attempt-3 keys: no rate hints at all. */
        internal fun basicFormatKeys(): Map<String, Int> =
            linkedMapOf(
                MediaFormat.KEY_PRIORITY to 0,
                CODEC_KEY_MAX_B_FRAMES to 0,
            )

        /** Surface output is the default whenever CfL buffer mode is off. */
        internal fun usesSurfaceOutput(bufferOutput: Boolean): Boolean = !bufferOutput
    }
}

/**
 * Primitive ring-buffer queue of MediaCodec input buffer indices scoped to one
 * decoder generation. Avoids per-frame wrapper/node allocations on the hot path
 * and wakes any blocked [pollAwait] immediately when [reset] advances the
 * generation (release, resolution rebuild, or codec failure).
 */
internal class GenerationInputBufferQueue(
    initialCapacity: Int = 16,
) {
    private val lock = ReentrantLock()
    private val notEmpty = lock.newCondition()
    private var buffer = IntArray(initialCapacity.coerceAtLeast(4))
    private var head = 0
    private var count = 0
    private var activeGeneration = 0L

    val size: Int
        get() {
            lock.lock()
            return try {
                count
            } finally {
                lock.unlock()
            }
        }

    fun reset(newGeneration: Long) {
        lock.lock()
        try {
            // Generations are strictly monotonic: ignore a stale or duplicate
            // reset so an out-of-order teardown/failure cannot roll the queue
            // back behind a rebuilt decoder generation.
            if (newGeneration <= activeGeneration) return
            activeGeneration = newGeneration
            head = 0
            count = 0
            notEmpty.signalAll()
        } finally {
            lock.unlock()
        }
    }

    fun offer(
        generation: Long,
        index: Int,
    ): Boolean {
        lock.lock()
        try {
            if (generation != activeGeneration) return false
            if (count == buffer.size) {
                grow()
            }
            val tail = (head + count) % buffer.size
            buffer[tail] = index
            count++
            notEmpty.signal()
            return true
        } finally {
            lock.unlock()
        }
    }

    fun hasAvailable(generation: Long): Boolean {
        lock.lock()
        return try {
            activeGeneration == generation && count > 0
        } finally {
            lock.unlock()
        }
    }

    fun sizeForGeneration(generation: Long): Int {
        lock.lock()
        return try {
            if (activeGeneration == generation) count else 0
        } finally {
            lock.unlock()
        }
    }

    /** Non-blocking fast path; returns [NO_BUFFER] if empty or stale generation. */
    fun pollNow(generation: Long): Int {
        lock.lock()
        return try {
            if (activeGeneration != generation || count == 0) {
                NO_BUFFER
            } else {
                removeHeadLocked()
            }
        } finally {
            lock.unlock()
        }
    }

    /**
     * Blocks up to [timeoutNs] for a slot in [generation], returning
     * [NO_BUFFER] on timeout or generation change.
     */
    @Throws(InterruptedException::class)
    fun pollAwait(
        generation: Long,
        timeoutNs: Long,
    ): Int {
        lock.lock()
        try {
            var remainingNs = timeoutNs
            while (activeGeneration == generation && count == 0) {
                if (remainingNs <= 0L) return NO_BUFFER
                remainingNs = notEmpty.awaitNanos(remainingNs)
            }
            if (activeGeneration != generation || count == 0) return NO_BUFFER
            return removeHeadLocked()
        } finally {
            lock.unlock()
        }
    }

    private fun removeHeadLocked(): Int {
        val index = buffer[head]
        head++
        if (head == buffer.size) head = 0
        count--
        return index
    }

    private fun grow() {
        val oldCap = buffer.size
        val next = IntArray(oldCap * 2)
        val firstPart = oldCap - head
        System.arraycopy(buffer, head, next, 0, firstPart)
        if (head > 0) {
            System.arraycopy(buffer, 0, next, firstPart, head)
        }
        buffer = next
        head = 0
    }

    companion object {
        const val NO_BUFFER = -1
    }
}
