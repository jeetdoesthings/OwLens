# OwLens Build 69 experiments

Base: v2.3.0 (Build 67). Working branch: `experiment/build69`.

## Dimming preference

The screen dimming switch now remembers ON/OFF across launches independently of the camera's Remember Settings switch. OwLens restores the previous system brightness when it becomes inactive and reapplies the 15% cap when the camera returns. Changing brightness externally while the dimming feature owns it disables the preference, preserving the user's adjustment.

## Fused LOG + HEVC 4:2:0 packing

The experimental Metal kernel computes LOG and 10-bit 4:2:0 packing in one dispatch. It is **disabled by default**, and entirely excluded from release Swift code. For a locally run DEBUG camera build, add the launch argument `-OwLensFusedLogPacking` in Xcode's Run scheme. Unsupported format/geometry and resource setup failure fall back to the original path. A failed fused GPU command prevents future fused submissions in that process.

Before treating this as a production optimization, run `testFusedLogPackingRegression` on a physical iPhone with an independent **Build 67** Metal library at the test app's Caches path `OwLens-Build67-reference.metallib`. The test checks full packed 10-bit planes and LOG half-floats (including clipping alpha) against that frozen library and reports interleaved GPU timings. It deliberately fails if the independent library is missing. Check real RAW capture FPS, dropped frames, GPU failures and heat with the same camera settings before/after, not just GPU timings.

## Additional isolated experiments

The compact crop/ROI kernel and its same-frame fallback are in `/log/OwLens-experiment` (`experiment/compact-metal`), with opt-in benchmark tests and no default live-camera changes. The bounded camera-owned RAW buffer lease and capture latency instrumentation remain in `/log/OwLens-latency`. The lease must stay off until real camera tests show it does not starve AVFoundation RAW capture; the earlier Build 68 capture regression means synthetic lease tests alone are insufficient.

`testFullSizeRAWCopyBenchmark` in Build 69 is an independent device-only microbenchmark for full 4032×3024 Bayer buffers: CPU lock/memcpy/unlock versus Metal IOSurface blit, with row-wise visible-byte equality checks, alternating test order, and median/p95 wall-clock statistics. This changes no production camera copy logic.


## Device test results — 2026-12-11

Physical iPhone 12 Pro / A14. Build 69 DEBUG, stable v2.3.0 processing path (fusion and compact ROI disabled). The full-size 4032x3024 14-bit Bayer synthetic copy test passed all 44 visible-byte comparisons plus a separate check of the actual CPU candidate helper. Initial isolated medians CPU 1.387 ms, GPU 5.728 ms; repeated medians CPU 1.364 ms, GPU 5.094 ms. These are warm synthetic IOSurfaces, not camera buffers.

The DEBUG-only `-OwLensCPUCopy` flag tries a bounded, format/stride-checked CPU memcpy into the same owned buffer pool, then falls back to the original synchronous GPU blit (and original CPU fallback). No camera-owned surface lease or pacing changes. Reports include the actual copy method counts. `-OwLensLiveCopyTest` explicitly requests one approximately 10-second normal recording; optional `-OwLensTestUltrawide` / `-OwLensTestTelephoto` select a test lens. The harness does not overwrite remembered camera configuration. Do not pass the live-test flag during ordinary use.

Live recordings: 2016x1512 Open Gate, S-Log3, HEVC 10-bit, 50 Mbps, 24 Hz target, 1/48 s exposure, AAC stereo; GPU then CPU on each lens, one pair per lens. Reports and console logs are local under `artifacts/benchmarks/` (`live-*-1.json`, `live-*-1.log`).

| Lens | GPU mean copy ms | CPU mean copy ms | Copy reduction | GPU / CPU unique FPS | GPU / CPU held frames | GPU / CPU mean GPU processing ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1x | 8.245 | 4.892 | 40.7% | 24.00 / 24.00 | 0 / 0 | 19.55 / 19.44 |
| 0.5x | 7.945 | 5.214 | 34.4% | 17.90 / 18.00 | 62 / 61 | 17.98 / 17.97 |
| 2x | 6.590 | 5.001 | 24.1% | 23.90 / 23.90 | 1 / 1 | 27.94 / 31.50 |

All six saved successfully with verified embedded motion, 10-bit video, no RAW queue drops, copy failures, GPU failures, writer drops or audio drops. All 665 CPU-candidate frames used that path with no fallback; GPU baseline used GPU for all 660 delivered frames. Telephoto GPU run logged one in-recording photo/finish error pair (-11800), CPU none; ultrawide had startup capture errors in console before tagged recording (zero tagged photo/finish errors in both reports). Ultrawide sensor release averaged ~161/162 ms; unique FPS remained effectively unchanged despite faster copies. This supports a capture-side limitation, not a demonstrated specific hardware limit. Telephoto CPU run started at serious thermal state (2), GPU run fair (1); not a controlled GPU timing or energy comparison. External power observed throughout; ultrawide brightness differed 70%/65%; battery savings cannot be inferred. One pair per lens is preliminary, not a production acceptance test. Do not enable CPU-copy by default until repeated thermally matched and sustained recording tests pass.

Independent parity tests used both a separately compiled v2.3.0 shader and the actual published Build 67 release IPA metallib. Fused packing failed Apple Log 2 CFA=2 variant=4; compact ROI failed Apple Log 2 CFA=0 variant=0. Both remain disabled; identify exact differing plane/pixels and isolate same-library baseline comparisons before changing color math or accepting tolerances. No performance benefit established for either. Dimming preference persistence XCTest passed; physical brightness lifecycle still requires a manual relaunch check.


### Detailed parity investigation (2026-12-11)

