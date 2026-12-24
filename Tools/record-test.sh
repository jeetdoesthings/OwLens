#!/bin/bash
# Run against an installed DEBUG build with camera/mic access, on a prepared device.
set -eu
: "${UDID:?Set UDID to the test iPhone}"
out=${1:?Specify a new output prefix}
shift
mkdir -p "$(dirname "$out")"
[[ ! -e "$out.log" && ! -e "$out.json" ]] || exit 2
device() { xcrun devicectl device "$@" --device "$UDID" --timeout 20; }
copy_report() {
    device copy from --domain-type appDataContainer --domain-identifier com.owlens.app \
      --source Library/Caches/OwLens-performance.json --destination "$1"
}
previous=$(mktemp -d)
trap 'rm -f "$previous/prior.json"; rmdir "$previous"' EXIT
copy_report "$previous/prior.json" >/dev/null 2>&1 || true
xcrun devicectl device process launch --device "$UDID" --terminate-existing --console \
    -- com.owlens.app -OwLensLiveCopyTest -OwLensGuardedTest "$@" > "$out.log" 2>&1 &
console=$!
for ((i=0;i<210;i++)); do
    if grep -Eq '\[LiveCopyTest\] (END .*saving=false|ABORT)' "$out.log"; then
        pid=$(device info processes | awk '/\/OwLens.app\/OwLens[[:space:]]*$/ {print $1;exit}')
        if [[ "$pid" =~ ^[0-9]+$ ]]; then device process terminate --pid "$pid"; fi
        grep 'LiveCopyTest' "$out.log"
        grep -q 'END .*saving=false' "$out.log" || exit 3
        copy_report "$out.json"
        python3 - "$out.json" "$previous/prior.json" "$@" <<'PY'
import json,sys,pathlib
r=json.load(open(sys.argv[1]))
if pathlib.Path(sys.argv[2]).exists() and json.load(open(sys.argv[2]))['file']==r['file']:
    sys.exit("Stale performance report")
if r.get("error") or not r.get("media"):
    sys.exit("Recording failed: " + (r.get("error") or "missing media report"))
for group,keys in [('capture','lens copyMethods unlockedRequests sensorSlotP95Ms copyP50Ms leadInFailures photoErrors finishErrors peakSensorRequests'),('processing','packingMethods gpuExecutionP50Ms processingWallP95Ms'),('writer','uniqueFPS heldFrames audioDrops writerDrops'),('media','audioEndMinusVideoMs videoBitDepth'),('energy','startThermalState endThermalState')]:
    print(group,*(k+'='+str(r[group].get(k)) for k in keys.split()))
args = set(sys.argv[3:])
expected_lens = ('UltraWide' if '-OwLensTestUltrawide' in args else
                 'Telephoto' if '-OwLensTestTelephoto' in args else 'WideAngle')
if r['capture']['lens'] != 'AVCaptureDeviceTypeBuiltIn' + expected_lens + 'Camera':
    sys.exit("Wrong lens")
if int(r['capture']['unlockedRequests']):
    sys.exit("Unstable 24 fps lock during capture")
for key in ('activeVideoMinFrameDuration', 'activeVideoMaxFrameDuration'):
    if not abs(float(r['capture'][key]) - 1/24) < 1e-6:
        sys.exit("Sensor did not hold the 24 fps setting")
media = r['media']
native = '-OwLensTestNative' in args
expected_size = (4032, 3024) if native else ((1920, 1080) if '-OwLensTestHD' in args else (2016, 1512))
if native and (int(r['capture']['rawWidth']) < 4032 or int(r['capture']['rawHeight']) < 3024):
    sys.exit('Insufficient native Bayer dimensions')
curve = 'AppleLog2' if '-OwLensTestAppleLog' in args else 'SLog3'
if ((media['videoWidth'], media['videoHeight']) != expected_size or curve not in r['file']
        or media['videoCodec'] != 'hvc1' or media['videoBitDepth'] != 10
        or media['videoDurationSeconds'] < (60 if '-OwLensSustainedTest' in args else 19)):
    sys.exit("Mismatched or incomplete test clip")
for group, keys in [('capture', 'leadInFailures photoErrors finishErrors copyFailures'),
                    ('processing', 'gpuFailures writerQueueDrops audioQueueOverflows'),
                    ('writer', 'audioDrops writerDrops slotCollisionDrops')]:
    if any(int(r[group][k]) for k in keys.split()):
        sys.exit("Review errors in " + group)
if r['error'] or not r['embeddedMotionVerified'] or r['rawQueueDrops']:
    sys.exit("Review recording integrity")
if expected_lens in ('WideAngle', 'Telephoto'):
    capture, writer = r['capture'], r['writer']
    frames = int(writer['uniqueFrames'])
    if (int(capture['exposureGaps']) or int(writer['heldFrames']) or
            any(int(capture[k]) != frames for k in ('requested', 'photoCallbacks', 'rawDelivered')) or
            abs(media['videoDurationSeconds'] * 24 - frames) > 0.001):
        sys.exit("Wide/telephoto capture did not deliver 24 fresh frames per second")
    if media.get('avBoundaryWarning'):
        sys.exit("Audio/video boundary mismatch")
PY
        if grep -E 'RAW request [0-9]+ failed|didFinishCaptureFor error|Missing pixel buffer or unexpected processed photo' "$out.log"; then
            echo "RAW error during preview, startup or recording" >&2
            exit 4
        fi
        exit 0
    fi
    kill -0 "$console" 2>/dev/null || { tail "$out.log"; exit 1; }
    sleep 1
done
echo "Timed out. Check phone for unfinished save." >&2
exit 1
