# Repository consolidation

Updated 2026-12-31. Re-verified against GitHub 2026-12-31 (reviewed code baseline `2765cea`, after #112 merged on Dec 30).

## Canonical repository

The canonical public repository is [tverma101/SideTab](https://github.com/tverma101/SideTab), renamed from `tverma101/SideScreen`. GitHub retains the repository's branches, issues, pull requests, and releases when its name changes. The existing SideScreen issues therefore remain attached to SideTab.

`tverma101/TabletBridge` had no issues, but it did have an open 30-commit pull request (#1) with a 15-file runtime-efficiency patch. Its source history is independent of SideScreen's history and is based on an older code snapshot. To preserve it without rolling back newer session and transport hardening, the complete PR head is kept on the public archive branch `archive/tabletbridge-pr-1-pre-consolidation` at commit `686454e465bb146298b8c8bd0e59c446dbfc3c14`. The archive branch is not part of the live implementation; review individual changes before porting them.

Deleting the TabletBridge repository closes its open pull request. The archive branch retains its commits and source tree, but not the pull request's review discussion or metadata.

## Compatibility identities

The user-facing product name is SideTab. The following existing identifiers remain unchanged so this rename does not create a new app identity or wire protocol:

- macOS bundle identifier: `com.sidescreen.app`
- legacy macOS `CFBundleName` and designated signing requirement, retained for Screen Recording permission continuity; the visible bundle name is SideTab
- Android application ID and namespace: `com.sidescreen.app`
- QR pairing scheme: `sidescreen://`
- Bonjour service type: `_sidescreen._tcp`
- existing preference keys, executable name, and `SideScreen.app` install path

The legacy website domain `sidescreen.dev` also remains in use.

## Local work integration (2026-09-29, re-verified 2026-12-29)

Every branch that existed only locally was either landed on the SideTab stack or given an explicit decision below. Local-only checkpoints were grouped under `archive/*` branches on the local clone (`archive/sidetab-worktree-20261229` for the December worktree cleanup, plus older `archive/*` branches), and original `origin` branches remain available. The two historical stash entries referenced below are no longer present in the current local clone; their decisions are kept here for reference.

The September stack is fully merged: `main` included #75 `codex/rename-sidestab`, #72 `fix/session-lifecycle`, #73 `feat/input-source`, #74 `perf/frame-signposts`, #76 `perf/settings-runtime-isolation`, and #77 `feat/android-power-policy`. Every PR that was open in the 2026-10-04 snapshot has since been merged or closed:

- **Oct 5:** #56, #70, #71, #79, and #80 merged; #52 closed unmerged.
- **Oct–Dec:** #83–#85, #87–#91, #92–#103, #104, #106, #108–#112 merged.
- **Dec 29 closures:** #81 and #86 closed as superseded (their branches are retained on `origin`), and the retired evaluation-base drafts #38, #43, and #53 closed unmerged. #81's AirPlay companion remains on `origin` as `codex/airplay-receiver-integration`; the separate AirPlay receiver review clone was moved to scratch storage outside this repository (`~/Projects/.agent-scratch/SideTab/airplay-companion-20261229`).
- **Retained unmerged:** `origin/feat/worktree-synthesis-improvements` (1 commit not in `main`) and the local branch `fix/streaming-power-transport` (4 local commits not in `main`). The separate `origin/fix/streaming-power-transport` branch was already merged into `main` as #89.

Open on top of `main` as of 2026-12-29:

- **#105** `reputation/wireless-token-admission` → `main`: draft, based on `78db5ef` and now 5 commits behind `main` after #112 changed the same host files; both CI lanes were green only at `c1d4fcf` (Dec 29). Adds generation-fenced wireless authentication and token-reset handling, integrated with #109's USB-mode Wi-Fi request replies. Needs a rebase onto `2765cea`, fresh CI, and real Mac + tablet validation.
- **#107** `reputation/explicit-cleartext-wireless-consent` → `main`: draft, based on `78db5ef` and stacked on #105 (`c1d4fcf`); both CI lanes were green at `e04424b` (Dec 29). Requires explicit opt-in for unencrypted wireless; tablet-triggered Wi-Fi switching and the Wireless menu item stay on USB without consent, and startup publication remains blocked. The Dec 31 audit merged it into `2765cea` in a temporary worktree and ran 562 Swift tests with 0 failures, but hosted CI has not run on the new base. Because it is stacked on #105, its PR diff includes #105's commits until #105 merges; do not merge before #105, a rebase, fresh CI, and real-device validation.
- **#82** `ci/dependabot-public-hardening-20261028` → `main`: draft adding Dependabot configuration and a bounded CodeQL workflow. Still stale since Nov 26 and 57 commits behind `main`; its `macos-15` workflow change already landed independently, its CodeQL workflow uses tag refs rather than the immutable SHAs required by #106, and enabling Dependabot needs explicit maintainer confirmation. Needs a rebase, pinned actions, and fresh Swift CodeQL/CI verification, or splitting/closing.

Nothing in the open stack is device-verified or user-confirmed. #105 and #107 are unit-tested only; hosted CI is green only at their Dec 29 heads.

### Landed

| Source | Where | Notes |
|---|---|---|
| `wired-cpu` branch (5 commits) | #76 | Runtime and metrics state split out of `DisplaySettings`, so ticks no longer relayout the settings form. |
| `codex/power-policy-wip-20260928` | #77 | Power-source-aware refresh and screen-off idle teardown. The WIP's decoder operating-rate change was not taken; see #77. |
| PR #56 `adaptive-usb-fps` | Merged Oct 5 as #56 | After being retargeted onto #77, which had already merged. Hardware cadence evidence remains the gate for follow-up work. |
| `stash@{0}` (crash fixes, 2026-08-15) | #75 | `showError` guard ported. Its slider-snap half was already covered by `PreferencesManager.snapToStep`. |
| `fix/usb-crash-recovery` | #79 | Manual USB bridge repair and honest ADB states. |
| `test/android-keystore-instrumentation` | #70 | AndroidKeyStore instrumentation source set compiled in CI. |
| `fix/pairing-save-off-main` | #71 | Android pairing save moved off the UI thread. |
| `fix/streaming-power-transport` (remote branch) | #89 | Retired half-open wired sessions after a confirmed USB unplug. The local branch of the same name has 4 different commits not in `main` and stays separate. |

### Not ported, with reasons

The August line forks from `4467484` (2026-08-21). `eval/runtime-snapshot-2026-08-23` is its base: 52 commits, which include all of `fix/adaptive-refresh-governor`. It is **a parallel evolution of the codebase, not a patch set.** Measured against the stack top, `MainActivity` differs by about 2,400 changed lines and `StreamClient` by about 1,800. It adds whole subsystems the stack does not have, several of which compete with designs the stack has since landed. The remaining evaluation-base drafts (#38, #43, #53) were closed unmerged on 2026-12-29.

| Branch | Decision | Reason |
|---|---|---|
| `exp/wireless-60fps-freshness` (draft #38) | Superseded; closed 2026-12-29 | `WirelessFreshnessPolicy` is on both sides of the stack in an evolved form; see `docs/wireless-60fps.md`. |
| `fix/android-foundation-hardening` (draft #52) | Superseded; closed Oct 5 | `main` re-landed the same outcomes with a different implementation: Keystore AES-GCM pairing tokens with forget-pair fencing in `PairedHostStorage` (#64), backup and data-extraction exclusions, the off-main QR analyzer (#68), no debug-key release signing, fail-closed legacy migration (#69), and Android lint in CI (#65). The instrumented test landed via #70 and the off-UI-thread save via #71. |
| `fix/android-session-ownership-races` (draft #53) | Closed 2026-12-29 | It was written against eval's `SessionController` and `BrightnessOwnershipController`, which the stack does not have; December work overhauled Android ownership and lifecycle (#93, #97, #102) instead. A current-main ownership audit is still listed in `docs/PROJECT_STATUS.md`. |
| `design/appliance-lifecycle` = `codex/pr43-rejected-implementation` ⊃ `codex/complete-pr-43` (draft #43) | Not ported; closed 2026-12-29 | The branch is named as a rejected implementation, and it depends on eval's `SessionController`. #72 covers the host-side session timeout; #110 handles Eye comfort restore on quit; suspend/wake "appliance" behaviour is still not implemented. |
| `codex/android-bridge-hardening` | Split; tooling re-homed | This is #52 and #53 (see above) plus a Mac/Android connection-mode admission handshake that would change the wire protocol. The repository-tooling half (a PR gate workflow, CodeQL, weekly stress/sanitizer jobs, Dependabot, repo-contract tests) was re-homed into issue #67 (now closed); the remaining Dependabot and CodeQL proposal is draft #82. The protocol handshake remains undecided. |
| `eval/runtime-snapshot-2026-08-23` (includes `fix/adaptive-refresh-governor`) | Historical; not merged | The code halves worth deliberate porting were the Android `SessionController` / `PresentationController` / `FramePacer` / `FrameTrace` grouping, `BrightnessOwnershipController`, `ScreenRecordingPermission` TCC diagnostics, and the QualityLab and contention/smoothness lab scripts. The transport-overlap items (adaptive capture cadence vs #56 and the dirty-rect gate, `ClockSync` vs `ClockOffsetEstimator`) are already covered by evolved versions on `main`. The evaluation receipts remain as historical evidence only. |
| `stash@{1}` (control channel WIP on `feat/sgsr1-vsr`) | Superseded; stash no longer present | The TCP control channel landed as `ControlPortResolver` / `ControlChannel`. The UDP variant, an experiment against TCP-over-ADB-tunnel stalls, never landed anywhere; its historical decision is recorded here. |