* CPU candidate regression `testCPUCopyCandidateRejectsIncompatibleBuffersAndPreservesPadding` passed on iPhone 12 Pro for all four 14-bit Bayer formats, different row strides, untouched padding and rejection of incompatible buffers.
* Fused packing: actual released Build67 reference and same-library unfused control were byte-identical; repeated control deterministic. Apple Log 2 CFA2 variant4 (256x192 binned native) differed at exactly one Cr word (54,70), code 519 stable versus 520 fused. All 49,152 Y and all 12,288 Cb words, and every R/G/B/A half word matched. See `artifacts/benchmarks/Fusion-diagnostics-69.log`. This isolates the observed divergence to chroma packing, not the LOG output. The matrix stops at its first failure; this is not a bound on other cases.
* Compact ROI: independent and same-library stable scene controls exact; Apple Log 2 CFA0 variant0 (256x144 aligned crop from 512x384, scene ROI 512x320 at 0,32) has 16 scene half-word differences (R6/G6/B4, each 1 ULP), and one final LOG G difference of 0.00048828125. All packed Y/Cb/Cr and alpha exact for this case. See `../OwLens-experiment/artifacts/benchmarks/Compact-diagnostics-67.log`. This isolates the observed divergence to compact scene generation; full matrix still required.

* Fusion fix `bc8d183`: explicit nested FMA luma and left-weighted chroma accumulation matched stable rounding. Device strict regression PASSED: 52 fused + 48 fallback comparisons, exact packed output and RGBA16Float against release Build67. Interleaved synthetic medians (unfused → fused ms, thermal state 2): 4032x3024 unbinned 20.9265→17.7001 (-15.4%); 2016x1512 binned 9.7928→8.3598 (-14.6%); 1920x1080 unbinned 13.4404→17.8510 (+32.8%); 2016x1512 zoom1.5 unbinned 12.2221→14.2594 (+16.7%). No blanket enablement; repeat cooler and with live recording, select only demonstrably beneficial geometries. See `artifacts/benchmarks/Fusion-order-fix.log`.
* Compact trial `0866bae` in compact branch aligned full-coordinate geometry and destination offset; same 16 scene and one final LOG half-word differences persisted, packed output still exact in first case. The attempted correction is insufficient. Leave compact disabled; further numerical analysis needed. See `../OwLens-experiment/artifacts/benchmarks/Compact-geometry-fix.log`.


### Combined selective experiment

DEBUG-only `-OwLensCombinedExperiment` enables the checked CPU-first copy with its existing fallback, and permits fused packing only on iPhone13,3 at exact native scene size, 1:1 crop scale and half-pixel start, 10-bit 4:2:0 non-linear output. Eligible measured geometries are binned 2016x1512 and unbinned 4032x3024. All other geometries stay unfused. Standard launch and Release remain baseline. `packingMethods` in recording processing report counts completed and failed GPU dispatch paths. `-OwLensLiveCopyTest -OwLensSustainedTest` requests up to 60 seconds with a guard against starting at serious/critical thermal state and stops when pressure reaches serious. User settings persistence remains suppressed for the explicit test harness.

Device `Combined-policy.log`: selective policy regression and frozen Build67 fusion regression both passed. 100 exact cases. Interleaved GPU medians at thermal state 2 (unfused→fused ms): native full 20.994→17.784; binned Open Gate 9.714→8.343; 1080p crop 12.778→18.476; 1.5x crop 12.199→14.022. No sustained clip recorded: baseline launch `combined-sustained-baseline.log` aborted before record at thermal=2. App terminated to stop preview workload. No battery estimate; USB external power and elevated thermal state invalidate energy comparison. Next: cool phone, repeat baseline/candidate at matching nominal/fair start thermal states and settings, preserve each report and verify actual packing/copy counts and output media. Unplug for battery measurement with sufficiently long matched runs.


### Sustained retry (2026-12-11)

Ultrawide baseline completed 61.04 s at nominal thermal state; candidate completed 43.71 s and saved normally after its thermal cutoff (started fair, stopped serious). Baseline→candidate: unique FPS 17.61→17.80; mean copy 8.218→5.361 ms (-34.8%); max copy 14.656→8.900 ms; mean processing 18.423→18.270 ms; sensor release 167.84→166.84 ms; unique frames 1075→778; held frames 390→271. Both had zero tagged capture/copy/RAW queue/GPU/writer/audio drops or errors and verified motion, 10-bit HEVC, audio end alignment ~-0.021 ms. Startup capture error pairs appeared in console, outside tagged capture stats. Candidate used CPU copy for all 778 frames but packingMethods=baseline=778: actual ultrawide RAW width 4224 (not nominal 4032) with height 3024 means a binned 2112x1512 scene and a 2016x1512 center crop. The selective guard correctly excluded this geometry. Main/telephoto actually deliver 4032x3024 but normally process unbinned for Open Gate, another untested full-size output geometry. No real-camera fused-dispatch validation yet. Both runs observed USB power; initial thermal/brightness differed, so no thermal/battery conclusions or causal FPS claim. Logs/reports `combined-sustained-{baseline,candidate}-2.{log,json}`. Closed camera after cutoff. Expanded strict reference benchmark with actual 4224x3024 binned and 4032x3024 unbinned 2016x1512 cases for both LOG curves (104 total cases); source review and diff check only, build/device run pending. Guard unchanged. Mac free storage ~1.7 GiB at 100% displayed capacity; avoid extra build/test artifacts until space is available.


### Actual geometry validation (2026-12-12)

