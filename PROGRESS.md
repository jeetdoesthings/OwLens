# OwLens handoff

Update this file after each implementation, device test, decision or blocker. Record the result, evidence and next action. Keep failed trials visible. Never include personal media, credentials or device identifiers.

## Current state

**December 16 — Build 70 release.** Version 2.3.2 retains focus lock, two sensor slots and regular scheduling. The 1× and 2× tests each passed a full minute. A repeat 2× run missed two intervals. This is an accepted limitation. Keep capture timing unchanged.

The six-phase pass started from v2.3.1 (69) at `83b4dfd`. Use the v2.3.2 tag for the release source. See [EXPERIMENTS.md](EXPERIMENTS.md) for measurements and rejected approaches.

## Build 70 phases

These six phases follow the December 15 Build 70 plan in the experiment log. The earlier eleven-phase research roadmap is separate.

| Phase and goal | Work and evidence | Remaining validation |
|---|---|---|
| 1. Keep disk checks off the idle UI thread | `6d779b7` coalesced background capacity reads and canceled stale results before a fresh synchronous recording preflight. Release built. | Retain the guard in all tests. |
| 2. Reduce idle work | `bd2eb9b` suspended unnecessary polling during recording, export and hidden HUD. All 16 monitor state combinations passed. | Measure battery savings unplugged under matched conditions. |
| 3. Recover reliably after interruptions | `532b8f0` merged audio notifications, canceled stale mic checks and suspended timers. Preference, audio timing, storage and recovery tests passed. | Physical mic changes, phone interruptions and resume cycles. |
| 4. Improve control usability | `f73ffb4` expanded tap targets within the existing layout, added VoiceOver names and explained startup delays. Release built. | Manual touch and VoiceOver checks. |
| 5. Remove unnecessary UI work | `deb017d` removed unused clock redraws, hidden views, redundant battery reads and an unused preview argument. No image pipeline changes in phases 1–5. | Watch for UI regressions. |
| 6. Validate release and sustain 24 distinct exposures/s | Initial signed app, widget and unsigned IPA checks passed. 49 tests passed and one skipped. Build 67 comparisons passed 104 cases each on phone and Mac. Later work targets 1× and 2× timing on iPhone 12 Pro. | Release accepted with the documented 2× limitation. |

## Phase 6 log

- **December 15** — Installed signed candidate. Two attempts lost foreground before capture. Neither was counted as a recording.
- **December 16, initial tests** — 1× and 2× delivered 240 and 118 fresh frames in short tests. A preview RAW error escaped the recording counters. Added console error detection and separate lead-in failure tracking. Tested telephoto phase offsets and kept 20% with 48% on wide. The device suite passed 50 tests with one missing Build 60 reference skipped.
- **Sustained baseline** — 1× delivered 1451/1451 in 60.458 s. 2× delivered 1453/1454 in 60.583 s. A repeat delivered 1354/1354 before a thermal stop at 56.417 s. Tracing identified an outstanding preview failure during startup.
- **Startup experiments** — Added a bounded asynchronous wait for preview callbacks before hardware changes. Three and seven warm-up requests each left an early exposure gap. A twelve-request trial was interrupted after 4.875 s. Tracing exposed an extra tick spent waiting for final callbacks even after sensor release. Rejected relying on a longer delay alone. Strengthened the sustained test to require 60 seconds of actual media.
- **Revised timing** — Wait for the final standby callback, then let telephoto warm up for six requests under the regular two-sensor and ISP limits. Wide retains three requests and bounded overlap. Keep 0.5× untouched. No shader, bitrate, resolution or denoise changes.
- **09:57 IST** — Optimized diagnostic build, 2× passed 1476/1476 in 61.500 s, 100.016 Mbps, no holds, capture errors or audio/writer drops. Original HEVC Main10 and 6163 gyro packets verified. Audio starts aligned and ends one sample early. Test movie removed. A phone cooler was attached during this test sequence. The 1× run is next.

## Reproduction and handoff

