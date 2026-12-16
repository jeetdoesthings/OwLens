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