Expanded 104-case frozen Build67 reference regression PASSED on physical A14 (56 fused, 48 fallback). All packed words and RGBA16Float exact. Fair thermal state synthetic median GPU command execution ms: actual ultrawide 4224x3024 binned to 2112x1512 then 2016x1512 crop, S-Log3 10.8005→9.5092 (-11.96%), Apple Log2 10.5096→9.5644 (-8.99%). Actual main/tele 4032x3024 unbinned to 2016x1512: S-Log3 16.6581→18.6945 (+12.22%), Apple Log2 15.9839→18.3939 (+15.08%); leave unfused. Native binned 4032x3024→2016x1512 mixed across runs (latest 8.998→9.102), so now excluded. Full native 4032x3024 remains eligible (latest 21.485→18.185). Selective guard now admits exactly 2112x1512 scene→2016x1512 with unit scale, center startX=48.5/startY=0.5, rawBinScale=2, on iPhone13,3 with either LOG curve and 420; policy XCTest passed. No changes to production defaults.

Guarded 20-second live A/B on physical ultrawide S-Log3 Open Gate 50Mbps, 1/48s, 24 Hz. Baseline 20.4167 s, candidate 20.2917 s; both fair throughout, brightness 0.75, USB power observed, 85% battery. Baseline GPU copies=362, packing baseline=362; candidate CPU copies=365, fused packing=365, no fallback. Mean copy 8.0096→5.3016 ms (-33.81%); max copy 14.9152→8.6380 (-42.09%); mean processing wall time 18.5928→17.8031 (-4.25%), max 42.5774→26.5181 (-37.72%); unique FPS 17.7306→17.9877 (+1.45%); held 128→122. Both saved 10-bit HEVC with verified motion, no copy/RAW queue/GPU/writer/audio drops. Baseline one tagged photo/finish error pair, candidate none. Audio end minus video baseline -0.021 ms, candidate -21.167 ms (under one 24fps frame); no audio drop, not exact same end time. Mean sensor release 165.57→165.66 ms unchanged. One sequential pair, not proof of FPS or thermal benefit. Apple Log2 exact synthetic parity, live recording still pending. Longer matched combined tests and unplugged battery testing remain pending. App closed after final clip; normal launch remains stable. Reports: Actual-geometry.log, Actual-geometry-policy.log and Actual-geometry-live-{baseline,combined}.{log,json}. Storage restored to ~16GiB free.


### Main/telephoto optimization investigation (2026-12-12)

The actual 4032x3024 unbinned -> 2016x1512 geometry is shared by main and telephoto. A14 tile sweep (12 variants per LOG curve, 6 interleaved timings each, exact packed and RGBA comparison against frozen-reference-verified control) passed all 24 candidate comparisons. At thermal state 2, S-Log3 default two-pass 15.9133 ms, best two-pass 8x16 15.7631 ms, best fused 16x4 17.2065 ms. Apple Log2 default two-pass 15.8465 ms, best two-pass 8x16 15.7749 ms, best fused 32x2 17.2644 ms. Differences of <1% among best two-pass and default are not compelling. No blanket fusion or tile override. See Tile-sweep.log. Repeated suite also showed ultrawide Apple Log2 fusion slower on one run, so its performance remains workload/clock dependent; do not promote globally.

New DEBUG-only test-selectable cropAndEncodeLogAligned2xExperiment specializes exact full-frame 2:1 downsampling, keeps original hardware bilinear sampling, explicit 4-texel clipping mask minimum, half-float boundary and LOG OETF. No live flag/default enablement. Optional PSO and exact geometry guard; baseline shader and packing unchanged. Eight extra full-size comparisons (2 LOG curves x flip x clipping) all byte-exact to actual published Build67 shader. 10 interleaved timing rounds per path: S-Log3 49.4763->46.5748 ms (-5.86%), Apple Log2 49.3888->46.4879 ms (-5.87%), thermal state 1. This run's absolute times were anomalously elevated (~3x earlier), despite reported fair state. Repeat under normal clock/thermal conditions before any live opt-in; not evidence of sustained live or battery gains. Full 104-case fusion regression passed again. See Aligned-crop.log and xcresult. Test flag restore added after device run; not recompiled yet. All production paths unchanged.

### 2026-12-13 — iPhone 12 Pro and offline validation

Physical device before final HUD and cache edits, Debug. The reference test now pins the SHA-256 of the published Build 67 library (526691fbc63dbc08a14a627f6239a49cf6deab4527e53b8b1fd749d26c4f7711). 43 tests passed, one older Build 60 comparison skipped for lack of its separate binary. Two runs passed 104 exact fusion/fallback comparisons and eight aligned crop comparisons each. At nominal pressure the aligned 2:1 GPU medians went from 16.245 to 16.046 ms and 16.648 to 15.496 ms for S-Log3, 15.635 to 15.174 and 15.677 to 15.394 ms for Apple Log 2. These small and variable gains require live tests. The original aligned benchmark only logged discrepancies. A mismatch now fails the test.

Both actual Bayer dimensions passed poisoned-buffer copy checks. First nominal run, isolated warm CPU versus GPU wall medians, 4032×3024 measured 1.482 versus 5.513 ms, 4224×3024 measured 1.683 versus 5.460 ms. The live CPU median was 5.125 ms for ultrawide. No measured energy savings.

Apple Log 2, Open Gate, 100 Mbps HEVC, 1/48 s, 0.5×, external power, nominal thermal state. CPU copy and fused packing were used on every delivered frame. Request counts refer to concurrent sensor slots.

| Slots | MOV seconds | Fresh / held | Fresh fps | Sensor slot p50 / p95 ms | Tagged photo errors | Processing wall p95 ms |
| --- | --- | --- | --- | --- | --- | --- |
| 3 | 20.375 | 367 / 122 | 18.012 | 165.75 / 181 | 0 | 22.25 |
| 4 | 16.542 | 297 / 100 | 17.955 | 221.375 / 233.75 | 2 | 24.125 |

Three-slot median submission to willCapture was 133.5 ms, to RAW callback 181.875 ms and to final callback 187.25 ms. Median GPU execution 16.25 ms, p99 24.75 ms. Untagged photo errors also appeared in console around startup. Four slots provided no measurable gain in this short test and were removed. The storage guard ended the second take early and blocked the main test. Keep the three-slot policy. No subsequent phone testing after switching to offline work.

