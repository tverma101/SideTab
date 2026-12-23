package com.sidescreen.app

import android.content.Context
import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES30
import android.opengl.GLES31
import android.os.Process
import android.view.Surface
import java.io.BufferedReader
import java.io.InputStreamReader
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.Locale

/**
 * GPU post-processing bridge between MediaCodec and the display surface.
 *
 * Two-pass OpenGL ES 3 pipeline (Kotlin port of Moonlight's GlesPassthroughBridge, PR #1567,
 * adapted for SideScreen's MediaCodec -> Surface architecture):
 *
 *   Pass 1: samplerExternalOES (hardware decoder output) -> standard 2D texture via FBO.
 *   Pass 2: post shader (SGSR1 / CAS / plain bridge copy) -> display surface.
 *
 * Rules honored (per campaign brief):
 *   - No CPU pixel readback, no Bitmap, no per-pixel JVM loops, no extra codec.
 *   - Frames stay on the GPU; textures/FBOs preallocated; shaders compiled once.
 *   - Dedicated render thread + own EGL context; swap interval 0 (no added vsync wait).
 *   - Drain-to-latest: if the decoder outpaces the GPU, intermediate frames are consumed
 *     and dropped; only the freshest complete frame is rendered.
 *   - CPU + GPU (EXT_disjoint_timer_query, when available) postprocess timing.
 */
class SgsrRenderer(private val context: Context) : SurfaceTexture.OnFrameAvailableListener {

    enum class Mode {
        BRIDGE_ONLY, // OES->2D bridge only (isolates bridge cost from shader cost)
        SGSR1,       // Snapdragon Game Super Resolution 1, edge-direction variant
        CAS;         // AMD FidelityFX CAS, sharpen-only (native-resolution use)

        companion object {
            fun from(name: String?): Mode {
                val n = name?.trim()?.uppercase(Locale.ROOT)?.replace("_", "")?.replace("-", "") ?: return SGSR1
                return when {
                    n.contains("BRIDGE") -> BRIDGE_ONLY
                    n.contains("CAS") -> CAS
                    n.contains("SGSR") -> SGSR1
                    else -> SGSR1
                }
            }
        }
    }

    data class Stats(
        val mode: Mode,
        val cpuAvgMs: Double,
        val cpuP95Ms: Double,
        val gpuMs: Double,
        val backlog: Long,
        val renderedFps: Double,
    ) {
        fun summary(): String =
            String.format(
                Locale.US,
                "%s %.0ffps PP%.1fms G%.1f bk%d",
                mode.name,
                renderedFps,
                cpuAvgMs,
                gpuMs,
                backlog,
            )
    }

    /** Invoked from the render thread every STAT_WINDOW frames. */
    @Volatile var onStats: ((Stats) -> Unit)? = null

    // --- Pass 1 shaders (OES -> 2D), identical to the Moonlight donor ---
    private val BLIT_VERTEX_SHADER =
        "#version 310 es\n" +
            "uniform mat4 uSTMatrix;\n" +
            "in vec4 aPosition;\n" +
            "in vec4 aTexCoord;\n" +
            "out vec2 vTexCoord;\n" +
            "void main() {\n" +
            "  gl_Position = aPosition;\n" +
            "  vTexCoord = (uSTMatrix * aTexCoord).xy;\n" +
            "}\n"

    private val BLIT_FRAGMENT_SHADER =
        "#version 310 es\n" +
            "#extension GL_OES_EGL_image_external_essl3 : require\n" +
            "precision mediump float;\n" +
            "in vec2 vTexCoord;\n" +
            "uniform samplerExternalOES sTexture;\n" +
            "out vec4 fragColor;\n" +
            "void main() {\n" +
            "  fragColor = texture(sTexture, vTexCoord);\n" +
            "}\n"

    private val POST_VERTEX_SHADER_PREFIX =
        "#version 310 es\n"

    private val POST_VERTEX_SHADER_BODY =
        "in vec4 aPosition;\n" +
            "in vec4 aTexCoord;\n" +
            "out vec2 v_texCoord;\n" +
            "out vec2 v_imgCoord;\n" +
            "void main() {\n" +
            "  gl_Position = aPosition;\n" +
            "  v_texCoord = aTexCoord.xy;\n" +
            "  v_imgCoord = (aTexCoord.xy * vec2(SRC_W, SRC_H)) + vec2(-0.5, 0.5);\n" +
            "}\n"

    private val BRIDGE_POST_FRAGMENT_SHADER =
        "#version 310 es\n" +
            "precision mediump float;\n" +
            "in vec2 v_texCoord;\n" +
            "uniform sampler2D ps0;\n" +
            "out vec4 fragColor;\n" +
            "void main() {\n" +
            "  fragColor = texture(ps0, v_texCoord);\n" +
            "}\n"

