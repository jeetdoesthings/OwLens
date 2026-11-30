# OwLens

<img src="owlens-logo.png" width="128" height="128" alt="OwLens Logo" />

🦉 **OwLens** is a native iOS cinema camera that captures Bayer RAW still frames and processes them on the GPU into grading-friendly 10-bit Log video, with manual camera controls.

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
- 10-bit HEVC 4:2:0 output; ProRes 422 / 422 HQ where hardware and recording format support it.
- 24 fps constant-frame-rate output, anchored to capture timestamps. Missing real frames are held to maintain timing; actual unique-frame rate depends on the lens, device and thermal conditions.
- Apple Log 2 and S-Log3 transfer functions, with a Rec.709 monitoring transform that does not alter the recorded Log image.
- Manual ISO and shutter angle, focus and white balance controls, exposure presets, zebras, focus peaking, grids, horizon level, histogram and waveform.
- Embedded CAMM motion metadata and companion GCSV files for Files exports. Photos exports retain only the imported MOV; use Files if a separate sidecar is required.
- Photos and Files destinations, storage budgeting, and recovery of unfinished recordings.

## Framing & Recording Modes

| Mode | Output resolution | Aspect ratio | HEVC bitrate |
| :--- | :---: | :---: | :---: |
| Open Gate | 2016 × 1512 | 4:3 | 50–150 Mbps |
| Full HD | 1920 × 1080 | 16:9 | 50–150 Mbps |

The pipeline may use Bayer binning where the selected output resolution can be preserved. Open Gate uses HEVC; ProRes availability is device-dependent.

## Color Grading in DaVinci Resolve

Set the input color space and gamma explicitly if automatic recognition is unavailable.

| OwLens profile | Input color space | Input gamma |
| :--- | :--- | :--- |
| Apple Log 2 | Apple Wide Gamut | Apple Log 2 |
| S-Log3 | Rec.2020 | Sony S-Log3 |

Choose your timeline working space or Rec.709 / Gamma 2.4 for delivery. S-Log3 in OwLens uses BT.2020 primaries, not Sony S-Gamut3.Cine. Apple Log 2 metadata is attached on supported OS versions; recognition in third-party editors is not guaranteed.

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