Both original MOVs copied locally for inspection. Tools/inspect-recording.swift read 489 and 397 video samples, exact 24 fps timestamps with holds, 2016×1512 hvc1, 10-bit luma and chroma, 102.21 and 102.13 Mbps. AAC start offset zero and end one 48 kHz sample early on both. This measures boundaries only. Tools/inspect-camm.py checked 2038 and 1657 finite Type 2 gyro packets with maximum sample duration 10 ms. No audio, writer, GPU or RAW queue losses in the reports. Local evidence under artifacts/dec13 is excluded from commits.

The final source caches four IOSurface descriptors on the serial queue, removes unused rolling frame logging, and shows cumulative fresh FPS from accepted writer frames. It retains the production copy, processing and exposure policies. CPU, fusion, compact and aligned paths remain experimental. Debug and unsigned Release builds compiled. New counter and percentile math ran on the Mac. Final device UI and physical recording validation remain outstanding.

#### Reproduction

* Run Tools/offline-metal.sh from this checkout to compare against the Build 67 shader source compiled for macOS. The Mac fixture initially differed for about half the RGB words due to the register versus texture conversion. The Mac-only OWLENS_MAC_TEXTURE_RTZ variant matched all 104 comparisons and the expanded 40 aligned cases. NATIVE_CAST=1 reproduces the failure on this host. This does not establish iOS binary equivalence.
* For device tests put the pinned release library at Library/Caches/OwLens-Build67-reference.metallib in the app container. The 40-case expanded aligned suite still needs the physical device. Keep the older Build 60 oracle separate.
* With an installed debug build and a prepared, unlocked test phone, set UDID and run Tools/record-test.sh with a fresh output prefix, then optional -OwLensTestUltrawide or -OwLensTestTelephoto (default main), -OwLensTestAppleLog, -OwLensTestHD, -OwLensCPUCopy, -OwLensCombinedExperiment, -OwLensTestAlignedCrop or -OwLensSustainedTest. Each run records camera and configured audio locally in Files. The harness fixes 100 Mbps, 24 fps, native zoom, ISO 100 within device limits and 180 degrees. It preflights the selected duration and stops under serious pressure. Control the lighting, focus, WB, brightness, microphone route and battery conditions between runs. Inspect actual dispatch counts and media before comparing.
* Pending gates include paired sustained and unplugged tests, codec and accessory coverage, interruptions, recovery and end-to-end sync. No promotion or publication until verified.

### 2026-12-13 — compact demosaic rounding on Apple silicon Mac

Reproduced Apple Log 2 CFA 0 variant 0 against Build 67 source compiled for macOS. The first fixture had 17 differing scene half words (4 R, 6 G, 7 B), one LOG G word and one Y code. The stable demosaic helper is shared across two entry points and emitted as an out-of-line function in the Metal compiler IR. The compact helper was inlined. Making the compact helper noinline restored exact comparisons twice on this Mac. The first arithmetic operation to diverge has not been isolated.

Run Tools/offline-metal.sh compact from the sibling OwLens-build69 checkout. All 75 comparisons passed with 51 compact dispatches, including separate fallback, recovery and texture-reuse checks. For 1080p unbinned, logical bytes per scene texture declined from 97,542,144 to 73,801,728. At 1.5× Open Gate zoom the compact allocation was 44,216,320 bytes. Binned 1080p was slower on both Mac runs. These counts exclude texture alignment and other GPU allocations. The device test build compiled. Keep compact off pending A14 binary-reference tests and on-device performance measurements.

### 2026-12-14 — iPhone 12 Pro recording comparisons

Device iPhone13,3, A14. Open Gate 2016×1512 HEVC Main10, 100 Mbps target, 24 fps, 180° shutter. Debug camera tests use a 20 second target. The initial lock is requested after choosing the lens via selectedFPS. The harness now requires both sensor frame-duration bounds to equal 1/24 for the final ten samples of the three second settling period. The report counts unlocked RAW requests and the runner fails if that count is nonzero. The static FPS label shows the selected file cadence. Actual fresh frames, holds and drops remain separate in reports.

The pinned Build 67 reference comparisons passed, including 40 aligned cases. The separate compact branch passed pixel comparisons but lost time on all measured A14 geometries. Unbinned HD went from 12.76 to 13.02 ms, binned HD from 10.06 to 10.47 ms and 1.5× Open Gate from 11.69 to 11.93 ms. Leave compact disabled.

S-Log3 initial runs had both duration limits at 1/24 at the last request. Per-request lock counting was added after these runs. Each GPU-copy baseline had one failed photo request. Main baseline ran at nominal pressure, the other five at fair. Each output had verified embedded motion, zero writer and audio drops, and 10-bit HEVC. Local logs and reports under artifacts/dec14 are excluded from Git.

| Run | Copy p50 / p95 ms | GPU p50 ms | Processing p95 ms | Fresh fps | Holds |
| --- | --- | --- | --- | --- | --- |
| Main GPU | 5.875 / 10.25 | 23.25 | 36.25 | 23.805 | 4 |
| Main CPU | 5 / 7 | 25.75 | 39.5 | 24 | 0 |
| Main CPU aligned | 5 / 6.5 | 25.75 | 35.375 | 23.951 | 1 |
| Ultra GPU | 7.625 / 11.875 | 16.25 | 25.125 | 17.889 | 124 |
| Ultra CPU | 5.125 / 6.875 | 16.375 | 23.375 | 18.012 | 122 |
| Ultra CPU fused | 5.125 / 7 | 16.375 | 24.625 | 17.963 | 123 |

