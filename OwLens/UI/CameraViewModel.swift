import Foundation
import AVFoundation
import Combine
import Metal
import Photos
import QuartzCore
import simd
import UIKit
import UniformTypeIdentifiers
import SwiftUI
import os

/// Publish the ticking counters only to the small recording status view.
@MainActor
final class RecordingClock: ObservableObject {
    @Published var elapsed = "00:00"
    @Published var remaining = "—"
    @Published var secondsLeft = 0
}

/// Dedicated observable object holding live audio peak levels.
/// Throttled to ~15 Hz with a deadband filter, isolating VU meter animations
/// to `MicButton` without invalidating the parent camera HUD.
@MainActor
final class AudioMonitor: ObservableObject {
    struct Levels: Equatable {
        var left: Float = 0
        var right: Float = 0
        var channels: Int = 0
        var clipped = false
        var leftPeak: Float = 0
        var rightPeak: Float = 0
    }
    @Published private(set) var levels = Levels()
    private var clippingUntil: CFTimeInterval = 0
    private var leftHoldUntil: CFTimeInterval = 0
    private var rightHoldUntil: CFTimeInterval = 0
    var level: Float { max(levels.left, levels.right) }
    static func dbFS(_ amplitude: Float) -> Float { max(-60, 20 * log10(max(0.001, amplitude))) }
    static func meterFraction(_ amplitude: Float) -> CGFloat { CGFloat((dbFS(amplitude) + 60) / 60) }

    func update(left: Float, right: Float, channels: Int, now: CFTimeInterval = CACurrentMediaTime()) {
        if levels.channels != channels { reset() }
        let l = min(1, max(0, left)), r = channels > 1 ? min(1, max(0, right)) : 0
        if max(l, r) >= 0.999 { clippingUntil = now + 1.5 }
        let leftPeak: Float
        let rightPeak: Float
        if l >= levels.leftPeak || now >= leftHoldUntil {
            leftPeak = l; leftHoldUntil = now + 0.8
        } else { leftPeak = levels.leftPeak }
        if r >= levels.rightPeak || now >= rightHoldUntil {
            rightPeak = r; rightHoldUntil = now + 0.8
        } else { rightPeak = levels.rightPeak }
        let value = Levels(left: max(l, levels.left * 0.78), right: channels > 1 ? max(r, levels.right * 0.78) : 0,
                           channels: channels, clipped: now < clippingUntil,
                           leftPeak: leftPeak,
                           rightPeak: rightPeak)
        if value != levels { levels = value }
    }

    func reset() {
        clippingUntil = 0; leftHoldUntil = 0; rightHoldUntil = 0
        if levels != Levels() { levels = Levels() }
    }
}

/// High-frequency isolated state for lossless sensor-crop zoom.
/// Decoupled from `CameraViewModel` to eliminate full HUD and root-view invalidations
/// during 60/120 Hz gesture tracking.
@MainActor
final class ZoomMonitor: ObservableObject {
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published var isWheelActive: Bool = false
    @Published var isSwitcherExpanded: Bool = false

    var onZoomChanged: (@Sendable (Float) -> Void)?
    /// The writer is still consuming late RAW frames after the stop tap.
    var isZoomFrozen = false
    private var zoomDismissTask: Task<Void, Never>?

    init() {}

    /// Sets the zoom factor.
    /// Updates the GPU Metal pipeline at zero latency on every call,
    /// and deadband-filters SwiftUI view updates to eliminate main runloop congestion.
    func setZoom(_ factor: CGFloat) {
        guard !isZoomFrozen else { return }
        let clamped = max(1.0, min(2.0, factor))
        // 1. Direct zero-latency hardware update
        onZoomChanged?(Float(clamped))

        // 2. Deadband check: publish only on measurable change
        guard abs(zoomFactor - clamped) >= 0.002 else { return }
        zoomFactor = clamped
    }

    func resetZoom() {
        setZoom(1.0)
    }

    func showWheelAndSwitcher() {
        cancelDismiss()
        if !isWheelActive {
            isWheelActive = true
        }
        if !isSwitcherExpanded {
            isSwitcherExpanded = true
        }
    }

    func hideWheelAndSwitcher() {
        cancelDismiss()
        if isWheelActive {
            isWheelActive = false
        }
        if isSwitcherExpanded {
            isSwitcherExpanded = false
        }
    }

    func toggleSwitcher() {
        Haptics.selection()
        if isSwitcherExpanded {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                hideWheelAndSwitcher()
            }
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                showWheelAndSwitcher()
            }
            scheduleDismiss(delaySeconds: 3.5)
        }
    }

    func showWheel() {
        showWheelAndSwitcher()
    }

    func hideWheel() {
        hideWheelAndSwitcher()
    }

    func cancelDismiss() {
        zoomDismissTask?.cancel()
        zoomDismissTask = nil
    }

    func scheduleDismiss(delaySeconds: Double = 3.5) {
        zoomDismissTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        zoomDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                self.isWheelActive = false
                self.isSwitcherExpanded = false
            }
        }
    }

    func effectiveZoomString(baseMultiplier: Float) -> String {
        let effective = Float(zoomFactor) * baseMultiplier
        if effective >= 10.0 {
            return String(format: "%.0f×", effective)
        } else if abs(effective.rounded() - effective) < 0.05 {
            return String(format: "%.0f×", effective)
        } else {
            return String(format: "%.1f×", effective)
        }
    }

    func equivalentFocalLengthString(deviceType: AVCaptureDevice.DeviceType?) -> String {
        let baseFocal: Float
        switch deviceType {
        case .builtInUltraWideCamera: baseFocal = 13.0
        case .builtInTelephotoCamera: baseFocal = 77.0
        default: baseFocal = 24.0
        }
        let focal = Int((baseFocal * Float(zoomFactor)).rounded())
        return "\(focal)mm"
    }
}

/// Require consecutive stable colour ratios before showing green. This
/// measures convergence only. It never delays the shutter or averages scenes.
struct WhiteBalanceStability {
    private var anchor: SIMD2<Float>?
    private var since = 0.0
    private var last = 0.0
    private var lens = ""

    mutating func settled(_ ratios: SIMD2<Float>, lensID: String, adjusting: Bool, now: Double) -> Bool {
        guard !adjusting, ratios.x.isFinite, ratios.y.isFinite, ratios.x > 0, ratios.y > 0 else {
            anchor = nil
            return false
        }
        defer { last = now }
        if let anchor, lens == lensID, now > last, now - last <= 0.6,
           abs(ratios.x / anchor.x - 1) <= 0.01, abs(ratios.y / anchor.y - 1) <= 0.01 {
            return now - since >= 0.3
        }
        anchor = ratios
        lens = lensID
        since = now
        return false
    }
}

/// Central view model — CaptureController → RawFrameBuffer → MetalPipeline → preview + VideoWriter.
@MainActor
final class CameraViewModel: NSObject, ObservableObject, UIDocumentPickerDelegate {
    // MARK: - Published State

