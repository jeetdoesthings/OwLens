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
