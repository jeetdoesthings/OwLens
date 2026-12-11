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