    /// High-speed direct preview feed to MTKView. Eliminates per-frame SwiftUI re-renders.
    let previewFeed = PreviewFeed()
    // The control reflects the remembered choice. The actual screen is temporarily
    // restored while the app is inactive and dimmed again when it returns.
    @Published private(set) var isScreenDimmed = CameraScreenDimming.isRememberedEnabled()
    private var dimmedScreen: UIScreen?
    private var brightnessBeforeDimming: CGFloat?
    private var appliedDimBrightness: CGFloat?
    @Published private(set) var preferences = CameraPreferences.load() {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save()
            if preferences.rememberSettings != oldValue.rememberSettings {
                if preferences.rememberSettings {
                    persistConfiguration()
                    schedulePreferenceSave()
                } else {
                    preferenceSaveTask?.cancel()
                    preferenceSaveTask = nil
                    lastPersistedConfiguration = nil
                }
            }
            if preferences.audioCodec != oldValue.audioCodec {
                refreshIdleCapacity()
                persistConfiguration()
                schedulePreferenceSave()
            }
        }
    }
    private var preferenceSaveTask: Task<Void, Never>?
    private var lastPersistedConfiguration: CameraConfiguration?
    private var restoringConfiguration = true
    private var initialConfiguration: CameraConfiguration?
    private var restoredZoom: (lensID: String, zoom: Double)?

    @Published var isRecording = false
    @Published var isSaving = false
    @Published var controlsLocked = false
    private var wasControlsLockedBeforeRecording = false
    private var wasAutoWBBeforeRecording = false
    @Published var thermalState: ProcessInfo.ThermalState = .nominal
    @Published var selectedCurve: LogCurveType = .sLog3Cine {
        didSet {
            guard !isRecording else { return }
            let curve = selectedCurve
            configurePipeline { $0.curveType = curve }
            if let dev = captureController.activeDevice {
                updateWBParams(from: dev)
            }
            refreshStatusLine()
            print("[CameraViewModel] Log curve switched to: \(selectedCurve.displayName)")
        }
    }
    @Published private(set) var availableFormats: [RecordingFormat] = [.openGate, .hd169]
    private var resolutionLensID: String?
    private var resolutionSize = CGSize.zero

    private func updateResolutionOptions(lensID: String, width: Int, height: Int, ultra: Bool) {
        guard !isRecording, !isSaving, captureController.currentLensUniqueID == lensID else { return }
        let size = CGSize(width: width, height: height)
        if lensID != resolutionLensID || resolutionSize != size {
            resolutionLensID = lensID
            resolutionSize = size
            availableFormats = RecordingFormat.available(width: width, height: height,
                encodable: DeviceCapabilities.highResolutionFormats, lowLatencyUltraWide: ultra)
        }
        if !availableFormats.contains(selectedFormat), let fallback = availableFormats.first {
            selectedFormat = fallback
            showToast("Switched to " + fallback.detailLabel + " for this lens")
        }
    }

    @Published var selectedFormat: RecordingFormat = .openGate {
        didSet {
            guard !isRecording else { return }
            updateProcessingDimensions()
            if selectedBitrate.rawValue > selectedFormat.maxBitratePreset.rawValue {
                selectedBitrate = selectedFormat.suggestedBitratePreset
            }
            if selectedFormat.requiresHEVC && (selectedCodec == .proRes422 || selectedCodec == .proRes422HQ) {
                selectedCodec = .hevc
            }
            refreshIdleCapacity()
            refreshStatusLine()
        }
    }
    @Published var selectedFPS: CaptureFrameRate = .fps24 {
        didSet {
            guard !controlsLocked, !isRecording else { return }
            captureController.lockCaptureTo24FPS()
            activeFPS = selectedFPS.rawValue
            // 180° shutter rule is now natively maintained by the angle system.
            // We just need to refresh limits and push the new duration to hardware.
            seedControlRanges()
            if isCameraReady { applyManualExposureAndWB() }
            refreshIdleCapacity()
            refreshStatusLine()
        }
    }
    @Published var preferHEVC422 = (UserDefaults.standard.object(forKey: "preferHEVC422") as? Bool)
        ?? (ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 17, minorVersion: 4, patchVersion: 0)) && DeviceCapabilities.hardwareMachineIdentifier() == "iPhone13,3") {
        didSet { UserDefaults.standard.set(preferHEVC422, forKey: "preferHEVC422") }
    }
    @Published var selectedBitrate: BitratePreset = RecordingFormat.openGate.suggestedBitratePreset {
        didSet {
            guard !controlsLocked else { return }
            refreshIdleCapacity()
            refreshStatusLine()
        }
    }
    @Published var selectedCodec: VideoCodecOption = .hevc {
        didSet {
            guard !isRecording else { return }
            if (selectedCodec == .proRes422 || selectedCodec == .proRes422HQ) && selectedFormat.requiresHEVC {
                // ProRes hardware encoding is strictly supported for 16:9 on iOS
                selectedFormat = .hd169
            }
            refreshIdleCapacity()
            refreshStatusLine()
        }
    }
    /// User-adjustable denoise strength (0.0–1.0). Default = 1.0.
    @Published var denoiseStrength: Float = 1.0 {
        didSet {
            let strength = denoiseStrength
            configurePipeline { $0.denoiseStrength = strength }
            // Last configuration persistence is centralized below.
            print("[CameraViewModel] Denoise strength: \(denoiseStrength)")
        }
    }
    @Published private(set) var selectedSaveDestination: VideoSaveDestination = .photos {
        didSet { refreshIdleCapacity() }
    }
    @Published var audioSources: [AudioSourceOption] = []
    @Published private(set) var selectedAudioSource: AudioSourceOption = .none {
        didSet { isAudioMutedUnsafe = selectedAudioSource.portUID == nil }
    }
    @Published private(set) var audioInputPreference = AudioInputPreference()
    @Published private(set) var isMicUnavailable = true
    private var micSwitchAttempts = 0
    private var micRetryTask: Task<Void, Never>?
    @Published var isSwitchingMic = false
    @Published var isSwitchingLens = false

    /// Dynamic back lenses for this device.
    @Published var availableLenses: [LensOption] = []
    @Published var selectedLens: LensOption? {
        didSet {
            guard !controlsLocked, !isRecording, !isSaving, !isConfiguringCamera else { return }
            guard let lens = selectedLens else { return }
            guard oldValue?.uniqueID != lens.uniqueID else { return }
            applyLens()
        }
    }

    // MARK: - Lossless Sensor-Crop Zoom (1.0x ... 2.0x)

    /// Isolated high-frequency zoom monitor. Eliminates full HUD and root-view invalidations during dragging.
    let zoomMonitor = ZoomMonitor()

    /// Current sensor-crop zoom factor (1.0 ... 2.0 lossless range).
    var zoomFactor: CGFloat {
        zoomMonitor.zoomFactor
    }

    /// Whether the circular zoom wheel UI is actively expanded.
    var isZoomWheelActive: Bool {
        get { zoomMonitor.isWheelActive }
        set { zoomMonitor.isWheelActive = newValue }
    }

    private var pinchStartZoom: CGFloat = 1.0

    /// Formatted effective zoom label (e.g. "1.0×", "1.4×", "2.0×").
    var effectiveZoomString: String {
        zoomMonitor.effectiveZoomString(baseMultiplier: selectedLens?.baseMultiplier ?? 1.0)
    }

    /// Approximate 35mm equivalent focal length string (e.g. "24mm", "35mm", "48mm").
    var equivalentFocalLengthString: String {
        zoomMonitor.equivalentFocalLengthString(deviceType: selectedLens?.deviceType)
    }

    /// Sets the zoom factor smoothly with clamping to 1.0...2.0.
    func setZoomFactor(_ factor: CGFloat) {
        zoomMonitor.setZoom(factor)
    }

    /// Resets zoom back to 1.0 (un-cropped full sensor).
    func resetZoom() {
        zoomMonitor.resetZoom()
    }

    /// Opens or touches the zoom wheel with auto-dismiss timeout.
    func touchZoomWheel() {
        zoomMonitor.showWheel()
        zoomMonitor.scheduleDismiss()
    }

    func scheduleZoomWheelDismiss(delaySeconds: Double = 2.5) {
        zoomMonitor.scheduleDismiss(delaySeconds: delaySeconds)
    }

    func handlePinchChanged(scale: CGFloat) {
        guard !isSaving else { return }
        zoomMonitor.cancelDismiss()
        if !zoomMonitor.isWheelActive {
            pinchStartZoom = zoomFactor
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                zoomMonitor.showWheel()
            }
        }
        let target = pinchStartZoom * scale
        zoomMonitor.setZoom(target)
    }

    func handlePinchEnded() {
        pinchStartZoom = zoomFactor
        zoomMonitor.scheduleDismiss()
    }

    @Published var showGrid = false
    @Published var showClipping = false {
        didSet {
            let enabled = showClipping
            clippingPreviewEnabled.withLock { $0 = enabled }

        }
    }
    nonisolated private let clippingPreviewEnabled = OSAllocatedUnfairLock(initialState: false)
    @Published var showFocusPeaking = false {
        didSet {
            let enabled = showFocusPeaking
            peakingPreviewEnabled.withLock { $0 = enabled }

        }
    }
    nonisolated private let peakingPreviewEnabled = OSAllocatedUnfairLock(initialState: false)
    @Published var showScopes = true { didSet { showScopesUnsafe = showScopes && !isHUDHidden } }
    let scopeMonitor = ScopeMonitor()
    var scopeData: ScopeData { scopeMonitor.scopeData }
    /// Optional viewfinder display transform; defaults to false so log preview remains untouched.
    @Published var showDisplayLUT: Bool = false
    @Published var importedLUTs: [ImportedLUT] = []
    @Published var selectedLUTID: UUID? = nil
    @Published var lutIntensity: Float = 1.0 {
        didSet {
            let clamped = lutIntensity.isFinite ? min(1, max(0, lutIntensity)) : 1.0
            if clamped != lutIntensity { lutIntensity = clamped; return }
            UserDefaults.standard.set(clamped, forKey: LUTLibrary.intensityKey)
        }
    }
    @Published var activePreviewLUT: ActivePreviewLUT? = nil
    @Published var lutImportStatus: String? = nil
    private var activeDocumentPickerMode: DocumentPickerMode = .saveFolder
    private enum DocumentPickerMode { case saveFolder, lut, lutFolder }

    var selectedLUT: ImportedLUT? {
        guard let id = selectedLUTID else { return nil }
        return importedLUTs.first { $0.id == id }
    }

    var isCustomLUTActive: Bool {
        showDisplayLUT && activePreviewLUT != nil
    }
    @Published var showLevel = false {
        didSet {
            updateLevelMonitoring()

        }
    }

    @Published var wbTint: Float = 0.0 {
        didSet {
            guard !isAutoWhiteBalanceEnabled, !controlsLocked else { return }
            frozenWB = nil
            scheduleExposureUpdate()
        }
    }

    @Published var meteringMode: MeteringMode = .matrix {
        didSet {
            captureController.setMeteringMode(meteringMode)
        }
    }

    let levelMonitor = LevelMonitor()

    private func updateLevelMonitoring() {
        if showLevel && isAppActive && isCameraReady {
            levelMonitor.start()
        } else {
            levelMonitor.stop()
        }
    }

    /// Frame count for recording telemetry (not published to avoid thrashing SwiftUI on every frame).
    private(set) var frameCount: Int = 0
    let recordingClock = RecordingClock()
    @Published var statusText: String = "Starting…"
    private var errorDismissWork: DispatchWorkItem?
    @Published var errorMessage: String? {
        didSet {
            errorDismissWork?.cancel()
            errorDismissWork = nil
            // Save/stop errors must remain visible until acknowledged.
            if errorMessage != nil && !isSaving {
                let work = DispatchWorkItem { [weak self] in
                    self?.errorMessage = nil
                }
                errorDismissWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
            }
        }
    }
    @Published var droppedFrames: Int = 0

    /// Runtime device probe (set once at setup).
    @Published private(set) var capabilities: DeviceCapabilities?
    /// No Bayer RAW — hard gate, record disabled.
    @Published private(set) var isDeviceUnsupportedForLog = false
    /// Allow-list miss — soft warning, record still allowed.
    @Published private(set) var showUnverifiedDeviceWarning = false
    /// True when session started (or hard-failed setup) so splash can dismiss.
    @Published private(set) var isCameraReady = false {
        didSet {
            if isCameraReady {
                refreshIdleCapacity()
                syncStorageMonitor()
            }
        }
    }
    /// Unlike a transient HUD error, this persists until the user retries.
    @Published private(set) var cameraFailureMessage: String?

    @Published private(set) var isoValue: Float = 100
    @Published private(set) var shutterValue: Float = 180
    @Published private(set) var wbKelvin: Float = 5600

    private var frozenWB: (lens: String, gains: AVCaptureDevice.WhiteBalanceGains)?
    private var wbStability = WhiteBalanceStability()
    nonisolated private let wbRevision = OSAllocatedUnfairLock(initialState: UInt64(0))

    @Published var isAutoWhiteBalanceEnabled: Bool = false {
        didSet {
            guard oldValue != isAutoWhiteBalanceEnabled else { return }
            wbStability = WhiteBalanceStability()
            isAutoWhiteBalanceAdjusting = isAutoWhiteBalanceEnabled
            if isAutoWhiteBalanceEnabled { frozenWB = nil }
            // The lock path already supplies exact gains to hardware and Metal.
            if frozenWB != nil { return }
            let enabled = isAutoWhiteBalanceEnabled
            configurePipeline { $0.isAutoWBEnabled = enabled }
            if !isAutoWhiteBalanceEnabled {
                wbStopIndex = ExposureStops.nearestIndex(in: wbStops, to: wbKelvin)
            }
            if isCameraReady { applyManualExposureAndWB() }
        }
    }

    @Published private(set) var isAutoWhiteBalanceAdjusting: Bool = false

    var remainingRecordSeconds: Int { recordingClock.secondsLeft }
    private var recordingCapacityTask: Task<Void, Never>?

    private var idleCapacityTask: Task<Void, Never>?
    private var storageRefreshTimer: Timer?


    @Published private(set) var focusLensPosition = CaptureController.farthestFocus

    var supportsManualFocus: Bool {
        guard let device = captureController.activeDevice else { return false }
        return CaptureController.supportsManualFocus(device)
    }

    // Exposure / WB control values

    /// Discrete stop lists (snap slider).
    @Published private(set) var isoStops: [Float] = ExposureStops.isoStops(in: 50...2000)
    @Published private(set) var wbStops: [Float] = ExposureStops.wbStops()

    @Published var isoStopIndex: Int = 0 {
        didSet {
            guard !isoStops.isEmpty else { return }
            let i = ExposureStops.clampIndex(isoStopIndex, count: isoStops.count)
            if i != isoStopIndex { isoStopIndex = i; return }
            let v = isoStops[i]
            guard v != isoValue else { return }
            isoValue = v
            guard !controlsLocked else { return }
            scheduleExposureUpdate()
        }
    }

    func setISOWithSnapping(_ rawValue: Float) {
        guard !controlsLocked else { return }
        let snapTargets: [Float] = [50, 100, 200, 400, 800, 1600, 3200].filter { isoRange.contains($0) }
        var finalValue = rawValue
        var didSnap = false

        for target in snapTargets {
            let logDiff = abs(log2(max(1.0, rawValue)) - log2(max(1.0, target)))
            // Magnetic snap radius of ~0.10 stops (~7% difference)
            if logDiff < 0.10 {
                finalValue = target
                didSnap = true
                break
            }
        }

        if !didSnap {
            // Round to nearest 5 for clean intervals
            finalValue = (finalValue / 5.0).rounded() * 5.0
        }

        finalValue = max(isoRange.lowerBound, min(isoRange.upperBound, finalValue))

        if finalValue != isoValue {
            let wasDifferent = abs(isoValue - finalValue) >= 1.0
            isoValue = finalValue
            if let idx = isoStops.firstIndex(where: { abs($0 - finalValue) < 5 }) {
                isoStopIndex = idx
            }
            if didSnap && wasDifferent {
                Haptics.selection()
            }
            if isCameraReady { scheduleExposureUpdate() }
        }
    }

    func setShutterAngleWithSnapping(_ rawValue: Float) {
        guard !controlsLocked else { return }
        let snapTargets: [Float] = [45.0, 90.0, 144.0, 172.8, 180.0, 360.0].filter { shutterRange.contains($0) }
        var finalValue = rawValue
        var didSnap = false
        
        for target in snapTargets {
            // Magnetic snap radius of 6 degrees
            if abs(rawValue - target) < 6.0 {
                finalValue = target
                didSnap = true
                break
            }
        }
        
        finalValue = max(shutterRange.lowerBound, min(shutterRange.upperBound, finalValue))
        
        if finalValue != shutterValue {
            let wasDifferent = abs(shutterValue - finalValue) > 0.05
            shutterValue = finalValue
            if didSnap && wasDifferent {
                Haptics.selection()
            }
            if isCameraReady { scheduleExposureUpdate() }
        }
    }

    var shutterSpeedText: String {
        let angle = Double(shutterValue)
        let fps = activeFPS
        guard angle > 0, fps > 0 else { return "" }
        let duration = angle / (360.0 * fps)
        guard duration > 0 else { return "" }
        let denom = Int((1.0 / duration).rounded())
        return "1/\(denom)s"
    }
    @Published var wbStopIndex: Int = 0 {
        didSet {
            guard !wbStops.isEmpty else { return }
            let i = ExposureStops.clampIndex(wbStopIndex, count: wbStops.count)
            if i != wbStopIndex { wbStopIndex = i; return }
            guard !isAutoWhiteBalanceEnabled else { return }
            let v = wbStops[i]
            guard v != wbKelvin else { return }
            frozenWB = nil
            wbKelvin = v
            guard !controlsLocked else { return }
            scheduleExposureUpdate()
        }
    }

    @Published var activePanel: ControlPanel? = nil

    // MARK: - Real-Time Audio & Battery Telemetry
    let audioMonitor = AudioMonitor()
    var audioLevel: Float { audioMonitor.level }
    nonisolated(unsafe) private var lastAudioLevelUpdateTime: CFTimeInterval = 0
    // Audio callback queue owns these accumulated peaks; no main-thread audio processing.
    nonisolated(unsafe) private var accumulatedAudioPeaks = SIMD2<Float>(repeating: 0)
    nonisolated(unsafe) private var accumulatedAudioChannels = 0

    @Published var batteryLevel: Float = {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let raw = UIDevice.current.batteryLevel
        return raw >= 0 ? raw : -1.0
    }()
    @Published var isBatteryCharging: Bool = false

    // Session-bound diagnostics only. No per-frame battery reads or new timer.
    private struct RecordingEnergySample {
        let startedAt: CFTimeInterval
        let startBattery: Float
        let startThermal: Int
        let startLowPower: Bool
        let startBrightness: CGFloat
        var peakThermal: Int
        var observedExternalPower: Bool
        var observedUnknownPower: Bool
        var lowPowerChanged = false
    }
    private var recordingEnergySample: RecordingEnergySample?

    // MARK: - HUD State & Toast Notifications
    @Published var isHUDHidden: Bool = false {
        didSet {
            showScopesUnsafe = showScopes && !isHUDHidden
            let hidden = isHUDHidden
            hudHiddenState.withLock { $0 = hidden }
            syncStorageMonitor()
            if isHUDHidden {
                audioMonitor.reset()
            } else {
                if isAppActive { updateBatteryStatus(); refreshIdleCapacity() }
            }
        }
    }
    @Published var activeToast: String? = nil
    private var toastWorkItem: DispatchWorkItem?

    var isoRange: ClosedRange<Float> = 50...2000
    var shutterRange: ClosedRange<Float> = 11.25...360.0

    // MARK: - Pipeline

    let captureController = CaptureController()
    nonisolated let metalPipeline: MetalPipeline?
    nonisolated private let videoWriter = VideoWriter()
    /// Eight 12 MP Bayer frames bound the backlog to about a third of a second.
    nonisolated(unsafe) private let frameBuffer = RawFrameBuffer(capacity: 8)

    private var cancellables = Set<AnyCancellable>()
    /// Debounce rapid slider changes to avoid blocking the main thread on lockForConfiguration().
    private var exposureDebounceWork: DispatchWorkItem?
    private var recordingStartTime: Date?
    private var lastRecordingProgressTime: CFTimeInterval = 0
    private var lastRecordedDuration: Double = 0
    private var recordingTimer: Timer?
    private var saveBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    nonisolated(unsafe) private var frameIndex: Int64 = 0
    private var filesFolderBookmark: Data?
    private let filesFolderBookmarkKey = "OwLens.FilesFolderBookmark"

    private let processQueue = DispatchQueue(label: "raw.process.queue", qos: .userInteractive)
    private let recordingQueue = DispatchQueue(label: "com.owlens.recording", qos: .userInteractive)
    private let exposureControlQueue = DispatchQueue(label: "com.owlens.exposure", qos: .userInitiated)
    nonisolated private let processLock = OSAllocatedUnfairLock()
    nonisolated(unsafe) private var freeSlots: Set<Int> = [0, 1, 2]

    private struct RecordedOutput: @unchecked Sendable {
        let pixels: CVPixelBuffer?
        let timestamp: CMTime
        let releaseSlot: () -> Void
    }

    // Each sequence number owns a slot until its output reaches the writer queue.
    nonisolated private let submittedRecordingWork = DispatchGroup()
    nonisolated(unsafe) private var nextDispatchSequenceID: UInt64 = 0
    nonisolated(unsafe) private var nextOutputSequenceID: UInt64 = 0
    nonisolated(unsafe) private var pendingVideoWrites = 0
    nonisolated(unsafe) private var pendingAudioWrites = 0
    nonisolated(unsafe) private var audioQueueOverflows = 0
    nonisolated private let lastFreshFrameAt = OSAllocatedUnfairLock(initialState: CFTimeInterval(0))
    nonisolated(unsafe) private var writerQueueDrops = 0
    nonisolated(unsafe) private var gpuFrameCount = 0
    nonisolated(unsafe) private var gpuMilliseconds = 0.0
    nonisolated(unsafe) private var gpuMaxMilliseconds = 0.0
    nonisolated(unsafe) private var gpuFrameFailures = 0
    nonisolated(unsafe) private var reorderBuffer: [UInt64: RecordedOutput] = [:]

    nonisolated(unsafe) private var activeEncodeWidth = 2016
    nonisolated(unsafe) private var activeEncodeHeight = 1512
    nonisolated(unsafe) private var activeFPS: Double = 30
    // Owned by processQueue; applies only to unrecorded viewfinder frames.
    nonisolated(unsafe) private var lastPreviewProcessingTime: CFTimeInterval = 0
    nonisolated private let processingZoom = OSAllocatedUnfairLock(initialState: Float(1))
    nonisolated(unsafe) private var isRecordingUnsafe = false
    nonisolated(unsafe) private var activeRecordingSessionID: UInt64 = 0
    nonisolated private let recordingFlip180 = OSAllocatedUnfairLock(initialState: false)
    nonisolated private let audioMutedState = OSAllocatedUnfairLock(initialState: true)
    nonisolated private var isAudioMutedUnsafe: Bool {
        get { audioMutedState.withLock { $0 } }
        set { audioMutedState.withLock { $0 = newValue } }
    }
    nonisolated private let scopesState = OSAllocatedUnfairLock(initialState: true)
    nonisolated private let hudHiddenState = OSAllocatedUnfairLock(initialState: false)
    nonisolated private let monitoringThermalState = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.thermalState)
    nonisolated private var showScopesUnsafe: Bool {
        get { scopesState.withLock { $0 } }
        set { scopesState.withLock { $0 = newValue } }
    }
    private struct PreviewTelemetry {
        var lastPreview: CFTimeInterval = 0
        var lastScope: CFTimeInterval = 0
        var lastHUD: CFTimeInterval = 0
    }
    nonisolated private let previewTelemetry = OSAllocatedUnfairLock(initialState: PreviewTelemetry())
    nonisolated private let appActiveState = OSAllocatedUnfairLock(initialState: true)
    nonisolated var isAppActive: Bool {
        get { appActiveState.withLock { $0 } }
        set { appActiveState.withLock { $0 = newValue } }
    }
    /// Measured LSC override from device calibration (set once at setup).
    nonisolated(unsafe) private var lscOverride: LSCCoefficients?

    /// Measured noise coefficients from device calibration (set once at setup).
    nonisolated(unsafe) private var noiseCoeffs: (shot: Float, read: Float) = (0.012, 0.0004)
    /// Noise profile for per-ISO coefficient lookup (nil on unknown device).
    nonisolated(unsafe) private var noiseProfileForISO: NoiseProfile?
    /// Latest calibrated color matrices extracted from DNG metadata.
    nonisolated(unsafe) private var latestColorMatrix: simd_float3x3?
    nonisolated(unsafe) private var latestSGamut3CineMatrix: simd_float3x3?
    nonisolated(unsafe) private var latestAppleWideGamutMatrix: simd_float3x3?
    nonisolated(unsafe) private var matrixLensID: String?
    nonisolated private let processingLens = OSAllocatedUnfairLock(initialState: Optional<String>.none)
    private var isConfiguringCamera = false
    private var needsCameraRebuild = false
    private var pendingMediaResetResume = false
    private var pendingSessionResume = false
    private var recordingAudioCodec: AudioCodecOption?
    private var recordingAudioChannels = 0
    private var recordingCurve: LogCurveType = .sLog3Cine
    private var recordingStorageURL: URL?
    private var recordingStorageRate: Double?

    /// All mutable shader parameters belong to the same serial queue as GPU submission.
    private func configurePipeline(_ update: (MetalPipeline) -> Void) {
        processQueue.sync {
            if let pipeline = metalPipeline { update(pipeline) }
        }
    }

    private func updateProcessingDimensions() {
        let width = selectedFormat.width, height = selectedFormat.height
        processQueue.sync {
            activeEncodeWidth = width
            activeEncodeHeight = height
        }
    }

    enum ControlPanel: String, Identifiable {
        case exposure, iso, shutter, wb, focus, format, bitrate, denoise, mic, lens, save, logCurve, lut
        var id: String { rawValue }
    }

    // MARK: - Init

    override init() {
        let pipeline = MetalPipeline()
        metalPipeline = pipeline
        super.init()
        // Retire the old independent power-profile preference.
        UserDefaults.standard.removeObject(forKey: "OwLens.PowerMode.v1")
        _ = Self.recoverPendingRecordingsOnLaunch
        zoomMonitor.onZoomChanged = { [weak self] z in
            self?.processingZoom.withLock { $0 = z }
        }
        captureController.sharedCommandQueue = pipeline?.commandQueue

        showScopesUnsafe = showScopes && !isHUDHidden
        captureController.setWindNoiseRemovalEnabled(false)
        captureController.setAudioZoomEnabled(false)
        startBatteryMonitoring()
        loadFilesFolderBookmark()
        loadLUTLibrary()
        preferences.save() // Drop retired Build 45 preferences without touching recordings or preset data.
        UserDefaults.standard.set(true, forKey: "OwLens.HapticsEnabled")
        if preferences.rememberSettings, let savedDenoise = UserDefaults.standard.object(forKey: "OwLens.DenoiseStrength") as? Float, savedDenoise.isFinite {
            denoiseStrength = min(1, max(0, savedDenoise))
        } else {
            denoiseStrength = 1.0
        }
        metalPipeline?.denoiseStrength = denoiseStrength
        metalPipeline?.zoomFactor = Float(zoomFactor)
        metalPipeline?.curveType = selectedCurve
        let initialThermalState = ProcessInfo.processInfo.thermalState
        thermalState = initialThermalState
        metalPipeline?.thermalState = initialThermalState
        monitoringThermalState.withLock { $0 = initialThermalState }
        activeEncodeWidth = selectedFormat.width
        activeEncodeHeight = selectedFormat.height
        activeFPS = selectedFPS.rawValue
        selectedBitrate = selectedFormat.suggestedBitratePreset
        // Open Gate + HEVC is the universal default. ProRes remains an explicit
        // option only on hardware that supports it, rather than changing framing
        // and codec behind the user's back at launch.
        selectedCodec = .hevc
        initialConfiguration = preferences.rememberSettings ? CameraConfiguration.load() : nil
        lastPersistedConfiguration = initialConfiguration
        objectWillChange.sink { [weak self] _ in
            self?.schedulePreferenceSave()
        }.store(in: &cancellables)
        zoomMonitor.$zoomFactor.dropFirst().sink { [weak self] _ in
            self?.schedulePreferenceSave()
        }.store(in: &cancellables)

        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let state = ProcessInfo.processInfo.thermalState
                self.thermalState = state
                self.monitoringThermalState.withLock { $0 = state }
                if let sample = self.recordingEnergySample {
                    self.recordingEnergySample?.peakThermal = max(sample.peakThermal, state.rawValue)
                }
                self.configurePipeline { $0.thermalState = state }
                if state.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    print("[CameraViewModel] Thermal state elevated (\(state.rawValue)) - reducing monitoring workload")
                }
                if state == .critical, self.isRecording {
                    self.stopRecording()
                    self.errorMessage = "Critical temperature — recording stopped to preserve footage. Allow device to cool."
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLowPowerState() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleScreenBrightnessChange() }
            .store(in: &cancellables)

        // Refresh mic list and handle disconnects / connects when route changes
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleAudioRouteChange() }
            .store(in: &cancellables)

        // Handle audio interruptions (incoming phone call, alarm, Siri)
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self else { return }
                guard let userInfo = note.userInfo,
                      let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                switch type {
                case .began:
                    if self.isRecording {
                        self.stopRecording()
                        self.errorMessage = "Audio interrupted (phone call/alarm) — Recording stopped"
                        self.refreshStatusLine()
                    }
                case .ended:
                    if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                        let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                        if options.contains(.shouldResume) {
                            DispatchQueue.global(qos: .userInitiated).async {
                                try? AVAudioSession.sharedInstance().setActive(true)
                            }
                        }
                    }
                    self.refreshAudioSources()
                @unknown default:
                    break
                }
            }
            .store(in: &cancellables)

        // Also catch AVCapture audio device connect/disconnect
        NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let device = note.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
                self?.handleAudioRouteChange()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let device = note.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
                self?.handleAudioRouteChange()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleAppInactive()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name.AVCaptureSessionWasInterrupted, object: captureController.session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                #if DEBUG
                let reason = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber
                print("[CaptureController] interrupted, reason=\(reason?.intValue ?? -1)")
                #endif
                self.isAppActive = false
                self.suspendStandbyWork()

                self.updateLevelMonitoring()
                self.lastFreshFrameAt.withLock { $0 = 0 }
                if self.isRecording { self.stopRecording() }
                self.frameBuffer.flush()
                self.pendingSessionResume = true
                self.statusText = self.isSaving ? "Saving…" : "Camera interrupted"
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .AVCaptureSessionInterruptionEnded, object: captureController.session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard UIApplication.shared.applicationState == .active else { return }
                self?.handleAppActive()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .AVCaptureSessionRuntimeError, object: captureController.session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, !self.isConfiguringCamera, !self.needsCameraRebuild else { return }
                if self.isRecording { self.stopRecording() }
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
                if error?.code == .mediaServicesWereReset, self.captureController.currentLensUniqueID != nil {
                    // Do not restart the graph while an old writer still accepts audio/RAW tails.
                    self.pendingMediaResetResume = true
                    self.lastFreshFrameAt.withLock { $0 = 0 }
                    if !self.isSaving, UIApplication.shared.applicationState == .active {
                        self.handleAppActive()
                    }
                } else {
                    self.enterCameraRecovery(reason: error?.localizedDescription ?? "Camera session failed.")
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleAppActive()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIScene.didActivateNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isCameraReady else { return }
                self.applyRememberedScreenDimming()
            }
            .store(in: &cancellables)

        captureController.previewRequestInterval = { [weak self] in
            guard let self else { return 0 }
            let thermal = self.monitoringThermalState.withLock { $0 }
            let precision = self.clippingPreviewEnabled.withLock { $0 } || self.peakingPreviewEnabled.withLock { $0 }
            return Self.monitoringIntervals(recording: false, thermal: thermal, precision: precision).preview
        }
        captureController.onRawFrameData = { [weak self] frameData in
            self?.handleIncomingFrame(frameData)
        }
        captureController.onManualExposureFailure = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enterCameraRecovery(reason: "Manual exposure failed: \(message)")
            }
        }
        captureController.onAudioSample = { [weak self] sample in
            guard let self else { return }
            self.processAudioSample(sample)
            let audio = SendableBox(value: sample)
            self.processLock.withLock {
                let sessionID = self.activeRecordingSessionID
                guard sessionID > 0, !self.isAudioMutedUnsafe else { return }
                // Bound queued audio ownership if the writer stalls. Do not
                // silently continue recording after an audio queue overflow.
                guard self.pendingAudioWrites < 256 else {
                    self.audioQueueOverflows += 1
                    if self.audioQueueOverflows == 1 {
                        Task { @MainActor [weak self] in
                            guard let self, self.isRecording,
                                  self.processLock.withLock({ self.activeRecordingSessionID == sessionID }) else { return }
                            self.stopRecording()
                            self.errorMessage = "Audio writer stalled — recording stopped to preserve footage."
                        }
                    }
                    return
                }
                self.pendingAudioWrites += 1
                self.recordingQueue.async { [weak self] in
                    guard let self else { return }
                    defer { self.processLock.withLock { self.pendingAudioWrites -= 1 } }
                    guard self.processLock.withLock({ self.activeRecordingSessionID == sessionID }) else { return }
                    _ = self.videoWriter.appendAudio(sampleBuffer: audio.value)
                }
            }
        }

        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncStereoOrientation()
            }
            .store(in: &cancellables)
        syncStereoOrientation()

        refreshIdleCapacity()
        syncStorageMonitor()
    }

    var viewfinderOrientation: UIInterfaceOrientation {
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        if let orientation = activeScene?.effectiveGeometry.interfaceOrientation, orientation != .unknown {
            return orientation
        }
        return .landscapeRight
    }

    private func syncStereoOrientation() {
        guard !isRecording, !isSaving else { return }
        captureController.setStereoOrientation(Self.stereoOrientation(for: viewfinderOrientation))
    }

    nonisolated static func stereoOrientation(for orientation: UIInterfaceOrientation) -> AVAudioSession.StereoOrientation {
        // Both orientation enums describe the interface/connector position,
        // not UIDevice's opposite landscape naming convention.
        switch orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeLeft
        default: return .landscapeRight
        }
    }

    private func suspendStandbyWork() {
        micRetryTask?.cancel()
        micRetryTask = nil
        cancelIdleCapacity()
        storageRefreshTimer?.invalidate()
        storageRefreshTimer = nil
    }

    private func handleAppInactive() {
        stopFocusPull()
        persistConfiguration()
        isAppActive = false

        updateLevelMonitoring()
        lastFreshFrameAt.withLock { $0 = 0 }
        UIApplication.shared.isIdleTimerDisabled = false
        suspendStandbyWork()
        // Stop tagging recording requests before stopping the camera graph.
        if isRecording { stopRecording() }
        restoreScreenBrightness()
        captureController.stopSession()
        frameBuffer.flush()
        previewFeed.reset()
        pendingSessionResume = true
        print("[CameraViewModel] App inactive — capture/GPU paused")
    }

    private func handleAppActive() {
        isAppActive = true
        refreshLowPowerState()
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBatteryStatus()
        refreshIdleCapacity()
        syncStorageMonitor()
        // Never restart the capture/audio graph while a recording tail or
        // Photos transaction still owns the previous session.
        if isSaving {
            pendingSessionResume = true
            return
        }
        if pendingMediaResetResume {
            pendingMediaResetResume = false
            pendingSessionResume = false
            enterCameraRecovery(reason: "Media services reset — rebuilding camera.")
            setupCamera()
            return
        }
        guard !captureController.session.isInterrupted else {
            isAppActive = false
            suspendStandbyWork()
            updateLevelMonitoring()
            pendingSessionResume = true
            return
        }
        pendingSessionResume = false
        // Restart session if we already configured once
        if isCameraReady, captureController.activeDevice == nil {
            enterCameraRecovery(reason: "Camera disconnected. Retry to rebuild the capture session.")
        } else if isCameraReady, !needsCameraRebuild, !isConfiguringCamera,
                  !(pendingMediaResetResume && isSaving) {
            pendingMediaResetResume = false
            captureController.lockCaptureTo24FPS()
            captureController.startSession()
            applyManualExposureAndWB()
            micSwitchAttempts = 0
            scheduleMicRefresh()
        }
        updateLevelMonitoring()
        if isCameraReady { applyRememberedScreenDimming() }

        print("[CameraViewModel] App active — capture resumed")
    }

    // MARK: - Session

    private func enterCameraRecovery(reason: String) {
        if isRecording { stopRecording() }

        restoreScreenBrightness()

        pendingMediaResetResume = false
        needsCameraRebuild = true
        processingLens.withLock { $0 = nil }
        lastFreshFrameAt.withLock { $0 = 0 }
        captureController.stopSession()
        frameBuffer.flush()
        previewFeed.reset()
        cameraFailureMessage = reason
        isCameraReady = false
        updateLevelMonitoring()
        cameraReadyTime = nil
        statusText = "Camera unavailable"
    }

    func setupCamera() {
        guard !isConfiguringCamera, !isCameraReady, !isSaving else { return }
        isConfiguringCamera = true
        cameraFailureMessage = nil
        errorMessage = nil
        statusText = "Configuring camera…"
        if needsCameraRebuild {
            // Keep the current recording settings and existing session identity.
            captureController.recoverSession(resume: isAppActive) { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    defer { self.isConfiguringCamera = false }
                    if let error {
                        self.enterCameraRecovery(reason: error.localizedDescription)
                    } else {
                        self.needsCameraRebuild = false
                        self.completeCameraSetup()
                    }
                }
            }
            return
        }
        requestMicThenConfigure()
    }

    private func requestMicThenConfigure() {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micStatus {
        case .authorized:
            finishCameraSetup()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in
                    self?.finishCameraSetup()
                }
            }
        default:
            // Camera can still work without mic
            finishCameraSetup()
        }
    }

    private func finishCameraSetup() {
        defer { isConfiguringCamera = false }
        // ── Capability probe (before session) ──
        let caps = DeviceCapabilities.probe()
        capabilities = caps
        showUnverifiedDeviceWarning = !caps.isVerifiedDevice
        isDeviceUnsupportedForLog = !caps.supportsBayerRAW

        // Apply tier defaults only when they match current defaults for A14/12 Pro
        // (same openGate + 24 + 100) — other tiers get safer recommendations.
        if restoringConfiguration && initialConfiguration == nil {
            selectedFPS = caps.recommendedFPS
            selectedFormat = caps.recommendedFormat
            selectedBitrate = selectedFormat.suggestedBitratePreset
            selectedCodec = .hevc
        }
        updateProcessingDimensions()
        activeFPS = selectedFPS.rawValue

// LSC and noise profile overrides from device calibration
        processQueue.sync {
            lscOverride = caps.lscOverride
            noiseProfileForISO = caps.noiseProfile
            noiseCoeffs = caps.noiseProfile?.coefficients(at: 33.0) ?? (0.012, 0.0004)
        }

        print(caps.diagnosticSummary)

        if isDeviceUnsupportedForLog {
            cameraFailureMessage = "This device does not support Bayer RAW stills. Log recording is not available."
            statusText = "Unsupported device"
            isCameraReady = false
            print("[CameraViewModel] HARD GATE: no Bayer RAW — record disabled")
            return
        }

        // CFA override table (nil on unknown → live OSType/DNG; 12 Pro → RGGB explicit)
        captureController.bayerPatternOverride = caps.bayerPatternOverride?.rawValue

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
            )
            try audioSession.setPreferredSampleRate(48_000)
            try audioSession.setPreferredIOBufferDuration(0.02)
            DispatchQueue.global(qos: .userInitiated).async {
                try? audioSession.setActive(true)
            }
        } catch {
            print("[CameraViewModel] Audio session: \(error)")
        }

        do {
            try captureController.configureSession()
            completeCameraSetup()
        } catch {
            cameraFailureMessage = error.localizedDescription
            statusText = "Camera failed"
            isCameraReady = false
            cameraReadyTime = nil
            // If session fails due to no Bayer after all, treat as unsupported
            if (error as NSError).code == 4 {
                isDeviceUnsupportedForLog = true
            }
            print("[CameraViewModel] Failed to configure camera: \(error.localizedDescription)")
        }
    }

    private func completeCameraSetup() {
        guard let currentID = captureController.currentLensUniqueID else {
            enterCameraRecovery(reason: "No usable camera after configuration.")
            return
        }
        lastFreshFrameAt.withLock { $0 = 0 }
        previewFeed.reset()
        processingLens.withLock { $0 = currentID }
        frameBuffer.flush()
        processQueue.sync {
            matrixLensID = nil
            latestColorMatrix = nil
            latestSGamut3CineMatrix = nil
            latestAppleWideGamutMatrix = nil
        }
        availableLenses = CaptureController.discoverBackLenses()
        selectedLens = availableLenses.first(where: { $0.uniqueID == currentID })
        seedControlRanges()
        captureController.lockCaptureTo24FPS()
        cameraFailureMessage = nil
        isCameraReady = true
        if restoringConfiguration, let config = initialConfiguration {
            applyConfiguration(config, restoring: true)
        }
        updateLevelMonitoring()
        micSwitchAttempts = 0
        refreshAudioSources(duringSetup: true)
        if isAppActive {
            captureController.startSession()
            UIApplication.shared.isIdleTimerDisabled = true
            applyRememberedScreenDimming()
        } else {
            captureController.stopSession()
        }
        applyManualExposureAndWB()
        refreshStatusLine()
        cameraReadyTime = Date()

        scheduleMicRefresh()
        if restoringConfiguration {
            restoringConfiguration = false
            initialConfiguration = nil
            schedulePreferenceSave()
        }
        Task.detached(priority: .utility) { Self.cleanStaleTemporaryRecordings() }
        print("[CameraViewModel] Camera session configured · lenses=\(availableLenses.map(\.shortLabel))")
    }

    func teardownCamera() {
        stopFocusPull()
        suspendStandbyWork()
        if isRecording { stopRecording() }

        restoreScreenBrightness()
        persistConfiguration()
        isCameraReady = false
        cameraReadyTime = nil
        processLock.withLock { isRecordingUnsafe = false }
        UIApplication.shared.isIdleTimerDisabled = false
        levelMonitor.stop()
        captureController.stopSession()
        frameBuffer.flush()
        DispatchQueue.global(qos: .userInitiated).async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    var canPullFocus: Bool {
        isRecording && !isSaving && isAppActive && isCameraReady &&
            !isSwitchingLens && !isSwitchingMic && supportsManualFocus
    }

    func togglePanel(_ panel: ControlPanel) {
        if (controlsLocked || isRecording || isSaving) && !(panel == .focus && canPullFocus) && !(panel == .lut && !isSaving && !controlsLocked) {
            activePanel = nil
            return
        }
        if activePanel == panel {
            activePanel = nil
        } else {
            activePanel = panel
            zoomMonitor.hideWheelAndSwitcher()
            // Fresh mic list when opening MIC (hot-plug refresh)
            if panel == .mic {
                refreshAudioSources()
            }
            if panel == .lens {
                availableLenses = CaptureController.discoverBackLenses()
            }
        }
    }

    func chooseSaveDestination(_ destination: VideoSaveDestination) {
        guard !isRecording, !isSaving else { return }
        activePanel = nil
        switch destination {
        case .photos:
            selectedSaveDestination = .photos
        case .files:
            presentFilesFolderPicker()
        }
    }

    func toggleHUDVisibility() {
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.22)) {
            isHUDHidden.toggle()
        }
    }

    func showToast(_ message: String) {
        toastWorkItem?.cancel()
        withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
            activeToast = message
        }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) {
                self?.activeToast = nil
            }
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func startBatteryMonitoring() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBatteryStatus()

        // Retry only if the initial device reading was unavailable.
        if batteryLevel < 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.isAppActive, self.batteryLevel < 0 else { return }
                self.updateBatteryStatus()
            }
        }
        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .sink { [weak self] _ in self?.updateBatteryStatus() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)
            .sink { [weak self] _ in self?.updateBatteryStatus() }
            .store(in: &cancellables)
    }

    private func updateBatteryStatus() {
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let raw = UIDevice.current.batteryLevel
        if raw >= 0 {
            if abs(batteryLevel - raw) > 0.001 {
                batteryLevel = raw
            }
        }
        let state = UIDevice.current.batteryState
        let charging = (state == .charging || state == .full)
        if charging { recordingEnergySample?.observedExternalPower = true }
        if state == .unknown { recordingEnergySample?.observedUnknownPower = true }
        if isBatteryCharging != charging {
            isBatteryCharging = charging
        }
    }

    private func refreshLowPowerState() {
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled

        if let sample = recordingEnergySample, sample.startLowPower != enabled {
            recordingEnergySample?.lowPowerChanged = true
        }
    }

    func toggleScreenDimming() {
        if isScreenDimmed {
            isScreenDimmed = false
            CameraScreenDimming.rememberEnabled(false)
            restoreScreenBrightness()
            showToast("Screen Dimming: OFF")
            return
        }
        isScreenDimmed = true
        CameraScreenDimming.rememberEnabled(true)
        applyRememberedScreenDimming()
        showToast("Screen Dimming: ON")
    }

    private func applyRememberedScreenDimming() {
        guard isScreenDimmed, dimmedScreen == nil,
              UIApplication.shared.applicationState == .active else { return }
        guard let screen = activeCameraScreen() else { return }
        let original = screen.brightness
        let dimmed = CameraScreenDimming.dimmedBrightness(from: original)
        dimmedScreen = screen
        brightnessBeforeDimming = original
        appliedDimBrightness = dimmed
        screen.brightness = dimmed
    }

    private func handleScreenBrightnessChange() {
        guard let screen = dimmedScreen, let applied = appliedDimBrightness,
              !CameraScreenDimming.shouldRestore(current: screen.brightness, applied: applied) else { return }
        // The user's brightness adjustment wins; never fight auto-brightness.
        clearScreenDimmingState()
        isScreenDimmed = false
        CameraScreenDimming.rememberEnabled(false)
    }

    private func clearScreenDimmingState() {
        dimmedScreen = nil
        brightnessBeforeDimming = nil
        appliedDimBrightness = nil
    }

    private func restoreScreenBrightness() {
        guard let screen = dimmedScreen, let original = brightnessBeforeDimming,
              let applied = appliedDimBrightness else { return }
        let restore = CameraScreenDimming.shouldRestore(current: screen.brightness, applied: applied)
        clearScreenDimmingState()
        if restore {
            screen.brightness = original
        } else {
            // Respect a manual/automatic adjustment that happened before the
            // brightness notification was delivered during app deactivation.
            isScreenDimmed = false
            CameraScreenDimming.rememberEnabled(false)
        }
    }

    private func beginRecordingEnergySample() {
        let device = UIDevice.current
        let state = device.batteryState
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        recordingEnergySample = RecordingEnergySample(startedAt: CACurrentMediaTime(),
            startBattery: device.batteryLevel, startThermal: thermal,
            startLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            startBrightness: currentScreenBrightness(), peakThermal: thermal,
            observedExternalPower: state == .charging || state == .full,
            observedUnknownPower: state == .unknown)
    }

    private func activeCameraScreen() -> UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.screen
    }

    private func currentScreenBrightness() -> CGFloat {
        activeCameraScreen()?.brightness ?? dimmedScreen?.brightness ?? -1
    }

    /// Coarse fuel-gauge readings, not watts, joules or a battery-life estimate.
    /// Preserve unknown readings explicitly and mark sessions that saw charging.
    private func endRecordingEnergySample() -> [String: String] {
        guard let sample = recordingEnergySample else { return [:] }
        recordingEnergySample = nil
        let device = UIDevice.current
        let endBattery = device.batteryLevel
        let state = device.batteryState
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let external = sample.observedExternalPower || state == .charging || state == .full
        let unknown = sample.observedUnknownPower || state == .unknown
        var report = [
            "elapsedSeconds": String(max(0, CACurrentMediaTime() - sample.startedAt)),
            "startBatteryFraction": sample.startBattery >= 0 ? String(sample.startBattery) : "unknown",
            "endBatteryFraction": endBattery >= 0 ? String(endBattery) : "unknown",
            "externalPowerObserved": String(external), "unknownPowerStateObserved": String(unknown),
            "startThermalState": String(sample.startThermal), "endThermalState": String(thermal),
            "peakObservedThermalState": String(max(thermal, sample.peakThermal)),
            "startLowPowerMode": String(sample.startLowPower), "endLowPowerMode": String(lowPower),
            "lowPowerModeChanged": String(sample.lowPowerChanged || lowPower != sample.startLowPower),
            "startScreenBrightness": String(Double(sample.startBrightness)),
            "endScreenBrightness": String(Double(currentScreenBrightness()))
        ]
        if !external, !unknown, sample.startBattery >= 0, endBattery >= 0, endBattery <= sample.startBattery {
            report["batteryPercentagePointsUsed"] = String(Double(sample.startBattery - endBattery) * 100)
        }
        return report
    }

    nonisolated private func processAudioSample(_ sample: CMSampleBuffer) {
        // This is the meter only. The original audio sample still goes to
        // VideoWriter independently, including while the HUD is hidden.
        guard isAppActive, !hudHiddenState.withLock({ $0 }) else {
            accumulatedAudioPeaks = .zero
            accumulatedAudioChannels = 0
            return
        }
        let now = CACurrentMediaTime()
        if isAudioMutedUnsafe {
            accumulatedAudioPeaks = .zero; accumulatedAudioChannels = 0
            guard now - lastAudioLevelUpdateTime >= 0.25 else { return }
            lastAudioLevelUpdateTime = now
            DispatchQueue.main.async { [weak self] in self?.audioMonitor.reset() }
            return
        }
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0,
              asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else { return }
        let channels = Int(asbd.mChannelsPerFrame)
        let frames = CMSampleBufferGetNumSamples(sample)
        let floating = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let signed = asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let stride = Int(asbd.mBytesPerFrame)
        let bytes = planar ? stride : stride / channels
        // Do not reinterpret an unknown layout as 16-bit samples.
        guard frames > 0, stride > 0, bytes > 0, bytes * (planar ? 1 : channels) == stride,
              (floating && (bytes == 4 || bytes == 8)) || (signed && [2,3,4].contains(bytes) && asbd.mBitsPerChannel == UInt32(bytes * 8)) else { return }
        var required = 0
        var retained: CMBlockBuffer?
        let flags = UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment)
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &required,
            bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: flags, blockBufferOut: nil)
        guard required >= MemoryLayout<AudioBufferList>.size, required <= 65536 else { return }
        var peaks = SIMD2<Float>(repeating: 0)
        withUnsafeTemporaryAllocation(byteCount: required, alignment: MemoryLayout<AudioBufferList>.alignment) { storage in
            let list = storage.baseAddress!.assumingMemoryBound(to: AudioBufferList.self)
            guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil,
                bufferListOut: list, bufferListSize: required, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: flags, blockBufferOut: &retained) == noErr else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for channel in 0..<min(2, channels) {
                let bufferIndex = planar ? channel : 0
                guard bufferIndex < buffers.count, let base = buffers[bufferIndex].mData else { continue }
                let available = Int(buffers[bufferIndex].mDataByteSize)
                let offset = planar ? 0 : channel * bytes
                guard available >= offset + bytes else { continue }
                let count = min(frames, 1 + (available - offset - bytes) / stride)
                for frame in 0..<count {
                    let ptr = UnsafeRawPointer(base.advanced(by: frame * stride + offset))
                    let value: Float
                    if floating { value = bytes == 4 ? ptr.loadUnaligned(as: Float.self) : Float(ptr.loadUnaligned(as: Double.self)) }
                    else if bytes == 2 { value = Float(ptr.loadUnaligned(as: Int16.self)) / 32768 }
                    else if bytes == 4 { value = Float(ptr.loadUnaligned(as: Int32.self)) / 2147483648 }
                    else {
                        let word = Int32(ptr.load(as: UInt8.self)) | (Int32(ptr.load(fromByteOffset: 1, as: UInt8.self)) << 8) | (Int32(ptr.load(fromByteOffset: 2, as: UInt8.self)) << 16)
                        value = Float((word << 8) >> 8) / 8388608
                    }
                    if value.isFinite { peaks[channel] = max(peaks[channel], abs(value)) }
                }
            }
            withExtendedLifetime(retained) {}
        }
        if accumulatedAudioChannels != channels { accumulatedAudioPeaks = .zero }
        accumulatedAudioChannels = channels
        accumulatedAudioPeaks = simd_max(accumulatedAudioPeaks, peaks)
        guard now - lastAudioLevelUpdateTime >= 0.066 else { return }
        lastAudioLevelUpdateTime = now
        let result = accumulatedAudioPeaks
        accumulatedAudioPeaks = .zero
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isAppActive, !self.isHUDHidden else { return }
            self.audioMonitor.update(left: result.x, right: result.y, channels: channels)
        }
    }

    func toggleGrid() {
        showGrid.toggle()
        showToast(showGrid ? "Framing Grid: ON" : "Framing Grid: OFF")
    }

    func toggleLevel() {
        showLevel.toggle()
        showToast(showLevel ? "Horizon Level: ON" : "Horizon Level: OFF")
    }

    func toggleClipping() {
        showClipping.toggle()
        showToast(showClipping ? "Zebra Clipping: ON" : "Zebra Clipping: OFF")
    }
    
    func toggleFocusPeaking() {
        showFocusPeaking.toggle()
        showToast(showFocusPeaking ? "Focus Peaking: ON" : "Focus Peaking: OFF")
    }

    func toggleScopes() {
        showScopes.toggle()
        if !showScopes {
            scopeMonitor.reset()
        }
        showToast(showScopes ? "Waveform & Histogram: ON" : "Scopes: OFF")
    }

    func selectResolution(_ format: RecordingFormat) {
        guard !controlsLocked, !isRecording, !isSaving, !preparingCapture,
              !isSwitchingLens, availableFormats.contains(format) else { return }
        if selectedFormat != format {
            // selectedFormat also handles codec compatibility.
            selectedFormat = format
            if format.width > 2016 { selectedBitrate = format.suggestedBitratePreset }
        }
        activePanel = nil
    }

    func cycleFPS() {
        guard !controlsLocked, !isRecording else { return }
        let cases = CaptureFrameRate.allCases
        if let idx = cases.firstIndex(of: selectedFPS) {
            let next = cases[(idx + 1) % cases.count]
            selectedFPS = next
            showToast("\(next.label) FPS")
        }
    }

    func toggleLogCurve() {
        guard !isRecording else { return }
        let cases = LogCurveType.uiCases
        if let idx = cases.firstIndex(of: selectedCurve) {
            let nextIdx = (idx + 1) % cases.count
            selectedCurve = cases[nextIdx]
        } else {
            selectedCurve = cases.first ?? .sLog3Cine
        }
        showToast("\(selectedCurve.displayName) · 10-Bit")
    }

    func toggleDisplayLUT() {
        showDisplayLUT.toggle()
        if showDisplayLUT {
            if let lut = selectedLUT, activePreviewLUT != nil {
                showToast("LUT: \(lut.name)")
            } else {
                showToast("Rec.709 Preview: ON")
            }
        } else {
            showToast("Log (Flat) Preview: ON")
        }
    }

    func selectLogPreview() {
        showDisplayLUT = false
        showToast("Log (Flat) Preview: ON")
    }

    func selectRec709Preview() {
        selectedLUTID = nil
        activePreviewLUT = nil
        showDisplayLUT = true
        UserDefaults.standard.removeObject(forKey: LUTLibrary.selectedIDKey)
        showToast("Rec.709 Preview: ON")
    }

    func selectLUT(_ item: ImportedLUT) {
        guard let device = metalPipeline?.device else { return }
        do {
            let cube = try LUTLibrary.loadCube(for: item)
            guard let texture = cube.makeTexture(device: device) else {
                errorMessage = "Could not upload LUT texture"
                return
            }
            selectedLUTID = item.id
            activePreviewLUT = ActivePreviewLUT(
                id: item.id,
                texture: texture,
                size: cube.size,
                domainMin: cube.domainMin,
                domainMax: cube.domainMax,
                inputIs709: item.inputSpace == .rec709
            )
            showDisplayLUT = true
            UserDefaults.standard.set(item.id.uuidString, forKey: LUTLibrary.selectedIDKey)
            showToast("LUT: \(item.name)")
        } catch {
            errorMessage = "LUT failed: \(error.localizedDescription)"
        }
    }

    func setLUTInputSpace(_ space: LUTInputSpace, for item: ImportedLUT) {
        guard let index = importedLUTs.firstIndex(where: { $0.id == item.id }) else { return }
        guard importedLUTs[index].inputSpace != space else { return }
        importedLUTs[index].inputSpace = space
        LUTLibrary.saveCatalog(importedLUTs)
        if let active = activePreviewLUT, active.id == item.id {
            activePreviewLUT = ActivePreviewLUT(
                id: active.id,
                texture: active.texture,
                size: active.size,
                domainMin: active.domainMin,
                domainMax: active.domainMax,
                inputIs709: space == .rec709
            )
        }
    }

    func deleteLUT(_ item: ImportedLUT) {
        guard !isRecording, !isSaving else { return }
        LUTLibrary.deleteFile(for: item)
        importedLUTs.removeAll { $0.id == item.id }
        LUTLibrary.saveCatalog(importedLUTs)
        if selectedLUTID == item.id {
            selectedLUTID = nil
            activePreviewLUT = nil
            UserDefaults.standard.removeObject(forKey: LUTLibrary.selectedIDKey)
            showToast("LUT removed · Rec.709")
        } else {
            showToast("LUT removed")
        }
    }

    func clearAllLUTs() {
        guard !isRecording, !isSaving, !importedLUTs.isEmpty else { return }
        let items = importedLUTs
        for item in items { LUTLibrary.deleteFile(for: item) }
        importedLUTs = []
        LUTLibrary.saveCatalog([])
        let wasCustom = selectedLUTID != nil
        selectedLUTID = nil
        activePreviewLUT = nil
        UserDefaults.standard.removeObject(forKey: LUTLibrary.selectedIDKey)
        showToast(wasCustom ? "Cleared LUTs · Rec.709" : "Cleared \(items.count) LUTs")
    }

    private func loadLUTLibrary() {
        let savedIntensity = UserDefaults.standard.object(forKey: LUTLibrary.intensityKey) as? Float
        if let savedIntensity, savedIntensity.isFinite {
            lutIntensity = min(1, max(0, savedIntensity))
        }
        let catalog = LUTLibrary.loadCatalog()
        importedLUTs = catalog
        guard let rawID = UserDefaults.standard.string(forKey: LUTLibrary.selectedIDKey),
              let id = UUID(uuidString: rawID),
              let item = catalog.first(where: { $0.id == id }),
              let device = metalPipeline?.device else {
            selectedLUTID = nil
            activePreviewLUT = nil
            return
        }
        if let cube = try? LUTLibrary.loadCube(for: item),
           let texture = cube.makeTexture(device: device) {
            selectedLUTID = item.id
            activePreviewLUT = ActivePreviewLUT(
                id: item.id,
                texture: texture,
                size: cube.size,
                domainMin: cube.domainMin,
                domainMax: cube.domainMax,
                inputIs709: item.inputSpace == .rec709
            )
        } else {
            selectedLUTID = nil
            activePreviewLUT = nil
            UserDefaults.standard.removeObject(forKey: LUTLibrary.selectedIDKey)
        }
    }

    func presentLUTPicker() {
        guard !isRecording, !isSaving else { return }
        activeDocumentPickerMode = .lut
        let cubeType = UTType(filenameExtension: "cube") ?? .data
        presentDocumentPicker(contentTypes: [cubeType, .data], asCopy: true, allowsMultipleSelection: true)
    }

    func presentLUTFolderPicker() {
        guard !isRecording, !isSaving else { return }
        activeDocumentPickerMode = .lutFolder
        presentDocumentPicker(contentTypes: [.folder], asCopy: false, allowsMultipleSelection: false)
    }

    private func presentDocumentPicker(contentTypes: [UTType], asCopy: Bool, allowsMultipleSelection: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
                  let rootVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else {
                self.errorMessage = "Files picker unavailable"
                return
            }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
            picker.delegate = self
            picker.allowsMultipleSelection = allowsMultipleSelection
            var presenter = rootVC
            while let presented = presenter.presentedViewController { presenter = presented }
            if let pop = picker.popoverPresentationController {
                pop.sourceView = presenter.view
                pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                pop.permittedArrowDirections = []
            }
            presenter.present(picker, animated: true)
        }
    }

    private func handleAudioRouteChange() {
        guard isAppActive else { return }
        // Handle a lost recording input immediately. Route and device notifications
        // often arrive together, so keep just one follow-up for USB enumeration.
        refreshAudioSources()
        scheduleMicRefresh(delay: 350_000_000)
    }

    func refreshAudioSources(duringSetup: Bool = false) {
        guard isAppActive || duringSetup, !needsCameraRebuild, !isConfiguringCamera || duringSetup else { return }
        let sources = captureController.availableAudioSources()
        if audioSources != sources {
            audioSources = sources
            micSwitchAttempts = 0
        }
        guard !isSwitchingMic else { return }
        let actualUID = captureController.currentAudioPortUID
        if isRecording || isSaving {
            if isRecording, let uid = selectedAudioSource.portUID,
               !sources.contains(where: { $0.portUID == uid }) || actualUID != uid {
                stopRecording()
                errorMessage = "Audio input changed — recording stopped."
            }
            return
        }

        guard let target = audioInputPreference.resolve(sources: sources, activeUID: actualUID) else {
            // No input currently discoverable. Do not send an Off request to AVFoundation,
            // and never persist this temporary state as the user's mute preference.
            selectedAudioSource = .none
            isMicUnavailable = true
            refreshStatusLine()
            refreshIdleCapacity()
            return
        }

        if selectedAudioSource != target { selectedAudioSource = target }
        let matches = target.portUID == nil ? !captureController.hasAttachedAudioInput : actualUID == target.portUID
        isMicUnavailable = !audioInputPreference.muted && !matches
        if matches {
            micSwitchAttempts = 0
        } else if isCameraReady && (isAppActive || duringSetup) && micSwitchAttempts < 2 {
            applyAudioSource()
        }
        refreshStatusLine()
        refreshIdleCapacity()
    }

    func chooseAudioSource(_ source: AudioSourceOption) {
        guard !isRecording, !isSaving, !isSwitchingMic, !controlsLocked else { return }
        audioInputPreference = AudioInputPreference(preferredUID: source.portUID, muted: source.portUID == nil)
        micSwitchAttempts = 0
        micRetryTask?.cancel()
        micRetryTask = nil
        refreshAudioSources()
        schedulePreferenceSave()
    }

    private func scheduleMicRefresh(delay: UInt64 = 600_000_000) {
        guard isAppActive else { return }
        micRetryTask?.cancel()
        micRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            self.micRetryTask = nil
            guard self.isAppActive, self.isCameraReady else { return }
            self.refreshAudioSources()
        }
    }

    private func applyAudioSource() {
        guard !isSwitchingMic, !needsCameraRebuild, isCameraReady else { return }
        let portUID = selectedAudioSource.portUID
        guard portUID != nil || audioInputPreference.muted else { return }
        micSwitchAttempts += 1
        isSwitchingMic = true
        captureController.selectAudioSource(portUID: portUID) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.isSwitchingMic = false
                let matched = portUID == nil ? !self.captureController.hasAttachedAudioInput :
                    self.captureController.currentAudioPortUID == portUID
                self.isMicUnavailable = !self.audioInputPreference.muted && !matched
                if matched {
                    self.micSwitchAttempts = 0
                } else if let error, self.micSwitchAttempts >= 2 {
                    self.errorMessage = "Mic unavailable: \(error.localizedDescription)"
                }
                self.audioSources = self.captureController.availableAudioSources()
                self.refreshStatusLine()
                self.refreshIdleCapacity()
                self.schedulePreferenceSave()
                // AVAudioSession can settle after completion. Recheck once; the bounded
                // attempt count prevents notification-driven detach/rebind loops.
                self.scheduleMicRefresh()
            }
        }
    }

    private func applyLens() {
        guard !isSwitchingLens, let lens = selectedLens else { return }
        stopFocusPull()
        refocusPoint = nil
        focusMarks.removeAll()
        isSwitchingLens = true
        processingLens.withLock { $0 = nil }
        lastFreshFrameAt.withLock { $0 = 0 }
        previewFeed.reset()
        frameBuffer.flush()
        resetZoom()
        captureController.selectLens(uniqueID: lens.uniqueID) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                defer { self.isSwitchingLens = false }
                self.processingLens.withLock { $0 = self.captureController.currentLensUniqueID }
                if let error {
                    if self.captureController.currentLensUniqueID == nil {
                        self.enterCameraRecovery(reason: "Lens: \(error.localizedDescription)")
                        return
                    }
                    self.errorMessage = "Lens: \(error.localizedDescription)"
                    // Resync selection to actual device
                    if let id = self.captureController.currentLensUniqueID,
                       let match = self.availableLenses.first(where: { $0.uniqueID == id }) {
                        self.selectedLens = match
                    }
                } else {
                    // ISO/shutter ranges can change per lens
                    self.seedControlRanges()
                    if let pending = self.restoredZoom, pending.lensID == self.captureController.currentLensUniqueID {
                        self.setZoomFactor(CGFloat(pending.zoom))
                    }
                    self.refreshStatusLine()
                }
                self.restoredZoom = nil
                // Rollback can also reset hardware exposure and WB.
                self.applyManualExposureAndWB()
                self.schedulePreferenceSave()
            }
        }
    }


    private func refreshStatusLine() {
        if isRecording || isSaving || needsCameraRebuild { return }
        let mode = controlsLocked ? "Locked" : "Edit"
        statusText = "\(mode) · \(selectedFormat.shortLabel) · \(selectedFPS.label)fps · \(statusMicName)"
    }

    private var statusMicName: String {
        if audioInputPreference.muted { return "mute" }
        if isMicUnavailable { return "mic unavailable" }
        guard selectedAudioSource.portUID != nil else { return "mic unavailable" }
        let name = selectedAudioSource.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "mic" }
        if name.count <= 12 { return name }
        return String(name.prefix(11)) + "…"
    }

    private func seedControlRanges() {
        guard let device = captureController.activeDevice ??
                AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return }
        isoRange = device.activeFormat.minISO...device.activeFormat.maxISO
        isoStops = ExposureStops.isoStops(in: isoRange)
        let clampedISO = min(isoRange.upperBound, max(isoRange.lowerBound, isoValue))
        isoStopIndex = ExposureStops.nearestIndex(in: isoStops, to: clampedISO)
        isoValue = clampedISO

        let minDur = CMTimeGetSeconds(device.activeFormat.minExposureDuration)
        let maxDur = CMTimeGetSeconds(device.activeFormat.maxExposureDuration)
        if minDur > 0, maxDur > 0 {
            let maxDur = Float(device.activeFormat.maxExposureDuration.seconds)
            let minDur = Float(device.activeFormat.minExposureDuration.seconds)
            
            let maxAngle = min(360.0, maxDur * 360.0 * Float(activeFPS))
            let minAngle = max(1.0, minDur * 360.0 * Float(activeFPS))
            if minAngle <= maxAngle {
                shutterRange = minAngle...maxAngle
            }

            let target: Float = 180.0 // Default 180° shutter rule
            
            // Just clamp the current shutter value to the new range, or snap to 180 if out of bounds
            if shutterValue < minAngle || shutterValue > maxAngle {
                shutterValue = max(minAngle, min(maxAngle, target))
            }
        }

        let savedKelvin = wbKelvin
        wbStops = ExposureStops.wbStops()
        wbStopIndex = ExposureStops.nearestIndex(in: wbStops, to: savedKelvin)
        wbKelvin = savedKelvin
    }

    func nudgeISO(_ delta: Int) {
        guard !controlsLocked else { return }
        isoStopIndex = ExposureStops.clampIndex(isoStopIndex + delta, count: isoStops.count)
    }

    func nudgeShutterAngle(_ direction: Int) {
        guard !controlsLocked else { return }
        let snapTargets: [Float] = [11.25, 22.5, 45.0, 90.0, 144.0, 172.8, 180.0, 270.0, 360.0]
            .filter { shutterRange.contains($0) }
        if direction > 0 {
            if let next = snapTargets.first(where: { $0 > shutterValue + 0.5 }) {
                setShutterAngleWithSnapping(next)
            } else {
                setShutterAngleWithSnapping(min(shutterRange.upperBound, shutterValue + 5.0))
            }
        } else {
            if let prev = snapTargets.last(where: { $0 < shutterValue - 0.5 }) {
                setShutterAngleWithSnapping(prev)
            } else {
                setShutterAngleWithSnapping(max(shutterRange.lowerBound, shutterValue - 5.0))
            }
        }
    }

    func nudgeWB(_ delta: Int) {
        guard !controlsLocked, !isAutoWhiteBalanceEnabled else { return }
        wbStopIndex = ExposureStops.clampIndex(wbStopIndex + delta, count: wbStops.count)
    }

    func nudgeTint(_ delta: Float) {
        guard !controlsLocked, !isAutoWhiteBalanceEnabled else { return }
        wbTint = max(-50.0, min(50.0, (wbTint + delta).rounded()))
    }

    enum FocusMark: String, CaseIterable { case a = "A", b = "B" }
    @Published private(set) var focusMarks: [FocusMark: Float] = [:]
    @Published var pullSeconds = 3.0
    @Published var pullCurve: FocusCurve = .cinematic
    @Published private(set) var pullingTo: FocusMark?
    @Published private(set) var refocusPoint: CGPoint?
    private var pullTask: Task<Void, Never>?

    var canAdjustFocus: Bool {
        isCameraReady && isAppActive && supportsManualFocus && !isSwitchingLens &&
        !isSaving && !preparingCapture && refocusPoint == nil &&
        (isRecording ? canPullFocus : !controlsLocked)
    }

    func saveFocusMark(_ mark: FocusMark) {
        guard canAdjustFocus, pullingTo == nil else { return }
        focusMarks[mark] = focusLensPosition
    }

    func stopFocusPull() {
        guard pullingTo != nil else { return }
        pullTask?.cancel()
        pullTask = nil
        pullingTo = nil
        if let position = captureController.cancelFocusPull() {
            focusLensPosition = position
        }
    }

    func pullFocus(to mark: FocusMark) {
        guard canAdjustFocus, let target = focusMarks[mark] else { return }
        stopFocusPull()
        guard target != focusLensPosition else { return }
        let move = FocusPull(from: focusLensPosition, to: target, start: CACurrentMediaTime(),
                             duration: pullSeconds, curve: pullCurve)
        pullingTo = mark
        let recording = isRecording
        captureController.startFocusPull(move)
        // HUD refresh only. The camera queue drives preview and recording.
        pullTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.canAdjustFocus, self.isRecording == recording else {
                    self.stopFocusPull()
                    return
                }
                let progress = self.captureController.pullProgress
                if let position = progress.position { self.focusLensPosition = position }
                if progress.finished {
                    self.pullingTo = nil
                    self.pullTask = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(41))
            }
        }
    }

    func refocusOnce(_ point: CGPoint) {
        guard canAdjustFocus, (0...1).contains(point.x),
              (0...1).contains(point.y) else { return }
        guard let camera = captureController.activeDevice,
              camera.isFocusPointOfInterestSupported, camera.isFocusModeSupported(.autoFocus) else {
            showToast("Point focus unavailable")
            return
        }
        stopFocusPull()
        let session = captureController.activeRecordingSessionID
        let target = FocusGeometry.sensorPoint(point, sourceAspect: captureController.recordingSensorAspect,
            outputAspect: selectedFormat.aspectRatio, zoom: zoomFactor, flipped: viewfinderOrientation == .landscapeLeft)
        refocusPoint = point
        captureController.refocusOnce(at: target) { [weak self] position, success in
            Task { @MainActor in
                guard let self, self.captureController.activeRecordingSessionID == session else { return }
                self.refocusPoint = nil
                if let position { self.focusLensPosition = position }
                self.showToast(success ? "Focus locked" : "Refocus incomplete")
            }
        }
    }

    func adjustFocus(_ position: Float) {
        guard position.isFinite, canAdjustFocus else { return }
        stopFocusPull()
        let target = min(1, max(0, position))
        if isRecording {
            guard canPullFocus else { return }
            captureController.requestRecordingFocus(target)
        } else {
            guard !controlsLocked else { return }
            captureController.setManualFocus(lensPosition: target)
        }
        focusLensPosition = target
    }

    func nudgeFocus(_ delta: Float) {
        adjustFocus(focusLensPosition + delta * 0.05)
    }

    // MARK: - Manual Controls (live when unlocked)

    /// Debounced exposure/WB push — coalesces rapid slider changes into one hardware call.
    /// Cancels any pending update and schedules a new one 100ms out.
    /// This prevents blocking the main thread on AVCaptureDevice.lockForConfiguration()
    /// during slider drag, which was causing the app to freeze.
    private func scheduleExposureUpdate() {
        exposureDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyManualExposureAndWB()
        }
        exposureDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    #if DEBUG
    func configureRecordingBenchmark(_ args: [String]) {
        guard args.contains("-OwLensLiveCopyTest"), !isRecording else { return }
        selectedSaveDestination = .files
        filesFolderBookmark = nil
        selectedCodec = .hevc
        selectedFormat = args.contains("-OwLensTestNative") ? .gate4K :
            (args.contains("-OwLensTestHD") ? .hd169 : .openGate)
        selectedCurve = args.contains("-OwLensTestAppleLog") ? .appleLog2 : .sLog3Cine
        selectedFPS = .fps24
        selectedBitrate = selectedFormat.suggestedBitratePreset
        resetZoom()
        isoValue = min(isoRange.upperBound, max(isoRange.lowerBound, 100))
        shutterValue = 180
        applyManualExposureAndWB()
    }
    #endif

    /// Push ISO / shutter / WB to hardware asynchronously off the main thread.
    func applyManualExposureAndWB() {
        captureController.setManualExposure(iso: isoValue, shutterAngle: shutterValue)
        guard let device = captureController.activeDevice else { return }
        let autoWB = isAutoWhiteBalanceEnabled
        let kelvin = wbKelvin
        let tint = wbTint
        let targetID = device.uniqueID
        let target = SendableBox(value: device)

        let exact = frozenWB?.lens == targetID ? frozenWB?.gains : nil
        let revision = wbRevision.withLock { $0 &+= 1; return $0 }
        // Preserve the order of exposure updates and discard work for an old lens.
        exposureControlQueue.async { [weak self] in
            guard let self, self.captureController.currentLensUniqueID == targetID else { return }
            let device = target.value
            var explicitGains: AVCaptureDevice.WhiteBalanceGains? = nil
            do {
                try device.lockForConfiguration()

                guard self.wbRevision.withLock({ $0 == revision }) else {
                    device.unlockForConfiguration()
                    return
                }
                if autoWB {
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                } else {
                    let temperatureAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: tint)
                    let wbGains = exact ?? device.deviceWhiteBalanceGains(for: temperatureAndTint)
                    let maxGain = device.maxWhiteBalanceGain
                    let r = wbGains.redGain.isNaN ? 1.0 : max(1.0, min(maxGain, wbGains.redGain))
                    let g = wbGains.greenGain.isNaN ? 1.0 : max(1.0, min(maxGain, wbGains.greenGain))
                    let b = wbGains.blueGain.isNaN ? 1.0 : max(1.0, min(maxGain, wbGains.blueGain))
                    let clamped = AVCaptureDevice.WhiteBalanceGains(
                        redGain: r,
                        greenGain: g,
                        blueGain: b
                    )
                    if device.isWhiteBalanceModeSupported(.locked) {
                        device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
                    } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    } else if device.isWhiteBalanceModeSupported(.autoWhiteBalance) {
                        device.whiteBalanceMode = .autoWhiteBalance
                    } else {
                        print("[CameraViewModel] No supported manual white balance mode on \(device.localizedName)")
                    }
                    explicitGains = clamped
                }
                device.unlockForConfiguration()
            } catch {
                print("[CameraViewModel] applyManualExposureAndWB: \(error)")
            }

            let finalGains = explicitGains
            DispatchQueue.main.async { [weak self] in
                guard let self, let activeDevice = self.captureController.activeDevice else { return }
                guard activeDevice.uniqueID == targetID, self.wbRevision.withLock({ $0 == revision }) else { return }
                self.updateWBParams(from: activeDevice, explicitGains: finalGains)
            }
        }
    }

    /// Freeze active auto white balance directly on hardware at its current values,
    /// ensuring that locking controls or starting recording prevents color drift.
    private func freezeAutoWhiteBalance(on device: AVCaptureDevice) {
        guard isAutoWhiteBalanceEnabled else { return }
        wbRevision.withLock { $0 &+= 1 }
        let currentGains = device.deviceWhiteBalanceGains
        let clamped = clampWhiteBalanceGains(currentGains, for: device)
        let tempTint = device.temperatureAndTintValues(for: clamped)
        wbKelvin = max(2000, min(10000, tempTint.temperature))
        wbStopIndex = ExposureStops.nearestIndex(in: wbStops, to: wbKelvin)
        wbTint = max(-50.0, min(50.0, tempTint.tint))
        frozenWB = (device.uniqueID, clamped)
        isAutoWhiteBalanceEnabled = false
        if device.isWhiteBalanceModeSupported(.locked) {
            device.setWhiteBalanceModeLocked(with: clamped)
        }
        updateWBParams(from: device, explicitGains: clamped)
    }

    func lockControls(freezeWhiteBalance: Bool = true) {
        guard let device = captureController.activeDevice ??
                AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return }

        do {
            try device.lockForConfiguration()
            if freezeWhiteBalance { freezeAutoWhiteBalance(on: device) }
            device.unlockForConfiguration()
        } catch {
            print("[CameraViewModel] lockControls: \(error)")
        }

        // Push manual exposure and WB settings
        applyManualExposureAndWB()

        if let device = captureController.activeDevice {
            isoRange = device.activeFormat.minISO...device.activeFormat.maxISO
        }

        controlsLocked = true
        let curve = selectedCurve
        configurePipeline { $0.curveType = curve }
        activePanel = nil
        refreshStatusLine()
        print("[CameraViewModel] Controls locked (curve=\(selectedCurve.displayName))")
    }

    func unlockControls() {
        controlsLocked = false
        let curve = selectedCurve
        configurePipeline { $0.curveType = curve }
        refreshStatusLine()
        print("[CameraViewModel] Controls unlocked (curve=\(selectedCurve.displayName))")
    }

    private func restoreWhiteBalanceAfterRecording() {
        if wasAutoWBBeforeRecording {
            isAutoWhiteBalanceEnabled = true
        }
    }

    private func clampWhiteBalanceGains(_ gains: AVCaptureDevice.WhiteBalanceGains, for device: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        let maxGain = device.maxWhiteBalanceGain
        let r = gains.redGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.redGain))
        let g = gains.greenGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.greenGain))
        let b = gains.blueGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.blueGain))
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: r,
            greenGain: g,
            blueGain: b
        )
    }

    private func updateWBParams(from device: AVCaptureDevice, explicitGains: AVCaptureDevice.WhiteBalanceGains? = nil) {
        let exact = frozenWB?.lens == device.uniqueID ? frozenWB?.gains : nil
        let gains = explicitGains ?? exact ?? device.deviceWhiteBalanceGains
        let g = max(gains.greenGain, 0.001)
        let enabled = isAutoWhiteBalanceEnabled
        let normalized = SIMD3<Float>(max(gains.redGain / g, 0.01), 1, max(gains.blueGain / g, 0.01))
        configurePipeline { pipeline in
            pipeline.isAutoWBEnabled = enabled
            pipeline.wbParams.gains = normalized
        }
    }

    func applyAntiFlicker(hertz: Int) {
        guard !isRecording, !isSaving, !isSwitchingLens else { return }
        if controlsLocked { unlockControls() }
        let angle: Float = hertz == 50 ? 172.8 : (hertz == 60 ? 144 : 180)
        guard shutterRange.contains(angle) else { showToast("Shutter not supported on this lens"); return }
        shutterValue = angle
        scheduleExposureUpdate()
        schedulePreferenceSave()
        showToast(hertz == 0 ? "180° shutter" : "\(hertz) Hz · \(shutterSpeedText)")
    }

    // MARK: - Settings persistence

    private func schedulePreferenceSave() {
        guard preferences.rememberSettings, !restoringConfiguration, !isRecording, !isSaving, preferenceSaveTask == nil else { return }
        // Coalesce HUD telemetry; never write preferences on every RAW frame.
        preferenceSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.preferenceSaveTask = nil
            self.persistConfiguration()
        }
    }

    private func currentConfiguration() -> CameraConfiguration {
        var value = CameraConfiguration()
        value.curve = selectedCurve.rawValue; value.format = selectedFormat.rawValue
        value.codec = selectedCodec.rawValue; value.bitrate = selectedBitrate.rawValue
        value.lensID = selectedLens?.uniqueID; value.zoom = Double(zoomFactor)
        value.iso = isoValue; value.shutter = shutterValue; value.kelvin = wbKelvin; value.tint = wbTint
        value.autoWB = isAutoWhiteBalanceEnabled
        value.denoise = denoiseStrength; value.metering = meteringMode.rawValue
        value.grid = showGrid; value.level = showLevel; value.zebras = showClipping; value.peaking = showFocusPeaking
        value.scopes = showScopes; value.displayAssist = showDisplayLUT
        value.micID = audioInputPreference.preferredUID ?? selectedAudioSource.portUID
        value.micMuted = audioInputPreference.muted
        value.micMuteConfirmed = true
        value.destination = selectedSaveDestination.rawValue; value.audioCodec = preferences.audioCodec
        // Auto-WB telemetry is not a user setting. Avoid rewriting defaults as the scene changes.
        if value.autoWB { value.kelvin = 5600; value.tint = 0 }
        value.validate()
        return value
    }

    private func persistConfiguration() {
        #if DEBUG
        // Lens switches made by the explicit live benchmark must not overwrite the user's saved camera configuration.
        if ProcessInfo.processInfo.arguments.contains("-OwLensLiveCopyTest") { return }
        #endif
        guard preferences.rememberSettings, !restoringConfiguration, isCameraReady,
              !isRecording, !isSaving, !isSwitchingLens, !isSwitchingMic else { return }
        let value = currentConfiguration()
        guard value != lastPersistedConfiguration, let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: CameraConfiguration.storageKey)
        UserDefaults.standard.removeObject(forKey: "OwLens.DenoiseStrength")
        lastPersistedConfiguration = value
    }

    private func applyConfiguration(_ requested: CameraConfiguration, restoring: Bool = false) {
        guard !isRecording, !isSaving, !isSwitchingLens, !isSwitchingMic else { return }
        var value = requested; value.validate()
        if controlsLocked { unlockControls() }
        selectedCurve = LogCurveType(rawValue: value.curve) ?? .sLog3Cine
        selectedFormat = RecordingFormat(rawValue: value.format) ?? .openGate
        let codec = VideoCodecOption(rawValue: value.codec) ?? .hevc
        selectedCodec = VideoCodecOption.availableCases.contains(codec) ? codec : .hevc
        selectedBitrate = BitratePreset(rawValue: value.bitrate) ?? .mbps100
        denoiseStrength = value.denoise
        isoValue = value.iso; shutterValue = value.shutter
        isAutoWhiteBalanceEnabled = value.autoWB
        wbKelvin = value.kelvin; wbTint = value.tint
        meteringMode = MeteringMode(rawValue: value.metering) ?? .matrix
        showGrid = value.grid; showLevel = value.level; showClipping = value.zebras; showFocusPeaking = value.peaking
        showScopes = value.scopes; showDisplayLUT = value.displayAssist
        selectedSaveDestination = VideoSaveDestination(rawValue: value.destination) ?? .photos
        audioInputPreference = value.audioInputPreference
        if let id = value.lensID, let lens = availableLenses.first(where: { $0.uniqueID == id }), id != captureController.currentLensUniqueID {
            restoredZoom = (id, value.zoom)
            selectedLens = lens
            // During initial setup, the selection observer deliberately skips configuration.
            if isConfiguringCamera && !isSwitchingLens { applyLens() }
        } else {
            setZoomFactor(CGFloat(value.lensID == nil || value.lensID == captureController.currentLensUniqueID ? value.zoom : 1))
            seedControlRanges()
            applyManualExposureAndWB()
        }
        schedulePreferenceSave()
    }

    func toggleRememberSettings() {
        guard isCameraReady, !isRecording, !isSaving, !isSwitchingLens, !isSwitchingMic,
              !restoringConfiguration else { return }
        preferences.rememberSettings.toggle()
        showToast(preferences.rememberSettings ? "Remember settings ON" : "Remember settings OFF")
    }

    func selectAudioCodec(_ codec: AudioCodecOption) {
        guard !isRecording, !isSaving, !isSwitchingLens, !isSwitchingMic, !controlsLocked else { return }
        preferences.audioCodec = codec.rawValue
    }

    // MARK: - File Naming

    private static let fileNameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    static func generateRecordingFileName(
        date: Date = Date(),
        format: RecordingFormat,
        fps: CaptureFrameRate,
        curve: LogCurveType,
        bitrateMbps: Int
    ) -> String {
        let dateString = fileNameDateFormatter.string(from: date)
        return "OWL_\(dateString)_\(format.shortLabel)_\(fps.label)fps_\(curve.fileLabel)_\(bitrateMbps)M.mov"
    }