Use a signed optimized test build on a connected unlocked phone with OwLens in the foreground and a non-private scene. Set UDID locally. Run `Tools/record-test.sh` with a new output prefix and `-OwLensTestDefaults -OwLensSustainedTest`, adding `-OwLensTestTelephoto` for 2×. Confirm 24 fps lock before capture. Use 2016×1512 open gate, 100 Mbps HEVC Main10, S-Log3. Inspect original MOV tracks with `Tools/inspect-recording.swift` and `Tools/inspect-camm.py`. Count capture requests, unique frames, gaps, holds and audio drops. Keep thermal and storage protections enabled. Remove only verified test recordings, then restore signed Release. Leave personal media and Recently Deleted alone.

For future validation, repeat starts/stops and lens changes, test long runs without external cooling, validate real Photos export and recovery, and rerun the skipped comparison if the original Build 60 library becomes available. A clean minute alone does not establish indefinite performance.

## Earlier research roadmap

The original eleven-phase roadmap used different numbering. These checkpoints summarize the evidence in the [benchmark log](EXPERIMENTS.md).

| Original goal | Outcome |
|---|---|
| 1. Establish benchmarks | Frozen Build 67 reference, pixel comparisons and device timing tests established. |
| 2. Finalize CPU-first copying | Checked CPU copies enabled for supported iPhone 12 Pro RAW geometries with GPU fallback. Copy p95 improved 18–34%. |
| 3. Optimize main and telephoto | Unbinned fusion was slower at production geometry. Retain baseline packing. |
| 4. Finalize ultrawide fusion | Fusion tested on device. Keep the current ultrawide path during this pass. |
| 5. Resolve compact texture parity | Pixel checks passed but the compact path was slower, so it stays off. |
| 6. Solve ultrawide capture | Deferred by request. Sustained 24 fps remains unproven on 0.5×. |
| 7–11. Efficiency, integration, reliability, battery and release | Build 70 phases cover efficiency and part of validation. Battery, endurance and publication remain separate milestones. |

## Handoff updates

- **09:58 IST** — Added repo guidance for keeping this log current. Next check the revised wide run, run the final suite and restore the signed app.
- **09:58 IST** — Rebuilt the optimized benchmark with the exact worktree capture controller after replacing the warm-up count comparison with an explicit lens flag and removing temporary tracing. Repeat 2× to verify the final version.
- **09:59 IST** — 1× passed 1483/1483 in 61.792 s, 100.226 Mbps, 6192 gyro packets, no holds, capture errors or drops. Audio start aligned, end one sample early. Verified original Main10 movie and removed it. Next repeat 2×.
- **10:00 IST** — Recorded timing and thermal measurements in EXPERIMENTS.md. Added Git exceptions for PROGRESS.md and AGENTS.md so both files can travel with the checkout. Shell syntax and whitespace checks passed.
- **10:02 IST** — Repeat 2× delivered 1472/1474, 61.417 s, 100.087 Mbps, 6155 gyro packets. All requests delivered, two retries expired, two exposure gaps, no audio drops. Thermal state nominal. Removed test file. Investigate an extra telephoto sensor slot only when ready.
- **10:04 IST** — Rejected a third in-flight telephoto request. It increased holds to five in 1478 slots, with 19 readiness deferrals and four expired ticks. Original verified and removed. Keep the two-request production cap.
- **10:05 IST** — Started strict timer experiment in the separate diagnostic build. It affects only paced 2× scheduling. Measurements of rejected policies are preserved in EXPERIMENTS.md.
- **10:07 IST** — Strict timer still held two frames of 1484. No RAW or writer failures. Files checked and removed. Rejected strict scheduling. Proceeding with the regular two-slot timer and improved startup.
- Final device suite completed. Restoring normal signed Release without temporary test helpers.

- **10:08 IST** — Final on-device tests passed 50, failed zero and skipped one. Verified signature and installed Release 2.3.2 (70). Confirmed the recording directories contain no remaining benchmark movies. The temporary diagnostic build was replaced. No publication in this pass.