Reproduce with Tools/record-test.sh and a new prefix. Without flags the test uses the original GPU copy. Use -OwLensTestDefaults for release policy or -OwLensInterleave on iPhone13,3 for alternating blocks of six RAW callbacks per copy method and twelve encoded submissions per shader. Inspect the actual dispatch counts. These are stage comparisons and cannot attribute a whole clip's fresh rate to either method. Keep the phone cool and check storage between trials. Interrupted, overheated and incomplete runs are excluded.

The later interleaved runs had zero unlocked requests across 1,345 submissions. The two paths shared the same recording settings. Timing distributions use 0.125 ms bins. p95 is the slow-frame measure for this comparison.

| Lens and curve | GPU → CPU copy p50 ms | GPU → CPU copy p95 ms | Standard → candidate processing p95 ms | Fresh fps | Failed photo requests |
| --- | --- | --- | --- | --- | --- |
| 1× Apple Log 2 | 5.125 → 5.5 | 10.875 → 8 | 45.375 → 43.25 aligned | 23.902 | 1 |
| 2× S-Log3 | 5.75 → 5.25 | 9.5 → 7.75 | 53.875 → 46.5 aligned | 23.804 | 2 |
| 0.5× Apple Log 2 | 7.25 → 5.25 | 10.75 → 7.125 | 23.875 → 23.5 fused | 17.976 | 0 |

Enable checked CPU copies on iPhone13,3 for tagged recording requests with 4032×3024 or 4224×3024 14-bit Bayer buffers. Fall back to the existing GPU path if the CPU copy is unavailable. Visible bytes matched in both full-size tests. The copy p95 improved by 18–34% on all three lenses. Apple Log 2 main median copy regressed by 0.375 ms, while its p99 fell from 22.375 to 10.25 ms. Favor the tail for the 41.67 ms frame budget. No sustained FPS, battery or thermal benefit established. Leave both shader candidates off given mixed medians and capture failures. No sensor, RAW quality, encoder or audio changes.

The 2× default run had 23.658 fresh fps and three camera errors. Two additional 2× runs stopped early under thermal pressure. One failed with Disk Full. Subsequent testing resumed after space was freed. Repeated thermal cutoffs prevented a complete six-way interleaved lens/curve matrix. Check the AVFoundation failures separately before publishing. All playable tests passed in-app media verification and were removed using temporary test-only cleanup. The failed recording and its motion file were verified by filename and digest before removal. No deletion harness ships.

### 2026-12-14 — request overlap and fresh frames on iPhone13,3

S-Log3 2016×1512, manual 180°, 24 fps lock checked on every submission, 100 Mbps HEVC Main10. The 1× and 2× baseline errors were AVFoundation -11800 with underlying OSStatus -12686. For gaps with preceding samples in the trace, RAW delivery for the request two positions earlier took 86–97 ms, longer than two frame intervals. The third request failed despite ready status. This correlation motivates capping concurrent sensor requests at two. These are short sequential trials at different thermal states.

| Run | Requests | Photo failures | Fresh frames | Held frames | Fresh fps |
| --- | --- | --- | --- | --- | --- |
| 1× baseline | 489 | 1 | 488 | 1 | 23.951 |
| 2× baseline | 488 | 4 | 484 | 3 | 23.852 |
| 1× two slots, timer retry | 486 | 0 | 486 | 2 | 23.902 |
| 2× two slots, timer retry | 486 | 0 | 486 | 2 | 23.902 |

Request limits alone did not satisfy the cadence test. The 2× trial needed 668 retry attempts. The next revision wakes blocked requests from sensor release, bounds retries by tick and session, isolates the recording clock and fetches capacity asynchronously. This revision compiled but remains unverified in live capture after audio activation and app interruptions. All four initial test clips were verified and removed. Tools/record-test.sh now rejects all four reports. Require new clean runs with -OwLensTestDefaults on main and -OwLensTestDefaults -OwLensTestTelephoto on telephoto, then repeat with -OwLensSustainedTest. Keep the 0.5× request policy unchanged.

### 2026-12-15 — iPhone 12 Pro wide and telephoto capture timing

The first RAW response sometimes carried an exposure from before the writer started. A timer running at exactly 1/24 second also drifted against the measured sensor period of approximately 41.66 ms. Both produced missing exposures even on runs with zero AVFoundation errors.

On iPhone13,3 wide and telephoto, keep the hardware duration lock and adjust the phase of request submission against photo timestamps. Ignore invalid and stale timestamps. Target 20 ms into the period with a 1 ms deadband and at most 2 ms correction per tick. Pause standby requests while preparing the writer, avoid reapplying manual settings at the transition, let previous deliveries finish, and use three preview requests before tagging recorded exposures. This costs approximately 125 ms of lead-in plus setup and any outstanding delivery delay. Stop preview requests during the recording tail and give pending RAW and queued frames up to one second total to reach processing before closing submissions. Keep the original drain behavior on other lenses and devices.

A first pair of optimized device tests with the new start timing, before extending the stop drain, locked 24 fps throughout. S-Log3, 2016×1512, HEVC Main10, 100 Mbps target, 180° shutter, default denoise. Wide recorded 849 fresh frames in 35.375 seconds at 100.54 Mbps. Telephoto recorded 848 in 35.333 seconds at 100.57 Mbps. Neither had capture errors, exposure gaps, holds or drops. Audio started together with video and ended within one 48 kHz sample. The storage estimate blocked 60-second runs.

Severe thermal throttling remains a limit. Subsequent 35-second Apple Log 2 trials under escalating or serious pressure delivered 19.43 and 18.51 fresh fps. The RAW ring overflowed 163 and 195 times. A longer stop drain cannot recover already discarded frames. These runs changed both temperature and curve, so they do not isolate the cost of Apple Log 2. No shader, bitrate, binning, denoise or resolution change was made to mask overload.