#if DEBUG
    @discardableResult
    static func runFileNameGenerationTest() -> Bool {
        var components = DateComponents()
        components.year = 2026
        components.month = 9
        components.day = 11
        components.hour = 14
        components.minute = 32
        components.second = 7
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        guard let testDate = cal.date(from: components) else {
            print("[FileNameTest] FAIL: couldn't construct test date")
            return false
        }

        let name = generateRecordingFileName(
            date: testDate,
            format: .openGate,
            fps: .fps24,
            curve: .sLog3Cine,
            bitrateMbps: 150
        )
        let expected = "OWL_20260911_143207_OG_24fps_SLog3_SGamut3Cine_150M.mov"
        guard name == expected else {
            print("[FileNameTest] FAIL: expected \(expected), got \(name)")
            return false
        }
        print("[FileNameTest] PASS: \(name)")
        return true
    }
#endif

    nonisolated static func cleanStaleTemporaryRecordings(
        in directory: URL = FileManager.default.temporaryDirectory,
        documents: URL? = nil,
        now: Date = Date()
    ) {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let oneHourAgo = now.addingTimeInterval(-3600)
        for url in contents where url.pathExtension.lowercased() == "mov" && url.lastPathComponent.hasPrefix("OWL_") {
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let creationDate = attrs[.creationDate] as? Date,
               creationDate < oneHourAgo {
                // An interrupted export may still contain valuable footage.
                // Never delete a recording solely because of its age.
                if Self.recoverRecording(at: url, documents: documents) {
                    print("[CameraViewModel] Recovered stale temp recording: \(url.lastPathComponent)")
                }
            }
        }
    }

    nonisolated static func pendingRecordingDirectory(documents: URL? = nil) throws -> URL {
        let files = FileManager.default
        let root = try documents ?? files.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let folder = root.appendingPathComponent("Pending Recordings", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // Once per process, before any camera can start a recording. Never scan
    // the pending folder while another export in this process might own it.
    private static let recoverPendingRecordingsOnLaunch: Void = {
        CameraViewModel.recoverPendingRecordings()
    }()

    nonisolated static func recoverPendingRecordings(documents: URL? = nil) {
        let files = FileManager.default
        guard let root = documents ?? files.urls(for: .documentDirectory, in: .userDomainMask).first,
              let entries = try? files.contentsOfDirectory(at: root.appendingPathComponent("Pending Recordings"),
                                                          includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for url in entries where url.pathExtension.lowercased() == "mov" {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            _ = recoverRecording(at: url, documents: root)
        }
        // An orphaned GCSV can still be valuable; leave it in the visible
        // pending folder instead of guessing that it is safe to delete.
    }

    // MARK: - Recording

    private var cameraReadyTime: Date?

    func toggleRecording() {
        if isRecording {
            stopRecording()
            return
        }
        guard isAppActive, isCameraReady, !isDeviceUnsupportedForLog, !isSaving,
              !isSwitchingLens, !isSwitchingMic else { return }
        guard let readyTime = cameraReadyTime, Date().timeIntervalSince(readyTime) > 1.5 else {
            showToast("Camera starting. Tap record again in a moment.")
            return
        }
        Haptics.selection()
        Task { @MainActor in await startRecording() }
    }

    private var preparingCapture = false

    @MainActor
    func startRecording() async {
        guard !preparingCapture, !isRecording, !isSaving, isAppActive, isCameraReady,
              !isSwitchingLens, !isSwitchingMic else { return }
        guard resolutionLensID == captureController.currentLensUniqueID,
              resolutionLensID != nil, availableFormats.contains(selectedFormat) else {
            showToast(availableFormats.isEmpty ? "No supported recording size on this lens" :
                "Waiting for a supported RAW frame")
            return
        }
        stopFocusPull()
        refocusPoint = nil
        preparingCapture = true
        defer { preparingCapture = false }

        // Finish preview callbacks before changing WB or audio routing.
        // Keep the main thread free for AVFoundation delegate callbacks.
        let paced = usesPacedCapture
        if paced { captureController.setPreviewDraining(true) }
        defer {
            if paced && !isRecording { captureController.setPreviewDraining(false) }
        }
        if paced {
            let deadline = CACurrentMediaTime() + 0.25
            while captureController.hasUnfinishedShots && CACurrentMediaTime() < deadline {
                do { try await Task.sleep(for: .milliseconds(4)) }
                catch { return }
            }
        }
        guard !Task.isCancelled else { return }
        beginRecording()
    }

    private func beginRecording() {
        guard !isDeviceUnsupportedForLog else {
            errorMessage = "Recording disabled — device has no Bayer RAW."
            return
        }
        guard isAppActive, isCameraReady, !isRecording, !isSaving, !isSwitchingLens, !isSwitchingMic else { return }
        guard captureController.session.isRunning, !captureController.session.isInterrupted,
              Self.isFreshCaptureFrame(last: lastFreshFrameAt.withLock({ $0 }), now: CACurrentMediaTime()) else {
            errorMessage = "Camera is not delivering fresh frames. Wait for live preview or reopen OwLens."
            return
        }
        guard ProcessInfo.processInfo.thermalState != .critical else {
            errorMessage = "Device too hot to record safely. Allow it to cool."
            return
        }

        // Never silently create a video without audio when the user asked for a mic.
        if !audioInputPreference.muted &&
            (selectedAudioSource.portUID == nil || !captureController.hasAttachedAudioInput ||
             captureController.currentAudioPortUID != selectedAudioSource.portUID) {
            micSwitchAttempts = 0
            refreshAudioSources()
            errorMessage = "Mic unavailable. Reconnect or choose Off for silent recording."
            return
        }

        // Clean stale temporary recordings from previous interrupted sessions in background
        Task.detached(priority: .utility) {
            Self.cleanStaleTemporaryRecordings()
        }

        // Verify storage capacity before starting recording
        updateStorageEstimate()
        guard remainingRecordSeconds > 5 else {
            errorMessage = "Not enough storage to record and save to \(selectedSaveDestination.label)."
            return
        }

        let pendingFolder: URL
        do {
            pendingFolder = try Self.pendingRecordingDirectory()
        } catch {
            errorMessage = "Cannot prepare recording storage: \(error.localizedDescription)"
            return
        }

        let paceStartup = usesPacedCapture
        wasControlsLockedBeforeRecording = controlsLocked
        wasAutoWBBeforeRecording = isAutoWhiteBalanceEnabled

        persistConfiguration()
        if !controlsLocked {
            if paceStartup {
                // The running preview already owns the requested manual settings.
                // Lock only automatic modes below, without resubmitting exposure or WB.
                controlsLocked = true
            } else {
                lockControls()
            }
        }

        // ProRes hardware encoding is strictly supported for standard 16:9 broadcast dimensions (1080p).
        // Keep ProRes confined to the tested HD writer configuration.
        var effectiveCodec = selectedCodec
        if (effectiveCodec == .proRes422 || effectiveCodec == .proRes422HQ) && selectedFormat.requiresHEVC {
            print("[CameraViewModel] Selected format requires HEVC — recording in HEVC 10-bit")
            effectiveCodec = .hevc
        }

        updateProcessingDimensions()
        activeFPS = selectedFPS.rawValue
        lockCurrentWhiteBalance()
        recordingCurve = selectedCurve
        let curve = selectedCurve, strength = denoiseStrength
        configurePipeline {
            $0.curveType = curve
            $0.denoiseStrength = strength
        }
        frameBuffer.flush()
        processLock.withLock {
            nextDispatchSequenceID = 0
            nextOutputSequenceID = 0
            reorderBuffer.removeAll(keepingCapacity: true)
            writerQueueDrops = 0
            audioQueueOverflows = 0
            gpuFrameCount = 0
            gpuMilliseconds = 0
            gpuMaxMilliseconds = 0
            gpuFrameFailures = 0
        }
        let effectiveBitrate = min(selectedBitrate.bitsPerSecond, selectedFormat.maxBitratePreset.bitsPerSecond)
        if effectiveBitrate < selectedBitrate.bitsPerSecond {
            print("[CameraViewModel] Bitrate clamped: \(selectedBitrate.label)Mbps → \(selectedFormat.maxBitratePreset.label)Mbps (max for \(selectedFormat.shortLabel))")
        }

        let recordingDate = Date()
        let fileName = Self.generateRecordingFileName(
            date: recordingDate,
            format: selectedFormat,
            fps: selectedFPS,
            curve: selectedCurve,
            bitrateMbps: effectiveBitrate / 1_000_000
        )
        let outputURL = Self.uniqueDestinationURL(in: pendingFolder, preferredName: fileName)

        let includeAudio = !audioInputPreference.muted && selectedAudioSource.portUID != nil

        // Match the visible interface even with iOS rotation lock enabled.
        let recordOrientation = viewfinderOrientation
        recordingFlip180.withLock { $0 = recordOrientation == .landscapeLeft }
        let audioChannels = includeAudio ? captureController.prepareAudioForRecording(orientation: Self.stereoOrientation(for: recordOrientation)) : 0
        let audioCodec = AudioCodecOption(rawValue: preferences.audioCodec) ?? .aac
        let audioSourceFormat = includeAudio ? captureController.currentAudioFormat : nil
        recordingAudioCodec = includeAudio ? audioCodec : nil
        recordingAudioChannels = audioChannels

        videoWriter.onLowDiskSpace = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.stopRecording()
                self.errorMessage = "Storage Full (<500MB left) — Recording Stopped"
                self.refreshStatusLine()
            }
        }
        videoWriter.onWriterFailure = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.stopRecording()
                self.errorMessage = "Encoder failed: \(message)"
            }
        }

        do {
            try videoWriter.start(
                outputURL: outputURL,
                width: selectedFormat.width,
                height: selectedFormat.height,
                bitrate: effectiveBitrate,
                captureClock: captureController.session.synchronizationClock,
                includeAudio: includeAudio,
                audioChannels: audioChannels,
                audioCodec: audioCodec,
                audioSourceFormat: audioSourceFormat,
                curveType: selectedCurve,
                codec: effectiveCodec,
                prefer422: preferHEVC422,
                orientation: recordOrientation
            )
            // VideoWriter may reject ProRes for this exact device/configuration and
            // transparently fall back to HEVC. Keep Metal's output pixel format in
            // lock-step with the writer; 4:2:2 frames fed to a 4:2:0 HEVC adaptor
            // otherwise fail with VideoToolbox's generic "cannot encode" error.
            let writerCodec = videoWriter.activeCodec
            let use422 = writerCodec != .hevc || (preferHEVC422 && selectedCurve != .linear)
            recordingStorageURL = outputURL
            recordingStorageRate = StorageEstimator.estimatedBytesPerSecond(
                format: selectedFormat, fps: selectedFPS, codec: writerCodec,
                bitratePreset: selectedBitrate, includeAudio: includeAudio,
                audioBitsPerSecond: estimatedAudioBitsPerSecond
            )
            let width = selectedFormat.width, height = selectedFormat.height, curve = selectedCurve
            let preferBinnedRAW = capabilities?.machineIdentifier == "iPhone13,3" &&
                captureController.activeDevice?.deviceType == .builtInUltraWideCamera
            // Texture pools belong to the same serial queue that submits GPU work.
            configurePipeline {
                #if DEBUG
                $0.resetLivePackingCounts()
                #endif
                $0.use422Encoding = use422
                $0.prewarm(width: width, height: height, curveType: curve, preferBinnedRAW: preferBinnedRAW)
            }
            frameIndex = 0
            captureController.setRecordingMode(true) { [self] sessionID in
                processLock.withLock {
                    activeRecordingSessionID = sessionID
                    isRecordingUnsafe = true
                }
            }
            isRecording = true
            syncStorageMonitor()
            beginRecordingEnergySample()
            UIApplication.shared.isIdleTimerDisabled = true
            frameCount = 0
            recordingStartTime = recordingDate
            lastRecordingProgressTime = CACurrentMediaTime()
            lastRecordedDuration = 0
            recordingClock.elapsed = "00:00"
            if activePanel != .focus || !canPullFocus { activePanel = nil }

            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.updateRecordingDuration()
                }
            }
            statusText = "REC · \(selectedFormat.shortLabel) · \(selectedFPS.label)fps · \(writerCodec.displayName)"
            let capsLine = capabilities?.diagnosticSummary ?? ""
            print("[CameraViewModel] Recording start \(selectedFormat.width)x\(selectedFormat.height) CFR \(selectedFPS.label) \(writerCodec.displayName) orientation=\(recordOrientation.rawValue)\n\(capsLine)")
        } catch {
            errorMessage = "Record failed: \(error.localizedDescription)"
            print("[CameraViewModel] Failed to start recording: \(error)")
            if !wasControlsLockedBeforeRecording { unlockControls() }
            restoreWhiteBalanceAfterRecording()
            schedulePreferenceSave()
        }
    }

    func setAutoWBFromPanel(_ enabled: Bool) {
        guard !controlsLocked, !isRecording else { return }
        if !enabled, isAutoWhiteBalanceEnabled, captureController.activeDevice != nil {
            lockCurrentWhiteBalance()
        } else {
            isAutoWhiteBalanceEnabled = enabled
        }
    }

    private func lockCurrentWhiteBalance() {
        guard isAutoWhiteBalanceEnabled, let device = captureController.activeDevice else { return }
        do {
            try device.lockForConfiguration()
            freezeAutoWhiteBalance(on: device)
            device.unlockForConfiguration()
        } catch {
            print("[CameraViewModel] lockCurrentWhiteBalance failed: \(error)")
        }
    }

    private var usesPacedCapture: Bool {
        captureController.activeDevice.map {
            CaptureController.supportsReadinessPacing(hardware: capabilities?.machineIdentifier ?? "", lens: $0.deviceType)
        } ?? false
    }

    func stopRecording() {
        guard isRecording, !isSaving else { return }


        stopFocusPull()
        refocusPoint = nil
        if activePanel == .focus { activePanel = nil }
        let energyReport = endRecordingEnergySample()
        zoomMonitor.isZoomFrozen = true
        isRecording = false
        isSaving = true
        recordingCapacityTask?.cancel()
        recordingCapacityTask = nil
        recordingTimer?.invalidate()
        recordingTimer = nil
        statusText = "Saving…"
        let drainTail = isAppActive && usesPacedCapture
        captureController.setRecordingMode(false, drainTail: drainTail)
        if let device = captureController.activeDevice, CaptureController.supportsManualFocus(device),
           (0...1).contains(device.lensPosition) {
            focusLensPosition = device.lensPosition
        }

        saveBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "OwLens-FinalizeRecording") { [weak self] in
            Task { @MainActor [weak self] in
                self?.releaseSaveBackgroundTime()
            }
        }

        // Take a barrier on the submission queue before registering for
        // completion so a frame already entering Metal isn't missed.
        let audioTailGrace: DispatchTimeInterval = isAudioMutedUnsafe ? .milliseconds(0) : .milliseconds(120)
        let rawTailGrace: DispatchTimeInterval = isAppActive ? .milliseconds(250) : .milliseconds(0)
        let controller = drainTail ? captureController : nil
        let deadline = DispatchTime.now() + .seconds(1)
        processQueue.asyncAfter(deadline: .now() + rawTailGrace) { [self] in
            drainRecordingTail(controller, until: deadline, audioGrace: audioTailGrace, energy: energyReport)
        }
    }

    // Run on processQueue. An empty Metal group alone does not mean that all
    // tagged exposures have reached the GPU. Allow callbacks and queued work
    // to drain without blocking this queue or waiting forever on a camera reset.
    nonisolated private func drainRecordingTail(_ controller: CaptureController?, until deadline: DispatchTime,
                                                audioGrace: DispatchTimeInterval, energy: [String: String]) {
        if let controller, isAppActive, DispatchTime.now() < deadline,
           controller.hasPendingRAWDelivery || frameBuffer.currentCount > 0 {
            processQueue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                drainRecordingTail(controller, until: deadline, audioGrace: audioGrace, energy: energy)
            }
            return
        }
        processLock.withLock { isRecordingUnsafe = false }
        controller?.setPreviewDraining(false)
        submittedRecordingWork.notify(queue: recordingQueue) { [self] in
            recordingQueue.asyncAfter(deadline: .now() + audioGrace) { [self] in
                finishSubmittedRecording(energyReport: energy)
            }
        }
    }

    nonisolated private func finishSubmittedRecording(energyReport: [String: String]) {
        let recordingID = processLock.withLock { activeRecordingSessionID }
        let gpuStats = processLock.withLock {
            activeRecordingSessionID = 0
            let mean = gpuMilliseconds / Double(max(1, gpuFrameCount))
            var stats = [
                "gpuFrames": String(gpuFrameCount), "gpuFailures": String(gpuFrameFailures),
                // Preserve legacy keys for old report readers. These include queue time.
                "gpuMsMean": String(mean), "gpuMsMax": String(gpuMaxMilliseconds),
                "submissionWallMsMean": String(mean), "submissionWallMsMax": String(gpuMaxMilliseconds),
                "writerQueueDrops": String(writerQueueDrops),
                "audioQueueOverflows": String(audioQueueOverflows)
            ]
            #if DEBUG
            stats.merge(metalPipeline?.timingReport ?? [:]) { old, _ in old }
            stats["packingMethods"] = metalPipeline?.livePackingSummary ?? ""
            #endif
            return stats
        }
        let count = Int(frameIndex)
        let rawDrops = frameBuffer.droppedCount(forRecordingSessionID: recordingID)
        print("[CameraViewModel] Recording stopped frames=\(count) queueDrops=\(rawDrops) \(gpuStats)")
        let recordedCodec = videoWriter.activeCodec
        videoWriter.finish { [self] url, error, embeddedMotionVerified in
            // Local, bounded diagnostic: replace the previous report, never
            // modify or add metadata to the user's recorded movie.
            let report: [String: Any] = [
                "file": url?.lastPathComponent ?? "",
                "capture": captureController.recordingPerformanceSummary(),
                "embeddedMotionVerified": embeddedMotionVerified,
                "processing": gpuStats,
                "energy": energyReport,
                "rawQueueDrops": rawDrops,
                "writer": videoWriter.recordingPerformanceSummary(),
                "error": error?.localizedDescription ?? ""
            ]
            do {
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                let directory = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: true)
                try data.write(to: directory.appendingPathComponent("OwLens-performance.json"), options: .atomic)
            } catch {
                print("[CameraViewModel] Performance report failed: \(error)")
            }
            processQueue.async { [weak self] in
                self?.metalPipeline?.trimMemory()
            }
            Task { @MainActor in
                self.frameCount = count
                if let url, let error {
                    await self.recoverUnexportedRecording(url, reason: error.localizedDescription)
                    self.endSaveTask()
                } else if let url {
                    await self.saveFinishedRecording(at: url, codec: recordedCodec, embeddedMotionVerified: embeddedMotionVerified)
                } else {
                    self.statusText = "Save failed"
                    self.errorMessage = error?.localizedDescription ?? "Recording ended with no frames"
                    self.endSaveTask()
                }
            }
        }
    }

    @MainActor
    private func endSaveTask() {
        recordingStorageURL = nil
        recordingStorageRate = nil
        zoomMonitor.isZoomFrozen = false
        pinchStartZoom = zoomFactor
        isSaving = false
        syncStorageMonitor()
        UIApplication.shared.isIdleTimerDisabled = isAppActive
        recordingStartTime = nil
        releaseSaveBackgroundTime()
        if !wasControlsLockedBeforeRecording { unlockControls() }
        restoreWhiteBalanceAfterRecording()
        refreshAudioSources()
        refreshIdleCapacity()
        schedulePreferenceSave()
        if (pendingMediaResetResume || pendingSessionResume), UIApplication.shared.applicationState == .active {
            handleAppActive()
        }
    }

    private func releaseSaveBackgroundTime() {
        if saveBackgroundTask != .invalid {
            let task = saveBackgroundTask
            saveBackgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func saveFinishedRecording(at url: URL, codec: VideoCodecOption, embeddedMotionVerified: Bool) async {
        do {
            try await verifyRecordedVideo(at: url, codec: codec, curve: recordingCurve)
        } catch {
            await recoverUnexportedRecording(url, reason: error.localizedDescription)
            endSaveTask()
            return
        }

        // A chosen Files folder receives the writer's MOV byte for byte.
        if selectedSaveDestination == .files, filesFolderBookmark != nil {
            await saveRecordingToChosenFilesFolder(url)
            return
        }

        defer { endSaveTask() }
        if selectedSaveDestination == .files {
            // The default Files destination is user-visible local storage, not
            // an extra copy of a Photos export.
            do {
                try await Task.detached(priority: .utility) {
                    let files = FileManager.default
                    let documents = try files.url(for: .documentDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
                    let folder = documents.appendingPathComponent("Original Recordings", isDirectory: true)
                    try files.createDirectory(at: folder, withIntermediateDirectories: true)
                    let target = Self.uniqueDestinationURL(in: folder, preferredName: url.lastPathComponent)
                    try Self.transferRecording(at: url, to: target, copyMovie: false)
                }.value
                statusText = "Saved to Files"
                showToast("Saved to Files")
            } catch {
                await recoverUnexportedRecording(url, reason: "Files save failed: \(error.localizedDescription)")
            }
            return
        }

        // Keep the durable pending MOV until PhotoKit confirms the import.
        // No second permanent MOV is created for successful Photos exports.
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            await recoverUnexportedRecording(url, reason: "Photos access denied")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = url.lastPathComponent
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
            }
        } catch {
            await recoverUnexportedRecording(url, reason: "Photos save failed: \(error.localizedDescription)")
            return
        }
        let cleanup = await Task.detached(priority: .utility) {
            Self.cleanupExportedRecording(at: url, embeddedMotionVerified: embeddedMotionVerified)
        }.value
        statusText = "Saved to Photos"
        showToast("Saved to Photos")
        if !cleanup.cleaned {
            errorMessage = "Saved to Photos, but some pending files remain. Check Files → On My iPhone → OwLens → Pending Recordings."
        } else if cleanup.preservedMotion {
            showToast("Saved to Photos · motion sidecar in Files")
        }
    }

    /// Only called after a successful Photos transaction. A missing or partial
    /// embedded gyro track must not cause the sole motion sidecar to be deleted.
    nonisolated static func cleanupExportedRecording(at url: URL, embeddedMotionVerified: Bool,
                                                      documents: URL? = nil) -> (cleaned: Bool, preservedMotion: Bool) {
        let files = FileManager.default
        let sidecar = url.deletingPathExtension().appendingPathExtension("gcsv")
        var cleaned = true
        var preservedMotion = false
        func remove(_ item: URL) {
            do { try files.removeItem(at: item) }
            catch let error as NSError {
                if error.domain == NSCocoaErrorDomain &&
                    (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return }
                cleaned = false
                print("[CameraViewModel] Exported file cleanup failed: \(error.localizedDescription)")
            }
        }
        if embeddedMotionVerified {
            remove(sidecar)
        } else {
            do {
                _ = try files.attributesOfItem(atPath: sidecar.path)
                let root = try documents ?? files.url(for: .documentDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
                let folder = root.appendingPathComponent("OwLens Gyro", isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = uniqueDestinationURL(in: folder, preferredName: sidecar.lastPathComponent)
                try files.moveItem(at: sidecar, to: target)
                preservedMotion = true
            } catch let error as NSError {
                if !(error.domain == NSCocoaErrorDomain &&
                     (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) {
                    cleaned = false
                    print("[CameraViewModel] Motion fallback remains in pending storage: \(error.localizedDescription)")
                } else if files.fileExists(atPath: sidecar.path) {
                    cleaned = false
                }
            }
        }
        // The Photos transaction succeeded even if the sidecar move failed.
        // The durable sidecar remains available; no need to retain a large MOV.
        remove(url)
        return (cleaned, preservedMotion)
    }

    private func verifyRecordedVideo(at url: URL, codec: VideoCodecOption, curve: LogCurveType) async throws {
        let requireTenBit = curve != .linear
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.timeRange).duration.seconds > 0,
              let format = try await track.load(.formatDescriptions).first else {
            throw NSError(domain: "OwLens", code: 110, userInfo: [NSLocalizedDescriptionKey: "The MOV has no playable video track"])
        }
        let subtype = CMFormatDescriptionGetMediaSubType(format)
        let bitrate = try await track.load(.estimatedDataRate)
        let videoRange = try await track.load(.timeRange)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var media: [String: Any] = [
            "videoDurationSeconds": videoRange.duration.seconds,
            "videoBitrateBps": Double(bitrate),
            "videoWidth": Int(CMVideoFormatDescriptionGetDimensions(format).width),
            "videoHeight": Int(CMVideoFormatDescriptionGetDimensions(format).height)
        ]
        if let expected = recordingAudioCodec {
            guard let audio = audioTracks.first,
                  let audioFormat = try await audio.load(.formatDescriptions).first,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee else {
                throw NSError(domain: "OwLens", code: 118, userInfo: [NSLocalizedDescriptionKey: "Expected audio track is missing; recording preserved in Files"])
            }
            let audioRange = try await audio.load(.timeRange)
            let audioSubtype = CMFormatDescriptionGetMediaSubType(audioFormat)
            guard audioRange.duration.seconds.isFinite, audioRange.duration.seconds > 0,
                  asbd.mChannelsPerFrame > 0, asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
                  expected == .pcm ? VideoWriter.nativePCMFormat(audioFormat) != nil :
                    (audioSubtype == kAudioFormatMPEG4AAC && Int(asbd.mChannelsPerFrame) == recordingAudioChannels) else {
                throw NSError(domain: "OwLens", code: 118, userInfo: [NSLocalizedDescriptionKey: "Requested audio format could not be verified; recording preserved in Files"])
            }
            let startDelta = audioRange.start.seconds - videoRange.start.seconds
            let endDelta = CMTimeRangeGetEnd(audioRange).seconds - CMTimeRangeGetEnd(videoRange).seconds
            guard startDelta.isFinite, endDelta.isFinite else {
                throw NSError(domain: "OwLens", code: 118, userInfo: [NSLocalizedDescriptionKey: "Audio timing could not be verified; recording preserved in Files"])
            }
            media["audioCodec"] = expected.displayName
            media["audioChannels"] = Int(asbd.mChannelsPerFrame)
            media["audioSampleRate"] = asbd.mSampleRate
            media["audioBitDepth"] = Int(asbd.mBitsPerChannel)
            media["audioBitrateBps"] = Double(try await audio.load(.estimatedDataRate))
            media["audioDurationSeconds"] = audioRange.duration.seconds
            media["audioStartMinusVideoMs"] = startDelta * 1000
            media["audioEndMinusVideoMs"] = endDelta * 1000
            print("[CameraViewModel] Original MOV audio minus video: startMs=\(startDelta * 1000) endMs=\(endDelta * 1000)")
            // Track boundaries are not a lip-sync measurement. Flag a large
            // mismatch, but retain the original MOV rather than altering it.
            if Self.hasLargeAVBoundaryMismatch(start: startDelta, end: endDelta) {
                errorMessage = "Audio/video track timing differs by over 250 ms. Review the saved clip."
                media["avBoundaryWarning"] = true
            }
        } else if !audioTracks.isEmpty {
            throw NSError(domain: "OwLens", code: 118, userInfo: [NSLocalizedDescriptionKey: "Unexpected audio in muted recording; recording preserved in Files"])
        } else {
            media["audioCodec"] = "off"
        }
        var depth: Int?
        if codec == .hevc {
            let formats = CMFormatDescriptionGetExtensions(format) as NSDictionary?
            let atoms = formats?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Data]
            if let config = atoms?["hvcC"], config.count > 18 {
                media["chromaFormatIDC"] = Int(config[config.startIndex + 16] & 3)
                depth = 8 + Int(config[config.startIndex + 17] & 7)
                if curve == .sLog3Cine {
                    let chromaDepth = 8 + Int(config[config.startIndex + 18] & 7)
                    guard depth == 10, chromaDepth == 10 else {
                        throw NSError(domain: "OwLens", code: 117, userInfo: [NSLocalizedDescriptionKey: "The Cine encoder did not produce 10-bit luma and chroma"])
                    }
                }
            } else if curve == .sLog3Cine {
                throw NSError(domain: "OwLens", code: 117, userInfo: [NSLocalizedDescriptionKey: "Unable to verify the Cine HEVC bit depths"])
            }
            if depth == nil {
                depth = (formats?[kCMFormatDescriptionExtension_BitsPerComponent] as? NSNumber)?.intValue
            }
            guard subtype == kCMVideoCodecType_HEVC, !requireTenBit || depth == 10 else {
                throw NSError(domain: "OwLens", code: 111, userInfo: [
                    NSLocalizedDescriptionKey: "The writer did not produce the requested HEVC format"
                ])
            }
        }
        if curve == .sLog3Cine {
            guard VideoWriter.hasCompatibleCineColorSignaling(format) else {
                throw NSError(domain: "OwLens", code: 115, userInfo: [
                    NSLocalizedDescriptionKey: "The encoder returned incompatible S-Gamut3.Cine color signaling; the original MOV has been preserved for recovery."
                ])
            }
            if codec == .proRes422 || codec == .proRes422HQ {
                let expected = codec == .proRes422HQ ? kCMVideoCodecType_AppleProRes422HQ : kCMVideoCodecType_AppleProRes422
                guard subtype == expected else {
                    throw NSError(domain: "OwLens", code: 116, userInfo: [NSLocalizedDescriptionKey: "Unexpected ProRes recording format"])
                }
            }
        }
        let fourCC = String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: subtype >> $0) },
                            encoding: .ascii) ?? String(subtype)
        media["videoCodec"] = fourCC
        if let depth { media["videoBitDepth"] = depth }
        // Keep actual container metrics alongside the capture diagnostics.
        // Failure to write diagnostics must never prevent a valid export.
        do {
            let directory = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true)
            let reportURL = directory.appendingPathComponent("OwLens-performance.json")
            var report = (try JSONSerialization.jsonObject(with: Data(contentsOf: reportURL))) as? [String: Any] ?? [:]
            if report["file"] as? String == url.lastPathComponent {
                report["media"] = media
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: reportURL, options: .atomic)
            }
        } catch {
            print("[CameraViewModel] Media diagnostic update failed: \(error)")
        }
        print("[CameraViewModel] Original MOV codec=\(fourCC) depth=\(depth.map(String.init) ?? "unreported") rateMbps=\(bitrate / 1_000_000)")
    }

    private func presentFilesFolderPicker() {
        activeDocumentPickerMode = .saveFolder
        // Build and present the picker asynchronously — the UIDocumentPickerViewController
        // creation involves security-scoped resource coordination that can stall the
        // main thread if done synchronously during an active capture loop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                  let rootVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
                self.errorMessage = "Files picker unavailable"
                self.refreshStatusLine()
                return
            }

            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            if let pop = picker.popoverPresentationController {
                pop.sourceView = rootVC.view
                pop.sourceRect = CGRect(x: rootVC.view.bounds.midX, y: rootVC.view.bounds.midY, width: 0, height: 0)
                pop.permittedArrowDirections = []
            }
            var presenter = rootVC
            while let presented = presenter.presentedViewController { presenter = presented }
            if let pop = picker.popoverPresentationController {
                pop.sourceView = presenter.view
                pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            }
            presenter.present(picker, animated: true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let mode = activeDocumentPickerMode
        activeDocumentPickerMode = .saveFolder
        guard let pickedURL = urls.first else {
            if mode == .saveFolder {
                selectedSaveDestination = .photos
            }
            refreshStatusLine()
            return
        }
        if mode == .lutFolder {
            // Claim security-scoped access synchronously before leaving the delegate callback.
            let shouldStop = pickedURL.startAccessingSecurityScopedResource()
            let existing = Set(importedLUTs.map { $0.name.lowercased() })
            let hadSelection = selectedLUTID != nil
            let device = metalPipeline?.device
            lutImportStatus = "Importing LUTs…"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    if shouldStop { pickedURL.stopAccessingSecurityScopedResource() }
                }
                var uploadedFirst = hadSelection
                let result = LUTLibrary.importFolder(from: pickedURL, existingNames: existing) { [weak self] current, total, item, cube in
                    let firstTex: MTLTexture? = {
                        guard !uploadedFirst else { return nil }
                        uploadedFirst = true
                        return device.flatMap { cube.makeTexture(device: $0) }
                    }()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if !self.importedLUTs.contains(where: { $0.id == item.id }) {
                            self.importedLUTs.append(item)
                            LUTLibrary.saveCatalog(self.importedLUTs)
                        }
                        self.lutImportStatus = "Importing \(current)/\(total)…"
                        if let tex = firstTex, self.selectedLUTID == nil {
                            self.selectedLUTID = item.id
                            self.activePreviewLUT = ActivePreviewLUT(
                                id: item.id,
                                texture: tex,
                                size: cube.size,
                                domainMin: cube.domainMin,
                                domainMax: cube.domainMax,
                                inputIs709: item.inputSpace == .rec709
                            )
                            self.showDisplayLUT = true
                            UserDefaults.standard.set(item.id.uuidString, forKey: LUTLibrary.selectedIDKey)
                        }
                    }
                }
                let firstTexture = result.firstCube.flatMap { pair in
                    device.flatMap { pair.1.makeTexture(device: $0) }
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lutImportStatus = nil
                    if result.imported.isEmpty {
                        if result.duplicates > 0 {
                            self.showToast("No new LUTs (\(result.duplicates) already added)")
                        } else if let err = result.errorMessage {
                            self.errorMessage = result.skipped > 0 ? "LUT import failed (\(result.skipped) skipped): \(err)" : "LUT folder failed: \(err)"
                        } else if result.skipped > 0 {
                            self.errorMessage = "No valid 3D .cube files (\(result.skipped) skipped)"
                        } else {
                            self.showToast("No .cube files found")
                        }
                        return
                    }
                    // Ensure all imported items are persisted in sorted order.
                    let existingIDs = Set(self.importedLUTs.map(\.id))
                    let missing = result.imported.filter { !existingIDs.contains($0.id) }
                    if !missing.isEmpty {
                        self.importedLUTs.append(contentsOf: missing)
                        LUTLibrary.saveCatalog(self.importedLUTs)
                    }
                    if self.selectedLUTID == nil, let first = result.firstCube?.0, let tex = firstTexture {
                        self.selectedLUTID = first.id
                        self.activePreviewLUT = ActivePreviewLUT(
                            id: first.id,
                            texture: tex,
                            size: result.firstCube!.1.size,
                            domainMin: result.firstCube!.1.domainMin,
                            domainMax: result.firstCube!.1.domainMax,
                            inputIs709: first.inputSpace == .rec709
                        )
                        self.showDisplayLUT = true
                        UserDefaults.standard.set(first.id.uuidString, forKey: LUTLibrary.selectedIDKey)
                    }
                    var msg = "Imported \(result.imported.count) LUT\(result.imported.count == 1 ? "" : "s")"
                    if result.skipped > 0 { msg += " (\(result.skipped) skipped)" }
                    self.showToast(msg)
                }
            }
            return
        }
        if mode == .lut {
            var importedCount = 0
            var skippedCount = 0
            var firstError: String?
            var lastLoaded: (ImportedLUT, CubeLUT, MTLTexture)?
            for url in urls {
                let shouldStop = url.startAccessingSecurityScopedResource()
                defer {
                    if shouldStop { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let (item, cube) = try LUTLibrary.importFile(from: url)
                    guard let device = metalPipeline?.device, let texture = cube.makeTexture(device: device) else {
                        LUTLibrary.deleteFile(for: item)
                        throw NSError(domain: "OwLensLUT", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not upload LUT texture"])
                    }
                    importedLUTs.append(item)
                    importedCount += 1
                    lastLoaded = (item, cube, texture)
                } catch {
                    skippedCount += 1
                    if firstError == nil { firstError = error.localizedDescription }
                }
            }
            if importedCount > 0 {
                LUTLibrary.saveCatalog(importedLUTs)
                if let (item, cube, texture) = lastLoaded {
                    selectedLUTID = item.id
                    activePreviewLUT = ActivePreviewLUT(
                        id: item.id,
                        texture: texture,
                        size: cube.size,
                        domainMin: cube.domainMin,
                        domainMax: cube.domainMax,
                        inputIs709: item.inputSpace == .rec709
                    )
                    showDisplayLUT = true
                    UserDefaults.standard.set(item.id.uuidString, forKey: LUTLibrary.selectedIDKey)
                }
                if importedCount == 1, let name = lastLoaded?.0.name {
                    showToast("Imported \(name)")
                } else {
                    var msg = "Imported \(importedCount) LUTs"
                    if skippedCount > 0 { msg += " (\(skippedCount) skipped)" }
                    showToast(msg)
                }
            } else {
                errorMessage = "LUT import failed: \(firstError ?? "Unknown error")"
            }
            return
        }
        let folderURL = pickedURL
        do {
            let shouldStop = folderURL.startAccessingSecurityScopedResource()
            defer {
                if shouldStop {
                    folderURL.stopAccessingSecurityScopedResource()
                }
            }
            filesFolderBookmark = try folderURL.bookmarkData(
                options: [.minimalBookmark],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(filesFolderBookmark, forKey: filesFolderBookmarkKey)
            selectedSaveDestination = .files
            statusText = "Files selected"
        } catch {
            selectedSaveDestination = .photos
            errorMessage = "Files folder failed: \(error.localizedDescription)"
        }
        refreshStatusLine()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        activeDocumentPickerMode = .saveFolder
        refreshStatusLine()
    }

    private func loadFilesFolderBookmark() {
        guard let bookmark = UserDefaults.standard.data(forKey: filesFolderBookmarkKey) else { return }
        filesFolderBookmark = bookmark
        _ = resolveFilesFolderURL()
    }

    private func resolveFilesFolderURL() -> URL? {
        guard let filesFolderBookmark else { return nil }
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: filesFolderBookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                UserDefaults.standard.removeObject(forKey: filesFolderBookmarkKey)
                self.filesFolderBookmark = nil
                selectedSaveDestination = .files
                return nil
            }
            return url
        } catch {
            UserDefaults.standard.removeObject(forKey: filesFolderBookmarkKey)
            self.filesFolderBookmark = nil
            selectedSaveDestination = .files
            return nil
        }
    }

    private func saveRecordingToChosenFilesFolder(_ url: URL) async {
        defer { endSaveTask() }
        guard let folderURL = resolveFilesFolderURL() else {
            await recoverUnexportedRecording(url, reason: "The selected Files folder is unavailable")
            return
        }
        do {
            let destination = try await Task.detached(priority: .utility) {
                let shouldStop = folderURL.startAccessingSecurityScopedResource()
                defer { if shouldStop { folderURL.stopAccessingSecurityScopedResource() } }
                let destination = Self.uniqueDestinationURL(in: folderURL, preferredName: url.lastPathComponent)
                try Self.transferRecording(at: url, to: destination, copyMovie: true)
                return destination
            }.value
            statusText = "Saved to Files"
            showToast("Saved to Files")
            refreshStatusLine()
            print("[CameraViewModel] Saved recording to Files: \(destination.path)")
        } catch {
            print("[CameraViewModel] Files save failed: \(error.localizedDescription)")
            await recoverUnexportedRecording(url, reason: "Files save failed: \(error.localizedDescription)")
        }
    }

    private func recoverUnexportedRecording(_ url: URL, reason: String) async {
        let recovered = await Task.detached(priority: .utility) { Self.recoverRecording(at: url) }.value
        statusText = recovered ? "Saved locally" : "Save failed"
        if recovered {
            errorMessage = "\(reason). Find your clip in Files → On My iPhone → OwLens → Recovered Recordings."
        } else if FileManager.default.fileExists(atPath: url.path) {
            errorMessage = "\(reason). Footage remains on disk; check Files → On My iPhone → OwLens → Pending Recordings."
        } else {
            errorMessage = "\(reason). OwLens couldn’t recover the MOV."
        }
    }

    nonisolated static func recoverRecording(at url: URL, documents: URL? = nil) -> Bool {
        let files = FileManager.default
        guard let documents = documents ?? files.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let folder = documents.appendingPathComponent("Recovered Recordings", isDirectory: true)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = uniqueDestinationURL(in: folder, preferredName: url.lastPathComponent)
            try transferRecording(at: url, to: destination, copyMovie: false)
            return true
        } catch {
            print("[CameraViewModel] Recording recovery failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Stage optional motion metadata first. If that fails, the original MOV and
    /// sidecar stay together for recovery; never remove the only movie copy.
    nonisolated static func transferRecording(at url: URL, to destination: URL, copyMovie: Bool) throws {
        let files = FileManager.default
        let sidecar = url.deletingPathExtension().appendingPathExtension("gcsv")
        let target = destination.deletingPathExtension().appendingPathExtension("gcsv")
        var hasSidecar = false
        do {
            _ = try files.attributesOfItem(atPath: sidecar.path)
            hasSidecar = true
        } catch let error as NSError {
            guard error.domain == NSCocoaErrorDomain,
                  error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError else {
                throw error
            }
        }
        if hasSidecar {
            do {
                try files.copyItem(at: sidecar, to: target)
            } catch {
                throw NSError(domain: "OwLens", code: 112, userInfo: [
                    NSLocalizedDescriptionKey: "Motion sidecar transfer failed: \(error.localizedDescription)",
                    NSUnderlyingErrorKey: error
                ])
            }
        }
        do {
            if copyMovie {
                try files.copyItem(at: url, to: destination)
            } else {
                try files.moveItem(at: url, to: destination)
            }
        } catch {
            if hasSidecar, files.fileExists(atPath: url.path) {
                try? files.removeItem(at: target)
            }
            throw error
        }
        // Both destination resources now exist. Cleanup failures may leave
        // redundant originals but cannot orphan the exported footage.
        if copyMovie {
            do { try files.removeItem(at: url) }
            catch {
                print("[CameraViewModel] Temporary MOV cleanup failed: \(error)")
                return
            }
        }
        if hasSidecar {
            do { try files.removeItem(at: sidecar) }
            catch { print("[CameraViewModel] Temporary motion cleanup failed: \(error)") }
        }
    }

    nonisolated private static func uniqueDestinationURL(in folderURL: URL, preferredName: String) -> URL {
        func available(_ url: URL) -> Bool {
            !FileManager.default.fileExists(atPath: url.path) &&
            !FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("gcsv").path)
        }
        let baseURL = folderURL.appendingPathComponent(preferredName)
        guard !available(baseURL) else { return baseURL }

        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent
        for index in 1..<1000 {
            let candidateName = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let candidate = folderURL.appendingPathComponent(candidateName)
            if available(candidate) {
                return candidate
            }
        }
        return folderURL.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)"))
    }

    private func updateRecordingDuration() {
        guard isRecording, recordingStartTime != nil else { return }
        let progress = videoWriter.recordingProgress
        let elapsed = progress.duration
        let now = CACurrentMediaTime()
        if elapsed > lastRecordedDuration {
            lastRecordedDuration = elapsed
            lastRecordingProgressTime = now
        } else if now - lastRecordingProgressTime > 5 {
            stopRecording()
            errorMessage = "No video frames for five seconds — recording stopped to preserve the clip."
            return
        }
        let minutes = Int(elapsed) / 60
        let seconds = Int(elapsed) % 60
        let durationText = String(format: "%02d:%02d", minutes, seconds)
        if recordingClock.elapsed != durationText {
            recordingClock.elapsed = durationText
        }

        // Storage countdown & auto-stop check
        guard recordingCapacityTask == nil else { return }
        recordingCapacityTask = Task { [weak self] in
            let available = await Task.detached(priority: .utility) {
                StorageEstimator.availableDiskSpaceBytes()
            }.value
            guard let self, !Task.isCancelled else { return }
            self.recordingCapacityTask = nil
            guard self.isRecording else { return }
            self.updateStorageEstimate(available: available)
            self.stopIfOutOfSpace()
        }
    }

    private func stopIfOutOfSpace() {
        if remainingRecordSeconds <= 0 && isRecording {
            print("[CameraViewModel] Auto-stopping recording: storage limit reached.")
            stopRecording()
            errorMessage = "Storage limit reached — recording stopped to reserve space for export."
            refreshStatusLine()
        }
    }

    // MARK: - Storage Estimation & Monitoring

    private var estimatedAudioBitsPerSecond: Double {
        guard preferences.audioCodec == "pcm" else { return 256_000 }
        // Use a conservative reserve until capture provides a real format.
        // Keep the estimate conservative if an accessory negotiates a new format.
        if let format = captureController.currentAudioFormat,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            let planes = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? asbd.mChannelsPerFrame : 1
            return max(2_304_000, Double(asbd.mBytesPerFrame) * Double(planes) * asbd.mSampleRate * 8)
        }
        return 12_288_000 // 192 kHz / 32-bit / two channels
    }

    var audioInputDescription: String {
        guard selectedAudioSource.portUID != nil else { return "Off" }
        guard let format = captureController.currentAudioFormat,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return "Waiting for input…" }
        let kind = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? " float" : ""
        return "\(asbd.mChannelsPerFrame) ch · \(String(format: "%.1f", asbd.mSampleRate / 1000)) kHz · \(asbd.mBitsPerChannel)-bit\(kind)"
    }

    private func cancelIdleCapacity() {
        idleCapacityTask?.cancel()
        idleCapacityTask = nil
    }

    // Multiple preference setters can fire during a single launch or lens change.
    // Read disk capacity once off the UI thread and use the latest settings on return.
    private func refreshIdleCapacity() {
        guard isAppActive, !isRecording, !isSaving, !isHUDHidden, idleCapacityTask == nil else { return }
        idleCapacityTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let bytes = await Task.detached(priority: .utility) {
                StorageEstimator.availableDiskSpaceBytes()
            }.value
            guard let self, !Task.isCancelled else { return }
            self.idleCapacityTask = nil
            guard self.isAppActive, !self.isRecording else { return }
            self.updateStorageEstimate(available: bytes)
        }
    }

    // Recording preflight must always use a current reading.
    func updateStorageEstimate() {
        cancelIdleCapacity()
        updateStorageEstimate(available: StorageEstimator.availableDiskSpaceBytes())
    }

    private func updateStorageEstimate(available: Int64) {
        let bytesPerSec = recordingStorageRate ?? StorageEstimator.estimatedBytesPerSecond(
            format: selectedFormat,
            fps: selectedFPS,
            codec: selectedCodec,
            bitratePreset: selectedBitrate,
            includeAudio: selectedAudioSource.portUID != nil,
            audioBitsPerSecond: estimatedAudioBitsPerSecond
        )
        let recordedBytes: Int64
        if let url = recordingStorageURL {
            let fileBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            // MOV writes can be buffered; reserve at least the nominal written rate.
            recordedBytes = max(fileBytes, Int64(videoWriter.recordingProgress.duration * bytesPerSec))
        } else {
            recordedBytes = 0
        }
        let remainingSecs = StorageEstimator.estimatedRemainingSeconds(
            availableBytes: available,
            bytesPerSecond: bytesPerSec,
            destination: selectedSaveDestination,
            copiesToChosenFolder: selectedSaveDestination == .files && filesFolderBookmark != nil,
            recordedBytes: recordedBytes
        )
        if remainingRecordSeconds != remainingSecs { recordingClock.secondsLeft = remainingSecs }
        let formattedTime = StorageEstimator.formatRemainingTime(seconds: remainingSecs)
        if recordingClock.remaining != formattedTime { recordingClock.remaining = formattedTime }
    }

    nonisolated static func needsIdleMonitor(active: Bool, hidden: Bool, recording: Bool, saving: Bool) -> Bool {
        active && !hidden && !recording && !saving
    }

    private func syncStorageMonitor() {
        guard Self.needsIdleMonitor(active: isAppActive, hidden: isHUDHidden,
                                    recording: isRecording, saving: isSaving) else {
            cancelIdleCapacity()
            storageRefreshTimer?.invalidate()
            storageRefreshTimer = nil
            return
        }
        guard storageRefreshTimer == nil else { return }
        storageRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isAppActive, !self.isRecording else { return }
                self.refreshIdleCapacity()
            }
        }
        storageRefreshTimer?.tolerance = 0.5
    }

    // MARK: - Frame Pipeline

    nonisolated static func isFreshCaptureFrame(last: CFTimeInterval, now: CFTimeInterval) -> Bool {
        last.isFinite && now.isFinite && last > 0 && now >= last && now - last <= 1
    }

    nonisolated static func hasLargeAVBoundaryMismatch(start: Double, end: Double) -> Bool {
        !start.isFinite || !end.isFinite || abs(start) > 0.25 || abs(end) > 0.25
    }

    nonisolated private func handleIncomingFrame(_ frameData: RawFrameData) {
        // Never enqueue GPU work while backgrounded (IOGPUMetalError 00000006)
        guard isAppActive else { return }
        guard processingLens.withLock({ $0 == frameData.lensID }) else { return }
        let receivedAt = CACurrentMediaTime()
        lastFreshFrameAt.withLock { $0 = receivedAt }
        let recordingID = processLock.withLock { isRecordingUnsafe ? activeRecordingSessionID : 0 }
        if recordingID != 0 && frameData.recordingSessionID != recordingID { return }

        frameBuffer.enqueue(frameData)
        scheduleProcess()
    }

    nonisolated private func scheduleProcess() {
        let slotToUse: Int? = processLock.withLock {
            guard !freeSlots.isEmpty, frameBuffer.currentCount > 0 else { return nil }
            return freeSlots.popFirst()
        }
        guard let slot = slotToUse else { return }

        processQueue.async { [weak self] in
            self?.drainBuffer(slot: slot)
        }
    }

    nonisolated private func drainBuffer(slot: Int) {
        let recording = processLock.withLock { isRecordingUnsafe }
        guard let frame = recording ? frameBuffer.dequeue() : frameBuffer.dequeueLatest() else {
            releaseProcessingSlot(slot)
            return
        }

        // Check if another frame can begin encoding concurrently in another available slot
        scheduleProcess()

        processFrame(frame, slot: slot) { [weak self] in
            self?.releaseProcessingSlot(slot)
        }
    }

    nonisolated private func releaseProcessingSlot(_ slot: Int) {
        _ = processLock.withLock { freeSlots.insert(slot) }
        scheduleProcess()
    }

    nonisolated private func processFrame(_ frameData: RawFrameData, slot: Int = 0, completion: @escaping () -> Void) {
        guard isAppActive, processingLens.withLock({ $0 == frameData.lensID }), let pipeline = metalPipeline else {
            completion()
            return
        }

        pipeline.bayerPattern = frameData.cfaPattern
        pipeline.blackLevel = frameData.blackLevel
        pipeline.whiteLevel = frameData.whiteLevel
        pipeline.zoomFactor = processingZoom.withLock { $0 }

        let hasGainMapTexture = pipeline.updateGainMap(lscOverride == nil ? frameData.gainMap : nil)
        if let override = lscOverride {
            pipeline.lscParams = override.asLSCParams
        } else if hasGainMapTexture, let gm = frameData.gainMap {
            var gmParams = Self.simd4ToLSCParams(frameData.lscCoefficients)
            gmParams.useGainMap = 1
            gmParams.gainMapScaleOffset = SIMD4<Float>(gm.uvScaleX, gm.uvScaleY, gm.uvOffsetX, gm.uvOffsetY)
            gmParams.outputScale = 1.0
            pipeline.lscParams = gmParams
        } else {
            pipeline.lscParams = Self.simd4ToLSCParams(frameData.lscCoefficients)
        }
        // Apple RAW can keep sensor DN nearly constant as ISO rises and express
        // the remaining exposure in DNG BaselineExposure (EV). Apply that
        // per-frame rendering instruction in scene-linear light before the log OETF.
        pipeline.lscParams.outputScale *= exp2(frameData.baselineExposureStops)
        pipeline.greenBalance = 1.0
        pipeline.iso = frameData.iso

        // Recompute noise coefficients from ISO-dependent profile
        if let prof = noiseProfileForISO {
            noiseCoeffs = prof.coefficients(at: frameData.iso)
        }
        pipeline.noiseShotCoeff = noiseCoeffs.shot
        pipeline.noiseReadCoeff = noiseCoeffs.read

        if matrixLensID != frameData.lensID {
            latestColorMatrix = nil
            latestSGamut3CineMatrix = nil
            latestAppleWideGamutMatrix = nil
            matrixLensID = frameData.lensID
        }
        if let cm = frameData.colorMatrix { latestColorMatrix = cm }
        if let sg = frameData.sgamutMatrix { latestSGamut3CineMatrix = sg }
        if let appleWide = frameData.appleWideGamutMatrix { latestAppleWideGamutMatrix = appleWide }

        let cMatrix: simd_float3x3
        switch pipeline.curveType {
        case .linear:
            // Convert calibrated BT.2020 RGB into linear Rec.709 primaries.
            let to709 = simd_float3x3(
                SIMD3<Float>(1.6605, -0.1246, -0.0182),
                SIMD3<Float>(-0.5876, 1.1329, -0.1006),
                SIMD3<Float>(-0.0728, -0.0083, 1.1187))
            cMatrix = to709 * (latestColorMatrix ?? WhiteBalanceParams.defaultSensorToBT2020)
        case .appleLog2:
            cMatrix = latestAppleWideGamutMatrix ?? WhiteBalanceParams.defaultSensorToAppleWideGamut
        case .sLog3Cine:
            // Use the per-lens DNG-derived matrix; if unavailable, preserve the
            // calibrated BT.2020 fallback by converting its linear RGB gamut.
            cMatrix = latestSGamut3CineMatrix ?? (WhiteBalanceParams.bt2020ToSGamut3Cine * (latestColorMatrix ?? WhiteBalanceParams.defaultSensorToBT2020))
        }

        if pipeline.isAutoWBEnabled, let gains = frameData.whiteBalanceGains {
            let g = max(gains.greenGain, 0.001)
            pipeline.wbParams = WhiteBalanceParams(
                gains: SIMD3<Float>(
                    max(gains.redGain / g, 0.01),
                    1.0,
                    max(gains.blueGain / g, 0.01)
                ),
                colorMatrix: cMatrix
            )
        } else {
            // When WB is locked (e.g. during recording), ensure the active colorMatrix stays in sync with the selected curve!
            pipeline.wbParams.colorMatrix = cMatrix
        }

        let w = activeEncodeWidth
        let h = activeEncodeHeight

        let sourceSessionID = frameData.recordingSessionID
        let preserveClipping = clippingPreviewEnabled.withLock { $0 }
        let isRecordingFrame = processLock.withLock {
            isRecordingUnsafe && sourceSessionID != 0 && sourceSessionID == activeRecordingSessionID
        }

        if isRecordingFrame {
            // ── Recording ──
            pipeline.processingQuality = .recordQuality
            let submittedAt = CACurrentMediaTime()
            let flip180 = recordingFlip180.withLock { $0 }
            let sequence = nextDispatchSequenceID
            nextDispatchSequenceID &+= 1
            let group = submittedRecordingWork
            group.enter()
            pipeline.process(frameData.pixelBuffer, encodeWidth: w, encodeHeight: h, encodeAsBGRA: true,
                             slot: slot, flip180: flip180, preferBinnedRAW: frameData.isLowLatencyUltraWide,
                             preserveClipping: preserveClipping, compactMonitor: true) { [weak self] log, pixels in
                guard let self else { completion(); group.leave(); return }
                let milliseconds = (CACurrentMediaTime() - submittedAt) * 1000
                self.completeRecordedFrame(sequence, pixels: pixels, timestamp: frameData.timestamp,
                                           sessionID: sourceSessionID, milliseconds: milliseconds) {
                    completion()
                    group.leave()
                }
                if let log {
                    self.publishFramePreview(PreviewFeed.Frame(log: log, flipped180: flip180, timestamp: frameData.timestamp),
                                             frameData: frameData)
                }
            }
        } else {
            // ── Preview (non-recording): lightweight path ──
            pipeline.processingQuality = .previewFast
            // Only the non-recording viewfinder is capped. On small screens
            // ordinary framing does not need a full encode-sized LOG surface;
            // retain the previous high-detail path when evaluating exposure/focus.
            let precisionMonitoring = preserveClipping || peakingPreviewEnabled.withLock { $0 }
            // Skip only standalone preview compute when hot. Preserve the
            // calibration/metadata updates above and all tagged recording frames.
            let thermal = monitoringThermalState.withLock { $0 }
            let interval = Self.monitoringIntervals(recording: false, thermal: thermal, precision: precisionMonitoring).preview
            let now = CACurrentMediaTime()
            guard now - lastPreviewProcessingTime >= interval else {
                completion()
                return
            }
            lastPreviewProcessingTime = now
            let (prevW, prevH) = Self.previewDimensions(width: w, height: h, precisionMonitoring: precisionMonitoring)
            // The crop shader now preserves peaks from the original unbinned
            // RAW footprint, so zebras no longer require a full-size demosaic.
            // The pipeline checks that binning can cover the selected output.
            pipeline.processPreviewOnly(frameData.pixelBuffer, encodeWidth: prevW, encodeHeight: prevH,
                                        slot: slot, preferBinnedPreview: true,
                                        preserveClipping: preserveClipping) { [weak self] log in
                defer { completion() }
                guard let self, let log else { return }
                self.publishFramePreview(PreviewFeed.Frame(log: log, flipped180: false, timestamp: frameData.timestamp),
                                         frameData: frameData)
            }
        }
    }

    nonisolated static func previewDimensions(width: Int, height: Int, precisionMonitoring: Bool) -> (Int, Int) {
        // Keep ordinary framing lightweight; retain precision monitoring detail.
        let limit = precisionMonitoring ? 1920 : 960
        guard width > 0, height > 0 else { return (width, height) }
        let longest = max(width, height)
        guard longest > limit else { return (width, height) }
        let scale = Double(limit) / Double(longest)
        return (max(2, Int(Double(width) * scale) & ~1),
                max(2, Int(Double(height) * scale) & ~1))
    }

    nonisolated private func completeRecordedFrame(
        _ sequence: UInt64, pixels: CVPixelBuffer?, timestamp: CMTime,
        sessionID: UInt64, milliseconds: Double, releaseSlot: @escaping () -> Void
    ) {
        let output = RecordedOutput(pixels: pixels, timestamp: timestamp, releaseSlot: releaseSlot)
        let released: [() -> Void] = processLock.withLock {
            guard sessionID == activeRecordingSessionID else { return [releaseSlot] }
            gpuFrameCount += 1
            gpuMilliseconds += milliseconds
            gpuMaxMilliseconds = max(gpuMaxMilliseconds, milliseconds)
            if output.pixels == nil { gpuFrameFailures += 1 }

            reorderBuffer[sequence] = output
            var slots: [() -> Void] = []
            while let next = reorderBuffer.removeValue(forKey: nextOutputSequenceID) {
                if let pixels = next.pixels {
                    enqueueVideoFrame(pixels, timestamp: next.timestamp, sessionID: sessionID)
                }
                nextOutputSequenceID &+= 1
                slots.append(next.releaseSlot)
            }
            return slots
        }
        for release in released { release() }
    }

    /// Called with processLock held to preserve the order of writer submissions.
    nonisolated private func enqueueVideoFrame(_ buffer: CVPixelBuffer, timestamp: CMTime, sessionID: UInt64) {
        guard pendingVideoWrites < 8 else {
            writerQueueDrops += 1
            return
        }
        pendingVideoWrites += 1
        let pixels = SendableBox(value: buffer)
        recordingQueue.async { [weak self] in
            guard let self else { return }
            defer { self.processLock.withLock { self.pendingVideoWrites -= 1 } }
            guard self.processLock.withLock({ self.activeRecordingSessionID == sessionID }) else { return }
            if self.videoWriter.appendFrame(pixelBuffer: pixels.value, captureTime: timestamp) {
                self.frameIndex += 1
            }
        }
    }

    nonisolated private func publishFramePreview(_ frame: PreviewFeed.Frame, frameData: RawFrameData) {
        guard isAppActive, processingLens.withLock({ $0 == frameData.lensID }) else { return }

        let now = CACurrentMediaTime()
        let recording = processLock.withLock { isRecordingUnsafe }
        let thermal = monitoringThermalState.withLock { $0 }
        let precision = clippingPreviewEnabled.withLock { $0 } || peakingPreviewEnabled.withLock { $0 }
        let intervals = Self.monitoringIntervals(recording: recording, thermal: thermal, precision: precision)
        // Drop display submissions only. Recorded frames have already been
        // queued to the writer, and the RAW/LOG recipe is independent of this policy.
        let shouldPublish = previewTelemetry.withLock { state in
            // Standalone preview compute is already paced before GPU submission.
            guard !recording || now - state.lastPreview >= intervals.preview else { return false }
            state.lastPreview = now
            return true
        }
        guard shouldPublish, previewFeed.submit(frame) else { return }
        let (updateScope, updateHUD) = previewTelemetry.withLock { state in
            let scope = showScopesUnsafe && now - state.lastScope >= intervals.scope
            let hud = now - state.lastHUD >= intervals.hud
            if scope { state.lastScope = now }
            if hud { state.lastHUD = now }
            return (scope, hud)
        }
        if updateScope {
            metalPipeline?.makeScopeData(from: frame.log) { [weak self] scope in
                guard let scope else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.isAppActive, self.showScopes, !self.isHUDHidden else { return }
                    self.scopeMonitor.update(scope)
                }
            }
        }
        // Recording locks WB. A hidden recording HUD has no telemetry consumer.
        // Standby still needs automatic WB updates even with the HUD hidden.
        guard updateHUD, !(recording && hudHiddenState.withLock({ $0 })) else { return }
        let drops = frameBuffer.droppedCount
        let width = CVPixelBufferGetWidth(frameData.pixelBuffer)
        let height = CVPixelBufferGetHeight(frameData.pixelBuffer)
        let lensID = frameData.lensID
        let ultra = frameData.isLowLatencyUltraWide
        let kelvin = frameData.kelvin
        let tint = frameData.tint
        let gains = SendableBox(value: frameData.whiteBalanceGains)
        Task { @MainActor [weak self] in
            guard let self, self.isAppActive else { return }
            if !recording {
                self.updateResolutionOptions(lensID: lensID, width: width, height: height, ultra: ultra)
            }
            if self.captureController.currentLensUniqueID == lensID {
                self.syncLiveAutoValues(kelvin: kelvin, tint: tint, gains: gains.value)
            }
            guard !self.isHUDHidden else { return }
            if self.droppedFrames != drops { self.droppedFrames = drops }
        }
    }

    nonisolated static func monitoringIntervals(recording: Bool, thermal: ProcessInfo.ThermalState,
                                                 precision: Bool) -> (preview: Double, scope: Double, hud: Double) {
        switch thermal {
        case .nominal: return (0, recording ? 0.25 : 0.15, 0.10)
        case .fair: return (0, 0.33, 0.20)
        case .serious: return (precision ? 0 : 1.0 / 15, 0.50, 0.50)
        case .critical: return (precision ? 0 : 0.125, .infinity, 0.50)
        @unknown default: return (0, recording ? 0.25 : 0.15, 0.10)
        }
    }

    /// Convert fixed lens coefficients to the shader's equal-RGB gains.
    nonisolated private static func simd4ToLSCParams(_ coeffs: SIMD4<Float>) -> LSCParams {
        let r2 = coeffs[0]
        let r4 = coeffs[1]
        let cornerBase = 1 + r2
        let cornerGain = 1 + (cornerBase * cornerBase - 1 + r4) / (1 + coeffs.z)
        // Halfway between the previous Balanced and Edge Lift presets in stops.
        let outputScale = max(exp2(-0.325), 1 / sqrt(sqrt(max(cornerGain, 1))))
        return LSCParams(
            radialR: r2,
            radialG: r2,
            radialB: r2,
            radial4R: r4,
            radial4G: r4,
            radial4B: r4,
            azimuthR: 0, azimuthG: 0, azimuthB: 0,
            radialRolloff: coeffs.z,
            outputScale: outputScale
        )
    }

    private func syncLiveAutoValues(kelvin: Float?, tint: Float?, gains: AVCaptureDevice.WhiteBalanceGains?) {
        guard isAutoWhiteBalanceEnabled || isAutoWhiteBalanceAdjusting else { return }
        guard let device = captureController.activeDevice else { return }

        if isAutoWhiteBalanceEnabled {
            // Fast path: use pre-smoothed Kelvin and Tint calculated on the capture queue
            // without performing expensive nonlinear polynomial root-finding on the main thread!
            if let temp = kelvin, let tintVal = tint {
                let clampedTemp = max(2000, min(10000, temp))
                if abs(wbKelvin - clampedTemp) >= 25 {
                    wbKelvin = clampedTemp
                    wbStopIndex = ExposureStops.nearestIndex(in: wbStops, to: clampedTemp)
                }
                let clampedTint = max(-50.0, min(50.0, tintVal))
                if abs(wbTint - clampedTint) >= 1.0 {
                    wbTint = clampedTint
                }
            } else if let gains {
                let clamped = clampWhiteBalanceGains(gains, for: device)
                let temperatureAndTint = device.temperatureAndTintValues(for: clamped)
                let temp = max(2000, min(10000, temperatureAndTint.temperature))
                if abs(wbKelvin - temp) >= 25 {
                    wbKelvin = temp
                    wbStopIndex = ExposureStops.nearestIndex(in: wbStops, to: temp)
                }
                let clampedTint = max(-50.0, min(50.0, temperatureAndTint.tint))
                if abs(wbTint - clampedTint) >= 1.0 {
                    wbTint = clampedTint
                }
            }
            let g = gains ?? device.deviceWhiteBalanceGains
            let ratios = SIMD2(g.redGain / g.greenGain, g.blueGain / g.greenGain)
            let isAdj = !wbStability.settled(ratios, lensID: device.uniqueID,
                                            adjusting: device.isAdjustingWhiteBalance, now: CACurrentMediaTime())
            if isAutoWhiteBalanceAdjusting != isAdj {
                isAutoWhiteBalanceAdjusting = isAdj
            }
        } else if isAutoWhiteBalanceAdjusting {
            isAutoWhiteBalanceAdjusting = false
        }
    }
}