    // AMD FidelityFX CAS, sharpen-only (noScaling) + better diagonals, per
    // https://github.com/GPUOpen-Effects/FidelityFX-CAS (MIT). Green-channel
    // coefficient fast path, as in the reference CasFilter().
    private val CAS_POST_FRAGMENT_SHADER =
        "#version 310 es\n" +
            "precision mediump float;\n" +
            "in vec2 v_texCoord;\n" +
            "uniform sampler2D ps0;\n" +
            "uniform float uSharpness;\n" +
            "out vec4 fragColor;\n" +
            "void main() {\n" +
            "  vec2 px = vec2(INV_SRC_W, INV_SRC_H);\n" +
            "  vec3 a = texture(ps0, v_texCoord + vec2(-px.x, -px.y)).rgb;\n" +
            "  vec3 b = texture(ps0, v_texCoord + vec2(0.0, -px.y)).rgb;\n" +
            "  vec3 c = texture(ps0, v_texCoord + vec2(px.x, -px.y)).rgb;\n" +
            "  vec3 d = texture(ps0, v_texCoord + vec2(-px.x, 0.0)).rgb;\n" +
            "  vec3 e = texture(ps0, v_texCoord).rgb;\n" +
            "  vec3 f = texture(ps0, v_texCoord + vec2(px.x, 0.0)).rgb;\n" +
            "  vec3 g = texture(ps0, v_texCoord + vec2(-px.x, px.y)).rgb;\n" +
            "  vec3 h = texture(ps0, v_texCoord + vec2(0.0, px.y)).rgb;\n" +
            "  vec3 i = texture(ps0, v_texCoord + vec2(px.x, px.y)).rgb;\n" +
            "  vec3 mn = min(min(min(d, e), min(f, b)), h);\n" +
            "  vec3 mn2 = min(mn, min(min(a, c), min(g, i)));\n" +
            "  mn += mn2;\n" +
            "  vec3 mx = max(max(max(d, e), max(f, b)), h);\n" +
            "  vec3 mx2 = max(mx, max(max(a, c), max(g, i)));\n" +
            "  mx += mx2;\n" +
            "  vec3 amp = clamp(min(mn, 2.0 - mx) / max(mx, vec3(1e-5)), 0.0, 1.0);\n" +
            "  amp = sqrt(amp);\n" +
            "  float peak = -1.0 / mix(8.0, 5.0, clamp(uSharpness, 0.0, 1.0));\n" +
            "  float wG = amp.g * peak;\n" +
            "  float rcpWeight = 1.0 / (1.0 + 4.0 * wG);\n" +
            "  vec3 color = clamp((b + d + f + h) * wG + e, 0.0, 1.0) * rcpWeight;\n" +
            "  fragColor = vec4(clamp(color, 0.0, 1.0), 1.0);\n" +
            "}\n"

    // EGL state
    private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglSurface: EGLSurface = EGL14.EGL_NO_SURFACE

    // Programs / GL objects
    private var blitProgram = 0
    private var postProgram = 0
    private var postVertexShader = 0
    private var postVertexWidth = 0
    private var postVertexHeight = 0
    private var oesTextureId = 0
    private var fboTextureId = 0
    private var fboId = 0

    private var surfaceTexture: SurfaceTexture? = null
    private var decoderSurface: Surface? = null
    private val transformMatrix = FloatArray(16)

    private var streamWidth = 0
    private var streamHeight = 0
    private var displayWidth = 0
    private var displayHeight = 0

    // Handles
    private var blitUstMatrix = -1
    private var blitAPos = -1
    private var blitATex = -1
    private var blitSTex = -1
    private var postAPos = -1
    private var postATex = -1
    private var postSTex = -1
    private var postSharpness = -1

    private val vertexBuffer: FloatBuffer
    private val sgsr1ShaderSource: String? by lazy { loadAsset(SGSR1_SHADER_ASSET) }

    // Threading
    @Volatile private var running = false
    private val frameLock = Object()
    @Volatile private var frameAvailable = false
    @Volatile private var forceRender = false
    private var hasDecodedFrame = false
    @Volatile private var renderThread: Thread? = null

    // Post program params (applied on the render thread via dirty flags)
    private val postParams = SgsrPostParams()
    @Volatile private var resizeDirty = false
    private var pendingStreamW = 0
    private var pendingStreamH = 0

    // Timing
    private var gpuTimerSupported = false
    private var gpuQuery = 0
    private var gpuQueryPending = false
    private val gpuQueryScratch = IntArray(1)
    private var lastGpuMs = Double.NaN
    private val cpuWindow = FrameTimeWindow()
    private var statFrameCount = 0
    private var statBacklogSum = 0L
    private var statWindowStart = System.nanoTime()

    private val vertices =
        floatArrayOf(
            -1.0f, -1.0f, 0.0f, 0.0f, // bottom-left
            1.0f, -1.0f, 1.0f, 0.0f, // bottom-right
            -1.0f, 1.0f, 0.0f, 1.0f, // top-left
            1.0f, 1.0f, 1.0f, 1.0f, // top-right
        )

    init {
        vertexBuffer =
            ByteBuffer
                .allocateDirect(vertices.size * 4)
                .order(ByteOrder.nativeOrder())
                .asFloatBuffer()
        vertexBuffer.put(vertices).position(0)
    }

    // ===================== PUBLIC API =====================

    /**
     * Creates the EGL/GL state and starts the render thread. Must be called with a valid
     * display surface (SurfaceView holder surface or TextureView surface) and the incoming
     * stream resolution. Throws on EGL failure so the caller can fall back to direct rendering.
     */
    @Throws(IllegalStateException::class)
    fun initialize(
        targetSurface: Surface,
        streamW: Int,
        streamH: Int,
    ) {
        if (streamW <= 0 || streamH <= 0) {
            throw IllegalStateException("SgsrRenderer: invalid stream size ${streamW}x${streamH}")
        }
        try {
            initializeGl(targetSurface, streamW, streamH)
        } catch (failure: Throwable) {
            running = false
            teardownGl()
            throw failure
        }
    }

