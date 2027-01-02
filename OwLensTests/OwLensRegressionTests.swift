import CryptoKit
import AVFoundation
import CoreVideo
import Metal
import IOSurface
import XCTest
import simd
@testable import OwLens

final class OwLensRegressionTests: XCTestCase {
    func testAudioQueueWrapAndReuse() {
        for capacity in [1, 3, 256, 1024] {
            var queue = AudioPacketQueue<Int>(capacity: capacity)
            XCTAssertNil(queue.popFirst())
            for value in 0..<capacity { queue.append(value) }
            XCTAssertTrue(queue.isFull)
            for value in 0..<(capacity * 3) {
                XCTAssertEqual(queue.first, value)
                XCTAssertEqual(queue.popFirst(), value)
                queue.append(value + capacity)
            }
            queue.removeAll()
            XCTAssertNil(queue.first)
            XCTAssertEqual(queue.count, 0)
            queue.append(77)
            XCTAssertEqual(queue.popFirst(), 77)
        }
    }

    func testAudioQueueReleasesDrainedPackets() {
        var queue = AudioPacketQueue<NSObject>(capacity: 2)
        weak var packet: NSObject?
        do {
            let sample = NSObject()
            packet = sample
            queue.append(sample)
        }
        XCTAssertNotNil(packet)
        queue.popFirst()
        XCTAssertNil(packet)
    }

    func testWhiteBalanceStability() {
        var meter = WhiteBalanceStability()
        func stable(_ t: Double, _ red: Float = 2, lens: String = "wide", busy: Bool = false) -> Bool {
            meter.settled(SIMD2(red, 1.5), lensID: lens, adjusting: busy, now: t)
        }
        XCTAssertFalse(stable(0))
        XCTAssertFalse(stable(0.2, 2.01))
        XCTAssertTrue(stable(0.31, 1.99))
        XCTAssertFalse(stable(0.4, 2.05))
        XCTAssertFalse(stable(0.5, 2.05, busy: true))
        XCTAssertFalse(stable(0.9, 2.05))
        XCTAssertTrue(stable(1.25, 2.05))
        XCTAssertFalse(stable(1.6, 2.05, lens: "tele"))
        XCTAssertFalse(stable(2.4, 2.05, lens: "tele"))
        XCTAssertFalse(stable(2.8, .nan, lens: "tele"))
        XCTAssertFalse(stable(3.2, 2.05, lens: "tele"))
    }

    func testIdleMonitorIsOnlyActiveForVisibleStandby() {
        for flags in 0..<16 {
            XCTAssertEqual(CameraViewModel.needsIdleMonitor(active: flags & 1 != 0,
                                                            hidden: flags & 2 != 0,
                                                            recording: flags & 4 != 0,
                                                            saving: flags & 8 != 0), flags == 1)
        }
    }

    func testRecordingProgressExcludesHolds() {
        typealias Progress = VideoWriter.RecordingProgress
        XCTAssertNil(Progress(duration: 0, uniqueFrames: 0).uniqueFPS)
        XCTAssertEqual(Progress(duration: 0.5, uniqueFrames: 9).uniqueFPS, 18)
        XCTAssertEqual(Progress(duration: 1, uniqueFrames: 7).uniqueFPS, 7)
        XCTAssertEqual(Progress(duration: 20.375, uniqueFrames: 367).uniqueFPS ?? 0, 18.01227, accuracy: 0.00001)
        XCTAssertEqual(Progress(duration: 10, uniqueFrames: 240).uniqueFPS, 24)
    }

    #if DEBUG
    func testBoundedStageTimingReport() {
        var timings = StageTimings()
        for n in 1...100 { timings.add("copy", Double(n)) }
        for invalid in [Double.nan, .infinity, -1] { timings.add("copy", invalid) }
        timings.add("stall", 1234)
        let report = timings.report
        XCTAssertEqual(report["copyCount"], "100")
        XCTAssertEqual(report["copyP50Ms"], "50.0")
        XCTAssertEqual(report["copyP95Ms"], "95.0")
        XCTAssertEqual(report["copyP99Ms"], "99.0")
        XCTAssertEqual(report["copyMaxMs"], "100.0")
        XCTAssertEqual(report["stallP99Ms"], "1234.0")
        XCTAssertTrue(StageTimings().report.isEmpty)
    }
    #endif

    func testRecordingRAWPolicyIsThermallyInvariant() {
        for preferBinning in [false, true] {
            for zoom: Float in [1, 1.5] {
                for strength: Float in [0, 1] {
                    let nominal = MetalPipeline.rawProcessingPolicy(recording: true, thermal: .nominal,
                        preferBinnedRAW: preferBinning, rawWidth: 4032, rawHeight: 3024,
                        outputWidth: 2016, outputHeight: 1512, zoom: zoom, denoise: strength)
                    XCTAssertEqual(nominal.bin, preferBinning && zoom == 1)
                    XCTAssertEqual(nominal.defectCorrection, strength > 0)
                    for thermal: ProcessInfo.ThermalState in [.fair, .serious, .critical] {
                        let actual = MetalPipeline.rawProcessingPolicy(recording: true, thermal: thermal,
                            preferBinnedRAW: preferBinning, rawWidth: 4032, rawHeight: 3024,
                            outputWidth: 2016, outputHeight: 1512, zoom: zoom, denoise: strength)
                        XCTAssertEqual(actual.bin, nominal.bin)
                        XCTAssertEqual(actual.defectCorrection, nominal.defectCorrection)
                    }
                }
            }
        }
        let preview = MetalPipeline.rawProcessingPolicy(recording: false, thermal: .serious,
            preferBinnedRAW: false, rawWidth: 4032, rawHeight: 3024,
            outputWidth: 1600, outputHeight: 1200, zoom: 1, denoise: 1)
        XCTAssertTrue(preview.bin)
        XCTAssertFalse(preview.defectCorrection)
    }

    func testThermalMonitoringKeepsPrecisionPreviewAndSuspendsCriticalScopes() {
        let normal = CameraViewModel.monitoringIntervals(recording: true, thermal: .nominal, precision: false)
        XCTAssertEqual(normal.preview, 0)
        XCTAssertEqual(normal.scope, 0.25)
        let hot = CameraViewModel.monitoringIntervals(recording: true, thermal: .serious, precision: false)
        XCTAssertGreaterThan(hot.preview, normal.preview)
        XCTAssertGreaterThan(hot.scope, normal.scope)
        let precision = CameraViewModel.monitoringIntervals(recording: true, thermal: .serious, precision: true)
        XCTAssertEqual(precision.preview, 0)
        let critical = CameraViewModel.monitoringIntervals(recording: true, thermal: .critical, precision: false)
        XCTAssertTrue(critical.scope.isInfinite)
    }

    func testScreenDimmingNeverBrightensAndRespectsExternalChanges() {
        XCTAssertEqual(CameraScreenDimming.dimmedBrightness(from: 0.8), 0.15)
        XCTAssertEqual(CameraScreenDimming.dimmedBrightness(from: 0.05), 0.05)
        XCTAssertEqual(CameraScreenDimming.dimmedBrightness(from: 0), 0)
        XCTAssertTrue(CameraScreenDimming.shouldRestore(current: 0.15, applied: 0.15))
        XCTAssertTrue(CameraScreenDimming.shouldRestore(current: 0.152, applied: 0.15))
        XCTAssertFalse(CameraScreenDimming.shouldRestore(current: 0.4, applied: 0.15))
        XCTAssertFalse(CameraScreenDimming.shouldRestore(current: 0.05, applied: 0.15))
    }

    func testScreenDimmingPreferenceSurvivesRelaunchIndependentlyOfCameraSettings() throws {
        let suite = "OwLens.DimmingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(CameraScreenDimming.isRememberedEnabled(in: defaults))
        CameraScreenDimming.rememberEnabled(true, in: defaults)
        XCTAssertTrue(CameraScreenDimming.isRememberedEnabled(in: defaults))
        var preferences = CameraPreferences()
        preferences.rememberSettings = false
        preferences.save(to: defaults)
        XCTAssertTrue(CameraScreenDimming.isRememberedEnabled(in: defaults))
        CameraScreenDimming.rememberEnabled(false, in: defaults)
        XCTAssertFalse(CameraScreenDimming.isRememberedEnabled(in: defaults))
    }

    func testFreshCaptureFrameRequiresValidRecentHostTime() {
        XCTAssertFalse(CameraViewModel.isFreshCaptureFrame(last: 0, now: 100))
        XCTAssertFalse(CameraViewModel.isFreshCaptureFrame(last: 101, now: 100))
        XCTAssertFalse(CameraViewModel.isFreshCaptureFrame(last: 98.99, now: 100))
        XCTAssertFalse(CameraViewModel.isFreshCaptureFrame(last: .nan, now: 100))
        XCTAssertTrue(CameraViewModel.isFreshCaptureFrame(last: 99, now: 100))
        XCTAssertTrue(CameraViewModel.isFreshCaptureFrame(last: 100, now: 100))
    }

