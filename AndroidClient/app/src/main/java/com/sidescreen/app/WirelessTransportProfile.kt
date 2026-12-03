package com.sidescreen.app

/** Socket sizing for the bounded wireless video path. */
object WirelessTransportProfile {
    /**
     * Socket receive buffer: sized from the stream's own bitrate so the window
     * is a latency budget rather than a fixed byte count.
     *
     * A fixed 256 KiB is 350 ms of video at 6 Mbps (the preset used on weak
     * links) against 52 ms at 40 Mbps, so the same constant is either wasteful
     * or laggy depending on settings. Measured on the S8+ the tablet's receive
     * queue was empty during steady streaming, so this is not where latency was
     * accumulating — but the sizing is still wrong for low bitrates, and a
     * buffer that large only hurts when the decoder briefly falls behind.
     *
     * Two frame intervals of the operating point covers bandwidth-delay product
     * plus one frame of scheduling slack, which is what the freshness contract
     * asks for.
     */
    const val VIDEO_SOCKET_RECEIVE_BUFFER_BYTES = 96 * 1024

    /** Largest socket buffer the receiver will ask for at any bitrate. */
    const val VIDEO_SOCKET_RECEIVE_BUFFER_MAX_BYTES = 256 * 1024

    /** Floor: below this a single large keyframe would stall the read loop. */
    const val MIN_SOCKET_RECEIVE_BUFFER_BYTES = 64 * 1024

    /**
     * Receive buffer for a given stream bitrate: two frame intervals of data at
     * [fps], floored at one frame and capped for high-bitrate sessions.
     */
    fun videoSocketReceiveBufferBytes(bitrateMbps: Int, fps: Int = 60): Int {
        val bytesPerSecond = maxOf(1, bitrateMbps) * 1_000_000 / 8
        val twoFrameIntervals = bytesPerSecond * 2 / maxOf(1, fps)
        return twoFrameIntervals.coerceIn(
            MIN_SOCKET_RECEIVE_BUFFER_BYTES,
            VIDEO_SOCKET_RECEIVE_BUFFER_MAX_BYTES,
        )
    }

    /** Keep app-side read-ahead below one 60-Hz frame burst at the wireless
     * ceiling. MediaCodec remains the bounded handoff point. */
    const val VIDEO_STREAM_BUFFER_BYTES = 64 * 1024
}
