package com.sidescreen.app

/** Socket sizing for the bounded wireless video path. */
object WirelessTransportProfile {
    /**
     * Socket receive-buffer hint for the current wireless operating point.
     * The host caps wireless at 40 Mbps/60 FPS, so 96 KiB is about 20 ms —
     * roughly one frame interval rather than a large stale backlog. This is a
     * deliberate fixed latency budget; the client has no negotiated bitrate
     * field from which to derive a different one.
     */
    const val VIDEO_SOCKET_RECEIVE_BUFFER_BYTES = 96 * 1024

    /** Host-side wireless average bitrate used by the latency-budget test. */
    const val WIRELESS_AVERAGE_BITRATE_MBPS = 40

    /** Host-side wireless target frame rate used by the latency-budget test. */
    const val WIRELESS_TARGET_FPS = 60

    /** Keep app-side read-ahead below one 60-Hz frame burst at the wireless
     * ceiling. MediaCodec remains the bounded handoff point. */
    const val VIDEO_STREAM_BUFFER_BYTES = 64 * 1024
}