After the bounded stop drain, Xcode 27.3 optimized device tests used the default recording path and temporary DEBUG tracing and cleanup. Each run confirmed both 24 fps duration limits and zero unlocked requests. All four clips had zero exposure gaps, holds, camera errors, queue drops and writer drops. Each original had 10-bit HEVC at 2016×1512 with audio starting at video start and ending one 48 kHz sample earlier. Only verified benchmark recordings were removed.

| Profile | Lens | Fresh frames | Unique fps | Mbps | Thermal start → end |
| --- | --- | --- | --- | --- | --- |
| Apple Log 2 | 2× | 484 | 24 | 100.39 | nominal → nominal |
| Apple Log 2 | 1× | 481 | 24 | 100.25 | nominal → fair |
| S-Log3 | 1× | 483 | 24 | 100.85 | fair → serious |
| S-Log3 | 2× | 485 | 24 | 100.57 | serious → serious |

After removing instrumentation, 14 device tests passed including the 104 packed and RGBA comparisons against the frozen Build 67 reference. The fused candidate took 18.45 vs 15.90 ms for S-Log3 and 19.57 vs 16.35 ms for Apple Log 2 at the actual unbinned geometry. Kept the production shader. Signed Release 2.3.0 (69) installed. The short trials do not establish sustained thermal performance.

### 2026-12-15 — Build 70 candidate, source deb017d

Published v2.3.1 (69) from 83b4dfd before starting this pass. The downloaded unsigned IPA matched SHA-256 d7a64383b5dada5dc60842b31ed9af8ef101ac46e48b656019933f9cc3c779be.

| Phase | Work | Evidence |
| --- | --- | --- |
| 1 | Coalesce idle capacity checks on a utility task. Cancel stale reads before recording preflight. | Release compiled. Recording preflight retains its synchronous capacity check. |
| 2 | Suspend idle polling during recording, export and hidden HUD. Avoid scheduling hidden recording telemetry. | Release compiled. All 16 idle-monitor state combinations passed. Battery savings remain unmeasured. |
| 3 | Merge duplicate audio-device notifications, cancel delayed rechecks and suspend timers on interruption. | Release compiled. Microphone preference, audio timestamp, storage and recovery tests passed. Hardware route changes remain unverified. |
| 4 | Expand monitoring tap targets inside existing frames, name controls for VoiceOver and explain startup delays. | Release compiled. Manual touch and VoiceOver checks remain open. |
| 5 | Remove unrendered clock and legend, unused preview argument and redundant battery reads. | Release compiled. No source changes under Capture, Processing or Encoding compared with v2.3.1. |
| 6 | Clean signed Release, separate unsigned package, app and widget checks, full iPhone test suite. | 49 passed, 0 failed, 1 skipped. The independent Build 60 crop comparison needs its original library. 104 exact packed and RGBA comparisons passed on the phone against Build 67, and another 104 on Mac against the Build 67 source. |

Two live checks saw the app resign active before a recording began. The logs showed a 24 fps sensor lock followed by capture shutdown. Neither attempt produced a clip. The signed Release was installed and queried as 2.3.2 (70). The unsigned candidate SHA-256 is 8c2824dfdb2938f635e64e9c714cfb853947aa643076547a24fc6beed9e4f355.

Keep the candidate separate from the public release until foreground recording, repeated stops and lens switches, thermal endurance and real-world export checks are complete. Check original file timestamps and CAMM packets with Tools/inspect-recording.swift and Tools/inspect-camm.py. Compare battery usage unplugged under matched brightness, temperature, scene, duration and lens. Earlier build 69 results remain specific to that build.

### December 16 · Build 70 device spot checks

The iPhone 12 Pro held a locked 24 Hz sensor cadence in short DEBUG trials with default processing, S-Log3, open gate 2016×1512 and a 100 Mbps target. The storage guard prevented the 20-second runs. Only the benchmark duration was shortened for the telephoto retry. Both original files had 10-bit HEVC, zero audio start offset, uniform 1/24 s video timestamps and readable CAMM packets.

| Lens | Unique frames | Seconds | Mbps | Audio end minus video (ms) | Held frames |
|---|---:|---:|---:|---:|---:|
| 1× | 240 | 10.000 | 100.52 | −10.438 | 0 |
| 2× | 118 | 4.917 | 100.39 | −0.021 | 0 |

The wide console logged one RAW request failure (−11800 / −12686). The scoped recording counters reported 240 of 240 requests delivered and zero photo errors. Investigate transition requests separately before claiming error-free capture. These runs do not establish endurance, perceptual synchronization or sustained throughput. The signed Release was restored after testing.

### Phase 6 · RAW startup and lens timing on iPhone13,3

Wait for final standby callbacks before the first lead-in request. Cap overlapping warm-up requests at two, carry request spacing across timer replacement, and track failed lead-in IDs separately. Tools/record-test.sh now also fails on untagged RAW errors from the console. The earlier failure could have been in preview or warm-up. Its exact origin cannot be reconstructed from the original log.

The telephoto lens had 364 busy ticks and 716 retries in one run. Targeting 70% into a sensor period after repeated late callbacks still lost one exposure. Targeting 20% from preview reduced retries to four and busy ticks to two in the next test. Keep wide at 48%. The 0.5× policy, 24 Hz sensor lock, 180° exposure, full-resolution Bayer input, processing and encoder settings are unchanged. These sequential measurements have different thermal histories.

| Timing trial | Video seconds | Fresh / held | Sensor release p95 (ms) | Mbps |
|---|---:|---:|---:|---:|
| 2× original phase, startup changes | 22.17 | 530 / 2 | 86.125 | 100.45 |
| 2× late adjustment | 20.04 | 480 / 1 | 84.375 | 100.06 |
| 2× fixed 20% | 20.08 | 482 / 0 | 72.750 | 100.08 |
| 1× unchanged 48% | 20.17 | 484 / 0 | 44.750 | 100.38 |

