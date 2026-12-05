# Adaptive USB FPS

Branch/PR experiment for high-refresh wired SideTab sessions.

## Integration notes (2026-09-29)

This work was written against an older `main` and merged onto the SideTab consolidation stack, which had independently changed three of the areas it touches. Where the two disagreed, the stack's behaviour was kept and this design was fitted around it:

- **Clean frames.** The stack's `CaptureDirtyRectGate` (formerly `WirelessDirtyRectGate`) already drops every frame ScreenCaptureKit reports as unchanged, on *both* transports, and the frame sender has its own keepalive. So the static-content tiers below (60/30/1 FPS) and the 1 FPS deep-idle keepalive are not in effect. `USBAdaptiveFramePacer` runs *after* that gate on USB and only paces changed frames through the motion ladder. The wake-from-idle punch-through still works, because the pacer measures idle time from changed frames only.
- **Android refresh rate.** `PowerPolicy` owns the panel request, because it is newer and power-aware: 120 Hz only on external power, 60 Hz on battery, seamless 60 Hz on wireless, cleared when idle. `SideScreenApplication`, which asked for 120 Hz unconditionally, was removed so the two would not fight over the same surface. `DisplayRefreshPolicy.chooseLegacyPreferredRate` now snaps the power policy's window request to an advertised mode below API 34, and `preferMinimalPostProcessing` is set by `MainActivity`.
- **Decoder.** The stack's hardened `VideoDecoder` and cached `CodecCapabilities` inventory were kept. This branch's 120-FPS provisioning (USB only; wireless stays 60), the operating-rate-without-low-latency configure attempt, and the performance-point ranking were ported onto them.

## Goal

Keep the capture source hot at up to 120 Hz for immediate interaction response, while adapting the expensive encode/send/decode cadence to actual content, host encode pressure, sender pressure, downstream recovery behavior, and the Android decoder's published capabilities.

## Static-content policy

> Superseded on integration by the stack's all-transport dirty-rect gate; see the notes at the top.

ScreenCaptureKit dirty-rect metadata is used before VideoToolbox:

- active content: motion controller target
- 150 ms clean: cap at 60 FPS
- 600 ms clean: cap at 30 FPS
- 2 s clean: cap at 1 FPS keepalive
- first changed frame after idle: always send immediately
- missing/unrecognized dirty metadata: fail open at the configured maximum
- synthetic pattern/dither passes: bypass the dirty gate
- forced keyframe/recovery request: bypass the gate

No per-frame full-buffer hashing is required. The 1-FPS deep-idle keepalive avoids repeatedly waking VideoToolbox, USB/TCP, and MediaCodec for identical pixels while still providing periodic liveness/stats traffic. A dirty frame does not wait for that one-second deadline.

The Android video-path liveness probe does not begin until a 3-second frame-silent interval, so a 1-FPS keepalive remains comfortably inside the existing liveness model.

## Motion-load policy

For configured rates above 60 FPS, USB motion uses a 60/90/max ladder. A 120-Hz stream therefore adapts 120 -> 90 -> 60 and cautiously climbs 60 -> 90 -> 120.

Primary pressure evidence:

1. Network.framework sends overlapping before `.contentProcessed`.
2. `.contentProcessed` taking multiple target-frame intervals.
3. Capture timestamp -> VideoToolbox output callback age staying over several target-frame intervals.
4. Repeated decoder recovery/keyframe pulses from the client-facing recovery path.

Corroborating evidence:

- TCP send-buffer headroom becoming critically small (<32 KiB).

A large encoded frame being larger than the currently available TCP send buffer is **not** treated as congestion. Network.framework can consume a larger application send asynchronously; completion/backlog is the stronger signal.

### Host encode-age feedback

VideoToolbox output callbacks can complete asynchronously. SideScreen already preserves the capture host-time timestamp into the encoded sample, so the encoder callback can measure how old the frame is when compression finishes without allocating per-frame timing objects.