    func testAVBoundaryWarningThreshold() {
        XCTAssertFalse(CameraViewModel.hasLargeAVBoundaryMismatch(start: 0, end: 0))
        XCTAssertFalse(CameraViewModel.hasLargeAVBoundaryMismatch(start: 0.25, end: -0.25))
        XCTAssertTrue(CameraViewModel.hasLargeAVBoundaryMismatch(start: 0.251, end: 0))
        XCTAssertTrue(CameraViewModel.hasLargeAVBoundaryMismatch(start: 0, end: -0.251))
        XCTAssertTrue(CameraViewModel.hasLargeAVBoundaryMismatch(start: .nan, end: 0))
    }

    func testPreviewResolutionKeepsRecordingDimensionsSeparate() {
        let ordinary = CameraViewModel.previewDimensions(width: 2016, height: 1512, precisionMonitoring: false)
        XCTAssertEqual(ordinary.0, 960)
        XCTAssertEqual(ordinary.1, 720)
        let precision = CameraViewModel.previewDimensions(width: 2016, height: 1512, precisionMonitoring: true)
        XCTAssertEqual(precision.0, 1920)
        XCTAssertEqual(precision.1, 1440)
        let hd = CameraViewModel.previewDimensions(width: 1920, height: 1080, precisionMonitoring: true)
        XCTAssertEqual(hd.0, 1920)
        XCTAssertEqual(hd.1, 1080)
        let hdOrdinary = CameraViewModel.previewDimensions(width: 1920, height: 1080, precisionMonitoring: false)
        XCTAssertEqual(hdOrdinary.0, 960)
        XCTAssertEqual(hdOrdinary.1, 540)
        let small = CameraViewModel.previewDimensions(width: 640, height: 360, precisionMonitoring: false)
        XCTAssertEqual(small.0, 640)
        XCTAssertEqual(small.1, 360)
    }

    func testPreviewDrawSignatureChangesOnlyForRenderingInputs() {
        let settings = CameraPreviewView.RenderSettings()
        let size = CGSize(width: 1920, height: 1080)
        let original = CameraPreviewView.DrawSignature(frameRevision: 1, settings: settings, drawableSize: size, interfaceFlipped: false)
        XCTAssertEqual(original, CameraPreviewView.DrawSignature(frameRevision: 1, settings: settings, drawableSize: size, interfaceFlipped: false))
        XCTAssertNotEqual(original, CameraPreviewView.DrawSignature(frameRevision: 2, settings: settings, drawableSize: size, interfaceFlipped: false))
        XCTAssertNotEqual(original, CameraPreviewView.DrawSignature(frameRevision: 1, settings: settings, drawableSize: size, interfaceFlipped: true))
        XCTAssertNotEqual(original, CameraPreviewView.DrawSignature(frameRevision: 1, settings: settings, drawableSize: CGSize(width: 1280, height: 720), interfaceFlipped: false))
        var changed = settings
        changed.showFocusPeaking = true
        XCTAssertNotEqual(original, CameraPreviewView.DrawSignature(frameRevision: 1, settings: changed, drawableSize: size, interfaceFlipped: false))
    }