    private fun initializeGl(
        targetSurface: Surface,
        streamW: Int,
        streamH: Int,
    ) {
        if (streamW <= 0 || streamH <= 0) {
            throw IllegalStateException("SgsrRenderer: invalid stream size ${streamW}x$streamH")
        }
        streamWidth = streamW
        streamHeight = streamH

        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        if (eglDisplay == EGL14.EGL_NO_DISPLAY) {
            throw IllegalStateException("eglGetDisplay failed")
        }
        val version = IntArray(2)
        if (!EGL14.eglInitialize(eglDisplay, version, 0, version, 1)) {
            throw IllegalStateException("eglInitialize failed")
        }

        val configAttribs =
            intArrayOf(
                EGL14.EGL_RENDERABLE_TYPE, EGLExt.EGL_OPENGL_ES3_BIT_KHR,
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_NONE,
            )
        val configs = arrayOfNulls<EGLConfig>(1)
        val numConfigs = IntArray(1)
        if (!EGL14.eglChooseConfig(eglDisplay, configAttribs, 0, configs, 0, 1, numConfigs, 0) || numConfigs[0] == 0) {
            throw IllegalStateException("eglChooseConfig failed (n=${numConfigs[0]})")
        }

        val ctxAttribs =
            intArrayOf(
                EGL14.EGL_CONTEXT_CLIENT_VERSION, 3,
                EGL14.EGL_NONE,
            )
        eglContext = EGL14.eglCreateContext(eglDisplay, configs[0], EGL14.EGL_NO_CONTEXT, ctxAttribs, 0)
        if (eglContext == EGL14.EGL_NO_CONTEXT) {
            throw IllegalStateException("eglCreateContext failed: ${EGL14.eglGetError()}")
        }

        eglSurface =
            EGL14.eglCreateWindowSurface(eglDisplay, configs[0], targetSurface, intArrayOf(EGL14.EGL_NONE), 0)
        if (eglSurface == EGL14.EGL_NO_SURFACE) {
            throw IllegalStateException("eglCreateWindowSurface failed: ${EGL14.eglGetError()}")
        }

        if (!EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)) {
            throw IllegalStateException("eglMakeCurrent failed: ${EGL14.eglGetError()}")
        }

        // No added vsync wait: frames are pushed to the compositor as soon as the GPU is done.
        EGL14.eglSwapInterval(eglDisplay, 0)

        val queryW = IntArray(1)
        val queryH = IntArray(1)
        EGL14.eglQuerySurface(eglDisplay, eglSurface, EGL14.EGL_WIDTH, queryW, 0)
        EGL14.eglQuerySurface(eglDisplay, eglSurface, EGL14.EGL_HEIGHT, queryH, 0)
        displayWidth = queryW[0]
        displayHeight = queryH[0]

        val ext = GLES30.glGetString(GLES30.GL_EXTENSIONS) ?: ""
        gpuTimerSupported = ext.contains("GL_EXT_disjoint_timer_query")
        if (gpuTimerSupported) {
            val q = IntArray(1)
            GLES30.glGenQueries(1, q, 0)
            gpuQuery = q[0]
            if (gpuQuery == 0) gpuTimerSupported = false
        }
        DiagLog.log("SGSR", "init stream=${streamWidth}x$streamHeight display=${displayWidth}x$displayHeight " +
            "gpuTimer=$gpuTimerSupported gl=${GLES30.glGetString(GLES30.GL_VERSION)}")

        // Pass 1 program
        blitProgram = createProgram(BLIT_VERTEX_SHADER, BLIT_FRAGMENT_SHADER)
        if (blitProgram == 0) throw IllegalStateException("blit program failed to link")
        blitUstMatrix = GLES31.glGetUniformLocation(blitProgram, "uSTMatrix")
        blitAPos = GLES31.glGetAttribLocation(blitProgram, "aPosition")
        blitATex = GLES31.glGetAttribLocation(blitProgram, "aTexCoord")
        blitSTex = GLES31.glGetUniformLocation(blitProgram, "sTexture")

        // Pass 2 program: consume any mode/sharpness/threshold set before
        // initialize() so startup compiles the requested shader once.
        postParams.consumePendingIfDirty()
        compilePostProgram()

        // Textures
        val textures = IntArray(2)
        GLES31.glGenTextures(2, textures, 0)
        oesTextureId = textures[0]
        fboTextureId = textures[1]