- at 120 FPS: pressure threshold is 25 ms (the floor is larger than three 8.33 ms frame periods only by rounding)
- at 90 FPS: threshold is about 33.3 ms
- at 60 FPS: threshold is 50 ms
- encode age is mild pressure; two over-budget encoded frames are required before a downshift
- invalid/non-host-time timestamps fail open because the existing timestamp helper substitutes the current uptime, producing near-zero age
- the forced-IDR grace window suppresses encode-age pressure from a large recovery keyframe

This catches the case where ScreenCaptureKit/VideoToolbox is slipping even though the USB/TCP sender and Android decoder still look healthy.

### Decoder-recovery burst feedback

A single client keyframe request is ambiguous: decoder initialization, reconnects, resolution changes, and codec resets can all legitimately ask for one. SideScreen therefore does **not** downshift on an isolated recovery.

The Android decoder's genuine input-buffer starvation path repeatedly force-requests an IDR and already rate-limits forced requests to 200 ms. The host reuses that existing recovery path without adding a wire-protocol message:

- one or two recovery pulses inside 1 s: no FPS change
- third recovery pulse inside 1 s: severe downstream pressure, step down one motion tier
- counter resets after the downshift; another fresh burst is required for the next tier
- pulses more than 1 s apart do not accumulate
- the normal 250 ms controller adjustment cooldown still applies

This adds a downstream signal for the case where ADB/TCP itself is healthy but MediaCodec cannot sustain the supplied cadence.

### Forced-IDR pressure grace

A forced IDR is intentionally much larger than a routine P-frame. One normal startup/recovery IDR can therefore create short-lived send backlog, low send-buffer headroom, slow `.contentProcessed`, or elevated encode age even on a healthy 120-FPS path.

Each explicit recovery pulse creates a 250 ms grace window in which transport and encode-age pressure are ignored. Repeated recovery pulses themselves are **not** ignored: a three-pulse recovery burst still steps down the FPS ladder. This separates “the recovery IDR was large” from “the steady-state path cannot sustain 120 FPS.”

### Hysteresis

- 3+ sends in flight: severe pressure, one-step downshift (subject to 250 ms adjustment cooldown).
- 2 sends in flight: mild pressure; two mild strikes required.
- critically low TCP headroom: mild pressure only.
- encode age above max(25 ms, three target-frame intervals): mild pressure; two strikes required.
- 3 recovery pulses inside 1 s: severe downstream pressure.
- healthy send completion can decay a mild strike.
- 60 -> 90: requires 12 healthy completions and at least 2 s pressure-free.
- 90 -> max: requires 12 healthy completions and at least 5 s pressure-free.
- failed upward probe within 2 s adds a ramp penalty; future recovery delay doubles per penalty up to 3 penalties.
- long stable operation at the ceiling gradually forgives penalties.
- source maximum changes mid-session reset the learned ladder while preserving the transport.
- stale callbacks from an older connection generation are ignored.

## 90 FPS pacing from a 120-Hz source

The pacer carries an ideal send deadline forward rather than checking only elapsed time since the last sent frame. This avoids quantizing an 11.1 ms target interval onto 8.33 ms source samples as ~60 FPS. Deterministic tests require 90 FPS to pass 9 of 12 120-Hz source frames.

## Periodic keyframe policy

A one-second USB keyframe-duration limit conflicts with 1-FPS deep idle: it can make nearly every idle keepalive an IDR. Explicit startup/recovery keyframes already cut through pacing immediately, so adaptive high-refresh USB now uses a five-second periodic safety GOP.

- wireless: 5 s (existing behavior)
- adaptive USB above 60 FPS: 5 s
- USB at 60 FPS: 3 s
- other non-adaptive USB rates: 1 s
- `SideScreen_exp_gop`: still overrides the periodic frame-count interval

This is isolated in `EncoderGOPPolicy` with deterministic tests.

## USB stability calibration

At native 60 Hz USB capture, the ScreenCaptureKit minimum interval is 1/120 s so an early changed sample is not suppressed; the 60 Hz display still bounds actual frame production. The periodic safety keyframe for that wired 60 Hz mode is spread over 3 s (30 Hz keeps 1 s) because large periodic IDRs can momentarily exhaust tablet decoder input slots. Android USB input-buffer polling waits up to 120 ms only when the callback queue is empty, while wireless keeps its tighter latency bound. Explicit IDR recovery and the throttled retry that re-arms sync after an unsendable reference frame remain in force. No experimental override names or semantics are changed.

