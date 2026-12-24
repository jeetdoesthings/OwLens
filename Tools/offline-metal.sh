#!/bin/bash
# macOS smoke/parity check against Build 67 source, independent of the iOS binary gate.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-fusion}
case "$mode" in
    fusion) ;;
    compact) cd ../OwLens-experiment ;;
    *) echo "Usage: $0 [fusion|compact]" >&2; exit 2 ;;
esac
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
git show 8e9a4f2:OwLens/Processing/Debayer.metal > "$out/reference.metal"
for name in reference candidate; do
    src="$out/reference.metal"
    if [[ "$name" == candidate ]]; then src=OwLens/Processing/Debayer.metal; fi
    # Mac texture stores truncate on the test host. The iPhone uses the
    # unmodified conversion, validated separately with the release binary.
    flags=(-c)
    if [[ "$name" == candidate && "${NATIVE_CAST:-0}" != 1 ]]; then
        flags+=(-DOWLENS_MAC_TEXTURE_RTZ)
    fi
    xcrun -sdk macosx metal "${flags[@]}" -fmetal-math-mode=fast "$src" -o "$out/$name.air"
    xcrun -sdk macosx metallib "$out/$name.air" -o "$out/$name.metallib"
done
# Isolate platform-independent models from iOS-only acquisition and UI.
{
    echo 'import Foundation'
    echo 'enum DeviceCapabilities { static func hardwareMachineIdentifier() -> String { "Mac" } }'
    sed -n '/^struct DNGGainMap:/,/^\/\/ MARK: - NoiseProfile/p' OwLens/Capture/DeviceCapabilities.swift
    sed -n '/^struct StageTimings {/,/^}/p' OwLens/Capture/RawFrameBuffer.swift
    sed -n '/^struct ScopeData:/,/^}/p' OwLens/Processing/ScopeData.swift
} > "$out/Models.swift"
cat > "$out/main.swift" <<'SWIFT'
import Foundation
import Metal
guard let candidate = MetalPipeline(customLibraryURL: URL(fileURLWithPath: CommandLine.arguments[1])),
      let reference = MetalPipeline(customLibraryURL: URL(fileURLWithPath: CommandLine.arguments[2])) else { exit(2) }
#if !COMPACT
guard let device = MTLCreateSystemDefaultDevice(),
      let library = try? device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1])),
      candidate.runClippingOverlayRegression(testLibrary: library) else { exit(1) }
#endif
guard candidate.runSyntheticHotPixelTest(), candidate.runScopeSamplingRegression(),
      candidate.runDNGGainMapTest() else { exit(1) }
#if COMPACT
guard candidate.runCropRegionRegression(referencePipeline: reference, compactReference: true) else { exit(1) }
#else
guard candidate.runFusedLogPackingRegression(reference: reference) else { exit(1) }
#endif
SWIFT
sed '/^    static func runAutoExposureAndWBValidationTest()/,/^    }/d' OwLens/Processing/MetalPipelineSyntheticTests.swift > "$out/Synthetic.swift"
flags=(-O -D DEBUG)
if [[ "$mode" == compact ]]; then flags+=(-D COMPACT); fi
swiftc "${flags[@]}" "$out/main.swift" "$out/Models.swift" "$out/Synthetic.swift" OwLens/Processing/{MetalPipeline,LogCurve}.swift -o "$out/test"
"$out/test" "$out/candidate.metallib" "$out/reference.metallib"
