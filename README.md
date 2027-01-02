# OwLens

<img src="owlens-logo.png" width="128" height="128" alt="OwLens Logo" />

🦉 **OwLens** is a native iOS cinema camera that captures Bayer RAW still frames and processes them on the GPU into grading-friendly 10-bit Log video, with manual camera controls.

## What's new in v2.4.2

- Added preview-only 3D `.cube` LUT monitoring (recordings remain untouched Log) with support for `LOG` or `709` input space, `DOMAIN_MIN`/`DOMAIN_MAX`, and a `0–100%` strength slider.
- Replaced the left-rail `709` tap with the `PREVIEW LUT` drawer (long-press still quick-toggles on/off), featuring an anchored scrollable `ACTIVE` dropdown and an `OPTIONS` menu with multi-file `.cube` import, recursive folder import, remove selected, and remove all.
- Added a fast UTF-8 byte parser, compact `.lutbin` binary caching for instant LUT switching (including `65³` LUTs), UTF-8 BOM handling, `NSFileCoordinator` access for iCloud Drive/Files folders, and live `Importing X/Y…` progress.

The release passed 11 regression tests, 3 `CubeLUT` unit tests (including recursive folder import and Metal 3D texture upload), a GPU 3D LUT sampling test, and offline Metal parity checks. Live `65³` folder import was verified on iPhone 12 Pro; sustained 4K 4:2:2 cadence/sync still need on-device verification.

## What's new in v2.4.1

- Added portrait recording support (`3:4` Open Gate and `9:16` Vertical) using a clockwise MOV display transform that keeps native sensor dimensions and chroma sampling intact, with matching portrait stereo orientation and preview/focus coordinates.
- Added a portrait HUD with bottom shutter controls, horizontal monitoring tools, scaled exposure deck and portrait resolution labels.
- Added an orientation lock toggle beside remaining time (starts locked in landscape on first launch, remembers the last locked orientation and relocks on background).
- Automatically holds the current orientation while recording or saving when unlocked, then restores automatic rotation once idle.

The portrait movie transform passed ten synthetic track-geometry checks alongside the orientation-lock, stereo-orientation, 11 regression tests and offline Metal checks. Live portrait controls, focus alignment, orientation relock, stereo direction and sustained 4K 4:2:2 cadence/sync still need on-device verification.

## What's new in v2.4.0

- Choose a resolution directly, including 4032 × 3024 Open Gate on supported devices and lenses.
- Tap Chroma beside Codec and Bitrate to switch between 10-bit HEVC 4:2:0 and 4:2:2 on iOS 17.4 or later. Hardware support varies. Select 4:2:0 if the encoder is unavailable.
- Adjust manual focus during recording, set A/B focus marks and use the updated focus peaking display.
- Preserve exact Auto WB gains when locking and show Apple Log 2 in the viewfinder.
- Reduce audio buffering overhead and avoid redundant color metadata updates.

The release passed 11 focused tests and offline Metal comparisons. Sustained 4K 4:2:2 frame delivery and audio sync still need verification on both 1× and 2×. Hardware, temperature and focus changes can affect frame delivery.

## What's new in v2.3.2

- Improved RAW recording startup on iPhone 12 Pro. OwLens lets pending preview captures finish before changing camera settings and uses separate warm-up timing for 1× and 2×.
- Reduced idle work, improved microphone recovery after interruptions, and expanded monitoring controls’ tap targets and VoiceOver labels.
- Retained focus lock during recording, existing 0.5× behavior, and the 10-bit Log processing pipeline.