        GLES31.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTextureId)
        GLES31.glTexParameterf(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES31.GL_TEXTURE_MIN_FILTER, GLES31.GL_NEAREST.toFloat())
        GLES31.glTexParameterf(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES31.GL_TEXTURE_MAG_FILTER, GLES31.GL_NEAREST.toFloat())
        GLES31.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES31.GL_TEXTURE_WRAP_S, GLES31.GL_CLAMP_TO_EDGE)
        GLES31.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES31.GL_TEXTURE_WRAP_T, GLES31.GL_CLAMP_TO_EDGE)

        GLES31.glBindTexture(GLES31.GL_TEXTURE_2D, fboTextureId)
        GLES31.glTexImage2D(
            GLES31.GL_TEXTURE_2D, 0, GLES31.GL_RGBA, streamWidth, streamHeight, 0,
            GLES31.GL_RGBA, GLES31.GL_UNSIGNED_BYTE, null,
        )
        GLES31.glTexParameteri(GLES31.GL_TEXTURE_2D, GLES31.GL_TEXTURE_MIN_FILTER, GLES31.GL_LINEAR)
        GLES31.glTexParameteri(GLES31.GL_TEXTURE_2D, GLES31.GL_TEXTURE_MAG_FILTER, GLES31.GL_LINEAR)
        GLES31.glTexParameteri(GLES31.GL_TEXTURE_2D, GLES31.GL_TEXTURE_WRAP_S, GLES31.GL_CLAMP_TO_EDGE)
        GLES31.glTexParameteri(GLES31.GL_TEXTURE_2D, GLES31.GL_TEXTURE_WRAP_T, GLES31.GL_CLAMP_TO_EDGE)

        // FBO
        val fbos = IntArray(1)
        GLES31.glGenFramebuffers(1, fbos, 0)
        fboId = fbos[0]
        GLES31.glBindFramebuffer(GLES31.GL_FRAMEBUFFER, fboId)
        GLES31.glFramebufferTexture2D(
            GLES31.GL_FRAMEBUFFER, GLES31.GL_COLOR_ATTACHMENT0, GLES31.GL_TEXTURE_2D, fboTextureId, 0,
        )
        val status = GLES31.glCheckFramebufferStatus(GLES31.GL_FRAMEBUFFER)
        if (status != GLES31.GL_FRAMEBUFFER_COMPLETE) {
            throw IllegalStateException("FBO incomplete: 0x${Integer.toHexString(status)}")
        }
        GLES31.glBindFramebuffer(GLES31.GL_FRAMEBUFFER, 0)

        // SurfaceTexture fed by MediaCodec
        surfaceTexture = SurfaceTexture(oesTextureId)
        surfaceTexture?.setOnFrameAvailableListener(this)
        decoderSurface = Surface(surfaceTexture)

        // Hand the context over to the render thread
        EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)

        running = true
        renderThread = Thread({ renderLoop() }, "SgsrRenderThread").also { it.start() }
        DiagLog.log("SGSR", "bridge initialized")
    }

    /** The surface MediaCodec must decode into. */
    val decoderSurfaceRef: Surface?
        get() = decoderSurface

    fun setMode(m: Mode) {
        postParams.setMode(m)
        requestRender()
    }

    fun setSharpness(s: Float) {
        // CAS reads uSharpness as a uniform at draw time; only SGSR1 bakes it
        // into a compile-time #define and requires shader recompilation.
        if (postParams.setSharpness(s)) requestRender()
    }

    fun setEdgeThreshold(t: Float) {
        // Only SGSR1 consumes EdgeThreshold at compile time; CAS and the bridge
        // copy must not recompile their shaders while the slider is dragged.
        if (postParams.setEdgeThreshold(t)) requestRender()
    }

    /**
     * Called when the decoder reports its real output size (SPS-driven). The crop rect is
     * deliberately IGNORED: the QTI decoder on this tablet reports crop in rotated
     * coordinates (observed: 0,2799,0,1751 for a 2800x1760 landscape stream) and pre-crops
     * the surface output itself, so the coded dims are the effective texture size
     * (verified empirically — proportions render correctly at coded dims).
     * Thread-safe — applied on the render thread.
     */
    fun resizeStream(
        w: Int,
        h: Int,
    ) {
        if (w <= 0 || h <= 0) return
        synchronized(frameLock) {
            pendingStreamW = w
            pendingStreamH = h
            resizeDirty = true
            forceRender = true
            frameLock.notifyAll()
        }
    }

    fun release() {
        running = false
        synchronized(frameLock) { frameLock.notifyAll() }
        val thread = renderThread
        if (thread == null) {
            teardownGl()
        } else if (thread !== Thread.currentThread()) {
            var stopped = false
            var waitedMs = 0L
            for (budget in TEARDOWN_JOIN_BUDGETS_MS) {
                try {
                    thread.join(budget)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
                waitedMs += budget
                if (!thread.isAlive) {
                    stopped = true
                    break
                }
            }
            if (stopped) {
                if (renderThread === thread) renderThread = null
            } else {
                DiagLog.log("SGSR", "render thread still stopping after ${waitedMs}ms; EGL cleanup remains on that thread")
            }
        }
        onStats = null
    }

    // ===================== SurfaceTexture.OnFrameAvailableListener =====================

    override fun onFrameAvailable(st: SurfaceTexture) {
        synchronized(frameLock) {
            frameAvailable = true
            frameLock.notifyAll()
        }
    }

    private fun requestRender() {
        synchronized(frameLock) {
            forceRender = true
            frameLock.notifyAll()
        }
    }

    // ===================== RENDER THREAD =====================

    private fun renderLoop() {
        runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY) }
        try {
            val st = surfaceTexture ?: return
            if (!EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)) {
                throw IllegalStateException("render thread eglMakeCurrent failed: ${EGL14.eglGetError()}")
            }
            while (running) {
                synchronized(frameLock) {
                    while (!frameAvailable && !forceRender && running) {
                        try {
                            frameLock.wait()
                        } catch (e: InterruptedException) {
                            Thread.currentThread().interrupt()
                            running = false
                            break
                        }
                    }
                    forceRender = false
                }
                if (!running) break

                // Drain-to-latest: consume every queued decoder frame, render only the newest.
                var backlog = 0L
                while (backlog < MAX_DRAIN) {
                    val hasFrame =
                        synchronized(frameLock) {
                            if (frameAvailable) {
                                frameAvailable = false
                                true
                            } else {
                                false
                            }
                        }
                    if (!hasFrame) break
                    st.updateTexImage()
                    backlog++
                }
                if (backlog > 0) {
                    hasDecodedFrame = true
                    renderFrame(backlog - 1)
                } else if (hasDecodedFrame) {
                    // forceRender with no new decoder frame: re-render the current texture
                    // (mode / sharpness / threshold changed) only after a frame exists.
                    renderFrame(0)
                }
            }
        } catch (e: Exception) {
            DiagLog.log("SGSR", "render loop failed: ${e.message}")
        } finally {
            running = false
            teardownGl()
            if (renderThread === Thread.currentThread()) renderThread = null
        }
    }

    private fun renderFrame(backlog: Long) {
        val st = surfaceTexture ?: return
        st.getTransformMatrix(transformMatrix)

        val cpuStart = System.nanoTime()

        // Fetch the previous frame's GPU time without stalling (query results are
        // typically ready by the next frame).
        if (gpuTimerSupported && gpuQueryPending) {
            GLES30.glGetQueryObjectuiv(gpuQuery, GL_QUERY_RESULT_AVAILABLE_EXT, gpuQueryScratch, 0)
            if (gpuQueryScratch[0] != 0) {
                GLES30.glGetQueryObjectuiv(gpuQuery, GL_QUERY_RESULT_EXT, gpuQueryScratch, 0)
                lastGpuMs = Integer.toUnsignedLong(gpuQueryScratch[0]) / 1_000_000.0
                gpuQueryPending = false
            }
        }

        var resized = false
        if (resizeDirty) {
            val (w, h) =
                synchronized(frameLock) {
                    resizeDirty = false
                    pendingStreamW to pendingStreamH
                }
            if (w != streamWidth || h != streamHeight) {
                streamWidth = w
                streamHeight = h
                GLES31.glBindTexture(GLES31.GL_TEXTURE_2D, fboTextureId)
                GLES31.glTexImage2D(
                    GLES31.GL_TEXTURE_2D, 0, GLES31.GL_RGBA, streamWidth, streamHeight, 0,
                    GLES31.GL_RGBA, GLES31.GL_UNSIGNED_BYTE, null,
                )
                GLES31.glBindTexture(GLES31.GL_TEXTURE_2D, 0)
                resized = true
                DiagLog.log("SGSR", "stream size changed to ${streamWidth}x$streamHeight")
            }
        }
        if (postParams.isDirty || resized) {
            postParams.consumePendingIfDirty()
            compilePostProgram()
        }

        // ===== PASS 1: OES -> 2D (FBO) =====
        if (gpuTimerSupported) {
            GLES30.glBeginQuery(GL_TIME_ELAPSED_EXT, gpuQuery)
        }

        GLES31.glBindFramebuffer(GLES31.GL_FRAMEBUFFER, fboId)
        GLES31.glViewport(0, 0, streamWidth, streamHeight)
        GLES31.glUseProgram(blitProgram)
        if (blitUstMatrix >= 0) {
            GLES31.glUniformMatrix4fv(blitUstMatrix, 1, false, transformMatrix, 0)
        }
        if (blitSTex >= 0) GLES31.glUniform1i(blitSTex, 0)
        GLES31.glActiveTexture(GLES31.GL_TEXTURE0)
        GLES31.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTextureId)
        drawQuad(blitAPos, blitATex)

        // ===== PASS 2: post shader -> display =====
        GLES31.glBindFramebuffer(GLES31.GL_FRAMEBUFFER, 0)
        GLES31.glViewport(0, 0, displayWidth, displayHeight)
        GLES31.glUseProgram(postProgram)
        if (postSTex >= 0) GLES31.glUniform1i(postSTex, 0)
        if (postSharpness >= 0) GLES31.glUniform1f(postSharpness, postParams.sharpness)
        GLES31.glActiveTexture(GLES31.GL_TEXTURE0)
        GLES31.glBindTexture(GLES31.GL_TEXTURE_2D, fboTextureId)
        drawQuad(postAPos, postATex)

        if (gpuTimerSupported) {
            GLES30.glEndQuery(GL_TIME_ELAPSED_EXT)
            gpuQueryPending = true
        }

        EGLExt.eglPresentationTimeANDROID(eglDisplay, eglSurface, cpuStart)
        EGL14.eglSwapBuffers(eglDisplay, eglSurface)

        // ===== timing bookkeeping =====
        val cpuNs = System.nanoTime() - cpuStart
        cpuWindow.record(cpuNs)
        statBacklogSum += backlog
        statFrameCount++
        if (statFrameCount >= STAT_WINDOW) {
            val now = System.nanoTime()
            val fps = STAT_WINDOW * 1e9 / (now - statWindowStart)
            val summary = cpuWindow.summarize()
            val gpu = if (lastGpuMs.isNaN()) -1.0 else lastGpuMs
            val avgBacklog = statBacklogSum / STAT_WINDOW
            onStats?.invoke(Stats(postParams.mode, summary.avgMs, summary.p95Ms, gpu, avgBacklog, fps))
            statFrameCount = 0
            statBacklogSum = 0
            statWindowStart = now
            lastGpuMs = Double.NaN
        }
    }

    private fun drawQuad(
        posHandle: Int,
        texHandle: Int,
    ) {
        if (posHandle >= 0) {
            GLES31.glEnableVertexAttribArray(posHandle)
            vertexBuffer.position(0)
            GLES31.glVertexAttribPointer(posHandle, 2, GLES31.GL_FLOAT, false, 16, vertexBuffer)
        }
        if (texHandle >= 0) {
            GLES31.glEnableVertexAttribArray(texHandle)
            vertexBuffer.position(2)
            GLES31.glVertexAttribPointer(texHandle, 2, GLES31.GL_FLOAT, false, 16, vertexBuffer)
        }
        GLES31.glDrawArrays(GLES31.GL_TRIANGLE_STRIP, 0, 4)
        if (posHandle >= 0) GLES31.glDisableVertexAttribArray(posHandle)
        if (texHandle >= 0) GLES31.glDisableVertexAttribArray(texHandle)
    }

    // ===================== SHADER MANAGEMENT =====================

    private fun compileTimeDefines(): String =
        "\n#define SRC_W " + streamWidth + ".0\n" +
            "#define SRC_H " + streamHeight + ".0\n" +
            "#define INV_SRC_W " + 1.0f / streamWidth + "\n" +
            "#define INV_SRC_H " + 1.0f / streamHeight + "\n"

    private fun ensurePostVertexShader(): Int {
        if (postVertexShader != 0 && postVertexWidth == streamWidth && postVertexHeight == streamHeight) {
            return postVertexShader
        }
        if (postVertexShader != 0) {
            GLES31.glDeleteShader(postVertexShader)
            postVertexShader = 0
        }
        val vertexSource = POST_VERTEX_SHADER_PREFIX + compileTimeDefines() + POST_VERTEX_SHADER_BODY
        postVertexShader = loadShader(GLES31.GL_VERTEX_SHADER, vertexSource)
        postVertexWidth = streamWidth
        postVertexHeight = streamHeight
        return postVertexShader
    }

    private fun compilePostProgram() {
        if (postProgram != 0) {
            GLES31.glDeleteProgram(postProgram)
            postProgram = 0
        }

        val vs = ensurePostVertexShader()
        if (vs == 0) {
            DiagLog.log("SGSR", "post vertex shader failed")
            postAPos = -1
            postATex = -1
            postSTex = -1
            postSharpness = -1
            return
        }

        val defines = compileTimeDefines()
        val mode = postParams.mode
        val sharpness = postParams.sharpness
        val edgeThreshold = postParams.edgeThreshold
        val fragmentSource =
            when (mode) {
                Mode.BRIDGE_ONLY -> BRIDGE_POST_FRAGMENT_SHADER
                Mode.CAS -> CAS_POST_FRAGMENT_SHADER.replaceFirst(VERSION_DIRECTIVE, "#version 310 es$defines")
                Mode.SGSR1 -> {
                    val raw = sgsr1ShaderSource
                    if (raw == null) {
                        DiagLog.log("SGSR", "SGSR1 asset missing — using bridge shader")
                        BRIDGE_POST_FRAGMENT_SHADER
                    } else {
                        // Inject stream size right after #version for compile-time constant folding.
                        // The Qualcomm reference shader uses EdgeSharpness 2.0. The shared UI
                        // control is normalized to 0..1 for CAS, so map it to the SGSR1
                        // algorithm's full 0..2 range instead of silently limiting SGSR1 to
                        // half strength.
                        val effectiveSharpness = sharpness * SGSR1_EDGE_SHARPNESS_MAX
                        raw.replaceFirst(VERSION_DIRECTIVE, "#version 310 es$defines")
                            .replaceFirst(EDGE_THRESHOLD_DIRECTIVE, "#define EdgeThreshold $edgeThreshold")
                            .replaceFirst(EDGE_SHARPNESS_DIRECTIVE, "#define EdgeSharpness $effectiveSharpness")
                    }
                }
            }

        postProgram = linkPostProgram(vs, fragmentSource)
        if (postProgram == 0) {
            DiagLog.log("SGSR", "post program failed — falling back to bridge shader")
            postProgram = linkPostProgram(vs, BRIDGE_POST_FRAGMENT_SHADER)
        }
        postAPos = GLES31.glGetAttribLocation(postProgram, "aPosition")
        postATex = GLES31.glGetAttribLocation(postProgram, "aTexCoord")
        postSTex = GLES31.glGetUniformLocation(postProgram, "ps0")
        if (postSTex < 0) postSTex = GLES31.glGetUniformLocation(postProgram, "sTexture")
        postSharpness = GLES31.glGetUniformLocation(postProgram, "uSharpness")
        val effectiveSharpness =
            if (mode == Mode.SGSR1) sharpness * SGSR1_EDGE_SHARPNESS_MAX else sharpness
        DiagLog.log(
            "SGSR",
            "post program compiled: mode=$mode sharpness=$sharpness " +
                "effectiveSharpness=$effectiveSharpness edgeThreshold=$edgeThreshold",
        )
    }

    private fun linkPostProgram(
        vertexShader: Int,
        fragmentSource: String,
    ): Int {
        val fs = loadShader(GLES31.GL_FRAGMENT_SHADER, fragmentSource)
        if (fs == 0) return 0
        val program = GLES31.glCreateProgram()
        GLES31.glAttachShader(program, vertexShader)
        GLES31.glAttachShader(program, fs)
        GLES31.glLinkProgram(program)
        GLES31.glDeleteShader(fs)
        val status = IntArray(1)
        GLES31.glGetProgramiv(program, GLES31.GL_LINK_STATUS, status, 0)
        if (status[0] != GLES31.GL_TRUE) {
            DiagLog.log("SGSR", "link failed: ${GLES31.glGetProgramInfoLog(program)}")
            GLES31.glDeleteProgram(program)
            return 0
        }
        return program
    }

    private fun loadAsset(fileName: String): String? {
        val sb = StringBuilder()
        try {
            context.assets.open(fileName).use { input ->
                BufferedReader(InputStreamReader(input)).use { reader ->
                    var line: String?
                    while (reader.readLine().also { line = it } != null) {
                        sb.append(line).append('\n')
                    }
                }
            }
        } catch (e: Exception) {
            DiagLog.log("SGSR", "loadAsset($fileName) failed: ${e.message}")
            return null
        }
        return sb.toString()
    }

    private fun createProgram(
        vertexSource: String,
        fragmentSource: String,
    ): Int {
        val vs = loadShader(GLES31.GL_VERTEX_SHADER, vertexSource)
        if (vs == 0) return 0
        val fs = loadShader(GLES31.GL_FRAGMENT_SHADER, fragmentSource)
        if (fs == 0) {
            GLES31.glDeleteShader(vs)
            return 0
        }
        val program = GLES31.glCreateProgram()
        GLES31.glAttachShader(program, vs)
        GLES31.glAttachShader(program, fs)
        GLES31.glLinkProgram(program)
        GLES31.glDeleteShader(vs)
        GLES31.glDeleteShader(fs)
        val status = IntArray(1)
        GLES31.glGetProgramiv(program, GLES31.GL_LINK_STATUS, status, 0)
        if (status[0] != GLES31.GL_TRUE) {
            DiagLog.log("SGSR", "link failed: ${GLES31.glGetProgramInfoLog(program)}")
            GLES31.glDeleteProgram(program)
            return 0
        }
        return program
    }

    private fun loadShader(
        type: Int,
        source: String,
    ): Int {
        val shader = GLES31.glCreateShader(type)
        GLES31.glShaderSource(shader, source)
        GLES31.glCompileShader(shader)
        val compiled = IntArray(1)
        GLES31.glGetShaderiv(shader, GLES31.GL_COMPILE_STATUS, compiled, 0)
        if (compiled[0] == 0) {
            DiagLog.log("SGSR", "shader compile failed: ${GLES31.glGetShaderInfoLog(shader)}")
            GLES31.glDeleteShader(shader)
            return 0
        }
        return shader
    }

    private fun teardownGl() {
        if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
            val contextCurrent =
                eglContext != EGL14.EGL_NO_CONTEXT && eglSurface != EGL14.EGL_NO_SURFACE &&
                    runCatching { EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext) }
                        .getOrDefault(false)
            if (contextCurrent) {
                if (postProgram != 0) runCatching { GLES31.glDeleteProgram(postProgram) }
                if (postVertexShader != 0) runCatching { GLES31.glDeleteShader(postVertexShader) }
                if (blitProgram != 0) runCatching { GLES31.glDeleteProgram(blitProgram) }
                if (fboId != 0) runCatching { GLES31.glDeleteFramebuffers(1, intArrayOf(fboId), 0) }
                if (oesTextureId != 0 || fboTextureId != 0) {
                    runCatching { GLES31.glDeleteTextures(2, intArrayOf(oesTextureId, fboTextureId), 0) }
                }
                if (gpuQuery != 0) runCatching { GLES30.glDeleteQueries(1, intArrayOf(gpuQuery), 0) }
                runCatching {
                    EGL14.eglMakeCurrent(
                        eglDisplay,
                        EGL14.EGL_NO_SURFACE,
                        EGL14.EGL_NO_SURFACE,
                        EGL14.EGL_NO_CONTEXT,
                    )
                }
            }
            if (eglSurface != EGL14.EGL_NO_SURFACE) runCatching { EGL14.eglDestroySurface(eglDisplay, eglSurface) }
            if (eglContext != EGL14.EGL_NO_CONTEXT) runCatching { EGL14.eglDestroyContext(eglDisplay, eglContext) }
            runCatching { EGL14.eglReleaseThread() }
            runCatching { EGL14.eglTerminate(eglDisplay) }
        }
        runCatching { surfaceTexture?.setOnFrameAvailableListener(null) }
        runCatching { decoderSurface?.release() }
        runCatching { surfaceTexture?.release() }
        surfaceTexture = null
        decoderSurface = null
        eglDisplay = EGL14.EGL_NO_DISPLAY
        eglContext = EGL14.EGL_NO_CONTEXT
        eglSurface = EGL14.EGL_NO_SURFACE
        postProgram = 0
        postVertexShader = 0
        postVertexWidth = 0
        postVertexHeight = 0
        blitProgram = 0
        fboId = 0
        oesTextureId = 0
        fboTextureId = 0
        gpuQuery = 0
        gpuQueryPending = false
        frameAvailable = false
        forceRender = false
        hasDecodedFrame = false
        DiagLog.log("SGSR", "teardown complete")
    }

    companion object {
        private const val TAG = "SgsrRenderer"
        private const val STAT_WINDOW = 60
        private const val MAX_DRAIN = 8
        private val TEARDOWN_JOIN_BUDGETS_MS = longArrayOf(150, 350)
        private const val SGSR1_EDGE_SHARPNESS_MAX = 2.0f
        private const val SGSR1_SHADER_ASSET = "sgsr1_shader_mobile_edge_direction.frag"
        private val VERSION_DIRECTIVE = Regex("#version 310 es")
        private val EDGE_THRESHOLD_DIRECTIVE = Regex("#define EdgeThreshold .*")
        private val EDGE_SHARPNESS_DIRECTIVE = Regex("#define EdgeSharpness .*")

        // EXT_disjoint_timer_query constants (reuse core ES3 query entry points)
        private const val GL_TIME_ELAPSED_EXT = 0x88BF
        private const val GL_QUERY_RESULT_EXT = 0x8866
        private const val GL_QUERY_RESULT_AVAILABLE_EXT = 0x8867
    }
}