- **10:13 IST** — Found automatic focus was explicitly locked at recording start. Add optional AF-C without changing default AF, manual exposure, WB or capture pacing.
- **10:13 IST** — AF-C opt-in and hardware mode check built in the optimized test harness. Static scene test. Compare actual lens mode, frame timing and original output.
- Static 1× AF-C recorded 483 distinct images in 491 slots. The 80.125 ms median sensor release and 387 not-ready ticks are materially worse than locked capture. Test locked control and adjusted timing with preview and exposure tracing.
- Locked 1× control passed 492/492 in 20.5 s. Preview stall of 255 ms at startup, median GPU time 25.875 ms. Verified and removed movie. Testing earlier AF-C requests.
- **10:17 IST** — Ended the AF experiment. Controlled AF reacquisition showed large exposure gaps. Test files removed. Reverted all AF changes for release, preserving focus lock and the Phase 6 recording policy.
- **10:17 IST** — Signed 2.3.2 (70) restored on the iPhone. Validated unsigned release archive, app and widget versions, executables and SHA-256. Publish the matching source, unsigned IPA and checksum.
- **10:18 IST** — Published [v2.3.2](https://github.com/jeetdoesthings/OwLens/releases/tag/v2.3.2) from 4df6b6f on main. Confirmed latest release, downloaded both assets and verified byte equality. IPA SHA-256 is a6d5dec5438b620a7e7d560d188c31d7a419538cca335de765bc618150587ad9.

## Continuous autofocus research — December 16

- Re-read the Build 70 source and prior failed AF trials. Keep the published focus lock and two-slot paced recording path unchanged. Phone unavailable by request; no hardware tests or install attempted.
- [AUTOFOCUS_RESEARCH.md](AUTOFOCUS_RESEARCH.md) records public SDK/documentation findings, code audit, competing hypotheses, safe native AF-C variants, bounded readiness wake design, locked actuator-motion discriminator, conditional software optical focus design and acceptance matrix. The 80.125 ms AF median is close to the ideal two-slot 83.333 ms mean-occupancy budget; neither that median nor readiness count proves the cause. No new performance measurement.
- Next research step: develop isolated trace/state-machine prototype if proceeding with implementation, then reproduce locked versus pre-acquired native AF-C and independently test lens motion with AF engine locked. Do not raise sensor slot cap, bypass all readiness gates or change image quality. Need physical measurements to establish autofocus plus genuine 24 fps. No release change or publication.

## Stable rollback — December 16, 18:58 IST

- User explicitly requested removal of recording hold-to-focus and rollback to the stable build. Switched the active worktree to optimize/build70; app and project source exactly match v2.3.2 (70), release commit 4df6b6f. Experimental autofocus branch remains intact at f597117 for archival reference only. No recording focus hold, rack focus or Deep Focus code in the restored source.
- Optimized signed Debug build succeeded; app version verified as 2.3.2 (70), signature verified and app installed over the existing app. No uninstall, media deletion, or new publication. Signed local backup: artifacts/build70-restored/OwLens.app. No new cadence benchmark performed; prior Build 70 hardware measurements remain the evidence for stable capture.

## Manual recording focus

- Started an isolated branch from stable Build 70. The existing Focus tile, drawer and slider each block recording. Enable only manual focus on supported lenses, leaving autofocus, RAW pacing and all other recording locks unchanged.
- Added recording-only access to Focus, slider and step buttons. The existing AF lock supplies the starting position. Recording requests keep only the latest target, limit hardware movement to one outstanding command, and reset at stop. Added a regression test for coalescing, bounds and failed commands.
- Unsigned iOS Release built successfully. Ran the exact focus queue model and regression test in a standalone macOS XCTest executable, one passed. No simulator runtime available. No phone install, recording, performance claims or GitHub changes. Next verify on-device lens motion and preview cadence if requested.
- Release signing initially lacked a widget profile. Retrying with Xcode automatic provisioning.
- Signed the manual-focus Release build and verified its signature for on-device testing.
- Installed the manual-focus build over the existing iPhone app and verified its version. Recording and focus motion checks are reserved for the user.

## Focus peaking
- Manual recording focus worked in user testing. The existing preview compares a Sobel gradient against a single neighboring brightness sample. Test edge continuity and sharpness to reduce false marks, preserving the recorded signal.
- Peaking now checks for a consistent edge on both sides and compares narrow versus wide contrast. Added real Metal overlay tests for a single bright dot, a soft ramp and two sharp edges. Running Mac checks and iOS compilation.
- Initial Mac Metal and iOS builds passed. Added a second edge alignment test to ensure a sharp boundary between display pixels stays visible at half resolution. Adjusted sampling radius only for downscaled previews.
- Final iOS Release build and Mac Metal suite passed, including sharp boundaries at both pixel alignments, dot and ramp rejection, clipping checks and 104 exact packing comparisons. Real scene readability and iPhone GPU cost remain untested. Built locally only.
- Signed and verified the Release build containing the revised peaking shader and manual recording focus.
- Installed the focus peaking update on the paired iPhone and verified the installed version. User will test the overlay personally.
- First peaking revision was too sparse in user testing. Restored low-contrast contours and narrow strokes with adjacent-row support. Added two regression cases alongside dot and ramp rejection.
- Signed iOS build passed. The Mac Metal suite detected the faint edge and thin line, rejected the dot and gradient, and passed all 104 packing comparisons.
- Installed the revised peaking build for user comparison and verified the version. No camera capture or publication.

## Manual-only focus
- Removed the AF controls, tap gesture, reticle, recording mode changes and saved focus values. Default the camera and slider to 1.00. Preserve manual movement and peaking. Added legacy settings coverage.
- Signed Release compiled. Both standalone macOS XCTest checks passed after including the audio settings dependency in the test harness. Legacy focus keys are ignored while ISO survives. Queued manual focus coalescing still passes.
- Installed the manual-only build and verified the version. No camera capture or GitHub release. Physical startup focus and slider response remain for user verification.

## Cinematic focus pulls
- Plan session-local A/B marks, configurable duration and four easing choices. Reuse the coalesced manual focus path, maintain far startup and make recording-only long press the sole autofocus trigger. No automatic refocusing or capture timing changes.
- Implemented elapsed-time focus sampling on recording ticks. A one-shot refocus clears the trajectory, waits for outstanding manual movement, then returns to locked mode. Recording stop clears scan state.
- Connected preview rehearsal, bidirectional marks, slider override and stop handling. Added a recording-only 0.4-second hold on the preview, mapped through the viewfinder rotation, zoom and crop, with a yellow target indicator.
- Added the compact Focus drawer with Set A/B, the manual slider, duration, curve menu, To A/B and Stop. Move from the current position to either mark and reverse mid-pull.
- Five offline regression tests passed, including focus curves, stale move skipping, manual takeover and target mapping. Physical focus timing and AF stalls remain unmeasured.
- Signed Release build verified. Refined recording stop and reversal to sample elapsed time instead of reusing a potentially stale display value.
- Rechecked the five offline tests and verified the updated signed iOS Release build.
- Installed the updated Release build on the paired iPhone and confirmed the app listing. No recording or camera session started. Pending handheld testing of pulls and emergency point focus.
- Follow-up review found no visible tap AF control, only a recording hold. Automated moves waited for lens completion and another RAW tick, skipping intermediate positions. Plan a separate timed pull path and visible one-shot tap control.
- Separated automated lens commands from the manual completion gate. A 60 Hz dispatch timer on the camera queue coalesces missed events, stops at the endpoint and yields to manual commands or one-shot focus. Preview and recording share the timer.
- Added Tap AF to the drawer and direct preview taps. During recording Tap AF arms one tap and the hold shortcut remains. Kept the manual slider and normal startup lock. Added continuous sampling coverage without actuator callbacks.
- Five offline regressions passed, including 60 consecutive trajectory samples without completion callbacks. Signed Release build verified. Device cadence still needs visual testing.
- Installed the Tap AF and timed pull revision on the paired iPhone and verified its listing. No camera or microphone test performed.
- User reported skipped frames and lens jumps on the 60 Hz build. Offline sample counts did not predict hardware response. Remove overlapping commands and redundant Tap AF arming, then test delayed callbacks and stop behavior.
- Removed Tap AF and the 60 Hz timer. Preview taps and recording holds remain. Timed moves use the manual completion gate and recording RAW delivery counter. Stop and reversal now use the last issued target. A slow camera can extend duration.
- Six standalone XCTest checks passed, including delayed lens callbacks, repeated frame counts, reversal across all curves and endpoint arrival. Signed iOS Release and diff checks passed. No live recording yet.
- Installed the paced revision on the paired iPhone and confirmed the app listing. User testing remains necessary for actual capture cadence and lens motion.
- LiDAR feasibility test started. Current pipeline uses physical cameras, photo preset and a 24 fps sensor lock. Check depth and Bayer availability together before benchmarking.
- Built an isolated camera-only probe using the signed app ID. Verified the original signed Release for restoration. Probe logs configuration and depth callback counts only.
- Phone exposes Bayer on the running 1× LiDAR photo graph with 23 depth callbacks in one second. Physical tele has no depth formats but the device advertises tele + LiDAR MultiCam. Test that graph separately and verify 1× with real captures.
- Single-camera sweep finished. Switching activeFormat manually lost Bayer even at 4032×3024. First MultiCam sweep found no Bayer, but session stopped after 5 formats. Retesting feasible configurations with a hardware cost check.
- MultiCam repeat completed. No Bayer on the 19 running telephoto combinations. See EXPERIMENTS.md. Built isolated optimized OwLens benchmark with 1× LiDAR and automatic test-only movie removal after media inspection.
- First 1× A/B passed at 24 fresh fps (485 physical wide and 483 LiDAR), no held frames. 488 depth callbacks in the LiDAR recording window. Both test MOVs verified and removed. Next compare decoded luma and temporal variation.
- Second A/B failed the cadence check in both paths (22.32 vs 21.77 fresh fps). Decoded one-second samples differed in brightness and temporal variation. Avoid attributing the difference to depth without a controlled repeat.
- Original signed paced-focus Release restored and app listing verified. All four new MOVs removed after media verification. No production LiDAR change. User still sees focus freezing. The benchmark did not command focus changes. Both the manual completion gate and fresh RAW frame gate can pause pull progression. Next correlate actuator completion, RAW timestamps, preview presentation and writer holds during a controlled focus pull. Results in EXPERIMENTS.md.
- Closed the LiDAR experiment at user request. Removed the isolated artifacts/depth probe, benchmark copies, temporary builds and reports. Aggregate results remain in EXPERIMENTS.md. Production source and restored phone build already exclude LiDAR. Retain manual A/B pulls, preview tap and recording hold AF. No further focus experiments planned.
- Compatibility audit found iOS 17 target, runtime Bayer gate, broad identifier table and iPhone 12 Pro-specific pacing. The unverified-device flag has no UI consumer. The model list does not certify performance.
- Cleanup verified with source scan and git diff --check. Six offline focus tests passed. No reinstall needed.
- Started native resolution work. Existing app requests up to 4032×3024 when available and encodes 2016×1512 or 1920×1080. Check real hardware Main10 support and cadence before enabling any larger mode.
- Native 4032×3024 hardware HEVC Main10 prepared on the A14. First 1× recording at 150 Mbps verified 10-bit dimensions but had four RAW errors, five held frames, 23.75 fresh fps. Test 2× and reduce native processing overhead.
- Added format choices filtered by live Bayer dimensions and hardware HEVC Main10 preparation. Initial fused wide 20 s passed, tele missed. Longer trial hit serious thermal state. Testing a half-size monitoring texture with independent full-resolution encoder samples.
- Compact monitor native S-Log3 and Apple Log 2 matched every packed 10-bit encoder byte against the independent reference in both orientations on Mac. Offline Metal also passed 56 fused and 48 fallback comparisons. Cooling without external hardware per user.
- Compact-monitor 2× passed 1,477 fresh frames at 24.0 fps, no holds, errors or drops in 61.54 seconds without external cooling. Signed Release and eight standalone tests passed. Cool down before 1×.
- Added repeatable -OwLensTestNative benchmark flag, documented mode choices, verified signed Release and eight tests. A 1× repeat is underway after idle cooling.
- 1× completed 1,482 fresh frames in 61.75 seconds at native Bayer and encoded 4032×3024. Both final runs passed. Verified automatic deletion for all seven benchmark movies, installed the normal signed Release and confirmed the app listing. See EXPERIMENTS.md for test limits. No GitHub release.
- Resolution UX review found tap cycling and a hidden long-press grid. Replace with a single-tap, aspect-grouped selector using existing supported formats and lock states.
- Replaced cycling with a direct two-row picker. The top button shows the resolution and aspect ratio. The picker highlights the active size and closes on selection. Re-selecting the current size preserves the configured bitrate.
- Signed Release and eight offline tests passed. No remaining cycleFormat calls. On-device picker interaction still needs a visual check.
- Installed resolution picker on the paired iPhone and verified the app listing. No capture or encoder changes in this step.
- 4:2:2 check. Existing HEVC Log uses Main10 and P010. ProRes uses 10-bit 4:2:2 only when supported. Test hardware HEVC Main42210 and ProRes from generated frames, including encoded stream metadata.
- Hardware-only VideoToolbox encoded 10-bit 4:2:2 HEVC at all five sizes (hvcC profile 4 chroma 2 depths 10/10). Hardware ProRes sessions failed with -12908. Restored normal app. Check temporary movie with generated frames.
- AVAssetWriter.canApply rejected Main42210 with A14 writer settings at both open-gate sizes. Main10 controls completed. Test compressed sample passthrough next.
- Verified hardware HEVC 422 10-bit passthrough in both open-gate MOV sizes with 120/120 synthetic samples each. Removed temporary movies and restored 2.3.2 (70). Shipping HEVC stays 420 pending integration and sustained live tests. See EXPERIMENTS.md.
- Added Main42210 compressed passthrough with bounded queues, stream format guard and final drain. Chroma switch in Codec & Bitrate. User requested installation before sustained testing.
- Extended native Metal packing to full-height chroma. First compile needed an iOS 17.4 hardware selection guard. Added it before rebuilding.
- Signed Release passed signature verification and installed on iPhone 12 Pro as 2.3.2 (70). HEVC Log defaults to 422 on this model. User requested install only. Live 1× and 2× sustained cadence, quality and A/V sync remain unverified.
- Found auto lock could reapply rounded WB through manual exposure updates. Preserved lens-specific gains on record, control lock and Auto off. Added stale-write guard and convergence check. Building and testing now.
- AWB Release signature and diff checks passed. Standalone Swift assertions passed for stability, drift, hardware adjustment, lens changes, invalid samples and gaps. XCTest runner unavailable in bare Swift. No device install or neutral-target measurements yet.
- Replaced the single chroma toggle with two direct choices inside the existing 44 pt header, keeping Close at the right edge. Checking Release and offline Metal regressions.
- Chroma selector signed Release passed and existing Metal test passed 56 fused and 48 fallback comparisons. Extended full-resolution packing comparisons to include 422 for both Log curves and orientations.
- Offline Metal passed all eight 4032×3024 packing comparisons. See EXPERIMENTS.md. No phone installation or live recording in this step. Sustained 422 capture and on-device selector layout remain open.
- User confirmed HEVC 4:2:2 recording works on the installed iPhone 12 Pro build. The newer chroma selector and AWB changes remain local. Sustained 4K Open Gate 24 fps and A/V sync on both lenses remain unmeasured for 4:2:2.
- Updated the camera HUD short label to APPLE LOG 2. The single-line pill sizes to its content. Profile encoding and filenames unchanged.
- Signed Release verified for installation with the new label, chroma selector and AWB fixes.
- First installation blocked by iOS device lock (10003). Retry once unlocked.
- Verified the Apple Log 2 label in Swift. Installed signed Release on the unlocked iPhone 12 Pro and confirmed the app listing. No live recording tests during this update.
- Replaced the two chroma choices with one cycling tile beside Codec and Bitrate. Preserved the saved preference and recording lock. Checking signed Release.
- Cycling chroma UI passed signed Release build, signature verification and diff checks. No installation or phone layout check for this revision.
- Installed the signed cycling chroma build on the paired iPhone 12 Pro and verified the app listing. No recording or visual test during installation.
- Prepared 2.4.0 (71). Replaced audio array shifts with fixed-capacity queues, reused timing storage, removed redundant Log metadata writes and unused AWB flag. Validating before publication.
- Build 71 unsigned clean Release passed package validation. Eleven standalone tests, offline Metal and queue benchmark completed. See EXPERIMENTS.md. Release SHA-256 5e7af1b238175fbd2fd0d275d9fc5cbca2a42dca6c1655843e1685b919ca371e.
- Published v2.4.0 (71) at 4830634 on GitHub. Verified main and tag at release time and compared the public IPA download byte for byte with the local package. Remaining checks are sustained 4K HEVC 422 cadence and A/V sync.
- Signed Release compiled from sources matching v2.4.0. Verified signature and app and widget version 2.4.0 (71) for device installation.
- Installed and confirmed 2.4.0 (71) on the paired iPhone 12 Pro. No recording tests during installation.
- Added portrait orientation, clockwise MOV display transform and matching stereo orientation. Preview and focus gestures share sensor coordinates. Next verify portrait controls and track geometry.
- Added a portrait HUD with bottom shutter, horizontal monitoring tools, adaptive deck and portrait resolution labels. Building the signed Release.
- Signed Release build and signature verification passed. Built plist supports upright portrait and both landscapes. All ten synthetic track checks passed. See [portrait movie geometry](EXPERIMENTS.md#portrait-movie-geometry). No device installation or live testing.
- Documented portrait recording and added rotation and stereo regression tests. Swift parsing and diff checks passed. XCTest suite not run. Next check portrait controls, focus alignment and playback on device.
- Installed the signed portrait build on iPhone 12 Pro and verified the device lists OwLens 2.4.0 (71). No live tests. Next verify portrait controls and playback.
- Added orientation lock beside remaining time before recording. Default landscape right, restore saved side or portrait, relock on background. Next verify build and mask selection.
- Signed Release verified. Added regression tests and README instructions. Initial temporary test extraction failed on the wrong input file, then all six isolated policy checks passed with stand-in enums. Swift test syntax and diff checks passed. No available simulator. Pending installation and physical rotation test.
- Verified the signed binary contains the orientation lock preference and installed it on iPhone 12 Pro. iOS lists OwLens 2.4.0 (71). Physical rotation and relock on reopening remain untested.
- Reinstall blocked by expired widget provisioning profile. Retrying with automatic signing.
- First rebuild reported missing Metal compiler. Verified xcrun metal now resolves the installed toolchain. Retrying.
- Signed Release rebuilt and installed on iPhone 12 Pro. Verified iOS app listing. No live tests.
- Patched OrientationLock and RootView to hold the current interface orientation while recording or saving when rotation is unlocked, restoring automatic rotation afterward without overwriting the saved lock preference. Locking on background while temporarily held saves the current orientation.
- Prepared 2.4.1 (72). Verified 11 regression tests, 3 portrait/orientation-lock/stereo tests, and offline Metal parity checks. Clean unsigned Release IPA passed plist, arm64, unsigned, Metal library, and zip checks. Release SHA-256 `a22012f3ea446f925f8dcfc67ca8ae8746b30be923d94b61c81e63af0e29dc87`.
- Published v2.4.1 (72) at 2072138 on GitHub. Verified main and tag and compared the public IPA download byte for byte with the local package. Remaining checks are live portrait controls, focus alignment, orientation relock, stereo direction, and sustained 4K HEVC 422 cadence and A/V sync.
- Installed signed Release 2.4.1 (72) on the paired iPhone 12 Pro and verified the app listing.
- Added preview-only 3D `.cube` LUT support (`CubeLUT.swift`, `displayFragment` 3D LUT sampling with `DOMAIN_MIN`/`DOMAIN_MAX` and intensity blend, `CameraPreviewView` placeholder binding, `CameraViewModel` library/import/delete/input-space controls, and `PREVIEW LUT` drawer on the existing left-rail `709` button). Recordings remain untouched. Passed offline Metal parity checks, `CubeLUT` parsing/upload tests, Metal GPU 3D LUT sampling check, and unsigned iOS Release build. Next: install and test live `.cube` import and preview on device.
- Replaced LUT chips and inline trash icon with anchored scrollable `ACTIVE` and `OPTIONS` dropdowns (multi-file `.cube` import, recursive folder import, remove selected, remove all). Removed the preview-only helper caption.
- Diagnosed slow folder import on iPhone (22 × 65³ `.cube` files, ~140 MB of text) and missing synchronous security-scoped access / `NSFileCoordinator`. Replaced the parser with a fast UTF-8 byte scanner (24.3 ms for 7.4 MB `65³` on Mac), compact `.lutbin` binary caching (2.20 MB, 0.13 ms decode, 1.29 ms GPU upload), UTF-8 BOM stripping, and live `Importing X/Y…` progress.
- Installed signed Release with the fast LUT pipeline on the paired iPhone 12 Pro.
- Prepared 2.4.2 (73). Verified 11 regression tests, 3 `CubeLUT` unit tests, offline Metal parity checks, and clean unsigned Release IPA packaging (plist, arm64, unsigned, Metal library, zip). Release SHA-256 `6cd9c1fd7b6c172ebdf7604e3230d927e089f83a4501b86e8420a8d7ef9e68d7`.