In iPhone 12 Pro tests at 2016×1512, S-Log3 and 100 Mbps HEVC Main10, 1× delivered 1,483 distinct frames in 61.79 seconds and 2× delivered 1,476 in 61.5 seconds. A repeat 2× run held two frames in 61.42 seconds. A phone cooler was used during the test sequence. See [test notes](https://github.com/jeetdoesthings/OwLens/blob/v2.3.2/EXPERIMENTS.md) for conditions and limitations.

## What's new in v2.3.1

- Improves RAW request timing on the iPhone 12 Pro main and telephoto cameras. Allows three preview requests to settle before recording and drains queued work at stop.
- Reduces unnecessary preview work when the phone is hot. Keeps the recording resolution, denoise and Log processing intact.
- Simplifies the recording timer by removing the FPS label.

Four short iPhone 12 Pro trials at 2016×1512 delivered 24 distinct fps in S-Log3 and Apple Log 2 on 1× and 2×. Sustained thermal throttling can still cause repeated frames. The 0.5× camera has a lower capture ceiling.

## What's new in v2.3.0

- Compact bookmark toggle below the record button remembers the last camera configuration across launches, with device-aware fallback. Turn it off to start with defaults next time, without changing the current shot.
- Choose AAC (default, lossy) or native Linear PCM (lossless) in the microphone drawer. PCM preserves the capture-delivered sample rate and precision rather than artificially expanding bit depth. Audio format is remembered only while memory is enabled.
- Separate stereo peak meters and clipping indication. Existing recording recovery and safe storage reserve remain intact.
- Recording RAW binning and defect correction retain the nominal lens-specific recipe across thermal states. Thermal pressure instead reduces viewfinder and monitoring work; critical temperature still stops and finalizes recording safely. Capture cadence, encoder configuration and motion metadata are unchanged.
- Reduce redundant clock polling, hidden audio-meter work, level sensor activity outside the active camera, and unnecessary scope and HUD updates. Power savings and sustained recording throughput require physical-device measurement.
- Efficient cropped/zoomed GPU processing: conservative demosaic and defect-correction regions preserve absolute Bayer coordinates, reflected sampling halos, original RAW clipping, and full-frame fallback. Reuse exact-dimension Bayer blit descriptors and retain the A14-benchmarked 16×16 threadgroup. No changes to the selected recording recipe.
- Ordinary standby preview now uses a 960-pixel longest edge (960 × 720 Open Gate or 960 × 540 Full HD), **64% fewer output pixels** than the previous 1600-pixel preview. Zebras and focus peaking retain the 1920-pixel precision preview. Native 4K OG produces a 2016 × 1512 monitor texture alongside full-size 10-bit encoder planes.
- A compact sun button above Record manually caps display brightness at 15%, never increases an already lower brightness, and restores the previous setting when toggled off or leaving the camera unless externally changed. Grey/white zebra icon; read-only battery indicator. No separate battery saver profiles or idle sleep.
- **Measured GPU efficiency (iPhone 12 Pro/A14, synthetic Bayer fixtures, nominal thermal state):** cropped/zoomed processing reduced GPU command-buffer time by 12.0–45.8% versus full-frame processing, and 3.6–18.5% versus the crop-only implementation in the three tested configurations. All 75 packed-pixel and RGBA16Float comparisons, including clipping alpha, matched the independent frozen Build 60 Metal library exactly. These percentages describe GPU execution time, not measured battery drain.
- **Battery impact:** actual whole-device power savings and endurance have not yet been measured. For illustration, if resolution-dependent preview work accounts for 25% of standby power and scales linearly with output pixel count, the 64% pixel reduction would yield 16% lower total standby power (about 19% longer runtime), not a measured result or a recording-mode estimate. Local recording reports capture coarse battery, charging, brightness and thermal observations; sustained testing is still required.

## What's new in v2.2.3

- Add S-Log3 / S-Gamut3.Cine as the default recording profile, using the per-lens DNG-derived color matrix, matching Rec.709 monitoring transform and explicit file profile labels. Retain Apple Log 2; retire BT.2020 S-Log3 for new recordings. Check finalized Cine MOV color signaling and codec/bit-depth compatibility before export.

- Request stereo capture on supported built-in microphone routes (including landscape orientation); retain 48 kHz AAC at 256 kbps stereo, with 128 kbps mono for confirmed mono accessory routes. Local recording reports include actual input PCM channel count, sample rate and bit depth; a two-channel file alone does not prove genuine stereo capture.

- Record directly into persistent pending storage. Interrupted recordings remain accessible in Files and are moved to Recovered Recordings on the next launch when possible.
- Successful Photos exports remove the pending MOV. The companion GCSV is removed only when the original MOV has a verified CAMM tag and sufficient accepted gyro samples; otherwise it is preserved in OwLens Gyro or Pending Recordings. Files exports retain their GCSV, including accelerometer data. Photos metadata retention still requires on-device verification.
- Keep capture request diagnostics through the final capture callback and synchronize project-generation version settings.

## What's new in v2.2.2

- Photos exports no longer retain a second MOV or GCSV in app storage after successful import. Failed exports are still recovered to Files.
- Files exports retain their original MOV and companion GCSV at the selected destination; redundant motion-data copies are no longer created on successful sidecar writes.
- Existing local originals are not automatically deleted by upgrading. Review or move them in Files → On My iPhone → OwLens before removing them.

## What's new in v2.2.1

- Phase-preserving ultra-wide capture scheduling and a modest increase in outstanding RAW capture requests on iPhone 12 Pro.
- Local per-recording performance diagnostics for capture, buffer copies, GPU processing, encoder backpressure and held frames. The latest report is stored in the app cache; no diagnostic data is uploaded.
- Physical-device investigation of ultra-wide Bayer RAW throughput: retained the 24 Hz sensor cadence and original photo preset after alternative configurations failed to improve capture.

## Highlights from v2.2.0

- Native Liquid Glass controls on iOS 26 and later, with a material fallback on older iOS versions.
- A circular, logo-only Lock Screen widget for launching OwLens.
- Improved 0.5× capture scheduling on iPhone 12 Pro, efficient preview processing even with zebras enabled, and matching recording buffer preallocation.
- Improved audio sample-boundary handling, timestamp-based video timing, and safer recording recovery.
- Persistent manual ISO and shutter, improved edge-highlight zebras, and more robust camera-session recovery.

## Capture and processing

- Bayer RAW acquisition through AVFoundation, with Metal demosaicing, factory DNG lens-shading correction when available, white balance, color matrices and Log transfer functions.
- 10-bit HEVC 4:2:0 or 4:2:2 output, plus ProRes 422 / 422 HQ where hardware and recording format support it.
- 24 fps constant-frame-rate output, anchored to capture timestamps. Missing real frames are held to maintain timing; actual unique-frame rate depends on the lens, device and thermal conditions.
- Apple Log 2 and S-Log3 transfer functions, with a Rec.709 monitoring transform that does not alter the recorded Log image.
- Manual ISO and shutter angle, focus and white balance controls, exposure presets, zebras, focus peaking, grids, horizon level, histogram and waveform.
- Embedded CAMM motion metadata and companion GCSV files for Files exports. Photos exports remove the redundant MOV and keep a GCSV when embedded gyro verification fails; use Files if a complete separate IMU sidecar (including accelerometer data) is required.
- Photos and Files destinations, storage budgeting, and recovery of unfinished recordings.

## Framing & Recording Modes

OwLens starts locked in landscape on first launch. Tap the rotation lock beside remaining time to enable rotation, then turn the phone before tapping Record. Tap again to lock the current view. Leaving the app also locks and saves the current orientation. Portrait Open Gate plays at 3:4 and widescreen plays at 9:16. The orientation stays fixed for the take. OwLens stores rotation in the MOV track to preserve the full frame. Editors that ignore this metadata need a 90° clockwise rotation.

| Mode | Output resolution | Aspect ratio | HEVC bitrate |
| :--- | :---: | :---: | :---: |
| Open Gate | 2016 × 1512 | 4:3 | 50–150 Mbps |
| Full HD | 1920 × 1080 | 16:9 | 50–150 Mbps |
| 2.7K OG | 2688 × 2016 | 4:3 | 50–150 Mbps |
| 4K UHD | 3840 × 2160 | 16:9 | 50–150 Mbps |
| 4K OG | 4032 × 3024 | 4:3 | 50–150 Mbps |

Tap the resolution at the top of the viewfinder, then choose a size in the **4:3 Open Gate** or **16:9 Widescreen** row. The checkmark shows the current selection. OwLens checks the current lens’s Bayer frame dimensions and, for the three larger modes, hardware Main10 encoder preparation on iOS 17.4 or later. The iPhone 12 Pro ultrawide keeps the original two choices. A lens change can return to a smaller supported format. Resolution stays fixed throughout a take.

The larger modes start at 150 Mbps when selected. Use 4K OG at 1× digital zoom for full 4032 × 3024 framing on supported sensors. Digital zoom crops the image. 4K UHD crops vertically for 16:9. Only Full HD offers ProRes on compatible hardware. Sustained performance depends on lens, device and temperature.

## Color Grading in DaVinci Resolve

Set the input color space and gamma explicitly if automatic recognition is unavailable.

| OwLens profile | Input color space | Input gamma |
| :--- | :--- | :--- |
| Apple Log 2 | Apple Wide Gamut | Apple Log 2 |
| S-Log3 / S-Gamut3.Cine (default) | Sony S-Gamut3.Cine | Sony S-Log3 |

Choose your timeline working space or Rec.709 / Gamma 2.4 for delivery. The new Cine profile uses DNG-derived Sony S-Gamut3.Cine RGB primaries. The Cine profile uses the published S-Log3 transfer function and 10-bit **video-range** YCbCr transport with BT.2020 nonconstant-luminance packing coefficients. In Resolve choose Clip Attributes → Data Levels → Video, not Full; the decoded normalized RGB signal is S-Log3. OwLens files are not Sony native full/extended-range XAVC. S-Gamut3.Cine and S-Log3 have no standard NCLC primaries/transfer code; the Cine file leaves these codes unspecified and identifies the exact profile in its filename and descriptive QuickTime metadata. Manually set the input color space and gamma (automatic recognition is not guaranteed). Apple Log 2 metadata is attached on supported OS versions; recognition in third-party editors is not guaranteed.

Older recordings named `*_SLog3_*` (without `SGamut3Cine`) still require Rec.2020 / Sony S-Log3 as their input color space and gamma. The retired profile is no longer selectable; old recordings are unchanged.

## Performance and compatibility

OwLens requires a physical device with Bayer RAW still capture support. The RAW still API does not guarantee 24 unique frames per second, particularly on older devices or the ultra-wide lens. The encoded timeline remains 24 fps; repeated frames are not new sensor exposures. On the tested iPhone 12 Pro, the ultra-wide lens delivered approximately 17–18 unique fps at 24 Hz sensor timing in full-resolution Bayer RAW, with no downstream frame drops in the measured clips. Increasing sensor timing to 30 Hz reduced throughput to about 15 fps. Twenty-three manually selected candidate camera formats did not expose Bayer RAW in the tested configuration, including binned modes. The original photo preset remains necessary in this test. These results do not establish a universal hardware limit or guarantee performance on other devices. Sustained throughput, perceptual audio synchronization and Gyroflow compatibility require further physical-device validation.

---

## Installation & Setup

### Method 1: Sideloading with Sideloadly (Recommended for Mac & Windows — No Xcode Required!)

The release IPA is unsigned and must be re-signed for your device. Widget installation depends on the sideloading tool supporting app extensions; Xcode is recommended if the widget is omitted.

1. **Download `OwLens.ipa`:**
   - Grab the latest `OwLens.ipa` from the [Releases](https://github.com/jeetdoesthings/OwLens/releases) page.

2. **Install Sideloadly:**
   - Download and install <a href="https://sideloadly.io" target="_blank" rel="noopener noreferrer">Sideloadly</a> (available for both macOS and Windows).

3. **Connect Your iPhone/iPad:**
   - Connect your device to your computer via USB (tap **Trust This Computer** if prompted).

4. **Sideload the App:**
   - Open Sideloadly.
   - Drag and drop `OwLens.ipa` into the IPA icon box in Sideloadly.
   - Enter your Apple ID email in the **Apple account** field.
   - Click **Start** and enter your password / 2-factor authentication code when prompted. Sideloadly securely communicates with Apple to sign the app for your device.

5. **Trust the Developer Profile on iPhone:**
   - On your device, navigate to **Settings** → **General** → **VPN & Device Management**.
   - Under **Developer App**, tap your Apple ID.
   - Tap **Trust "[Your Apple ID]"** and confirm.
   - Launch **OwLens** from your home screen and enjoy cinema-grade Log recording!

---

### Method 2: Build from Source via Xcode (macOS)

#### Requirements
- Mac with Xcode 26 or later (for the native Liquid Glass SDK)
- Physical iPhone running iOS 17.0+ (RAW capture requires physical camera hardware)
- Apple Developer Account (free personal account works for device provisioning)

#### Steps

1. **Clone the repository:**
   ```bash
   git clone https://github.com/jeetdoesthings/OwLens.git
   cd OwLens
   ```

2. **Open the project in Xcode:**
   ```bash
   open OwLens.xcodeproj
   ```

3. **Configure code signing:**
   - In Xcode, select both the **OwLens** and **OwLensWidget** targets.
   - Under **Signing & Capabilities**, check **Automatically manage signing** and select your **Team** (Apple ID).

4. **Build and install on device:**
   - Connect your iPhone and select it as the run target.
   - Press **Cmd + R** to compile and launch.
   - On iOS, navigate to **Settings** → **General** → **VPN & Device Management** and tap **Trust** on your developer certificate (first launch only).

---

## License

OwLens is a source-available project. The source code is provided for personal, educational, and evaluation purposes only. Commercial exploitation, distribution, and publishing to any public app store (including the Apple App Store) are strictly prohibited. Refer to the [LICENSE](LICENSE) for full terms.