/**
 * Thread-safe holder for the SGSR post-program parameters. UI-thread setters
 * publish pending values under one lock; the render thread consumes them
 * atomically so a slider update racing a shader compile cannot be lost.
 */
internal class SgsrPostParams {
    private val lock = Any()

    @Volatile var mode: SgsrRenderer.Mode = SgsrRenderer.Mode.SGSR1
        private set

    @Volatile var sharpness: Float = 0.8f
        private set

    @Volatile var edgeThreshold: Float = 8.0f / 255.0f
        private set

    @Volatile private var programDirty = false
    private var pendingMode: SgsrRenderer.Mode? = null
    private var pendingSharpness: Float? = null
    private var pendingEdgeThreshold: Float? = null

    val isDirty: Boolean
        get() = programDirty

    fun setMode(m: SgsrRenderer.Mode) {
        synchronized(lock) {
            pendingMode = m
            programDirty = true
        }
    }

    /** Returns true when the change requires the render thread to redraw. */
    fun setSharpness(s: Float): Boolean {
        if (!s.isFinite()) return false
        val clamped = s.coerceIn(0f, 1f)
        return synchronized(lock) {
            when (pendingMode ?: mode) {
                SgsrRenderer.Mode.CAS -> {
                    sharpness = clamped
                    true
                }
                SgsrRenderer.Mode.BRIDGE_ONLY -> {
                    sharpness = clamped
                    false
                }
                SgsrRenderer.Mode.SGSR1 -> {
                    pendingSharpness = clamped
                    programDirty = true
                    true
                }
            }
        }
    }

