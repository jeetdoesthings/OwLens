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