The final two original movies were 2016×1512 HEVC Main10, S-Log3. Both started audio at video start. Audio ended 0.021 ms early on telephoto and 21.021 ms early on wide. One separate interrupted telephoto trial stopped after 0.38 s when the app went inactive and AVFoundation reported a finish error. Exclude interrupted clips from cadence measurements. The available disk budget limits individual clips, so a continuous 60-second test remains open.

#### Repeat checks and selection

The repeat wide run produced 505 unique frames in 21.04 s with zero holds, errors or audio drops. Telephoto at 20% delivered all 508 submitted requests, but missed two exposure intervals and held two frames in 21.25 s (23.906 unique fps). Its sensor-release p95 was 74.25 ms with six retries. An isolated 32% timing experiment had 49 retries, p95 of 79.875 ms and two holds in 460 slots. Retain 20% for the lower observed retry rate. These measurements do not establish sustained 24 fps on telephoto. All completed foreground trials after the startup changes had zero reported RAW failures.

Final on-device suite passed 50 tests, failed zero and skipped the unavailable Build 60 reference. The signed release configuration passed signature validation and was installed on the test device. All new test movies and their gyro sidecars were removed after inspection. The temporary benchmark harness was excluded from Release.

### Phase 6 sustained runs on iPhone13,3, December 16

Locked 24 fps before recording. Open Gate 2016×1512, S-Log3, 100 Mbps HEVC Main10. Inspected original MOV tracks and gyro data. Counts below use distinct delivered exposures and writer holds. The nominal MOV frame rate alone cannot establish capture cadence.

| Trial | Video seconds | Fresh / held | Result |
|---|---:|---:|---|
| Wide baseline | 60.458 | 1451 / 0 | 100.296 Mbps, audio starts aligned and ends one 48 kHz sample early |
| Telephoto baseline | 60.583 | 1453 / 1 | One exposure gap, 100.401 Mbps |
| Telephoto with request tracing | 56.417 | 1354 / 0 | Thermal stop. One preview request failed during startup |
| Telephoto waiting for final preview callbacks | 60.542 | 1452 / 1 | No RAW failures. Exposure interval doubled at index 3 |
| Telephoto with seven warm-up requests | 25.083 | 601 / 1 | Thermal stop. Exposure interval doubled at index 2 |

In the two traced gaps, requests were about 41 ms apart, but timestamps changed from about 52 ms behind submission to about 10 ms behind. The camera skipped one exposure at the transition. Longer warm-up increases tap-to-first-frame delay. The sustained test now reserves a second of extra runtime and requires at least 60 seconds of media. Keep thermal and space guards enabled.

#### Phase 6 revised startup

A 12-request telephoto warm-up trial was interrupted by loss of foreground at 4.875 s. It also exposed an 83 ms warm-up request interval while waiting for the final callback of an already released sensor slot. Retain the full standby drain before the first request, allow subsequent telephoto requests to use the normal recording limits, and use six warm-up requests. This reserves about 250 ms before the first tagged telephoto request, plus setup and preview drain time. The wide path retains three requests with bounded overlap. A cooler was attached during this sequence. Results apply to these test conditions.

| Lens | Seconds | Distinct frames | Holds | Sensor release p95 ms | Processing p95 ms | Mbps | Gyro packets | Thermal start and end |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 2× | 61.500 | 1476 | 0 | 73.125 | 34.750 | 100.016 | 6163 | fair → fair |
| 1× | 61.792 | 1483 | 0 | 44.625 | 35.625 | 100.226 | 6192 | nominal → nominal |
| 2× repeat | 61.417 | 1472 | 2 | 73.500 | 35.875 | 100.087 | 6155 | nominal → nominal |
| 2× three slots, rejected | 61.583 | 1473 | 5 | 74.375 | 35.125 | 100.094 | 6171 | nominal → nominal |

The two-slot repeat hit two expired retries and eight readiness deferrals with a 150.94 ms maximum release latency. A third slot removed sensor-busy ticks but increased readiness deferrals to 19 and expired retries to four. Every submitted request reached the writer in both trials. A held slot still fails the test.

The strict dispatch timer variant delivered 1482/1484 frames in 61.833 seconds. It saw 12 readiness deferrals, two expired ticks and no writer or audio drops. Keep the regular timer. Further work should isolate extended sensor release times and photo output readiness under identical conditions.

## LiDAR feasibility • iPhone 12 Pro
- Physical wide and telephoto exposed 55 formats each, zero with depth. At photo preset and 24 fps both offered Bayer (1919379252). Merely adding depth output to those physical inputs produced no active depth connection or callbacks.
- LiDAR virtual wide at photo preset reported Bayer and 23 depth callbacks (320×240) in one second. Explicitly selecting each of 35 depth-capable formats removed Bayer in this sweep.
- MultiCam paired telephoto with a 640×480 LiDAR source at locked 24 fps. First sweep stopped running after a hardware budget overrun. Repeat sweep checked 30 tele formats. 11 exceeded hardware cost 1 and 19 ran with live depth, active photo connection and no Bayer format. No 4032×3024 tele MultiCam format was available.

### 1× live A/B
Isolated optimized test copy, benchmark flags enabled. Same 24 fps lock, 100 Mbps S-Log3 open gate, physical wide vs builtInLiDARDepthCamera with AVCaptureDepthDataOutput. Temporary reports removed after summarizing results. Files inspected before removal. Each run captured 4032×3024 Bayer, encoded 2016×1512 HEVC Main 10 (10-bit verified), zero unlocked requests and zero photo/finish errors. Depth counts cover startRecording through stop request and include setup. No focus pulls or depth-based focus estimation.