## Android display policy

> Superseded on integration: see the notes at the top. The original design is kept below for reference.

SideScreen expresses a 120-FPS display intent when MainActivity starts and requests minimal post-processing on Android 11+.

The direct SurfaceView also uses `Surface.setFrameRate(120, FRAME_RATE_COMPATIBILITY_DEFAULT)` on Android 11+. This is Android's preferred per-surface frame-rate hint for interactive/non-fixed-rate content and lets the compositor select a compatible panel refresh. The hint is installed once per surface lifetime and reapplied only when that surface is recreated/changed, not on every adaptive FPS transition.

The window-level preference remains useful for the mirrored TextureView path and older Android versions:

- Android 14 / API 34 and newer: request 120 Hz directly. Android allows `preferredRefreshRate` to be an intended rate even when it is not an exact advertised panel mode, then chooses the compatible display refresh itself.
- Android 13 / API 33 and older: `preferredRefreshRate` must be an advertised mode, so SideScreen chooses the same-resolution rate closest to 120 Hz. Equal-distance ties prefer the higher refresh rate so presentation is not unnecessarily capped below the stream rate.

Examples covered by JVM tests:

- 60/90/120/144 -> 120
- 60/90/144 -> 144
- 60/96/144 -> 144 (96 and 144 are equally distant from 120; higher wins)
- 60/90 -> 90
- 59.94/119.88/144 -> 119.88

These are OS preferences; thermal, power, user, and device policy may override them.

## Android decoder policy

The decoder is provisioned for SideScreen's 120-FPS stream intent rather than the panel's refresh rate at the instant the decoder happens to be constructed. Configuration falls back in stages when a vendor codec rejects a hint:

1. low latency + priority + 120-FPS operating rate
2. priority + 120-FPS operating rate (without the low-latency key)
3. basic prioritized config without an explicit operating rate
4. minimal resolution-only config

Decoder selection no longer relies only on codec-name prefixes on modern Android:

- API 29+: use `MediaCodecInfo.isHardwareAccelerated`, `isVendor`, and `isAlias`
- API 26-28: retain the old codec-name heuristic as a compatibility fallback
- prefer hardware decoders with manufacturer performance points covering the actual stream width/height at 120 FPS
- use manufacturer achievable-frame-rate measurements as additional ranking evidence when published
- `areSizeAndRateSupported()` is only weaker standards/capability-envelope evidence, not treated as a real-time performance guarantee
- Android 11+ low-latency feature support receives an additional ranking preference
- hardware remains preferred over software because software-only codecs make no rendering-performance guarantee

If vendor performance measurements are absent, selection still falls back to size/rate capability and hardware preference rather than rejecting the decoder.

## Intentionally not included yet

- Dynamic SCStream reconfiguration. Capture stays at the configured maximum to avoid configuration-transition latency.
- Treating every isolated keyframe request as decoder overload. Only a short recovery burst is used as pressure evidence because startup/reconnect/reset requests remain valid single events.
- VideoToolbox `MaximumRealTimeFrameRate`. It is a good semantic match for variable-rate real-time input, but current platform availability is newer than SideScreen's macOS 13 deployment floor; keep `ExpectedFrameRate` for this branch until deployment/SDK behavior is proven.
- Automatic resolution/bitrate adaptation. FPS is isolated first so a hardware trace can identify the actual bottleneck later.

## Hardware-free validation

Swift tests cover static ramp-down, one-FPS deep idle, forced recovery, forced-IDR pressure grace, host encode-age pressure, recovery-burst feedback, fail-open behavior, 120/90/60 cadence, transport hysteresis, recovery backoff, stale generations, mid-session maximum changes, adaptive GOP policy, and a longer marginal-path simulation.

Android JVM tests cover version-aware refresh-rate selection. CI also builds the macOS arm64/x86_64 release binaries and Android application, which verifies the Android Surface frame-rate and codec-capability API use against the configured min/compile SDKs.

Hardware validation is still required before merging to claim sustained real-device 120 FPS or to tune thresholds for a specific tablet/USB path.