    func testLegacyFocusSettingsDoNotOverrideFarStart() throws {
        XCTAssertEqual(CaptureController.farthestFocus, 1)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(CameraConfiguration())) as? [String: Any])
        legacy["autoFocus"] = true
        legacy["manualFocus"] = 0.2
        legacy["iso"] = 250
        let config = try JSONDecoder().decode(CameraConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(config.iso, 250)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        XCTAssertNil(saved["autoFocus"])
        XCTAssertNil(saved["manualFocus"])
    }

    func testRecordingFocusCoalescesUntilLensCompletes() {
        var focus = CaptureController.RecordingFocus()
        focus.request(.nan)
        XCTAssertNil(focus.take())
        focus.request(-1)
        XCTAssertEqual(focus.take(), 0)
        focus.request(0.25)
        focus.request(0.75)
        XCTAssertNil(focus.take())
        focus.complete()
        XCTAssertEqual(focus.take(), 0.75)
        focus.complete()
        focus.request(0.75)
        XCTAssertNil(focus.take())
        focus.request(2)
        XCTAssertEqual(focus.take(), 1)
        focus.complete(failed: true)
        focus.request(1)
        XCTAssertEqual(focus.take(), 1)
    }

    func testResolutionFiltersSensorEncoderAndLens() {
        let all = Set(RecordingFormat.allCases)
        func formats(_ w: Int, _ h: Int, _ supported: Set<RecordingFormat>, ultra: Bool = false) -> [RecordingFormat] {
            RecordingFormat.available(width: w, height: h, encodable: supported, lowLatencyUltraWide: ultra)
        }
        XCTAssertEqual(formats(4032, 3024, all), RecordingFormat.allCases)
        XCTAssertEqual(formats(8064, 6048, all), RecordingFormat.allCases)
        XCTAssertEqual(formats(4032, 3024, []), [.openGate, .hd169])
        XCTAssertEqual(formats(3840, 2160, all), [.openGate, .hd169, .gate27, .uhd])
        XCTAssertEqual(formats(4224, 3024, all, ultra: true), [.openGate, .hd169])
        XCTAssertEqual(formats(1920, 1080, all), [.hd169])
        XCTAssertTrue(formats(1280, 720, all).isEmpty)
        XCTAssertEqual(formats(4032, 3024, [.gate4K]), [.openGate, .hd169, .gate4K])
    }

    func testHighResolutionPresetCompatibility() {
        for format in [RecordingFormat.gate4K, .uhd, .gate27] {
            var config = CameraConfiguration()
            config.format = format.rawValue
            config.codec = VideoCodecOption.proRes422.rawValue
            config.validate()
            XCTAssertEqual(config.codec, VideoCodecOption.hevc.rawValue)
            XCTAssertEqual(config.format, format.rawValue)
            XCTAssertEqual(format.suggestedBitratePreset, .mbps150)
        }
        XCTAssertEqual(RecordingFormat.gate4K.width * RecordingFormat.gate4K.height, 12_192_768)
        XCTAssertEqual(RecordingFormat.openGate.suggestedBitratePreset, .mbps100)
    }

    func testFocusCurvesAndDuration() {
        XCTAssertEqual(FocusCurve.linear.fraction(0.25), 0.25)
        XCTAssertEqual(FocusCurve.easeIn.fraction(0.25), 0.0625)
        XCTAssertEqual(FocusCurve.easeOut.fraction(0.25), 0.4375)
        XCTAssertEqual(FocusCurve.cinematic.fraction(0.25), 0.15625)
        for curve in FocusCurve.allCases {
            for duration in [0.5, 3.0, 10.0] {
                let move = FocusPull(from: 0.95, to: 0.1, start: 10, duration: duration, curve: curve)
                XCTAssertEqual(move.position(at: 9), move.from)
                let points = (0...240).map { move.position(at: 10 + duration * Double($0) / 240) }
                XCTAssertEqual(points, points.sorted(by: >))
                XCTAssertEqual(move.position(at: 10 + duration), move.to)
                XCTAssertEqual(move.position(at: 22), move.to)
            }
        }
    }

    func testPullWaitsForLensAndNewFramesWithoutCatchingUp() {
        var focus = CaptureController.RecordingFocus()
        focus.start(FocusPull(from: 0, to: 1, start: 10, duration: 2, curve: .linear))
        XCTAssertEqual(focus.samplePull(frame: 1), Float(1.0 / 48))
        XCTAssertNil(focus.samplePull(frame: 12))
        focus.complete()
        XCTAssertNil(focus.samplePull(frame: 1))
        XCTAssertEqual(focus.samplePull(frame: 13), Float(2.0 / 48))
        focus.request(0.625)
        XCTAssertNil(focus.take())
        focus.complete()
        XCTAssertNil(focus.samplePull(frame: 14))
        XCTAssertEqual(focus.take(), 0.625)
        focus.complete()
        focus.start(FocusPull(from: 0.625, to: 1, start: 14, duration: 1, curve: .linear))
        focus.clearTargets()
        XCTAssertNil(focus.samplePull(frame: 15))
    }

    func testPullEndpointsAndReversalWithDelayedFrames() {
        for curve in FocusCurve.allCases {
            var focus = CaptureController.RecordingFocus()
            focus.start(FocusPull(from: 1, to: 0, start: 0, duration: 3, curve: curve))
            for i in 1...36 {
                XCTAssertNotNil(focus.samplePull(frame: i * 3))
                focus.complete()
            }
            let middle = Float(1 - curve.fraction(0.5))
            XCTAssertEqual(focus.last, middle)
            focus.start(FocusPull(from: middle, to: 1, start: 10, duration: 0.5, curve: curve))
            for i in 1...12 {
                XCTAssertNotNil(focus.samplePull(frame: 108 + i))
                XCTAssertTrue(focus.inFlight)
                focus.complete()
            }
            XCTAssertEqual(focus.last, 1)
            XCTAssertNil(focus.pull)
            XCTAssertNil(focus.samplePull(frame: 121))
        }
    }

    func testHoldFocusMapsPreviewCropZoomAndRotation() {
        let corner = CGPoint(x: 0, y: 0)
        let source: CGFloat = 4.0 / 3
        XCTAssertEqual(FocusGeometry.sensorPoint(corner, sourceAspect: source, outputAspect: source,
                                                 zoom: 1, flipped: false), corner)
        let cropped = FocusGeometry.sensorPoint(corner, sourceAspect: source, outputAspect: 16.0 / 9,
                                               zoom: 2, flipped: true)
        XCTAssertEqual(cropped.x, 0.75, accuracy: 0.0001)
        XCTAssertEqual(cropped.y, 0.6875, accuracy: 0.0001)
        let center = CGPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(FocusGeometry.sensorPoint(center, sourceAspect: source, outputAspect: 16.0 / 9,
                                                 zoom: 2, flipped: true), center)
    }

    func testLeadInWaitsForFinalCallbackWithoutSerializingRecording() {
        for telephoto in [false, true] {
            let initial = CaptureController.previewFlushCount(telephoto: telephoto)
            XCTAssertEqual(initial, telephoto ? 6 : 3)
            XCTAssertFalse(CaptureController.canSubmitLeadIn(remaining: initial, unfinished: 1, telephoto: telephoto))
            XCTAssertTrue(CaptureController.canSubmitLeadIn(remaining: initial, unfinished: 0, telephoto: telephoto))
            for remaining in 1..<initial {
                XCTAssertTrue(CaptureController.canSubmitLeadIn(remaining: remaining, unfinished: 1, telephoto: telephoto))
                XCTAssertEqual(CaptureController.canSubmitLeadIn(remaining: remaining, unfinished: 2, telephoto: telephoto), telephoto)
            }
            XCTAssertTrue(CaptureController.canSubmitLeadIn(remaining: 0, unfinished: 2, telephoto: telephoto))
        }
    }

    func testWideRecordingRequestOverlapIsBoundedAndDeviceSpecific() {
        for lens in [AVCaptureDevice.DeviceType.builtInWideAngleCamera, .builtInTelephotoCamera] {
            XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: lens, recording: true, baseline: 3), 2)
            XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: lens, recording: false, baseline: 3), 3)
        }
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInWideAngleCamera, recording: true, baseline: 2), 2)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInWideAngleCamera, recording: false, baseline: 2), 2)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInUltraWideCamera, recording: false, baseline: 2), 3)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInUltraWideCamera, recording: true, baseline: 2), 3)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInTelephotoCamera, recording: true, baseline: 2), 2)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone13,3", lens: .builtInTelephotoCamera, recording: false, baseline: 2), 2)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone15,2", lens: .builtInTelephotoCamera, recording: true, baseline: 2), 2)
        XCTAssertEqual(CaptureController.sensorRequestLimit(hardware: "iPhone15,2", lens: .builtInWideAngleCamera, recording: true, baseline: 2), 2)
    }

    func testReadinessPacingAppliesOnlyToWideAndTelephotoOn12Pro() {
        XCTAssertTrue(CaptureController.supportsReadinessPacing(hardware: "iPhone13,3", lens: .builtInWideAngleCamera))
        XCTAssertTrue(CaptureController.supportsReadinessPacing(hardware: "iPhone13,3", lens: .builtInTelephotoCamera))
        XCTAssertFalse(CaptureController.supportsReadinessPacing(hardware: "iPhone13,3", lens: .builtInUltraWideCamera))
        XCTAssertFalse(CaptureController.supportsReadinessPacing(hardware: "iPhone15,2", lens: .builtInWideAngleCamera))
        XCTAssertFalse(CaptureController.supportsReadinessPacing(hardware: "iPhone15,2", lens: .builtInTelephotoCamera))
    }

    func testWidePhaseCorrection() {
        let period = 1.0 / 24
        func correction(_ age: Double) -> Double {
            CaptureController.phaseCorrection(now: 100, exposure: 100 - age, interval: period)
        }
        XCTAssertEqual(correction(0.48 * period), 0)
        XCTAssertEqual(correction(3.48 * period), 0)
        XCTAssertEqual(correction(1.3 * period), 0.002)
        XCTAssertEqual(correction(1.85 * period), -0.002)
        // A frame boundary is closer across the wrap than in the current cycle.
        XCTAssertEqual(correction(1.995 * period), 0.002)
        XCTAssertEqual(correction(7 * period), 0)
        XCTAssertEqual(correction(-0.001), 0)
        XCTAssertEqual(correction(.nan), 0)
        XCTAssertEqual(CaptureController.phaseCorrection(now: 0, exposure: nil, interval: period), 0)
        XCTAssertEqual(CaptureController.phaseCorrection(now: 1, exposure: 0, interval: 0), 0)
    }

    func testWidePhaseTracksSensorClock() {
        let period = 1.0 / 24
        // Exercise every starting millisecond against the measured sensor drift.
        for telephoto in [false, true] {
            checkPhaseTracking(period: period, telephoto: telephoto)
        }
    }

    private func checkPhaseTracking(period: Double, telephoto: Bool) {
        for offset in 0...41 {
            var age = period + Double(offset) / 1000
            for _ in 0..<1440 {
                let adjustment = CaptureController.phaseCorrection(now: age, exposure: 0, interval: period, telephoto: telephoto)
                XCTAssertTrue(abs(adjustment) <= 0.002)
                age += period + adjustment - 0.041660
            }
            let phase = age.truncatingRemainder(dividingBy: period)
            XCTAssertTrue(abs(phase - (telephoto ? 0.20 : 0.48) * period) < 0.0011)
        }
    }

    func testWideCaptureRetryIsBoundedAndSpaced() {
        let t: UInt64 = 1_000_000_000
        let period: UInt64 = 40_000_000
        XCTAssertEqual(CaptureController.wideRetryDeadline(tickStart: t, now: t, lastSubmitted: t - period, interval: period), t + 1_000_000)
        XCTAssertEqual(CaptureController.wideRetryDeadline(tickStart: t, now: t + 3_000_000, lastSubmitted: t - 24_000_000, interval: period), t + 6_000_000)
        XCTAssertEqual(CaptureController.wideRetryDeadline(tickStart: t, now: t + 29_000_000, lastSubmitted: t - period, interval: period), t + 30_000_000)
        XCTAssertNil(CaptureController.wideRetryDeadline(tickStart: t, now: t + 30_000_000, lastSubmitted: t - period, interval: period))
        XCTAssertNil(CaptureController.wideRetryDeadline(tickStart: t, now: t + 4_000_000, lastSubmitted: t + 2_000_000, interval: period))
        XCTAssertNil(CaptureController.wideRetryDeadline(tickStart: t, now: t - 1, lastSubmitted: 0, interval: period))
        XCTAssertNil(CaptureController.wideRetryDeadline(tickStart: t, now: t, lastSubmitted: 0, interval: 0))
    }

    func testUltraWideCapturePhaseDoesNotAccumulateSmallDelays() {
        let period: UInt64 = 40_000_000
        let start: UInt64 = 1_000_000_000
        let late = CaptureController.nextCaptureDeadline(previous: start, submitted: start + 2_000_000, interval: period)
        XCTAssertEqual(late.phase, start + period)
        XCTAssertEqual(late.deadline, start + period)
        let busy = CaptureController.nextCaptureDeadline(previous: start, submitted: start + 20_000_000, interval: period)
        XCTAssertEqual(busy.phase, start + period)
        XCTAssertEqual(busy.deadline, start + 50_000_000)
        let stalled = CaptureController.nextCaptureDeadline(previous: start, submitted: start + 100_000_000, interval: period)
        XCTAssertEqual(stalled.deadline, start + 140_000_000)
    }

    func testLogCurvesAndColorMatrices() {
        XCTAssertTrue(MetalPipeline.runAppleLog2AccuracyTest())
        XCTAssertTrue(MetalPipeline.runColorMatrixValidationTest())
        XCTAssertTrue(MetalPipeline.runLogCurvesStandardComplianceTest())
        XCTAssertTrue(MetalPipeline.runHighlightShoulderTest())
        XCTAssertTrue(MetalPipeline.runMalvarNeutralityTest())
    }

    func testCineProfilePreservesGammaAndUsesPublishedPrimaries() {
        // Sony S-Gamut3.Cine -> XYZ D65, from published xy primaries.
        let cineToXYZ = simd_float3x3(
            SIMD3<Float>(0.599083921, 0.215075820, -0.032065850),
            SIMD3<Float>(0.248925516, 0.885068502, -0.027658391),
            SIMD3<Float>(0.102446490, -0.100144322, 1.148781991))
        let rec2020ToXYZ = simd_float3x3(
            SIMD3<Float>(0.636958048, 0.262700212, 0),
            SIMD3<Float>(0.144616904, 0.677998072, 0.028072693),
            SIMD3<Float>(0.168880975, 0.059301716, 1.060985058))
        let converted = cineToXYZ * WhiteBalanceParams.bt2020ToSGamut3Cine
        for column in 0..<3 {
            XCTAssertLessThan(simd_length(converted[column] - rec2020ToXYZ[column]), 0.00001)
        }
        let neutrals = WhiteBalanceParams.bt2020ToSGamut3Cine * SIMD3<Float>(repeating: 0.18)
        XCTAssertLessThan(simd_length(neutrals - SIMD3<Float>(repeating: 0.18)), 0.00001)
        let samples: [Float] = [-0.01, 0, 0.01125, 0.18, 0.9, 1, 8, 16, 32]
        for value in samples {
            let input = SIMD3<Float>(repeating: value)
            let cine = LogCurve.apply(input, type: .sLog3Cine)
            XCTAssertEqual(cine.x, min(1, max(0, LogCurve.sLog3Approx(value))))
            XCTAssertEqual(LogCurve.inverse(cine, type: .sLog3Cine).x, value, accuracy: max(0.00001, abs(value) * 0.00001))
        }
        XCTAssertEqual(LogCurve.apply(SIMD3<Float>(repeating: 0.18), type: .sLog3Cine).x, 420.0 / 1023.0, accuracy: 0.000001)
        XCTAssertNil(LogCurveType(rawValue: 2))
        XCTAssertEqual(LogCurveType.uiCases, [.sLog3Cine, .appleLog2])
        XCTAssertEqual(LogCurveType.sLog3Cine.rawValue, 4)
        XCTAssertEqual(LogCurveType.sLog3Cine.fileLabel, "SLog3_SGamut3Cine")
    }

    func testCineFileSignalingRejectsFalseColorTags() throws {
        func description(primaries: CFString? = nil, transfer: CFString? = nil,
                         matrix: CFString = kCVImageBufferYCbCrMatrix_ITU_R_2020,
                         fullRange: Bool = false) throws -> CMFormatDescription {
            var extensions: [String: Any] = [
                kCMFormatDescriptionExtension_YCbCrMatrix as String: matrix,
                kCMFormatDescriptionExtension_FullRangeVideo as String: fullRange]
            if let primaries { extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] = primaries }
            if let transfer { extensions[kCMFormatDescriptionExtension_TransferFunction as String] = transfer }
            var format: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_HEVC, width: 128, height: 128,
                extensions: extensions as CFDictionary, formatDescriptionOut: &format), noErr)
            return try XCTUnwrap(format)
        }
        XCTAssertTrue(VideoWriter.hasCompatibleCineColorSignaling(try description()))
        XCTAssertFalse(VideoWriter.hasCompatibleCineColorSignaling(try description(primaries: kCVImageBufferColorPrimaries_ITU_R_2020)))
        XCTAssertFalse(VideoWriter.hasCompatibleCineColorSignaling(try description(transfer: kCVImageBufferTransferFunction_ITU_R_709_2)))
        XCTAssertFalse(VideoWriter.hasCompatibleCineColorSignaling(try description(matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)))
        XCTAssertFalse(VideoWriter.hasCompatibleCineColorSignaling(try description(fullRange: true)))
    }

    func testCameraPreferencesAndConfigurationPersistence() throws {
        let suite = "OwLens.SettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Build 45 included these fields; they must be ignored on migration.
        let legacy: [String: Any] = ["rememberSettings": true, "audioCodec": "pcm",
                                     "falseColor": true, "frameGuide": "9:16", "haptics": false]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: CameraPreferences.storageKey)
        var preferences = CameraPreferences.load(from: defaults)
        XCTAssertTrue(preferences.rememberSettings)
        XCTAssertEqual(preferences.audioCodec, "pcm")
        preferences.save(to: defaults)
        let migrated = try XCTUnwrap(defaults.data(forKey: CameraPreferences.storageKey))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertEqual(Set(keys.keys), Set(["rememberSettings", "audioCodec"]))
        var config = CameraConfiguration()
        config.iso = 235; config.shutter = 172.8; config.zoom = 1.42; config.micMuted = true
        config.audioCodec = "pcm"
        defaults.set(try JSONEncoder().encode(config), forKey: CameraConfiguration.storageKey)
        XCTAssertEqual(CameraConfiguration.load(from: defaults), config)
        preferences.rememberSettings = false
        preferences.save(to: defaults)
        XCTAssertEqual(preferences.audioCodec, "pcm", "Do not change the live audio control")
        XCTAssertFalse(CameraPreferences.load(from: defaults).rememberSettings)
        XCTAssertEqual(CameraPreferences.load(from: defaults).audioCodec, "aac")
        XCTAssertNil(CameraConfiguration.load(from: defaults))
        preferences.rememberSettings = true
        preferences.save(to: defaults)
        XCTAssertEqual(CameraPreferences.load(from: defaults).audioCodec, "pcm")
        var bad = config
        bad.curve = 2; bad.codec = "proRes422HQ"; bad.format = "openGate"; bad.zoom = 4
        bad.shutter = 500; bad.kelvin = 12000
        bad.validate()
        XCTAssertEqual(bad.curve, LogCurveType.sLog3Cine.rawValue)
        XCTAssertEqual(bad.codec, VideoCodecOption.hevc.rawValue)
        XCTAssertEqual(bad.zoom, 2); XCTAssertEqual(bad.shutter, 360)
        XCTAssertEqual(bad.kelvin, 10000)
        defaults.set(Data([0, 1, 2]), forKey: CameraConfiguration.storageKey)
        XCTAssertNil(CameraConfiguration.load(from: defaults))
    }

    func testMicrophoneIntentSurvivesEmptyRoutesAndFallback() {
        let builtIn = AudioSourceOption(id: "built", name: "Built-in Mic", portUID: "built")
        let external = AudioSourceOption(id: "usb", name: "USB Mic", portUID: "usb")
        let preferred = AudioInputPreference(preferredUID: "usb")
        XCTAssertNil(preferred.resolve(sources: [.none], activeUID: nil))
        XCTAssertEqual(preferred.resolve(sources: [.none, builtIn], activeUID: nil), builtIn)
        XCTAssertEqual(preferred.resolve(sources: [.none, builtIn, external], activeUID: "built"), external)
        XCTAssertEqual(AudioInputPreference().resolve(sources: [.none, builtIn, external], activeUID: "usb"), external)
        XCTAssertEqual(AudioInputPreference(muted: true).resolve(sources: [.none, builtIn], activeUID: "built"), AudioSourceOption.none)
        var legacy = CameraConfiguration()
        legacy.micMuted = true
        XCTAssertFalse(legacy.audioInputPreference.muted)
        legacy.micMuteConfirmed = true
        XCTAssertTrue(legacy.audioInputPreference.muted)
    }

    func testStorageEstimateIncludesNativePCMRate() {
        let aac = StorageEstimator.estimatedBytesPerSecond(format: .openGate, fps: .fps24, codec: .hevc, bitratePreset: .mbps100, includeAudio: true)
        let pcm = StorageEstimator.estimatedBytesPerSecond(format: .openGate, fps: .fps24, codec: .hevc, bitratePreset: .mbps100, includeAudio: true, audioBitsPerSecond: 3_072_000)
        XCTAssertEqual(pcm - aac, (3_072_000 - 256_000) / 8, accuracy: 0.001)
    }

    @MainActor
    func testStereoMeterPeakHoldAndClipping() {
        let meter = AudioMonitor()
        meter.update(left: 1, right: 0.25, channels: 2, now: 1)
        XCTAssertTrue(meter.levels.clipped)
        XCTAssertEqual(meter.levels.leftPeak, 1)
        XCTAssertEqual(meter.levels.rightPeak, 0.25)
        meter.update(left: 0.1, right: 0.3, channels: 2, now: 1.4)
        XCTAssertEqual(meter.levels.leftPeak, 1)
        XCTAssertEqual(meter.levels.rightPeak, 0.3)
        meter.update(left: 0.1, right: 0.05, channels: 2, now: 1.9)
        XCTAssertEqual(meter.levels.leftPeak, 0.1)
        XCTAssertEqual(meter.levels.rightPeak, 0.3)
        meter.update(left: 0.1, right: 0, channels: 1, now: 3)
        XCTAssertFalse(meter.levels.clipped)
        XCTAssertEqual(meter.levels.right, 0)
        XCTAssertEqual(AudioMonitor.dbFS(0.5), -6.0206, accuracy: 0.001)
        meter.reset(); XCTAssertEqual(meter.levels.channels, 0)
    }

    func testExposureAndScopeMath() {
        XCTAssertTrue(MetalPipeline.runAutoExposureAndWBValidationTest())
        XCTAssertTrue(MetalPipeline.runFlawsValidationTest())
        XCTAssertTrue(MetalPipeline.runScopeDataBT2020Test())
        XCTAssertTrue(MetalPipeline.run10BitYCbCrEncodingTest())
    }

    @MainActor
    func testRecordingFileName() {
        XCTAssertTrue(CameraViewModel.runFileNameGenerationTest())
    }

    func testStaleRecordingRecoveryPreservesOriginalBytesAndSidecar() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let incoming = base.appendingPathComponent("incoming", isDirectory: true)
        let documents = base.appendingPathComponent("documents", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let movie = incoming.appendingPathComponent("OWL_test.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let movieBytes = Data([1, 2, 3, 4])
        let motionBytes = Data("motion".utf8)
        try movieBytes.write(to: movie)
        try motionBytes.write(to: sidecar)
        CameraViewModel.cleanStaleTemporaryRecordings(in: incoming, documents: documents, now: Date().addingTimeInterval(7200))
        let recovered = documents.appendingPathComponent("Recovered Recordings").appendingPathComponent(movie.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: recovered), movieBytes)
        XCTAssertEqual(try Data(contentsOf: recovered.deletingPathExtension().appendingPathExtension("gcsv")), motionBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
    }

    func testSuccessfulPhotosCleanupRemovesOnlyExportedPair() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let movie = base.appendingPathComponent("OWL_exported.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let unrelated = base.appendingPathComponent("OWL_unexported.mov")
        for url in [movie, sidecar, unrelated] { try Data([1, 2, 3]).write(to: url) }
        XCTAssertTrue(CameraViewModel.cleanupExportedRecording(at: movie, embeddedMotionVerified: true).cleaned)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
        XCTAssertTrue(CameraViewModel.cleanupExportedRecording(at: movie, embeddedMotionVerified: true).cleaned)
    }

    func testPendingRecordingSurvivesInterruptedExportAndRecoversBothFiles() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        let pending = try CameraViewModel.pendingRecordingDirectory(documents: base)
        XCTAssertEqual(pending.lastPathComponent, "Pending Recordings")
        let movie = pending.appendingPathComponent("OWL_interrupted.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let orphan = pending.appendingPathComponent("orphan.gcsv")
        let movieBytes = Data([1, 2, 3]), motionBytes = Data("motion".utf8)
        try movieBytes.write(to: movie)
        try motionBytes.write(to: sidecar)
        try motionBytes.write(to: orphan)
        CameraViewModel.recoverPendingRecordings(documents: base)
        let recovered = base.appendingPathComponent("Recovered Recordings/OWL_interrupted.mov")
        XCTAssertEqual(try Data(contentsOf: recovered), movieBytes)
        XCTAssertEqual(try Data(contentsOf: recovered.deletingPathExtension().appendingPathExtension("gcsv")), motionBytes)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try Data(contentsOf: orphan), motionBytes)
        CameraViewModel.recoverPendingRecordings(documents: base)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: recovered.deletingLastPathComponent().path).count, 2)
    }

    func testPhotosCleanupKeepsUnverifiedMotionWithoutDuplicateMovie() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        let pending = try CameraViewModel.pendingRecordingDirectory(documents: base)
        let movie = pending.appendingPathComponent("OWL_clip.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let gyroFolder = base.appendingPathComponent("OwLens Gyro", isDirectory: true)
        try files.createDirectory(at: gyroFolder, withIntermediateDirectories: true)
        let existing = gyroFolder.appendingPathComponent(sidecar.lastPathComponent)
        let original = Data("existing".utf8), motion = Data("motion".utf8)
        try original.write(to: existing)
        try Data([1]).write(to: movie)
        try motion.write(to: sidecar)
        let cleanup = CameraViewModel.cleanupExportedRecording(at: movie, embeddedMotionVerified: false, documents: base)
        XCTAssertTrue(cleanup.cleaned)
        XCTAssertTrue(cleanup.preservedMotion)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(try Data(contentsOf: gyroFolder.appendingPathComponent("OWL_clip-1.gcsv")), motion)
    }

    func testPhotosCleanupPreservesMotionWhenFallbackFolderFails() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        let pending = try CameraViewModel.pendingRecordingDirectory(documents: base)
        let movie = pending.appendingPathComponent("OWL_clip.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let motion = Data("motion".utf8)
        try Data([1]).write(to: movie)
        try motion.write(to: sidecar)
        try Data([7]).write(to: base.appendingPathComponent("OwLens Gyro"))
        let cleanup = CameraViewModel.cleanupExportedRecording(at: movie, embeddedMotionVerified: false, documents: base)
        XCTAssertFalse(cleanup.cleaned)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertEqual(try Data(contentsOf: sidecar), motion)
    }

    func testCAMMTagRequiresNonemptySufficientSampleTable() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        func word(_ value: UInt32) -> Data {
            var big = value.bigEndian
            return withUnsafeBytes(of: &big) { Data($0) }
        }
        func box(_ type: String, _ payload: Data) -> Data {
            word(UInt32(payload.count + 8)) + Data(type.utf8) + payload
        }
        func fixture(entry: String = "mebx", sampleCount: UInt32, sampleSize: UInt32 = 16) -> Data {
            let stsd = box("stsd", word(0) + word(1) + box(entry, Data(repeating: 0, count: 8)))
            let stsz = box("stsz", word(0) + word(sampleSize) + word(sampleCount))
            return box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd + stsz)))))
        }
        for (index, count, entry, size, expected) in [(0, 10, "mebx", 16, true), (1, 0, "mebx", 16, false), (2, 2, "mebx", 16, false), (3, 10, "avc1", 16, false), (4, 10, "mebx", 0, false), (5, 10, "camm", 16, true)] {
            let url = base.appendingPathComponent("clip-\(index).mov")
            let original = fixture(entry: entry, sampleCount: UInt32(count), sampleSize: UInt32(size))
            try original.write(to: url)
            XCTAssertEqual(VideoWriter.patchMebxToCamm(at: url, minimumSampleCount: 10), expected)
            if expected {
                XCTAssertNotNil(try Data(contentsOf: url).range(of: Data("camm".utf8)))
            } else {
                XCTAssertEqual(try Data(contentsOf: url), original)
            }
        }
    }

    func testStorageReservesBothOriginalAndExportCopy() {
        let reserve = StorageEstimator.safetyReserveBytes
        let rate = 10_000_000.0
        let initial = reserve + 1_000_000_000
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: initial, bytesPerSecond: rate, destination: .files), 100)
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: initial, bytesPerSecond: rate, destination: .photos), 50)
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: initial, bytesPerSecond: rate, destination: .files,
            copiesToChosenFolder: true), 50)
        // After 20 seconds, free space is down by 200 MB AND the final export
        // needs another 200 MB for the material already captured.
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: initial - 200_000_000, bytesPerSecond: rate,
            destination: .photos, recordedBytes: 200_000_000), 30)
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: reserve + 200_000_000, bytesPerSecond: rate,
            destination: .photos, recordedBytes: 200_000_000), 0)
        XCTAssertEqual(StorageEstimator.estimatedRemainingSeconds(
            availableBytes: initial - 200_000_000, bytesPerSecond: rate,
            destination: .files, recordedBytes: 200_000_000), 80)
    }

    @MainActor
    func testZoomStaysFrozenDuringRecordingTail() {
        let zoom = ZoomMonitor()
        zoom.setZoom(1.5)
        zoom.isZoomFrozen = true
        zoom.setZoom(2)
        zoom.resetZoom()
        XCTAssertEqual(zoom.zoomFactor, 1.5)
        zoom.isZoomFrozen = false
        zoom.setZoom(1.75)
        XCTAssertEqual(zoom.zoomFactor, 1.75)
    }

    func testFailedSidecarTransferPreservesSourcePair() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let movie = base.appendingPathComponent("source.mov")
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let target = base.appendingPathComponent("destination.mov")
        let targetSidecar = target.deletingPathExtension().appendingPathExtension("gcsv")
        let movieData = Data([9, 8, 7])
        let motionData = Data("motion".utf8)
        let existing = Data("existing".utf8)
        try movieData.write(to: movie)
        try motionData.write(to: sidecar)
        try existing.write(to: targetSidecar)
        for copyMovie in [false, true] {
            XCTAssertThrowsError(try CameraViewModel.transferRecording(at: movie, to: target, copyMovie: copyMovie))
            XCTAssertEqual(try Data(contentsOf: movie), movieData)
            XCTAssertEqual(try Data(contentsOf: sidecar), motionData)
            XCTAssertEqual(try Data(contentsOf: targetSidecar), existing)
            XCTAssertFalse(files.fileExists(atPath: target.path))
        }
        try files.removeItem(at: targetSidecar)
        try CameraViewModel.transferRecording(at: movie, to: target, copyMovie: true)
        XCTAssertEqual(try Data(contentsOf: target), movieData)
        XCTAssertEqual(try Data(contentsOf: targetSidecar), motionData)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
    }

    func testTransferWithoutSidecarAndMovieCollision() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let movie = base.appendingPathComponent("source.mov")
        let target = base.appendingPathComponent("destination.mov")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: movie)
        try CameraViewModel.transferRecording(at: movie, to: target, copyMovie: false)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        let sidecar = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let targetSidecar = target.deletingPathExtension().appendingPathExtension("gcsv")
        try bytes.write(to: movie)
        try bytes.write(to: sidecar)
        XCTAssertThrowsError(try CameraViewModel.transferRecording(at: movie, to: target, copyMovie: false))
        XCTAssertEqual(try Data(contentsOf: movie), bytes)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertFalse(files.fileExists(atPath: targetSidecar.path))
    }

    func testMotionSidecarWriteDoesNotOverwriteExistingFile() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let movie = base.appendingPathComponent("clip.mov")
        let target = movie.deletingPathExtension().appendingPathExtension("gcsv")
        let bytes = Data("motion".utf8)
        try VideoWriter.writeMotionSidecar(bytes, beside: movie)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertThrowsError(try VideoWriter.writeMotionSidecar(Data("replacement".utf8), beside: movie))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }

    func testWriterDoesNotOverwriteExistingFootage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([5, 6, 7, 8])
        try bytes.write(to: url)
        let writer = VideoWriter()
        XCTAssertThrowsError(try writer.start(outputURL: url, width: 64, height: 64, captureClock: nil, includeAudio: false))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testStereoAACSettingsAndMonoAccessoryFallback() {
        XCTAssertEqual(CaptureController.aacChannelCount(builtIn: true, routeChannels: 1), 2)
        XCTAssertEqual(CaptureController.aacChannelCount(builtIn: false, routeChannels: 1), 1)
        XCTAssertEqual(CaptureController.aacChannelCount(builtIn: false, routeChannels: 2), 2)
        XCTAssertEqual(CaptureController.aacChannelCount(builtIn: false, routeChannels: 0), 2)
        XCTAssertEqual(CaptureController.aacChannelCount(builtIn: false, routeChannels: 8), 2)
        for channels in [1, 2] {
            let settings = VideoWriter.aacSettings(channels: channels)
            XCTAssertEqual(settings[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
            XCTAssertEqual(settings[AVSampleRateKey] as? Int, 48_000)
            XCTAssertEqual(settings[AVNumberOfChannelsKey] as? Int, channels)
            XCTAssertEqual(settings[AVEncoderBitRateKey] as? Int, channels * 128_000)
        }
    }

    @MainActor
    func testOrientationLockModes() {
        XCTAssertEqual(OrientationLock.normalized(.unknown), .landscapeRight)
        XCTAssertEqual(OrientationLock.normalized(.portraitUpsideDown), .landscapeRight)
        XCTAssertEqual(OrientationLock.mask(for: nil), .allButUpsideDown)
        XCTAssertEqual(OrientationLock.mask(for: OrientationLock.normalized(.portrait)), .portrait)
        XCTAssertEqual(OrientationLock.mask(for: OrientationLock.normalized(.landscapeLeft)), .landscapeLeft)
        XCTAssertEqual(OrientationLock.mask(for: OrientationLock.normalized(.landscapeRight)), .landscapeRight)

        // Unlocked before recording -> temporarily locked to current orientation, then restored.
        let started = OrientationLock.recordingLockTransition(
            locked: nil, restoreUnlock: false, isRecording: true, current: .portrait)
        XCTAssertEqual(started.locked, .portrait)
        XCTAssertTrue(started.restoreUnlock)
        let stopped = OrientationLock.recordingLockTransition(
            locked: started.locked, restoreUnlock: started.restoreUnlock, isRecording: false, current: .portrait)
        XCTAssertNil(stopped.locked)
        XCTAssertFalse(stopped.restoreUnlock)

        // Already locked before recording -> remains locked after stop.
        let keptStart = OrientationLock.recordingLockTransition(
            locked: .landscapeLeft, restoreUnlock: false, isRecording: true, current: .portrait)
        XCTAssertEqual(keptStart.locked, .landscapeLeft)
        XCTAssertFalse(keptStart.restoreUnlock)
        let keptStop = OrientationLock.recordingLockTransition(
            locked: keptStart.locked, restoreUnlock: keptStart.restoreUnlock, isRecording: false, current: .portrait)
        XCTAssertEqual(keptStop.locked, .landscapeLeft)
        XCTAssertFalse(keptStop.restoreUnlock)
    }

    func testMovieRotationPreservesFullFrame() {
        for (width, height) in [(4032, 3024), (3840, 2160), (2688, 2016), (2016, 1512), (1920, 1080)] {
            let frame = CGRect(x: 0, y: 0, width: width, height: height)
            let rotation = VideoWriter.movieTransform(portrait: true, height: height)
            XCTAssertEqual(frame.applying(rotation), CGRect(x: 0, y: 0, width: height, height: width))
            XCTAssertEqual(CGPoint.zero.applying(rotation), CGPoint(x: height, y: 0))
            XCTAssertEqual(VideoWriter.movieTransform(portrait: false, height: height), .identity)
        }
    }

    func testStereoOrientationMatchesVideoOrientation() {
        XCTAssertEqual(CameraViewModel.stereoOrientation(for: .portrait), .portrait)
        XCTAssertEqual(CameraViewModel.stereoOrientation(for: .landscapeLeft), .landscapeLeft)
        XCTAssertEqual(CameraViewModel.stereoOrientation(for: .landscapeRight), .landscapeRight)
    }

    func testCubeLUTParsingAndValidation() throws {
        let valid = """
        # Test 2x2x2 cube
        TITLE "Identity 2"
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let cube = try CubeLUT.parse(text: valid)
        XCTAssertEqual(cube.title, "Identity 2")
        XCTAssertEqual(cube.size, 2)
        XCTAssertEqual(cube.packedRGBA16.count, 8 * 4 * MemoryLayout<UInt16>.stride)
        let firstRed = cube.packedRGBA16.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self) }
        XCTAssertEqual(Float(Float16(bitPattern: firstRed)), 1.0)
        let decoded = try XCTUnwrap(CubeLUT.decodeCache(cube.encodedCache()))
        XCTAssertEqual(decoded.size, cube.size)
        XCTAssertEqual(decoded.domainMin, cube.domainMin)
        XCTAssertEqual(decoded.domainMax, cube.domainMax)
        XCTAssertEqual(decoded.packedRGBA16, cube.packedRGBA16)

        XCTAssertThrowsError(try CubeLUT.parse(text: "LUT_1D_SIZE 4\n0 0 0\n"))
        XCTAssertThrowsError(try CubeLUT.parse(text: "LUT_3D_SIZE 2\n0 0 0\n"))
        XCTAssertThrowsError(try CubeLUT.parse(text: "DOMAIN_MIN 1 1 1\nDOMAIN_MAX 0 0 0\nLUT_3D_SIZE 2\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n"))
        XCTAssertThrowsError(try CubeLUT.parse(text: "LUT_3D_SIZE 66\n"))
    }

    func testCubeLUTFolderImportFiltersDuplicatesAndInvalidFiles() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("owlens-lut-folder-\(UUID().uuidString)", isDirectory: true)
        let nestedDir = tempDir.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let validCube = "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
        try validCube.write(to: tempDir.appendingPathComponent("B_Look.cube"), atomically: true, encoding: .utf8)
        try validCube.write(to: nestedDir.appendingPathComponent("A_Film.cube"), atomically: true, encoding: .utf8)
        try "LUT_1D_SIZE 4\n0 0 0\n".write(to: tempDir.appendingPathComponent("Bad.cube"), atomically: true, encoding: .utf8)
        try "not a lut".write(to: tempDir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let result = LUTLibrary.importFolder(from: tempDir, existingNames: ["b_look"])
        defer { result.imported.forEach { LUTLibrary.deleteFile(for: $0) } }

        XCTAssertEqual(result.imported.map(\.name), ["A_Film"])
        XCTAssertEqual(result.duplicates, 1)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.firstCube?.0.name, "A_Film")
        XCTAssertNotNil(result.errorMessage)
        // UTF-8 BOM support
        XCTAssertEqual(try CubeLUT.parse(text: "\u{FEFF}" + validCube).size, 2)
    }

    func testPCMTrimmingPreservesCaptureTimestamps() throws {
        for rate: Int32 in [44_100, 48_000] {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
            var format: CMAudioFormatDescription?
            XCTAssertEqual(CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format), noErr)
            let count = 1024
            var block: CMBlockBuffer?
            XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count * 4,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: count * 4, flags: 0, blockBufferOut: &block), noErr)
            let anchor = CMTime(value: 10, timescale: 1)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
                                            presentationTimeStamp: anchor, decodeTimeStamp: .invalid)
            var sampleSize = 4
            var source: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: try XCTUnwrap(block),
                formatDescription: try XCTUnwrap(format), sampleCount: count,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                sampleBufferOut: &source), noErr)
            let original = try XCTUnwrap(source)
            // A half-sample offset requires rounding start up, end down.
            let start = CMTimeAdd(anchor, CMTime(value: 201, timescale: rate * 2))
            let end = CMTimeAdd(anchor, CMTime(value: 1401, timescale: rate * 2))
            let trimmed = try XCTUnwrap(VideoWriter.trimAudioBuffer(original, start: start, end: end))
            XCTAssertEqual(CMSampleBufferGetNumSamples(trimmed), 599)
            XCTAssertEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(trimmed),
                                         CMTimeAdd(anchor, CMTime(value: 101, timescale: rate))), 0)
            XCTAssertEqual(CMTimeCompare(VideoWriter.audioEndTime(trimmed),
                                         CMTimeAdd(anchor, CMTime(value: 700, timescale: rate))), 0)
            XCTAssertNil(VideoWriter.trimAudioBuffer(original, start: VideoWriter.audioEndTime(original)))
            XCTAssertNil(VideoWriter.trimAudioBuffer(original, end: anchor))
        }
    }

    func testFrameBufferCountsDropsPerRecording() throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(pixelBuffer)
        func frame(_ id: UInt64) -> RawFrameData {
            RawFrameData(pixelBuffer: pixels, whiteBalanceGains: nil, cfaPattern: 0, blackLevel: 0,
                         whiteLevel: 1, pixelFormat: kCVPixelFormatType_32BGRA, lscCoefficients: .zero,
                         gainMap: nil, iso: 100, baselineExposureStops: 0, exposureDurationSeconds: 1/48,
                         colorMatrix: nil, sgamutMatrix: nil, appleWideGamutMatrix: nil, timestamp: .zero,
                         recordingSessionID: id, lensID: "test", kelvin: nil, tint: nil, isLowLatencyUltraWide: false)
        }
        let buffer = RawFrameBuffer(capacity: 2)
        buffer.enqueue(frame(1))
        buffer.enqueue(frame(0))
        buffer.enqueue(frame(1))
        XCTAssertEqual(buffer.dequeueLatest()?.recordingSessionID, 1)
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.droppedCount(forRecordingSessionID: 1), 1)
    }

    func testMetalRegression() throws {
        let pipeline = try XCTUnwrap(MetalPipeline())
        XCTAssertTrue(pipeline.runSyntheticHotPixelTest())
        XCTAssertTrue(pipeline.runScopeSamplingRegression())
        XCTAssertTrue(pipeline.runClippingOverlayRegression())
        #if !targetEnvironment(simulator)
        XCTAssertTrue(pipeline.runSignedLogAndPackingRegression())
        XCTAssertTrue(pipeline.runThermalRecordingPixelRegression())
        XCTAssertTrue(pipeline.runDNGGainMapTest())
        #endif
    }

    #if DEBUG
    func testSelectiveFusionGeometryPolicy() {
        let ultra = CropParams(scaleX: 1, scaleY: 1, startX: 48.5, startY: 0.5, flip180: 0, rawBinScale: 2)
        func eligible(_ crop: CropParams, machine: String = "iPhone13,3", scene: (Int, Int) = (2112,1512), output: (Int, Int) = (2016,1512), curve: LogCurveType = .sLog3Cine, is422: Bool = false) -> Bool {
            MetalPipeline.selectiveFusionEligible(machine: machine, sceneWidth: scene.0, sceneHeight: scene.1, width: output.0, height: output.1, crop: crop, curve: curve, is422: is422)
        }
        XCTAssertTrue(eligible(ultra)); XCTAssertTrue(eligible(ultra, curve: .appleLog2))
        var flipped = ultra; flipped.flip180 = 1; XCTAssertTrue(eligible(flipped))
        var native = ultra; native.startX = 0.5
        XCTAssertFalse(eligible(native, scene: (2016,1512)))
        var full = native; full.rawBinScale = 1
        XCTAssertTrue(eligible(full, scene: (4032,3024), output: (4032,3024)))
        XCTAssertFalse(eligible(full, scene: (4032,3024)))
        XCTAssertFalse(eligible(ultra, machine: "unknown"))
        XCTAssertFalse(eligible(ultra, is422: true)); XCTAssertFalse(eligible(ultra, curve: .linear))
        XCTAssertFalse(eligible(ultra, output: (1920,1080)))
        XCTAssertFalse(eligible(ultra, scene: (4032,3024)))
        var zoom = ultra; zoom.scaleX = 0.75; XCTAssertFalse(eligible(zoom))
        var crop = ultra; crop.startY = 12.5; XCTAssertFalse(eligible(crop))
        var offset = ultra; offset.startX = 47.5; XCTAssertFalse(eligible(offset))
    }

    func testRecordingCopyPolicy() {
        func selected(_ w: Int, _ h: Int, _ model: String = "iPhone13,3", recording: Bool = true) -> Bool {
            CaptureController.prefersCPUCopy(hardware: model, width: w, height: h, recording: recording)
        }
        XCTAssertTrue(selected(4032, 3024))
        XCTAssertTrue(selected(4224, 3024))
        XCTAssertFalse(selected(4032, 3024, recording: false))
        XCTAssertFalse(selected(4032, 3024, "iPhone13,2"))
        XCTAssertFalse(selected(4032, 2268))
        XCTAssertFalse(selected(4000, 3024))
    }

    func testCPUCopyCandidateRejectsIncompatibleBuffersAndPreservesPadding() throws {
        let width = 48, height = 12
        func buffer(_ w: Int, _ h: Int, _ format: OSType, _ alignment: Int) throws -> CVPixelBuffer {
            var result: CVPixelBuffer?
            let attrs = [kCVPixelBufferBytesPerRowAlignmentKey: alignment] as CFDictionary
            XCTAssertEqual(CVPixelBufferCreate(nil, w, h, format, attrs, &result), kCVReturnSuccess)
            return try XCTUnwrap(result)
        }
        func access(_ pb: CVPixelBuffer, _ flags: CVPixelBufferLockFlags = [], _ body: (UnsafeMutableRawPointer, Int) throws -> Void) throws {
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pb, flags), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pb, flags) }
            try body(XCTUnwrap(CVPixelBufferGetBaseAddress(pb)), CVPixelBufferGetBytesPerRow(pb))
        }
        for format in [kCVPixelFormatType_14Bayer_RGGB, kCVPixelFormatType_14Bayer_GRBG, kCVPixelFormatType_14Bayer_GBRG, kCVPixelFormatType_14Bayer_BGGR] {
            let src = try buffer(width, height, format, 64)
            let dst = try buffer(width, height, format, 256)
            XCTAssertNotEqual(CVPixelBufferGetBytesPerRow(src), CVPixelBufferGetBytesPerRow(dst))
            try access(src) { base, stride in
                memset(base, 0xA5, stride * height)
                for y in 0..<height {
                    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                    for x in 0..<width { row[x] = UInt16((x * 101 + y * 307) & 0x3FFF) }
                }
            }
            try access(dst) { base, stride in memset(base, 0xFF, stride * height) }
            XCTAssertTrue(CaptureController.copyBayerCPU(src, to: dst))
            try access(src, .readOnly) { a, aStride in
                try access(dst, .readOnly) { b, bStride in
                    for y in 0..<height {
                        XCTAssertEqual(memcmp(a.advanced(by: y * aStride), b.advanced(by: y * bStride), width * 2), 0)
                        let row = b.advanced(by: y * bStride).assumingMemoryBound(to: UInt8.self)
                        for x in width * 2..<bStride { XCTAssertEqual(row[x], 0xFF) }
                    }
                }
            }
            let wrongSize = try buffer(width + 2, height, format, 64)
            let wrongFormat = try buffer(width, height, kCVPixelFormatType_32BGRA, 64)
            XCTAssertFalse(CaptureController.copyBayerCPU(src, to: wrongSize))
            XCTAssertFalse(CaptureController.copyBayerCPU(src, to: wrongFormat))
            XCTAssertFalse(CaptureController.copyBayerCPU(wrongFormat, to: wrongFormat))
        }
    }
    #endif

    func testFullSizeRAWCopyBenchmark() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires native IOSurface Metal blit timing")
        #else
        for width in [4032, 4224] {
            try autoreleasepool { try benchmarkRAWCopy(width: width) }
        }
        #endif
    }

    #if !targetEnvironment(simulator)
    private func benchmarkRAWCopy(width: Int) throws {
        enum CopyError: Error { case lockFailed, invalidStride, incorrectBytes, blitFailed }
        let height = 3024
        let visibleRowBytes = width * MemoryLayout<UInt16>.stride
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:],
                          kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        func makeBuffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_14Bayer_RGGB,
                                             attributes, &buffer)
            XCTAssertEqual(status, kCVReturnSuccess)
            return try XCTUnwrap(buffer)
        }
        let source = try makeBuffer(), destination = try makeBuffer()
        let sourceSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(source)).takeUnretainedValue()
        let destinationSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(destination)).takeUnretainedValue()
        let srcStride = CVPixelBufferGetBytesPerRow(source)
        let dstStride = CVPixelBufferGetBytesPerRow(destination)
        guard srcStride >= visibleRowBytes, dstStride >= visibleRowBytes else { throw CopyError.invalidStride }
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm,
            width: width, height: height, mipmapped: false)
        srcDesc.storageMode = .shared
        srcDesc.usage = [.shaderRead]
        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm,
            width: width, height: height, mipmapped: false)
        dstDesc.storageMode = .shared
        dstDesc.usage = [.shaderRead, .shaderWrite]
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: width, height: height, depth: 1)

        func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func ms(_ start: UInt64, _ end: UInt64) -> Double { Double(end - start) / 1_000_000 }
        func withBase(_ buffer: CVPixelBuffer, flags: CVPixelBufferLockFlags,
                      _ body: (UnsafeMutableRawPointer) throws -> Void) throws {
            guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw CopyError.lockFailed }
            defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
            try body(XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)))
        }

        // Populate all visible sensels with deterministic, nonuniform 14-bit values.
        // Poison every destination before copying; stale output cannot pass verification.
        try withBase(source, flags: []) { base in
            memset(base, 0xA5, srcStride * height)
            for y in 0..<height {
                let row = base.advanced(by: y * srcStride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    row[x] = UInt16((x * 131 + y * 293 + (x ^ y) * 17) & 0x3FFF)
                }
            }
        }
        func poisonDestination() throws {
            try withBase(destination, flags: []) { base in
                memset(base, 0xFF, dstStride * height)
            }
        }
        func verifyVisibleBytes() throws {
            try withBase(source, flags: .readOnly) { src in
                try withBase(destination, flags: .readOnly) { dst in
                    for y in 0..<height {
                        guard memcmp(src.advanced(by: y * srcStride), dst.advanced(by: y * dstStride),
                                     visibleRowBytes) == 0 else {
                            XCTFail("RAW copy differs at row \(y)")
                            throw CopyError.incorrectBytes
                        }
                    }
                }
            }
        }
        func cpuCopy() throws -> (wall: Double, memcpy: Double) {
            let start = now()
            var copyMs = 0.0
            try withBase(source, flags: .readOnly) { src in
                try withBase(destination, flags: []) { dst in
                    let copyStart = now()
                    // Match capture's CPU fallback including stride/padding behavior.
                    if srcStride == dstStride {
                        memcpy(dst, src, srcStride * height)
                    } else {
                        for y in 0..<height {
                            memcpy(dst.advanced(by: y * dstStride), src.advanced(by: y * srcStride),
                                   min(srcStride, dstStride))
                        }
                    }
                    copyMs = ms(copyStart, now())
                }
            }
            return (ms(start, now()), copyMs)
        }
        func gpuCopy() throws -> (wall: Double, setup: Double, wait: Double, gpu: Double?) {
            let start = now()
            // Cached descriptors and queue, fresh surface bindings/encoder, exactly as capture.
            let src = try XCTUnwrap(device.makeTexture(descriptor: srcDesc, iosurface: sourceSurface, plane: 0))
            let dst = try XCTUnwrap(device.makeTexture(descriptor: dstDesc, iosurface: destinationSurface, plane: 0))
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
                      sourceSize: size, to: dst, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: origin)
            blit.endEncoding()
            let waitStart = now()
            cb.commit()
            cb.waitUntilCompleted()
            let end = now()
            guard cb.status == .completed else {
                XCTFail("RAW blit failed: \(String(describing: cb.error))")
                throw CopyError.blitFailed
            }
            let gpuMs = cb.gpuStartTime > 0 && cb.gpuEndTime > cb.gpuStartTime
                ? (cb.gpuEndTime - cb.gpuStartTime) * 1000 : nil
            return (ms(start, end), ms(start, waitStart), ms(waitStart, end), gpuMs)
        }

        #if DEBUG
        // Verify the actual candidate helper against the same poisoned full-size Bayer buffer.
        try poisonDestination()
        XCTAssertTrue(CaptureController.copyBayerCPU(source, to: destination))
        try verifyVisibleBytes()
        print("[RAWCopy] CPU candidate helper exact visible-byte check passed")
        #endif
        let warmup = 2, rounds = 20
        var cpuWall = [Double](), cpuMemcpy = [Double]()
        var gpuWall = [Double](), gpuSetup = [Double](), gpuWait = [Double](), gpuExecution = [Double]()
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        for round in 0..<(warmup + rounds) {
            // Alternate first path to reduce ordering/cache/thermal bias. Poisoning,
            // full visible-byte verification and allocation of buffers are untimed.
            for offset in 0..<2 {
                try autoreleasepool {
                    try poisonDestination()
                    if (round + offset) % 2 == 0 {
                        let timing = try cpuCopy()
                        if round >= warmup {
                            cpuWall.append(timing.wall); cpuMemcpy.append(timing.memcpy)
                        }
                    } else {
                        let timing = try gpuCopy()
                        if round >= warmup {
                            gpuWall.append(timing.wall); gpuSetup.append(timing.setup); gpuWait.append(timing.wait)
                            if let gpu = timing.gpu { gpuExecution.append(gpu) }
                        }
                    }
                    try verifyVisibleBytes()
                }
            }
        }
        func report(_ label: String, _ values: [Double]) {
            let sorted = values.sorted()
            guard !sorted.isEmpty else {
                print("[RAWCopy] \(label) unavailable")
                return
            }
            let mid = sorted.count / 2
            let median = sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
            let p95 = sorted[max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1)]
            print(String(format: "[RAWCopy] %@ n=%d median_ms=%.3f p95_ms=%.3f p99_ms=%.3f max_ms=%.3f", label, sorted.count, median, p95, sorted[Int(ceil(Double(sorted.count) * 0.99)) - 1], sorted.last!))
        }
        XCTAssertEqual(cpuWall.count, rounds)
        XCTAssertEqual(gpuWall.count, rounds)
        print("[RAWCopy] \(device.name) \(width)x\(height) visible_bytes=\(visibleRowBytes * height) src_stride=\(srcStride) dst_stride=\(dstStride) exact_checks=\((warmup + rounds) * 2) thermal=\(thermalStart)->\(ProcessInfo.processInfo.thermalState.rawValue) isolated_warm_buffers=true")
        report("CPU lock+memcpy+unlock wall", cpuWall)
        report("CPU memcpy only", cpuMemcpy)
        report("GPU bind+encode+commit+wait wall", gpuWall)
        report("GPU bind+encode setup", gpuSetup)
        report("GPU commit+wait", gpuWait)
        report("GPU command execution", gpuExecution)
        withExtendedLifetime((source, destination)) {}
    }
    #endif

    func testRecordingThreadgroupBenchmark() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires native device Metal timing and 10-bit IOSurface output")
        #else
        let pipeline = try XCTUnwrap(MetalPipeline())
        XCTAssertTrue(pipeline.runRecordingThreadgroupBenchmark())
        #endif
    }

    func testFusedLogPackingRegression() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires native 10-bit IOSurface output")
        #else
        let pipeline = try XCTUnwrap(MetalPipeline())
        let cache = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let frozenURL = cache.appendingPathComponent("OwLens-Build67-reference.metallib")
        guard FileManager.default.fileExists(atPath: frozenURL.path) else {
            XCTFail("Independent Build 67 Metal library required; no same-library substitute")
            return
        }
        let digest = SHA256.hash(data: try Data(contentsOf: frozenURL)).map { String(format: "%02x", $0) }.joined()
        guard digest == "526691fbc63dbc08a14a627f6239a49cf6deab4527e53b8b1fd749d26c4f7711" else {
            return XCTFail("Expected published Build 67 release metallib, received \(digest)")
        }
        let baseline = try XCTUnwrap(MetalPipeline(customLibraryURL: frozenURL))
        XCTAssertFalse(pipeline.benchmarkEnableFusedLogPacking, "Experiment must default off")
        XCTAssertFalse(baseline.benchmarkHasFusedLogPacking)
        XCTAssertTrue(pipeline.runFusedLogPackingRegression(reference: baseline))
        #endif
    }

    func testCropRegionRegression() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires native 10-bit IOSurface output")
        #else
        let pipeline = try XCTUnwrap(MetalPipeline())
        let cache = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let frozenURL = cache.appendingPathComponent("OwLens-Build60-baseline.metallib")
        guard FileManager.default.fileExists(atPath: frozenURL.path) else {
            throw XCTSkip("Independent frozen Build 60 Metal library required; no same-library substitute")
        }
        let baseline = try XCTUnwrap(MetalPipeline(customLibraryURL: frozenURL))
        XCTAssertFalse(baseline.benchmarkHasCropRegion, "Must use the independent pre-optimization library")
        XCTAssertFalse(baseline.benchmarkHasDefectRegion)
        XCTAssertTrue(pipeline.runCropRegionRegression(referencePipeline: baseline))
        print("[CropRegion] Independent Build 60 iOS metallib comparison passed if assertions succeed")
        #endif
    }
}