| Run | Seconds | Unique frames | Held | Fresh fps | Mbps | Sensor slot p95 ms | Depth callbacks |
|---|---:|---:|---:|---:|---:|---:|---:|
| Wide 1 | 20.208 | 485 | 0 | 24.00 | 100.05 | 43.75 | 0 |
| LiDAR 1 | 20.125 | 483 | 0 | 24.00 | 100.75 | 45.13 | 488 |
| Wide 2 | 20.208 | 451 | 34 | 22.32 | 100.46 | 84.13 | 0 |
| LiDAR 2 | 20.167 | 439 | 45 | 21.77 | 100.94 | 84.13 | 488 |

Second pair had one writer drop each and 6 vs 10 exposure gaps. Same reported ISO 100.15, shutter 1/48, lens 1.0 and FoV 67.80°. Post-capture decode sampled every eighth luma pixel per axis, seconds 3–4. Mean luma 499.5 vs 436.1, temporal RMS delta 16.60 vs 3.74. Scene equivalence uncertain. Do not infer a LiDAR quality effect from these two clips.

## Native 4K Open Gate • iPhone 12 Pro, A14

Optimized test build with diagnostics enabled. Locked 24 fps, 180° shutter, ISO 100, S-Log3, 4032×3024 Bayer to 4032×3024 10-bit HEVC at a requested 150 Mbps. No external cooler. Existing thermal and storage stops remain. Counting distinct source frames from the writer and checking finalized media duration, dimensions, profile, A/V boundaries and capture counters. Reported freshness is based on source timestamps, not visual frame hashing.

| Path | Lens | Seconds | Fresh frames | Held | Fresh fps | RAW errors |
|---|---|---:|---:|---:|---:|---:|
| Separate Log and packing | 1× | 20.17 | 479 | 5 | 23.75 | 4 |
| Separate Log and packing | 2× | 20.08 | 480 | 2 | 23.90 | 0 |
| Fused with full monitor | 1× | 20.17 | 484 | 0 | 24.00 | 0 |
| Fused with full monitor | 2× | 20.12 | 476 | 7 | 23.65 | 0 |
| Fused with full monitor, thermal stop | 1× | 10.00 | 239 | 1 | 23.90 | 0 |
| Compact monitor | 2× | 61.54 | 1477 | 0 | 24.00 | 0 |
| Compact monitor | 1× | 61.75 | 1482 | 0 | 24.00 | 0 |

The initial sustained full-monitor attempt hit serious thermal state. Subsequent hot starts were blocked. Allowed idle cooling before the compact runs. Final wide and tele results at 149.86 and 149.95 Mbps had no exposure gaps, writer drops, audio drops or unlocks. End differences were under 0.03 ms. Final runs were separate, with one passing minute per lens. This does not establish unlimited take length, moving focus performance or all devices.

The compact path packs full-size P010 and produces only the monitoring surface at 2016×1512. Offline Metal tests against the Build 67 reference matched all active P010 bytes for 4032×3024 S-Log3 and Apple Log 2 in both orientations. This validates pre-compression parity on the Mac, not lossless HEVC or every scene. The test movies were removed after checks. Use Tools/record-test.sh with -OwLensTestDefaults -OwLensTestNative -OwLensSustainedTest and optionally -OwLensTestTelephoto to repeat with a diagnostic build.

### HEVC 10-bit 4:2:2 feasibility on iPhone 12 Pro

Hardware-only VideoToolbox single-frame output confirmed Main42210 at 4032×3024, 3840×2160, 2688×2016, 2016×1512 and 1920×1080. ProRes 422 and HQ hardware session creation returned -12908. AVAssetWriter.canApply rejected the 422 compression settings at both open-gate sizes. Main10 controls passed.

Passing compressed samples from VideoToolbox to AVAssetWriter with nil output settings succeeded. Generated four repeating patterns in 10-bit bi-planar buffers, 150 Mbps target, 24 fps timestamps, no frame reordering. Each MOV read back 120 samples in 5.0 seconds with zero timestamp mismatches. HEVC configuration showed profile 4, chroma 2 and 10/10 bits for 422, profile 2 and chroma 1 for 420. Throughput including finalization was 44.93 vs 47.08 fps at 4032×3024 and 94.38 vs 94.58 at 2016×1512 (422 vs 420). Local diagnostics in artifacts/chroma. Synthetic throughput excludes Bayer processing, preview, audio, sustained thermal load and real scene complexity. Verify chroma detail and Log tags on live output before enabling.

### Chroma selector and native packing verification

The signed Release compiled. Tools/offline-metal.sh passed all eight native comparisons on Mac. Both chroma layouts, both Log curves and both landscape orientations matched the two-pass reference byte for byte before compression. This does not measure live RAW cadence, compressed movie quality or A/V sync. The local iOS simulator runtime was unavailable.

### Build 71 release checks

The optimized Mac queue microbenchmark rotated a single NSObject reference 500,000 times per queue size. At depths 4, 256 and 1,024 the array took 7.72, 20.98 and 46.64 ms. The fixed ring took 4.89, 2.77 and 1.98 ms. These are single-run container measurements. They exclude capture, encoding and disk I/O. The queues reserve 1,280 optional reference slots combined and release packets as they drain.

Eleven standalone XCTest cases passed including wraparound, packet release, focus, resolution and WB stability. Offline Metal passed 56 fused and 48 fallback comparisons plus eight native packing checks. The clean Release package contains the arm64 app, widget and Metal library. Live sustained 4:2:2 recording and sync remain unverified for this build.

## Portrait movie geometry

Encoded three synthetic HEVC frames per MOV with the writer's transform and read the track back using AVURLAsset. All ten cases passed. Landscape retained the original raster and portrait swapped width and height with origin (0, 0) at 4032×3024, 3840×2160, 2688×2016, 2016×1512 and 1920×1080. This checks track geometry only. Live orientation, touch mapping and stereo direction still need device testing.
