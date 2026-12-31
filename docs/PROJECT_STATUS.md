# SideTab project status

_Last reviewed: 2026-12-31 · repository version: 0.11.2 · reviewed `main`: `2765cea`_

This document is the short, maintained view of what is finished on `main`, what still blocks a production-quality release, and which pull requests remain open.

The GitHub issue tracker has **no open issues** as of 2026-12-31. Issue numbers below are historical references only; verify any old report against current `main` and keep its hardware acceptance criteria before reopening or replacing it.

## Current baseline

The reviewed code baseline is `2765cea` (Dec 30, 2026), after #112 completed the MacHost/AndroidClient performance overhaul and USB/Night Shift recovery work. `VERSION` is still 0.11.2.

Current user-facing baseline:

- macOS 13+ host and Android API 26+ (Android 8.0+) client;
- fixed 1400×876 logical / 2800×1752 physical HiDPI display profile;
- 30, 60, 90, and 120 Hz refresh choices, with 60 Hz as the normal default;
- USB via ADB reverse forwarding (video `54321`, control `54322`), with manual bridge repair, half-open session retirement after USB unplug, and relaunch-safe USB resume;
- wireless local-network mode with QR pairing and the bounded 60 FPS profile;
- Startup modes **Last used**, **USB**, and **Wireless**; **Follow the tablet to Wi-Fi** lets an already-paired tablet ask a USB-mode Mac with nothing connected to switch to Wireless (#109);
- touch and S Pen input;
- HEVC with H.264 fallback;
- paired-host secrets encrypted at rest on Android, with Keychain/Keystore access isolated from test runs (#103);
- menu-bar accessory Mac host (#88) with Night Shift → tablet Eye comfort mirroring (#94) and tablet-setting restore before host quit (#110);
- release APK builds require explicit release-signing configuration.

The fork publishes no GitHub Release objects. Treat `VERSION` as the source version and `main` as development until a release/tag process is established.

## Recently completed on `main`

- **Dec 2026 reliability and performance:** MacHost and Android overhauls (#92, #93, #97–#102), bounded pending video (#87), wired freeze/standby and capture-crash recovery (#85, #95), USB unplug and relaunch handling (#84, #89), wired/wireless handoff hardening (#109), MacHost/Android hot-path performance and USB/Night Shift recovery (#112), Night Shift mirroring and quit restore (#94, #110), menu-bar packaging (#88), and wireless ADB install targets (#90).
- **Oct 5 stack:** adaptive 120 FPS USB pacing (#56), AndroidKeyStore instrumentation (#70), off-main-thread pairing save (#71), USB ADB crash repair (#79), and bounded black-screen recovery (#80).
- **Earlier fix:** Reset Settings uses the same 60 Hz refresh default as a fresh install (#31/#58; closed).
- **Docs, tests, and CI:** Keychain/Keystore test isolation (#103), website/docs cleanup and removal of the published pairing screenshot (#104), SHA-pinned existing actions (#106), CI once per pull-request commit (#108), and AGENTS.md live-repair workflow (#111).

Full merge and closure history is in [`repository-consolidation.md`](repository-consolidation.md).

## Production blockers

No GitHub issue currently tracks these; they remain release gates.

### 1. Session protocol and wireless security

Historical references: #8, #12, #13, #34.

The current tree has meaningful hardening: paired-host credentials are encrypted at rest on Android, and wireless control traffic authenticates with the pairing token. Draft #105 adds generation fencing around token resets; draft #107 requires explicit opt-in to the unencrypted wireless transport and keeps revocation visible while USB is selected. Neither replaces TLS or Protocol V2.

**Release gate:** one logical session across video and control, bounded framing/parsing, stale-session rejection, authenticated channel replacement, and encrypted/pinned wireless transport without regressing USB. Both #105 and #107 stay drafts until real Mac + tablet validation.

### 2. Lock, sleep, wake, and reconnect lifecycle

Historical references: #39, #40, #41, #42.

A locked Mac must not keep exposing fresh desktop pixels to an unattended tablet, and wake/reconnect must be predictable. #110 restores tablet Eye comfort state before the host quits; it does not complete the lock/sleep/wake state machine.

**Release gate:** deterministic state-machine tests plus real Mac/tablet lock, sleep, wake, reconnect, and explicit-disconnect torture runs.

### 3. Android runtime and ownership cleanup

Historical references: #23, #24, #44–#51.

Many fixes landed in #92, #93, #97, #102, and #103, and those historical issues are closed. A current-main ownership audit and real-device lifecycle torture runs are still needed before claiming this area complete.

**Release gate:** one authoritative session model with generation-safe cleanup, verified on the target tablet.

### 4. Trustworthy performance evidence

Historical references: #15, #16, #27, #28.

Internal timestamps and the statistics overlay measure components, not glass-to-glass latency. #97–#102 reduced known wakeups and hot-path work, but public claims stay conservative until the measured path is defined.

**Release gate:** defined timestamp boundaries, percentile distributions, queue/decode/presentation freshness, and paired real-device observations.

### 5. Real-device validation of current `main` and drafts

Hosted CI proves builds, lint, and synthetic tests only. The redesigned tablet connection screen and USB/Wi-Fi handoff (#109), token-reset fencing (#105), and unencrypted-wireless consent gate (#107) still need a real Mac + Android tablet pass for pairing, reconnect, token reset, and USB-mode requests.

## Performance and power investigations

These matter but are not correctness blockers unless measurements show a user-visible regression. Issue references are historical; the tracker currently has no open issues.

| Area | Historical references | Status / question |
| --- | --- | --- |
| 120 Hz / WindowServer cost | #3, #29, #30 | Attribution still open; hidden-Settings detach (#99) and static-screen wakeup cuts (#98) reduce known overhead. |
| Idle CPU / bandwidth | #5, #19 | Static-screen wakeups, hidden-UI timers, and server I/O were cut (#98–#100); no new percentile evidence yet. |
| VideoToolbox latency | #14 | Encoder setup and callback fences were optimized (#100, #101); real latency measurement remains open. |
| Android decoder policy | #17 | Decoder/network overhaul landed (#93, #97); capability-driven selection on target devices still needs evidence. |
| Transport evolution | #7, #21 | TCP remains; TLS/Protocol V2 is a security blocker, not only an optimization. |
| Capture alternatives | #6, #20 | ScreenCaptureKit remains; capture crash recovery landed (#95). |
| ADB lifecycle | #10, #78, #79 | Manual repair (#79), half-open USB-unplug retirement (#89), and relaunch-safe resume (#84) landed; a device-bound session manager is still absent. |
| Touch hot path | #9 | Coalescing and logging fixes landed; no new input-latency measurements. |
| Adaptive high refresh | #56 | Adaptive 120 FPS USB pacing merged Oct 5; hardware cadence evidence stays a merge gate for any follow-up. |

## Open pull request map

Verified against GitHub on 2026-12-31. "Green CI" below means the Android and macOS workflows passed at that head; it is not hardware proof. On 2026-12-31 the open PRs were rechecked against `main` `2765cea`: #107 (which includes #105) was merged into `main` in a temporary worktree and passed 562 Swift tests with 0 failures, but the hardware gates and draft state remain.

| PR | Head → base | State | CI | Notes |
| --- | --- | --- | --- | --- |
| #105 Fence wireless authentication across token resets | `reputation/wireless-token-admission` → `main` | draft, mergeable; based on `78db5ef`, now 5 commits behind `main` (`2765cea` changed the same host files) | green only on Dec 29 head `c1d4fcf`; not re-run on `2765cea` | Generation-fenced wireless admission and token-reset handling, including USB-mode Wi-Fi request replies from #109. Rebase onto `2765cea`, re-run CI, then validate pairing/reconnect/reset/USB on a real Mac + tablet. Active streams stay connected until stopped; not TLS. |
| #107 Require informed consent before unencrypted wireless pairing | `reputation/explicit-cleartext-wireless-consent` → `main` | draft, mergeable; stacked on #105, based on `78db5ef` | green only on Dec 29 head `e04424b`; merges cleanly into `2765cea` and passes 562 Swift tests locally (Dec 31), but no hosted CI on `2765cea` | Explicit opt-in for unencrypted wireless, legacy auto-start blocked until approved, revocation works while USB is selected, and tablet-triggered Wi-Fi switching and the Wireless menu item stay on USB without consent. Its diff includes #105's commits until #105 merges. Rebase with #105, re-run CI, then validate the consent gate, tablet-triggered Wi-Fi request, and revoke-while-USB flow on real hardware; do not merge before #105. |
| #82 Controlled updates and bounded CodeQL scans | `ci/dependabot-public-hardening-20261028` → `main` | draft, mergeable; 57 commits behind `main`, stale since Nov 26 | not run on current `main` | Adds Dependabot config and a CodeQL workflow. Its `build-mac.yml` change to `macos-15` already landed independently; CodeQL uses tag refs (`actions/checkout@v4`, etc.) instead of immutable SHAs required by #106; Swift CodeQL and full CI are unverified at a current head; enabling Dependabot needs explicit maintainer confirmation. Rebase, pin actions, split/confirm scope, and recheck before adoption. |

Closed without merge: #81 and #86 (Dec 29; superseded by landed work, branches retained), #52 (Oct 5), and #2, #32, #33, #36, #37, #54 (Sep 9). The evaluation-base drafts #38, #43, and #53 were closed on Dec 29.

## Recommended next steps

1. Rebase #105 onto `2765cea`, re-run hosted CI, and validate it on a real Mac + Android tablet: pairing, reconnect, token reset during a request, USB-mode Wi-Fi request, and startup reset race. Keep it draft until that passes.
2. Keep #107 draft until #105 merges. Rebase with #105, re-run CI on the new base (its diff shrinks to #107's commits), and validate the consent gate, tablet-triggered Wi-Fi request, and revoke-while-USB flow on real hardware.
3. Decide #82: rebase it, replace tag refs with SHA-pinned actions to match #106, confirm Dependabot scope, and recheck Swift CodeQL and both CI lanes; or split/close it.
4. Implement and test Protocol V2/TLS and the lock/sleep/wake lifecycle before treating wireless as production-ready.
5. Audit Android runtime ownership against current `main` and measure end-to-end latency before publishing performance claims.
6. Publish a real release/tag only after version metadata, changelog, signed artifacts, and release notes refer to the same commit.

## Version and release policy

For future releases:

- `VERSION` is the canonical application version.
- Android `versionName`/`versionCode` and macOS bundle versions must derive from or be checked against `VERSION`.
- `CHANGELOG.md` gets a dated section before the release is tagged.
- The tag, signed artifacts, release notes, and source tree must all identify the same version/commit.
- Do not advertise a GitHub release/download badge until this fork actually publishes GitHub Releases.
- Keep unreleased experimental performance work under `Unreleased` or in its PR until hardware validation is complete.

## Definition of “done”

Keep these evidence states separate. Reporting one as another is the most
common way a reliability claim becomes wrong:

| State | What it proves |
| --- | --- |
| implemented | The change exists in the tree. Nothing more. |
| unit-tested | Deterministic tests exercise the changed behavior and pass. |
| CI-green | The hosted Android and macOS build/test/lint lanes pass at this exact head. |
| installed | The built artifact was installed on the target device. |
| live-verified | Someone observed the behavior on the target Mac/tablet in a real session. |
| user-confirmed | The user reported the symptom is gone in normal use. |

Depending on the subsystem, completion can require unit/state-machine coverage,
protocol compatibility tests, target-device receipts for codec, display,
brightness, lifecycle, USB, or Wi-Fi behavior, before/after measurements for any
performance claim, and user-facing documentation that matches shipped behavior.

Hosted CI can prove many code contracts, but it cannot prove real
CGVirtualDisplay, VideoToolbox, MediaCodec, panel-refresh, USB, or sleep/wake
behavior on the target hardware.

## CI lanes

`.github/workflows/build-android.yml` and `.github/workflows/build-mac.yml` run
once per pull-request commit (and on `main`, tags, and manual dispatch). Changes
that touch only Markdown, `docs/`, or `website/` skip both workflows. The
Android lane runs unit tests, lint, the debug APK, and instrumentation APK
compilation in one Gradle invocation; the macOS lane runs the menu-bar packaging
and version checks, `swift test`, release arm64/x86_64 builds, and universal
`lipo` assembly.