    /** Returns true when the change requires the render thread to redraw. */
    fun setEdgeThreshold(t: Float): Boolean {
        if (!t.isFinite()) return false
        val clamped = t.coerceIn(0f, 1f)
        return synchronized(lock) {
            if ((pendingMode ?: mode) == SgsrRenderer.Mode.SGSR1) {
                pendingEdgeThreshold = clamped
                programDirty = true
                true
            } else {
                edgeThreshold = clamped
                false
            }
        }
    }

    /** Apply pending values and clear the dirty flag; true means recompile. */
    fun consumePendingIfDirty(): Boolean =
        synchronized(lock) {
            if (!programDirty) return@synchronized false
            pendingMode?.let { mode = it }
            pendingSharpness?.let { sharpness = it }
            pendingEdgeThreshold?.let { edgeThreshold = it }
            pendingMode = null
            pendingSharpness = null
            pendingEdgeThreshold = null
            programDirty = false
            true
        }
}

/**
 * Fixed-capacity frame-time ring that computes average and p95 without
 * allocating or boxing on the render thread.
 */
internal class FrameTimeWindow(private val capacity: Int = 600) {
    data class Summary(val avgMs: Double, val p95Ms: Double)

    private val ring = LongArray(capacity)
    private val scratch = LongArray(capacity)
    private var index = 0
    private var count = 0

    fun record(nanos: Long) {
        ring[index] = nanos
        index = (index + 1) % capacity
        if (count < capacity) count++
    }

    fun summarize(): Summary {
        if (count == 0) return Summary(0.0, 0.0)
        System.arraycopy(ring, 0, scratch, 0, count)
        java.util.Arrays.sort(scratch, 0, count)
        var sum = 0.0
        for (i in 0 until count) sum += scratch[i]
        val avgMs = sum / count / 1_000_000.0
        val p95Index = minOf(count - 1, (count * 0.95).toInt())
        val p95Ms = scratch[p95Index] / 1_000_000.0
        return Summary(avgMs, p95Ms)
    }
}
