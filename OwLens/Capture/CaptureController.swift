import AVFoundation
import AudioToolbox
import CoreVideo
import QuartzCore
import simd
import os
import Metal
import IOSurface

enum FocusCurve: String, CaseIterable, Sendable {
    case linear = "Linear"
    case easeIn = "Ease In"
    case easeOut = "Ease Out"
    case cinematic = "Cinematic"

    func fraction(_ time: Double) -> Double {
        let t = min(1, max(0, time))
        switch self {
        case .linear: return t
        case .easeIn: return t * t
        case .easeOut: return t * (2 - t)
        case .cinematic: return t * t * (3 - 2 * t)
        }
    }
}

struct FocusPull: Sendable {
    let from: Float
    let to: Float
    let start: Double
    let duration: Double
    let curve: FocusCurve

    func position(at time: Double) -> Float {
        if time >= start + duration { return to }
        return from + (to - from) * Float(curve.fraction((time - start) / duration))
    }
}

enum FocusGeometry {
    static func sensorPoint(_ point: CGPoint, sourceAspect: CGFloat, outputAspect: CGFloat,
                            zoom: CGFloat, flipped: Bool) -> CGPoint {
        let scale: CGFloat = (flipped ? -1 : 1) / max(1, zoom)
        return CGPoint(x: 0.5 + (point.x - 0.5) * scale * min(1, outputAspect / sourceAspect),
                       y: 0.5 + (point.y - 0.5) * scale * min(1, sourceAspect / outputAspect))
    }
}

/// Exposure metering modes supported by the camera pipeline.
enum MeteringMode: String, CaseIterable, Identifiable, Sendable {
    case matrix = "MATRIX"
    case centerWeighted = "CENTER"
    case spot = "SPOT"
    var id: String { rawValue }
}

/// Metadata extracted from each RAW photo capture.
/// `pixelBuffer` is always an **owned copy** so the capture pipeline can start the next still immediately.
struct RawFrameData {
    let pixelBuffer: CVPixelBuffer
    let whiteBalanceGains: AVCaptureDevice.WhiteBalanceGains?
    let cfaPattern: Int32
    let blackLevel: Float
    let whiteLevel: Float
    let pixelFormat: OSType
    let lscCoefficients: SIMD4<Float>
    let gainMap: DNGGainMap?
    let iso: Float
    let baselineExposureStops: Float
    let exposureDurationSeconds: Double
    let colorMatrix: simd_float3x3?
    let sgamutMatrix: simd_float3x3?
    let appleWideGamutMatrix: simd_float3x3?
    let timestamp: CMTime
    let recordingSessionID: UInt64
    let lensID: String
    let kelvin: Float?
    let tint: Float?
    let isLowLatencyUltraWide: Bool
}

final class CaptureController: NSObject, ObservableObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    var isShutterSoundSuppressionSupported: Bool {
        if #available(iOS 18.0, *) {
            return photoOutput.isShutterSoundSuppressionSupported
        }
        return false
    }
    private let audioOutput = AVCaptureAudioDataOutput()
    // Owned by captureQueue, never changed mid-recording.
    private var preferredStereoOrientation: AVAudioSession.StereoOrientation = .landscapeRight
    private var preferredWindNoiseRemoval: Bool?
    private var preferredAudioZoom = false
    // Capture callback records the real format; the session's negotiated
    // sample rate/channel count can differ from AudioDataOutput.
    private var latestAudioFormat: CMFormatDescription?
    private var latestAudioFormatHostTime: CFTimeInterval = 0
    // The active device is also read by the UI and photo delegate. Protect the
    // reference independently of captureQueue to avoid racing graph replacement.
    private let deviceLock = NSLock()
    private var storedDevice: AVCaptureDevice?
    private var device: AVCaptureDevice? {
        get {
            deviceLock.lock()
            defer { deviceLock.unlock() }
            return storedDevice
        }
        set {
            deviceLock.lock()
            storedDevice = newValue
            deviceLock.unlock()
        }
    }
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var captureTimer: DispatchSourceTimer?
    private var captureTickID: UInt64 = 0
    private var timerGeneration: UInt64 = 0
    // captureQueue owns the next deadline. The pending tick is protected by
    // captureLock so a delegate can wake a waiting ultra-wide request once.
    private var nextUltraWideCaptureAt: DispatchTime = .now()
    private var ultraWidePhaseDeadline: DispatchTime = .now()
    private var pendingSlotWakeTick: UInt64?
    // Wait for an actual sensor release instead of polling a full queue.
    private var pendingWideWake: (tick: UInt64, session: UInt64)?
    // Wide/telephoto retries must finish before the next nominal tick.
    // All deadlines and retry scheduling belong exclusively to captureQueue.
    private var wideTickStartedAt: UInt64 = 0
    private var lastWideSubmissionAt: UInt64 = 0
    private var latestWideExposure: Double? // captureLock, sensor timestamp in host seconds
    private let captureQueue = DispatchQueue(label: "raw.capture.queue", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "raw.audio.queue", qos: .userInitiated)

    private let captureLock = OSAllocatedUnfairLock()
    // A lens/stop transition must not clear calibration or buffer pools while
    // an old photo callback is still using them. Never hold this lock while
    // calling AVFoundation session configuration or stopRunning.
    private let photoProcessingLock = NSLock()
    private struct ShotState {
        let camera: AVCaptureDevice
        var iso: Float
        var exposureDuration: Double
        var gains: AVCaptureDevice.WhiteBalanceGains
        let submittedHostTime: CFTimeInterval
        let readinessAtSubmission: Int?
        let leadInSession: UInt64?
    }
    private var shotStates: [Int64: ShotState] = [:]
    private var isConfigured = false
    private var lastConfiguredLensID: String?
    private var wantsRunningSession = false
    // Owned exclusively by captureQueue. Reapply these values whenever a
    // session or lens is reconfigured, never substitute continuous AE.
    private var requestedISO: Float = 100
    private var requestedShutterAngle: Float = 180
    private var exposureFailureReported = false
    private var lastExposureRestoreAttempt: CFTimeInterval = 0
    /// Sensor-stage in-flight counter: tracks active physical exposure and sensor readout.
    /// Released immediately when `didCapturePhotoFor` fires.
    private var maxSensorInFlight = 2
    private var sensorActiveIDs: Set<Int64> = []

    /// ISP-stage in-flight counter: tracks total active DNG processing jobs in mediaserverd.
    /// Released when `didFinishProcessingPhoto` (or `didFinishCaptureFor` fallback) fires.
    private var maxISPInFlight = 5
    private var activeCaptureIDs: Set<Int64> = []
    private var recordingCaptureRequests = 0
    private var recordingSensorBusyTicks = 0
    private var recordingSensorLimit = 0
    private var recordingPeakSensorRequests = 0
    private var recordingReadinessAttempts: [Int: Int] = [:]
    private var recordingReadinessSubmissions: [Int: Int] = [:]
    private var recordingReadinessDeferredTicks = 0
    private var recordingWideRetryAttempts = 0
    private var recordingWideRetryExpiredTicks = 0
    private var recordingCaptureErrorCodes: [String: Int] = [:]
    private var recordingFailedSubmissionReadiness: [Int: Int] = [:]
    private var recordingSensorReleaseCount = 0
    #if DEBUG
    private var timings = StageTimings()
    private var unlockedRequests = 0
    #endif
    private var recordingSensorReleaseMs = 0.0
    private var recordingSensorReleaseMaxMs = 0.0
    private var recordingFinishErrors = 0
    private var recordingISPBusyTicks = 0
    private var recordingRecoveredTicks = 0
    private var recordingRawFrames = 0
    private var recordingPhotoCallbacks = 0
    private var recordingLeadInFailures = Set<Int64>()
    private var recordingPhotoErrors = 0
    private var recordingCopyFailures = 0
    private var firstRequestHostTime: Double?
    private var lastRequestHostTime: Double?
    private var firstPhotoTimestamp = CMTime.invalid
    private var lastPhotoTimestamp = CMTime.invalid
    private var recordingLensName = ""
    private var recordingRawWidth = 0
    private var recordingRawHeight = 0
    private var recordingLastExposureSeconds = 0.0
    private var recordingVideoMinDuration = 0.0
    private var recordingVideoMaxDuration = 0.0
    private var recordingCopyMethods: [String: Int] = [:]
    private var recordingCopyMilliseconds = 0.0
    private var recordingMaxCopyMilliseconds = 0.0
    private var recordingMetadataMilliseconds = 0.0
    private var recordingExposureGaps = 0
    private var firstRecordingExposure = CMTime.invalid
    private var lastRecordingExposure = CMTime.invalid
    private var recordingSessionCounter: UInt64 = 0
    private var currentRecordingSessionID: UInt64 = 0
    private var captureSessionIDs: [Int64: UInt64] = [:]

    var activeRecordingSessionID: UInt64 {
        captureLock.withLock { currentRecordingSessionID }
    }

    var previewRequestInterval: (@Sendable () -> Double)?
    var onRawFrameData: ((RawFrameData) -> Void)?
    var onAudioSample: ((CMSampleBuffer) -> Void)?
    var onManualExposureFailure: (@Sendable (String) -> Void)?

    private var rawPixelFormat: OSType = 0
    private var formatCFAPattern: Int32 = 0
    private let targetFPS = CaptureFrameRate.fps24.rawValue
    private let minFrameInterval = 1.0 / CaptureFrameRate.fps24.rawValue
    private var selectedAudioPortUID: String?
    private var audioInputAttached = false
    // Protected by captureLock; do not forward samples from a stopped graph or
    // while its microphone input is being replaced.
    private var audioDeliveryEnabled = false
    private var isReconfiguringAudio = false
    /// Whether the capture timer runs in recording mode (tighter settings).
    private var isRecordingMode = false
    private var isReconfiguringSession = false

    private var bayerBufferPool: CVPixelBufferPool?
    private var bayerPoolW: Int = 0
    private var bayerPoolH: Int = 0
    private var bayerPoolFormat: OSType = 0
    // Only accessed from copyBayerPixelBuffer under photoProcessingLock.
    private var bayerBlitDescriptors: (width: Int, height: Int, source: MTLTextureDescriptor, destination: MTLTextureDescriptor)?
    private let metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private lazy var blitCommandQueue: MTLCommandQueue? = metalDevice?.makeCommandQueue()
    /// Shared Metal command queue from MetalPipeline. When set, copyBayerPixelBuffer enqueues
    /// Fallback queue for RAW copies when a dedicated blit queue is unavailable.
    var sharedCommandQueue: MTLCommandQueue?
    private var cachedMaxPhotoDimensions: CMVideoDimensions?
    private var cachedShutterSoundSuppression: Bool = false

    private var cachedBlackLevel: Float?
    private var cachedWhiteLevel: Float?
    private var cachedISO: Float?
    private var cachedCFAPattern: Int32?
    private var cachedKelvin: Float?
    private var cachedTint: Float?
    private var cachedFM1: [Float]?
    private var cachedFM2: [Float]?
    private var cachedColorMatrices: (bt2020: simd_float3x3?, sgamut: simd_float3x3?, appleWideGamut: simd_float3x3?)?
    private var lastComputedMatrixKelvin: Float?
    private let hardwareModel = DeviceCapabilities.hardwareMachineIdentifier()
    private func usesLowLatencyPath(for camera: AVCaptureDevice?) -> Bool {
        hardwareModel == "iPhone13,3" && camera?.deviceType == .builtInUltraWideCamera
    }
    /// Wide and telephoto on iPhone 12 Pro share the readiness-aware
    /// recording policy. Ultra-wide retains its separate slot-driven path.
    static func supportsReadinessPacing(hardware: String, lens: AVCaptureDevice.DeviceType) -> Bool {
        hardware == "iPhone13,3" &&
            (lens == .builtInWideAngleCamera || lens == .builtInTelephotoCamera)
    }

    /// A third overlapping RAW request can fail while the previous pair is still in flight.
    /// Keep preview, other devices, ISP capacity, and RAW settings unchanged.
    static func sensorRequestLimit(hardware: String, lens: AVCaptureDevice.DeviceType,
                                   recording: Bool, baseline: Int) -> Int {
        guard hardware == "iPhone13,3" else { return baseline }
        if lens == .builtInUltraWideCamera { return 3 }
        if recording && supportsReadinessPacing(hardware: hardware, lens: lens) { return min(2, baseline) }
        return baseline
    }

    private var cachedLSC: SIMD4<Float> = .zero
    private let gainMapLock = OSAllocatedUnfairLock()
    private var cachedGainMapsByLens: [String: DNGGainMap] = [:]
    private var attemptedGainMapLenses: Set<String> = []
    // Accessed only by the serialized photo processing callback. Avoid
    // allocating the same lens/resolution identifier on every RAW frame.
    private var lastGainMapIdentity: (lensID: String, width: Int, height: Int, cacheID: String)?
    private var lastWBGains: AVCaptureDevice.WhiteBalanceGains?
    private var targetKelvin: Float?
    private var targetTint: Float?

    private static let gainMapDefaultsPrefix = "OwLens.FactoryGainMap.v1."

    private func loadSavedGainMapIfNeeded(for lensID: String) {
        guard !lensID.isEmpty else { return }
        let shouldLoad = gainMapLock.withLock { cachedGainMapsByLens[lensID] == nil }
        guard shouldLoad else { return }
        let key = Self.gainMapDefaultsPrefix + hardwareModel + "." + lensID
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(DNGGainMap.self, from: data) else {
            return
        }
        gainMapLock.withLock {
            if cachedGainMapsByLens[lensID] == nil {
                cachedGainMapsByLens[lensID] = saved
            }
        }
        print("[CaptureController] Loaded cached DNG shading correction for \(lensID): \(saved.summary)")
    }

    private func extractGainMapIfNeeded(
        from photo: AVCapturePhoto,
        dngMetadata: [String: Any]?,
        lensID: String,
        cfaPattern: Int32,
        rawWidth: Int,
        rawHeight: Int
    ) -> DNGGainMap? {
        guard !lensID.isEmpty else { return nil }
        let cacheID: String
        if let identity = lastGainMapIdentity, identity.lensID == lensID,
           identity.width == rawWidth, identity.height == rawHeight {
            cacheID = identity.cacheID
        } else {
            cacheID = "\(lensID)_\(rawWidth)x\(rawHeight)"
            lastGainMapIdentity = (lensID, rawWidth, rawHeight, cacheID)
        }
        let recordingActive = captureLock.withLock { isRecordingMode }
        let (existing, shouldExtract) = gainMapLock.withLock { () -> (DNGGainMap?, Bool) in
            let cached = cachedGainMapsByLens[lensID].flatMap { $0.cacheID == cacheID ? $0 : nil }
            guard !recordingActive, cached == nil else { return (cached, false) }
            return (nil, attemptedGainMapLenses.insert(cacheID).inserted)
        }
        guard shouldExtract else { return existing }

        let extracted: DNGGainMap? = autoreleasepool {
            if let opcodeData = dngMetadata?["OpcodeList2"] as? Data,
               let parsed = DNGGainMapParser.parseOpcodeList(
                   opcodeData,
                   cfaPattern: cfaPattern,
                   rawWidth: rawWidth,
                   rawHeight: rawHeight,
                   cacheID: cacheID
               ) {
                return parsed
            }
            if let dngBytes = photo.fileDataRepresentation(),
               let parsed = DNGGainMapParser.extract(
                   fromDNGData: dngBytes,
                   cfaPattern: cfaPattern,
                   rawWidth: rawWidth,
                   rawHeight: rawHeight,
                   cacheID: cacheID
               ) {
                return parsed
            }
            return nil
        }

        if let extracted {
            gainMapLock.withLock {
                cachedGainMapsByLens[lensID] = extracted
            }
            let key = Self.gainMapDefaultsPrefix + hardwareModel + "." + lensID
            if let encoded = try? JSONEncoder().encode(extracted) {
                UserDefaults.standard.set(encoded, forKey: key)
            }
            print("[CaptureController] Extracted DNG shading correction for \(device?.localizedName ?? lensID): \(extracted.summary)")
            return extracted
        } else {
            print("[CaptureController] No usable DNG shading correction for \(lensID) — using LSC fallback")
            return existing
        }
    }

    private func updateCachedLSC(for camera: AVCaptureDevice) {
        loadSavedGainMapIfNeeded(for: camera.uniqueID)
        // Fallback for a lens whose DNG has no factory GainMap. For a rectilinear
        // lens, cos^-4(theta) = (1 + tan^2(theta))^2. The shader's radial
        // coefficient is tan^2(theta) at the sensor corner. In particular,
        // capping this at a 3x corner gain leaves ultra-wide RAW severely
        // under-corrected: its optical cos^4 falloff can be much larger.
        cachedLSC = .zero
        guard camera.position == .back else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
        let width = Float(dimensions.width)
        let height = Float(dimensions.height)
        let horizontalFOV = Float(camera.activeFormat.videoFieldOfView)
        guard width > 0, height > 0, horizontalFOV.isFinite,
              horizontalFOV > 0, horizontalFOV < 180 else { return }
        let halfWidthTangent = tan(horizontalFOV * .pi / 360)
        let cornerTangentSquared = halfWidthTangent * halfWidthTangent * (1 + height * height / (width * width))
        // Keep the estimate finite for fisheye-like formats where a
        // rectilinear field-of-view model stops being physically meaningful.
        let coefficient = min(cornerTangentSquared, 3.0)
        // SIMD4 stores radial r², radial r⁴, rolloff, then a spare value.
        // Setting rolloff to the radial coefficient would suppress the very
        // corner lift this fallback is meant to provide.
        cachedLSC = SIMD4(coefficient, 0, 0, 0)
        print("[CaptureController] Field-of-view LSC fallback: \(horizontalFOV)° coefficient=\(coefficient)")
    }

    // MARK: - Session Configuration

    func configureSession() throws {
        try captureQueue.sync {
            guard !isConfigured else { return }
            try configureSessionOnQueue()
            isConfigured = true
        }
    }

    /// Rebuild an unusable capture graph while keeping the session instance
    /// (and thus existing notification subscriptions) intact. Stop recording
    /// and close its capture tail before asking for a resumed session.
    func recoverSession(resume: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        captureQueue.async { [self] in
            guard !captureLock.withLock({ isRecordingMode }) else {
                let error = NSError(domain: "OwLens", code: 9, userInfo: [NSLocalizedDescriptionKey: "Stop recording before recovering the camera"])
                DispatchQueue.main.async { completion(error) }
                return
            }
            resetGraphOnQueue()
            do {
                try configureSessionOnQueue()
                isConfigured = true
                if resume {
                    wantsRunningSession = true
                    session.startRunning()
                    guard session.isRunning else {
                        throw NSError(domain: "OwLens", code: 10, userInfo: [NSLocalizedDescriptionKey: "Camera session could not restart"])
                    }
                    if audioInput != nil {
                        let audioSession = AVAudioSession.sharedInstance()
                        if let port = audioSession.currentRoute.inputs.first {
                            configureStereoRoute(port, session: audioSession)
                            requestNativeAudioChannels(session: audioSession)
                            applyStereoAudioOptionsOnQueue()
                        }
                    }
                    setAudioDeliveryEnabledOnQueue(true)
                    startFrameTimer()
                }
                DispatchQueue.main.async { completion(nil) }
            } catch {
                if isConfigured { resetGraphOnQueue() }
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    /// Only on captureQueue, outside a configuration transaction. Never hold
    /// photoProcessingLock across AVFoundation stop/configuration calls.
    private func resetGraphOnQueue() {
        isConfigured = false
        wantsRunningSession = false
        setAudioDeliveryEnabledOnQueue(false)
        captureTimer?.cancel()
        captureTimer = nil
        timerGeneration &+= 1
        captureTickID &+= 1
        invalidatePendingCaptures()
        if session.isRunning { session.stopRunning() }
        audioOutput.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
        videoInput = nil
        audioInput = nil
        device = nil
        selectedAudioPortUID = nil
        captureLock.withLock {
            audioInputAttached = false
            latestAudioFormat = nil
            latestAudioFormatHostTime = 0
        }
        rawPixelFormat = 0
        formatCFAPattern = 0
        cachedLSC = .zero
        cachedShutterSoundSuppression = false
        resetLensCalibration()
    }

    private func configureSessionOnQueue() throws {
        // Activate .playAndRecord audio session early — this suppresses the
        // system shutter sound that otherwise fires 24×/sec during RAW burst.
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
            )
            try audioSession.setPreferredSampleRate(48_000)
            try audioSession.setPreferredIOBufferDuration(0.02)
            if #available(iOS 27.0, *) {
                audioSession.activate(options: []) { _, error in
                    if let error {
                        print("[CaptureController] Audio session async activate failed (non-fatal): \(error)")
                    }
                }
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try audioSession.setActive(true)
                    } catch {
                        print("[CaptureController] Audio session configure failed (non-fatal): \(error)")
                    }
                }
            }
            AudioServicesDisposeSystemSoundID(1108)
        } catch {
            print("[CaptureController] Audio session configure failed (non-fatal): \(error)")
        }

        // Disable automatic audio session reconfiguration so AVCaptureSession does NOT
        // override our manual microphone routing (built-in vs. external) back to system default.
        session.automaticallyConfiguresApplicationAudioSession = false

        // Build graph under begin/commit, then resolve Bayer *after* commit.
        // availableRawPhotoPixelFormatTypes is often empty *inside* beginConfiguration.
        let lenses = Self.discoverBackLenses()
        // Prefer Wide (most reliable Bayer), then Tele, then Ultra Wide — single-lens only.
        let ordered = lenses.sorted { a, b in
            if let preferred = lastConfiguredLensID, (a.uniqueID == preferred) != (b.uniqueID == preferred) {
                return a.uniqueID == preferred
            }
            return Self.singleLensSortKey(a.deviceType) < Self.singleLensSortKey(b.deviceType)
        }

        guard let firstLens = ordered.first,
              let camera = Self.requireSingleLensDevice(uniqueID: firstLens.uniqueID) else {
            throw NSError(domain: "OwLens", code: 1, userInfo: [NSLocalizedDescriptionKey: "No single-lens back camera found"])
        }
        let input = try AVCaptureDeviceInput(device: camera)
        self.device = camera
        self.updateCachedLSC(for: camera)
        Self.logSelectedCamera(camera, context: "configureSession")

        var completed = false
        defer {
            if !completed {
                resetGraphOnQueue()
            }
        }
        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            session.sessionPreset = .photo
            guard session.canAddInput(input) else {
                throw NSError(domain: "OwLens", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot add camera input"])
            }
            session.addInput(input)
            self.videoInput = input

            guard session.canAddOutput(photoOutput) else {
                throw NSError(domain: "OwLens", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot add photo output"])
            }
            session.addOutput(photoOutput)

            photoOutput.maxPhotoQualityPrioritization = .speed
            maxSensorInFlight = 2
            maxISPInFlight = 5

            // Mic permission or attachment failure must not block video.
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let defaultMic = AVCaptureDevice.default(for: .audio) {
                do { try attachAudioDevice(defaultMic) }
                catch { print("[CaptureController] Mic unavailable: \(error)") }
            }
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            } else if let input = audioInput {
                session.removeInput(input)
                audioInput = nil
                captureLock.withLock { audioInputAttached = false }
            }
        }
        // Use the active camera's maximum native RAW dimension. On this device that
        // is 12 MP, so capture remains full quality without artificial downscaling.
        if #available(iOS 16.0, *) {
            updateCachedMaxPhotoDimensions()
            if let maxDims = cachedMaxPhotoDimensions {
                photoOutput.maxPhotoDimensions = maxDims
            }
        }
        if #available(iOS 18.0, *) {
            cachedShutterSoundSuppression = photoOutput.isShutterSoundSuppressionSupported
            print("[CaptureController] iOS 18+ isShutterSoundSuppressionSupported: \(cachedShutterSoundSuppression)")
        }
        // ── configuration committed: RAW format list is now meaningful ──

        // Pure .photo preset — do NOT force activeFormat (that was zeroing Bayer).
        try applyDefaultCameraModes(on: camera)
        lockSensorToTargetFPS(on: camera, fps: targetFPS)

        try resolveBayerRAWOrThrow(allowFallbackToOtherLenses: true)
        // RAW discovery may have switched the physical input.
        refreshPhotoDimensions()

        // Burst helpers only after Bayer is confirmed
        enableBurstHelpersIfSafe()
        prepareRAWPhotoResources()

        let audioSession = AVAudioSession.sharedInstance()
        if audioInput != nil, let current = audioSession.currentRoute.inputs.first {
            selectedAudioPortUID = current.uid
            print("[CaptureController] Initial active audio input: \(current.portName) (\(current.portType.rawValue)) uid=\(current.uid)")
        } else if audioInput != nil, let builtIn = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            selectedAudioPortUID = builtIn.uid
            try? audioSession.setPreferredInput(builtIn)
        }

        if audioInput != nil, let port = audioSession.currentRoute.inputs.first {
            configureStereoRoute(port, session: audioSession)
            requestNativeAudioChannels(session: audioSession)
            applyStereoAudioOptionsOnQueue()
        }

        completed = true
        lastConfiguredLensID = device?.uniqueID
        print("[CaptureController] Ready. singleLensTypes=\(lenses.map { Self.deviceTypeLabel($0.deviceType) }.joined(separator: ", ")) Bayer=\(fourCC(rawPixelFormat)) sensorInFlight=\(maxSensorInFlight) ispInFlight=\(maxISPInFlight)")
    }

    /// Lock sensor cadence without changing activeFormat (keeps photo/RAW path).
    private func lockSensorToTargetFPS(on camera: AVCaptureDevice, fps: Double) {
        let rate = min(max(fps, 1), 30)
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            let ranges = camera.activeFormat.videoSupportedFrameRateRanges
            guard ranges.contains(where: { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }) else {
                print("[CaptureController] Sensor FPS \(rate) not in range; leaving default")
                return
            }
            let frameDuration = CMTime(value: 1, timescale: CMTimeScale(rate))
            // Keep sensor timing fixed. Leaving max duration open lets the sensor
            // silently extend its cadence below 24 fps under the photo preset.
            camera.activeVideoMaxFrameDuration = .invalid
            camera.activeVideoMinFrameDuration = frameDuration
            camera.activeVideoMaxFrameDuration = frameDuration
            let dims = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
            print("[CaptureController] Sensor \(dims.width)x\(dims.height) cadence locked @ \(rate)fps (preset .photo)")
        } catch {
            print("[CaptureController] lockSensorToTargetFPS: \(error)")
        }
    }

    private func enableBurstHelpersIfSafe() {
        let before = bayerFormatsAvailable()
        guard !before.isEmpty else { return }

        // Note: Zero Shutter Lag (ZSL) is NOT compatible with manual exposure (.custom mode)
        // or continuous Bayer RAW, and causes AVFoundation to reject or drop photo captures.
        if photoOutput.isZeroShutterLagSupported {
            photoOutput.isZeroShutterLagEnabled = false
        }
        if photoOutput.isResponsiveCaptureSupported {
            photoOutput.isResponsiveCaptureEnabled = true
            if bayerFormatsAvailable().isEmpty {
                photoOutput.isResponsiveCaptureEnabled = false
                print("[CaptureController] Responsive capture disabled — would remove Bayer RAW")
            }
        }
        if photoOutput.isResponsiveCaptureEnabled {
            maxISPInFlight = 6
        } else {
            maxISPInFlight = 5
        }

        if photoOutput.isFastCapturePrioritizationSupported {
            photoOutput.isFastCapturePrioritizationEnabled = true
            if bayerFormatsAvailable().isEmpty {
                photoOutput.isFastCapturePrioritizationEnabled = false
                print("[CaptureController] Fast capture prioritization disabled — Bayer safety")
            }
        }
    }

    private func updateCachedMaxPhotoDimensions() {
        cachedMaxPhotoDimensions = nil
        if #available(iOS 16.0, *) {
            if let dev = device {
                let supported = dev.activeFormat.supportedMaxPhotoDimensions
                // Cap to 12MP (4032x3024) for sustained continuous cinema burst capture.
                // 48MP Bayer RAW takes ~50ms sensor readout and ISP transfer (~97MB/frame),
                // physically limiting throughput to ~18 fps and causing frame drops/stutter.
                // 12MP binned sensor readout sustains true 24.000 fps without drops or RAM stalls.
                let eligible = supported.filter { $0.width <= 4032 && $0.height <= 3024 }
                if let maximum = (eligible.isEmpty ? supported : eligible).max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                    cachedMaxPhotoDimensions = maximum
                }
            } else {
                cachedMaxPhotoDimensions = photoOutput.maxPhotoDimensions
            }
        }
        if #available(iOS 18.0, *) {
            cachedShutterSoundSuppression = photoOutput.isShutterSoundSuppressionSupported
        }
    }

    private func refreshPhotoDimensions() {
        updateCachedMaxPhotoDimensions()
        if #available(iOS 16.0, *), let dimensions = cachedMaxPhotoDimensions {
            photoOutput.maxPhotoDimensions = dimensions
        }
    }

    private func resetLensCalibration() {
        cachedBlackLevel = nil
        cachedWhiteLevel = nil
        cachedISO = nil
        cachedCFAPattern = nil
        cachedKelvin = nil
        cachedTint = nil
        cachedFM1 = nil
        cachedFM2 = nil
        cachedColorMatrices = nil
        lastComputedMatrixKelvin = nil
        lastWBGains = nil
        targetKelvin = nil
        targetTint = nil
        cachedMaxPhotoDimensions = nil
        bayerBufferPool = nil
        bayerPoolW = 0
        bayerPoolH = 0
        bayerPoolFormat = 0
    }

    private func bayerFormatsAvailable() -> [OSType] {
        photoOutput.availableRawPhotoPixelFormatTypes.filter {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
    }

    /// Must run **after** `session.commitConfiguration()` with photo input+output attached.
    private func resolveBayerRAWOrThrow(allowFallbackToOtherLenses: Bool = false) throws {
        var allRaw = photoOutput.availableRawPhotoPixelFormatTypes
        print("[CaptureController] Available RAW formats: \(allRaw.map { fourCC($0) })")

        var bayer = bayerFormatsAvailable()
        print("[CaptureController] Bayer formats: \(bayer.map { fourCC($0) })")

        // When switching lenses on an active session, the camera hardware/pipeline
        // can require a few milliseconds to re-negotiate format capabilities.
        if bayer.isEmpty {
            for _ in 0..<8 {
                Thread.sleep(forTimeInterval: 0.025)
                allRaw = photoOutput.availableRawPhotoPixelFormatTypes
                bayer = bayerFormatsAvailable()
                if !bayer.isEmpty { break }
            }
        }

        if bayer.isEmpty {
            print("[CaptureController] Bayer empty — soft reset (.photo, no burst opts)")
            session.beginConfiguration()
            session.sessionPreset = .photo
            photoOutput.maxPhotoQualityPrioritization = .speed
            maxSensorInFlight = 2
            maxISPInFlight = 5
            session.commitConfiguration()

            for _ in 0..<8 {
                Thread.sleep(forTimeInterval: 0.025)
                allRaw = photoOutput.availableRawPhotoPixelFormatTypes
                bayer = bayerFormatsAvailable()
                if !bayer.isEmpty { break }
            }
            print("[CaptureController] Bayer after soft reset: \(bayer.map { fourCC($0) }) all=\(allRaw.map { fourCC($0) })")
        }

        // Try other back lenses ONLY if allowFallbackToOtherLenses is true (initial setup only)
        if bayer.isEmpty && allowFallbackToOtherLenses {
            for lens in Self.discoverBackLenses() {
                guard lens.uniqueID != device?.uniqueID,
                      let cam = AVCaptureDevice(uniqueID: lens.uniqueID) else { continue }
                print("[CaptureController] Trying lens for Bayer: \(lens.shortLabel)")
                if switchVideoDeviceSync(to: cam) {
                    bayer = bayerFormatsAvailable()
                    if !bayer.isEmpty {
                        print("[CaptureController] Bayer found on \(lens.shortLabel)")
                        break
                    }
                }
            }
        }

        // Last resort: if *any* RAW exists and Bayer filter fails, still reject ProRAW-only
        // but log everything for debugging
        if bayer.isEmpty && !allRaw.isEmpty {
            print("[CaptureController] WARNING: RAW present but none classified as Bayer — \(allRaw.map { fourCC($0) })")
        }

        guard let rawFormat = Self.preferredBayerFormat(from: bayer) else {
            throw NSError(
                domain: "OwLens",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "No Bayer RAW available for \(device?.localizedName ?? "selected lens")."]
            )
        }
        self.rawPixelFormat = rawFormat
        self.formatCFAPattern = Self.cfaPattern(forBayerFormat: rawFormat)
        print("[CaptureController] Selected Bayer RAW: \(fourCC(rawFormat)) CFA=\(formatCFAPattern)")
    }

    /// Synchronous lens swap for setup recovery on captureQueue.
    private func switchVideoDeviceSync(to camera: AVCaptureDevice) -> Bool {
        guard Self.isAllowedSingleLens(camera.deviceType), !camera.isVirtualDevice else {
            print("[CaptureController] switchVideoDeviceSync rejected multi-cam/virtual \(Self.deviceTypeLabel(camera.deviceType))")
            return false
        }
        Self.logSelectedCamera(camera, context: "switchVideoDeviceSync")
        do {
            let newInput = try AVCaptureDeviceInput(device: camera)
            session.beginConfiguration()
            if let old = videoInput {
                session.removeInput(old)
            }
            guard session.canAddInput(newInput) else {
                if let old = videoInput, session.canAddInput(old) {
                    session.addInput(old)
                } else {
                    videoInput = nil
                    device = nil
                    rawPixelFormat = 0
                }
                session.commitConfiguration()
                return false
            }
            session.addInput(newInput)
            videoInput = newInput
            device = camera
            updateCachedLSC(for: camera)
            resetLensCalibration()
            session.sessionPreset = .photo
            photoOutput.maxPhotoQualityPrioritization = .speed
            if #available(iOS 17.0, *) {
                if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = false }
                if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = false }
                if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = false }
            }
            maxSensorInFlight = 2
            maxISPInFlight = 5
            session.commitConfiguration()
            refreshPhotoDimensions()
            try? applyDefaultCameraModes(on: camera)
            lockSensorToTargetFPS(on: camera, fps: targetFPS)
            enableBurstHelpersIfSafe()
            return true
        } catch {
            return false
        }
    }

    /// Warm capture pipeline for repeated RAW stills (WWDC: setPreparedPhotoSettingsArray).
    private func prepareRAWPhotoResources() {
        if let cam = device {
            var targetW = 0
            var targetH = 0
            if #available(iOS 16.0, *) {
                if let best = cachedMaxPhotoDimensions {
                    targetW = Int(best.width)
                    targetH = Int(best.height)
                } else {
                    let eligible = cam.activeFormat.supportedMaxPhotoDimensions.filter { $0.width <= 4032 && $0.height <= 3024 }
                    if let best = (eligible.isEmpty ? cam.activeFormat.supportedMaxPhotoDimensions : eligible).max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                        targetW = Int(best.width)
                        targetH = Int(best.height)
                    }
                }
            }
            if targetW == 0 || targetH == 0 {
                let dims = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
                targetW = Int(dims.width)
                targetH = Int(dims.height)
            }
            if targetW > 0 && targetH > 0 && rawPixelFormat != 0 {
                prewarmBayerBufferPool(width: targetW, height: targetH, format: rawPixelFormat)
            }
        }
        // AVFoundation prepares resource types, which persist for future
        // requests. One representative describes this lens's RAW settings.
        photoOutput.setPreparedPhotoSettingsArray([makeRAWPhotoSettings()]) { preparedOK, error in
            if let error {
                print("[CaptureController] prepare RAW settings failed: \(error)")
            } else {
                print("[CaptureController] RAW photo resources prepared=\(preparedOK)")
            }
        }
    }

    private func makeRAWPhotoSettings() -> AVCapturePhotoSettings {
        let settings = AVCapturePhotoSettings(rawPixelFormatType: rawPixelFormat)
        settings.flashMode = .off
        settings.photoQualityPrioritization = .speed
        if #available(iOS 16.0, *) {
            if let maxDims = cachedMaxPhotoDimensions {
                settings.maxPhotoDimensions = maxDims
            } else if let dev = device {
                let supported = dev.activeFormat.supportedMaxPhotoDimensions
                let eligible = supported.filter { $0.width <= 4032 && $0.height <= 3024 }
                if let best = (eligible.isEmpty ? supported : eligible).max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                    cachedMaxPhotoDimensions = best
                    settings.maxPhotoDimensions = best
                }
            }
        }
        if #available(iOS 18.0, *) {
            if cachedShutterSoundSuppression || photoOutput.isShutterSoundSuppressionSupported {
                settings.isShutterSoundSuppressionEnabled = true
            }
        }
        return settings
    }

    private func applyDefaultCameraModes(on camera: AVCaptureDevice) throws {
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        if Self.supportsManualFocus(camera) {
            camera.setFocusModeLocked(lensPosition: requestedFocus, completionHandler: nil)
        } else if camera.isFocusModeSupported(.locked) {
            camera.focusMode = .locked
        }
        try applyRequestedExposureLocked(on: camera)
        if camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            camera.whiteBalanceMode = .continuousAutoWhiteBalance
        }
    }

    /// Called only with the device configuration lock held on captureQueue.
    private func applyRequestedExposureLocked(on camera: AVCaptureDevice) throws {
        guard camera.isExposureModeSupported(.custom) else {
            throw NSError(domain: "OwLens", code: 115, userInfo: [
                NSLocalizedDescriptionKey: "Manual ISO and shutter are unavailable on this lens."
            ])
        }
        let format = camera.activeFormat
        let iso = max(format.minISO, min(format.maxISO, requestedISO))
        let seconds = Double(requestedShutterAngle) / 360.0 / targetFPS
        let duration = CMTimeMakeWithSeconds(seconds, preferredTimescale: 1_000_000)
        let clampedDuration = CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(duration, format.maxExposureDuration))
        lastExposureRestoreAttempt = CACurrentMediaTime()
        camera.setExposureModeCustom(duration: clampedDuration, iso: iso, completionHandler: nil)
        exposureFailureReported = false
    }

    private func restoreRequestedExposure(on camera: AVCaptureDevice) -> Bool {
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            try applyRequestedExposureLocked(on: camera)
            return true
        } catch {
            if !exposureFailureReported {
                exposureFailureReported = true
                print("[CaptureController] Manual exposure failed: \(error)")
                onManualExposureFailure?(error.localizedDescription)
            }
            return false
        }
    }

    /// Serialize manual exposure with graph changes and RAW submissions.
    func setManualExposure(iso: Float, shutterAngle: Float) {
        guard iso.isFinite, iso > 0, shutterAngle.isFinite, shutterAngle > 0 else { return }
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.requestedISO = iso
            self.requestedShutterAngle = min(360, shutterAngle)
            if let camera = self.device {
                _ = self.restoreRequestedExposure(on: camera)
            }
        }
    }

    // MARK: - Lenses (single physical cameras ONLY)

    /// Device types that are a **single** physical back camera.
    /// Virtual multi-cam (Dual / DualWide / Triple / Continuity) do **not** expose Bayer RAW
    /// the way this pipeline needs — stock Camera app uses those for seamless zoom.
    static let allowedSingleLensTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInTelephotoCamera,
        .builtInUltraWideCamera
    ]

    /// Explicitly rejected virtual / multi-camera types (must never be session input).
    static let forbiddenMultiCamTypes: Set<AVCaptureDevice.DeviceType> = {
        var s: Set<AVCaptureDevice.DeviceType> = [
            .builtInDualCamera,
            .builtInDualWideCamera,
            .builtInTripleCamera,
            .builtInTrueDepthCamera
        ]
        if #available(iOS 17.0, *) {
            s.insert(.continuityCamera)
        }
        return s
    }()

    static func isAllowedSingleLens(_ type: AVCaptureDevice.DeviceType) -> Bool {
        allowedSingleLensTypes.contains(type) && !forbiddenMultiCamTypes.contains(type)
    }

    static func deviceTypeLabel(_ type: AVCaptureDevice.DeviceType) -> String {
        switch type {
        case .builtInWideAngleCamera: return "builtInWideAngleCamera"
        case .builtInTelephotoCamera: return "builtInTelephotoCamera"
        case .builtInUltraWideCamera: return "builtInUltraWideCamera"
        case .builtInDualCamera: return "builtInDualCamera(FORBIDDEN)"
        case .builtInDualWideCamera: return "builtInDualWideCamera(FORBIDDEN)"
        case .builtInTripleCamera: return "builtInTripleCamera(FORBIDDEN)"
        case .builtInTrueDepthCamera: return "builtInTrueDepthCamera(FORBIDDEN)"
        default: return type.rawValue
        }
    }

    static func singleLensSortKey(_ type: AVCaptureDevice.DeviceType) -> Int {
        switch type {
        case .builtInWideAngleCamera: return 0
        case .builtInTelephotoCamera: return 1
        case .builtInUltraWideCamera: return 2
        default: return 99
        }
    }

    static func logSelectedCamera(_ device: AVCaptureDevice, context: String) {
        let type = device.deviceType
        let ok = isAllowedSingleLens(type)
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        print("""
        [OwLens] CAMERA SELECT context=\(context)
          deviceType=\(deviceTypeLabel(type))
          singleLensOK=\(ok)
          localizedName=\(device.localizedName)
          uniqueID=\(device.uniqueID)
          position=\(device.position.rawValue)
          activeFormat=\(dims.width)x\(dims.height)
          isVirtualDevice=\(device.isVirtualDevice)
        """)
        if !ok || device.isVirtualDevice {
            print("[CaptureController] ERROR: multi-cam / virtual device selected — Bayer RAW path will fail")
        }
    }

    /// Resolve device by uniqueID and reject multi-cam / virtual.
    static func requireSingleLensDevice(uniqueID: String) -> AVCaptureDevice? {
        guard let device = AVCaptureDevice(uniqueID: uniqueID) else { return nil }
        guard isAllowedSingleLens(device.deviceType), !device.isVirtualDevice else {
            print("[CaptureController] Rejected camera uniqueID=\(uniqueID) type=\(deviceTypeLabel(device.deviceType)) virtual=\(device.isVirtualDevice)")
            return nil
        }
        return device
    }

    /// Discover **only** single-lens back cameras (never Dual/Triple virtual devices).
    static func discoverBackLenses() -> [LensOption] {
        // Discovery session restricted to single physical types — never Dual/Triple.
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: allowedSingleLensTypes,
            mediaType: .video,
            position: .back
        )

        // Use field of view to derive dynamic tele labels (2x, 3x, 5x) across iPhone models.
        let wideFOV: Float? = discovery.devices
            .first(where: { $0.deviceType == .builtInWideAngleCamera && !$0.isVirtualDevice })
            .map { $0.activeFormat.videoFieldOfView }

        var options: [LensOption] = []
        var seen = Set<String>()

        for device in discovery.devices {
            guard isAllowedSingleLens(device.deviceType) else {
                print("[CaptureController] discover: skip forbidden type \(deviceTypeLabel(device.deviceType))")
                continue
            }
            guard !device.isVirtualDevice else {
                print("[CaptureController] discover: skip virtual \(device.localizedName)")
                continue
            }
            guard !seen.contains(device.uniqueID) else { continue }
            seen.insert(device.uniqueID)

            let (name, short, baseMult): (String, String, Float)
            switch device.deviceType {
            case .builtInUltraWideCamera: name = "Ultra Wide"; short = "0.5×"; baseMult = 0.5
            case .builtInWideAngleCamera: name = "Wide"; short = "1×"; baseMult = 1.0
            case .builtInTelephotoCamera:
                let multiplier = Self.relativeZoomLabel(
                    wideFOV: wideFOV,
                    lensFOV: device.activeFormat.videoFieldOfView,
                    fallback: 2
                )
                name = "Telephoto"; short = "\(multiplier)×"; baseMult = Float(multiplier)
            default:
                print("[CaptureController] discover: unexpected type \(deviceTypeLabel(device.deviceType)) — skipped")
                continue
            }

            options.append(LensOption(
                id: device.uniqueID,
                name: name,
                shortLabel: short,
                deviceType: device.deviceType,
                uniqueID: device.uniqueID,
                baseMultiplier: baseMult
            ))
            print("[CaptureController] discover: + \(short) \(deviceTypeLabel(device.deviceType)) id=\(device.uniqueID)")
        }

        // Fallback if DiscoverySession empty: explicit defaults per type (still single-lens only)
        if options.isEmpty {
            print("[CaptureController] discover: DiscoverySession empty — trying defaultDevice per single-lens type")
            for type in allowedSingleLensTypes {
                guard let device = AVCaptureDevice.default(type, for: .video, position: .back),
                      !device.isVirtualDevice else { continue }
                let name: String
                let short: String
                let baseMult: Float
                switch type {
                case .builtInUltraWideCamera: name = "Ultra Wide"; short = "0.5×"; baseMult = 0.5
                case .builtInWideAngleCamera: name = "Wide"; short = "1×"; baseMult = 1.0
                case .builtInTelephotoCamera:
                    name = "Telephoto"
                    let multiplier = Self.relativeZoomLabel(
                        wideFOV: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)?.activeFormat.videoFieldOfView,
                        lensFOV: device.activeFormat.videoFieldOfView,
                        fallback: 2
                    )
                    short = "\(multiplier)×"
                    baseMult = Float(multiplier)
                default: continue
                }
                options.append(LensOption(
                    id: device.uniqueID,
                    name: name,
                    shortLabel: short,
                    deviceType: type,
                    uniqueID: device.uniqueID,
                    baseMultiplier: baseMult
                ))
                print("[CaptureController] discover fallback: + \(short) \(deviceTypeLabel(type))")
            }
        }

        // Sort from smallest to biggest focal length: UW (0.5×) → Wide (1×) → Tele (2×+)
        let sortOrder: [AVCaptureDevice.DeviceType: Int] = [
            .builtInUltraWideCamera: 0,
            .builtInWideAngleCamera: 1,
            .builtInTelephotoCamera: 2
        ]
        options.sort { (sortOrder[$0.deviceType] ?? 9) < (sortOrder[$1.deviceType] ?? 9) }

        print("[CaptureController] discoverBackLenses count=\(options.count) types=[\(options.map { "\($0.shortLabel) \(deviceTypeLabel($0.deviceType))" }.joined(separator: ", "))]")
        return options
    }

    private static func relativeZoomLabel(wideFOV: Float?, lensFOV: Float, fallback: Int) -> Int {
        guard let wideFOV, wideFOV > 0, lensFOV > 0 else { return fallback }
        let wideRadians = Double(wideFOV) * .pi / 180.0
        let lensRadians = Double(lensFOV) * .pi / 180.0
        let ratio = tan(wideRadians / 2.0) / tan(lensRadians / 2.0)
        guard ratio.isFinite, ratio > 1 else { return fallback }
        return max(2, Int(ratio.rounded()))
    }

    var currentLensUniqueID: String? { device?.uniqueID }

    func selectLens(uniqueID: String, completion: (@Sendable (Error?) -> Void)? = nil) {
        captureQueue.async { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            guard self.isConfigured, self.device != nil, self.rawPixelFormat != 0 else {
                let error = NSError(domain: "OwLens", code: 9, userInfo: [NSLocalizedDescriptionKey: "Camera needs to be recovered before switching lenses"])
                DispatchQueue.main.async { completion?(error) }
                return
            }
            guard !self.captureLock.withLock({ self.isRecordingMode }) else {
                let error = NSError(domain: "OwLens", code: 9, userInfo: [NSLocalizedDescriptionKey: "Stop recording before switching lenses"])
                DispatchQueue.main.async { completion?(error) }
                return
            }
            if uniqueID == self.device?.uniqueID {
                DispatchQueue.main.async { completion?(nil) }
                return
            }

            self.isReconfiguringSession = true
            defer { self.isReconfiguringSession = false }

            let wasRunning = self.session.isRunning
            self.captureTimer?.cancel()
            self.captureTimer = nil
            self.waitForInFlightClear(timeout: 0.5)
            self.invalidatePendingCaptures()

            let previousInput = self.videoInput
            let previousDevice = self.device

            do {
                guard let camera = Self.requireSingleLensDevice(uniqueID: uniqueID) else {
                    throw NSError(
                        domain: "OwLens",
                        code: 7,
                        userInfo: [NSLocalizedDescriptionKey: "Lens not found or is multi-cam virtual (Bayer RAW requires single-lens device)"]
                    )
                }
                Self.logSelectedCamera(camera, context: "selectLens")
                let newInput = try AVCaptureDeviceInput(device: camera)

                self.session.beginConfiguration()
                if let old = self.videoInput {
                    self.session.removeInput(old)
                }
                guard self.session.canAddInput(newInput) else {
                    if let old = previousInput, self.session.canAddInput(old) {
                        self.session.addInput(old)
                        self.videoInput = old
                        self.device = previousDevice
                    } else {
                        self.videoInput = nil
                        self.device = nil
                        self.rawPixelFormat = 0
                    }
                    self.session.commitConfiguration()
                    throw NSError(domain: "OwLens", code: 8, userInfo: [NSLocalizedDescriptionKey: "Cannot switch to this lens"])
                }
                self.session.addInput(newInput)
                self.videoInput = newInput
                self.device = camera
                self.updateCachedLSC(for: camera)

                self.session.sessionPreset = .photo
                self.photoOutput.maxPhotoQualityPrioritization = .speed
                self.maxSensorInFlight = 2
                self.maxISPInFlight = 5
                self.session.commitConfiguration()

                // Resolve Bayer *after* commit (list is empty mid-configuration)
                do {
                    try self.applyDefaultCameraModes(on: camera)
                    try self.resolveBayerRAWOrThrow(allowFallbackToOtherLenses: false)
                    self.lockSensorToTargetFPS(on: camera, fps: self.targetFPS)
                    self.enableBurstHelpersIfSafe()
                } catch {
                    // Roll back lens
                    if let old = previousInput, let prev = previousDevice {
                        self.session.beginConfiguration()
                        self.session.removeInput(newInput)
                        if self.session.canAddInput(old) {
                            self.session.addInput(old)
                            self.videoInput = old
                            self.device = prev
                            self.updateCachedLSC(for: prev)
                        } else {
                            self.videoInput = nil
                            self.device = nil
                            self.rawPixelFormat = 0
                        }
                        self.session.sessionPreset = .photo
                        self.photoOutput.maxPhotoQualityPrioritization = .speed
                        self.maxSensorInFlight = 2
                        self.maxISPInFlight = 5
                        self.session.commitConfiguration()
                        if self.videoInput != nil {
                            self.refreshPhotoDimensions()
                            try? self.applyDefaultCameraModes(on: prev)
                            self.lockSensorToTargetFPS(on: prev, fps: self.targetFPS)
                            do {
                                try self.resolveBayerRAWOrThrow(allowFallbackToOtherLenses: false)
                                self.enableBurstHelpersIfSafe()
                            } catch {
                                self.rawPixelFormat = 0
                            }
                        }
                    }
                    throw error
                }
                
                self.resetLensCalibration()
                self.refreshPhotoDimensions()
                if #available(iOS 18.0, *) {
                    self.cachedShutterSoundSuppression = self.photoOutput.isShutterSoundSuppressionSupported
                }
                self.prepareRAWPhotoResources()
                self.lastConfiguredLensID = camera.uniqueID

                if wasRunning {
                    self.startFrameTimer()
                }
                print("[CaptureController] Lens → \(camera.localizedName)")
                DispatchQueue.main.async { completion?(nil) }
            } catch {
                if self.device == nil || self.rawPixelFormat == 0 {
                    self.resetGraphOnQueue()
                } else if wasRunning {
                    self.refreshPhotoDimensions()
                    self.prepareRAWPhotoResources()
                    self.startFrameTimer()
                }
                print("[CaptureController] Lens switch failed: \(error)")
                DispatchQueue.main.async { completion?(error) }
            }
        }
    }

    // MARK: - Audio sources

    func availableAudioSources() -> [AudioSourceOption] {
        var options: [AudioSourceOption] = [.none]
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return options }
        let audioSession = AVAudioSession.sharedInstance()

        var seen = Set<String>()
        // Route enumeration can briefly be empty during startup or interruptions.
        // An already-routed input is valid evidence even before availableInputs catches up.
        for port in (audioSession.availableInputs ?? []) + audioSession.currentRoute.inputs {
            guard !seen.contains(port.uid) else { continue }
            seen.insert(port.uid)
            let name: String
            if port.portType == .builtInMic {
                name = "Built-in Mic"
            } else if !port.portName.isEmpty {
                name = port.portName
            } else {
                switch port.portType {
                case .headsetMic: name = "Headset"
                case .usbAudio: name = "USB Mic"
                case .bluetoothHFP, .bluetoothA2DP: name = "Bluetooth"
                default: name = "External Mic"
                }
            }
            options.append(AudioSourceOption(id: port.uid, name: name, portUID: port.uid))
        }
        return options
    }

    var hasAttachedAudioInput: Bool {
        captureLock.withLock { audioInputAttached }
    }

    var currentAudioPortUID: String? {
        guard hasAttachedAudioInput else { return nil }
        return AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
    }

    func selectAudioSource(portUID: String?, completion: (@Sendable (Error?) -> Void)? = nil) {
        captureQueue.async { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            guard self.isConfigured else {
                let error = NSError(domain: "OwLens", code: 9, userInfo: [NSLocalizedDescriptionKey: "Camera needs to be configured before switching audio sources"])
                DispatchQueue.main.async { completion?(error) }
                return
            }
            guard !self.captureLock.withLock({ self.isRecordingMode }) else {
                let error = NSError(domain: "OwLens", code: 9, userInfo: [NSLocalizedDescriptionKey: "Stop recording before switching audio sources"])
                DispatchQueue.main.async { completion?(error) }
                return
            }
            if portUID == self.currentAudioPortUID,
               (portUID != nil) == (self.audioInput != nil) {
                self.selectedAudioPortUID = portUID
                DispatchQueue.main.async { completion?(nil) }
                return
            }

            self.isReconfiguringAudio = true
            self.setAudioDeliveryEnabledOnQueue(false)
            self.captureTimer?.cancel()
            self.captureTimer = nil
            self.timerGeneration &+= 1
            self.captureTickID &+= 1
            self.waitForInFlightClear(timeout: 0.4)

            let wasRunning = self.session.isRunning
            let audioSession = AVAudioSession.sharedInstance()
            defer {
                self.setAudioDeliveryEnabledOnQueue(wasRunning && self.session.isRunning)
            }

            do {
                try audioSession.setActive(true, options: [])

                if let portUID {
                    let selectablePort = audioSession.availableInputs?.first(where: { $0.uid == portUID })
                    guard let port = selectablePort ?? audioSession.currentRoute.inputs.first(where: { $0.uid == portUID }) else {
                        self.isReconfiguringAudio = false
                        if wasRunning { self.startFrameTimer() }
                        let err = NSError(domain: "OwLens", code: 5, userInfo: [NSLocalizedDescriptionKey: "Mic port not found — reconnect"])
                        DispatchQueue.main.async { completion?(err) }
                        return
                    }

                    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          let mic = AVCaptureDevice.default(for: .audio) else {
                        throw NSError(domain: "OwLens", code: 6, userInfo: [NSLocalizedDescriptionKey: "Microphone access unavailable"])
                    }
                    let previousPort = audioSession.preferredInput
                    // Force the audio session's preferred input to the selected hardware port
                    if let selectablePort {
                        try audioSession.setPreferredInput(selectablePort)
                    }

                    // Configure the rear stereo beamformer where available;
                    // external inputs retain their own hardware channel layout.
                    self.configureStereoRoute(port, session: audioSession)

                    // Re-bind the capture session audio input so mediaserverd binds to the new route
                    let replacement: AVCaptureDeviceInput
                    do {
                        replacement = try AVCaptureDeviceInput(device: mic)
                        self.configureStereoCaptureInput(replacement)
                    } catch {
                        try? audioSession.setPreferredInput(previousPort)
                        throw error
                    }
                    let previousInput = self.audioInput
                    self.session.beginConfiguration()
                    if let previousInput { self.session.removeInput(previousInput) }
                    if self.session.canAddInput(replacement) {
                        self.session.addInput(replacement)
                        self.audioInput = replacement
                    } else {
                        if let previousInput, self.session.canAddInput(previousInput) {
                            self.session.addInput(previousInput)
                            self.audioInput = previousInput
                        } else {
                            self.audioInput = nil
                            self.selectedAudioPortUID = nil
                        }
                        self.session.commitConfiguration()
                        self.captureLock.withLock { self.audioInputAttached = self.audioInput != nil }
                        try? audioSession.setPreferredInput(previousPort)
                        throw NSError(domain: "OwLens", code: 6, userInfo: [NSLocalizedDescriptionKey: "Cannot add mic input"])
                    }
                    self.session.commitConfiguration()
                    self.captureLock.withLock { self.audioInputAttached = true }

                    self.selectedAudioPortUID = portUID
                    self.requestNativeAudioChannels(session: audioSession)
                    self.applyStereoAudioOptionsOnQueue()
                    print("[CaptureController] Audio port switched to: \(port.portName) (\(port.portType.rawValue)) uid=\(port.uid), activeRoute=\(audioSession.currentRoute.inputs.first?.portName ?? "none")")
                } else {
                    try? audioSession.setPreferredInput(nil)
                    if self.audioInput != nil {
                        self.session.beginConfiguration()
                        if let existing = self.audioInput {
                            self.session.removeInput(existing)
                        }
                        self.audioInput = nil
                        self.session.commitConfiguration()
                    }
                    self.selectedAudioPortUID = nil
                    self.captureLock.withLock { self.audioInputAttached = false }
                    print("[CaptureController] Audio: Off")
                }

                self.isReconfiguringAudio = false
                self.clearObservedAudioFormat()
                if wasRunning { self.startFrameTimer() }
                DispatchQueue.main.async { completion?(nil) }
            } catch {
                self.isReconfiguringAudio = false
                self.clearObservedAudioFormat()
                if wasRunning { self.startFrameTimer() }
                print("[CaptureController] Audio switch failed: \(error)")
                DispatchQueue.main.async { completion?(error) }
            }
        }
    }

    /// iOS 18+ exposes a dedicated stereo capture mode. Older devices/OSes
    /// can still use the supported AVAudioSession stereo polar pattern.
    private func configureStereoCaptureInput(_ input: AVCaptureDeviceInput) {
        if #available(iOS 18.0, *), input.isMultichannelAudioModeSupported(.stereo) {
            input.multichannelAudioMode = .stereo
            if input.isWindNoiseRemovalSupported, let preferredWindNoiseRemoval {
                input.isWindNoiseRemovalEnabled = preferredWindNoiseRemoval
            }
            if #available(iOS 26.4, *), input.isAudioZoomSupported {
                input.isAudioZoomEnabled = preferredAudioZoom
            }
        }
    }

    /// Controls apply only to a supported built-in stereo microphone. External
    /// inputs keep their hardware processing and are never advertised as
    /// supporting these camera-specific options.
    private var activeBuiltInStereoInput: AVCaptureDeviceInput? {
        guard #available(iOS 18.0, *),
              AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType == .builtInMic,
              let input = audioInput, input.multichannelAudioMode == .stereo else { return nil }
        return input
    }

    var supportsWindNoiseRemoval: Bool {
        captureQueue.sync {
            if #available(iOS 18.0, *) { return activeBuiltInStereoInput?.isWindNoiseRemovalSupported == true }
            return false
        }
    }

    var supportsAudioZoom: Bool {
        captureQueue.sync {
            if #available(iOS 26.4, *) { return activeBuiltInStereoInput?.isAudioZoomSupported == true }
            return false
        }
    }

    var isWindNoiseRemovalEnabled: Bool {
        captureQueue.sync {
            if #available(iOS 18.0, *), let input = activeBuiltInStereoInput,
               input.isWindNoiseRemovalSupported { return input.isWindNoiseRemovalEnabled }
            return false
        }
    }

    var isAudioZoomEnabled: Bool {
        captureQueue.sync {
            if #available(iOS 26.4, *), let input = activeBuiltInStereoInput,
               input.isAudioZoomSupported { return input.isAudioZoomEnabled }
            return false
        }
    }

    func setWindNoiseRemovalEnabled(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self, !self.captureLock.withLock({ self.isRecordingMode }) else { return }
            self.preferredWindNoiseRemoval = enabled
            self.applyStereoAudioOptionsOnQueue()
        }
    }

    func setAudioZoomEnabled(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self, !self.captureLock.withLock({ self.isRecordingMode }) else { return }
            self.preferredAudioZoom = enabled
            self.applyStereoAudioOptionsOnQueue()
        }
    }

    private func applyStereoAudioOptionsOnQueue() {
        guard #available(iOS 18.0, *), let input = activeBuiltInStereoInput else { return }
        if input.isWindNoiseRemovalSupported, let preferredWindNoiseRemoval,
           input.isWindNoiseRemovalEnabled != preferredWindNoiseRemoval {
            input.isWindNoiseRemovalEnabled = preferredWindNoiseRemoval
        }
        if #available(iOS 26.4, *), input.isAudioZoomSupported,
           input.isAudioZoomEnabled != preferredAudioZoom {
            input.isAudioZoomEnabled = preferredAudioZoom
        }
    }

    private func clearObservedAudioFormat() {
        captureLock.withLock {
            latestAudioFormat = nil
            latestAudioFormatHostTime = 0
        }
    }

    private func setAudioDeliveryEnabledOnQueue(_ enabled: Bool) {
        captureLock.withLock {
            audioDeliveryEnabled = enabled
            if !enabled {
                latestAudioFormat = nil
                latestAudioFormatHostTime = 0
            }
        }
    }

    /// Observed live sample format, used for UI and storage estimates only.
    /// The PCM writer establishes its format from the actual take.
    var currentAudioFormat: CMFormatDescription? {
        captureQueue.sync { observedAudioFormatOnQueue() }
    }

    private func observedAudioFormatOnQueue() -> CMFormatDescription? {
        // A disconnected accessory can fall back to the built-in microphone
        // without an explicit selectAudioSource call. Discard the old format
        // once, then let live samples establish the new route's format.
        let currentUID = currentAudioPortUID
        if selectedAudioPortUID != currentUID {
            selectedAudioPortUID = currentUID
            clearObservedAudioFormat()
        }
        guard currentUID != nil else { return nil }
        return captureLock.withLock {
            guard CACurrentMediaTime() - latestAudioFormatHostTime <= 1 else { return nil }
            return latestAudioFormat
        }
    }

    var currentAudioChannelCount: Int {
        captureQueue.sync {
            if let description = observedAudioFormatOnQueue(),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                return Int(asbd.mChannelsPerFrame)
            }
            guard audioInput != nil else { return 0 }
            return AVAudioSession.sharedInstance().inputNumberOfChannels
        }
    }

    var currentAudioSampleRate: Double {
        captureQueue.sync {
            if let description = observedAudioFormatOnQueue(),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                return asbd.mSampleRate
            }
            guard audioInput != nil else { return 0 }
            return AVAudioSession.sharedInstance().sampleRate
        }
    }

    var currentAudioBitDepth: Int {
        guard let description = currentAudioFormat,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return 0 }
        return Int(asbd.mBitsPerChannel)
    }

    var currentAudioBytesPerFrame: Int {
        guard let description = currentAudioFormat,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return 0 }
        let planes = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? asbd.mChannelsPerFrame : 1
        return Int(asbd.mBytesPerFrame) * Int(planes)
    }

    private func configureStereoRoute(_ port: AVAudioSessionPortDescription, session audioSession: AVAudioSession) {
        guard port.portType == .builtInMic else { return }
        let sources = port.dataSources ?? []
        let rearStereo = sources.first { $0.orientation == .back && ($0.supportedPolarPatterns ?? []).contains(.stereo) }
        let stereoSource = rearStereo ?? sources.first { ($0.supportedPolarPatterns ?? []).contains(.stereo) }
        do {
            if let stereoSource {
                if stereoSource.preferredPolarPattern != .stereo {
                    try stereoSource.setPreferredPolarPattern(.stereo)
                }
                if port.preferredDataSource?.dataSourceID != stereoSource.dataSourceID {
                    try port.setPreferredDataSource(stereoSource)
                }
                if audioSession.preferredInputOrientation != preferredStereoOrientation {
                    try audioSession.setPreferredInputOrientation(preferredStereoOrientation)
                }
            } else if let rear = sources.first(where: { $0.orientation == .back }) {
                if port.preferredDataSource?.dataSourceID != rear.dataSourceID {
                    try port.setPreferredDataSource(rear)
                }
            }
        } catch {
            // An unavailable stereo pattern must not prevent recording audio.
            print("[CaptureController] Stereo microphone preference unavailable: \(error.localizedDescription)")
        }
    }

    private func requestNativeAudioChannels(session audioSession: AVAudioSession) {
        let supported = audioSession.maximumInputNumberOfChannels
        guard supported > 0, !audioSession.currentRoute.inputs.isEmpty else { return }
        let channels = min(2, supported)
        if audioSession.preferredInputNumberOfChannels != channels {
            do { try audioSession.setPreferredInputNumberOfChannels(channels) }
            catch { print("[CaptureController] Preferred audio channel count unavailable: \(error.localizedDescription)") }
        }
        print("[CaptureController] Audio route=\(audioSession.currentRoute.inputs.first?.portName ?? "unknown") channels=\(audioSession.inputNumberOfChannels)/\(supported) sampleRate=\(audioSession.sampleRate)")
    }

    /// Called only while idle. Keep the stereo field aligned with the physical
    /// landscape orientation used for the recorded image, without rotating it
    /// during a take or reconfiguring the capture graph.
    func setStereoOrientation(_ orientation: AVAudioSession.StereoOrientation) {
        captureQueue.async { [weak self] in
            guard let self, !self.captureLock.withLock({ self.isRecordingMode }) else { return }
            self.applyStereoOrientationOnQueue(orientation)
        }
    }

    private func applyStereoOrientationOnQueue(_ orientation: AVAudioSession.StereoOrientation) {
        preferredStereoOrientation = orientation
        let audioSession = AVAudioSession.sharedInstance()
        guard audioInput != nil, audioSession.currentRoute.inputs.first?.portType == .builtInMic,
              audioSession.preferredInputOrientation != orientation else { return }
        do { try audioSession.setPreferredInputOrientation(orientation) }
        catch { print("[CaptureController] Stereo orientation unavailable: \(error.localizedDescription)") }
    }

    /// Choose the writer layout once at the start of a take. Keep stereo for
    /// built-in inputs (the capture output may have a different channel count
    /// from the audio-session route). Genuine mono accessories remain mono.
    func prepareAudioForRecording(orientation: AVAudioSession.StereoOrientation) -> Int {
        captureQueue.sync {
            applyStereoOrientationOnQueue(orientation)
            applyStereoAudioOptionsOnQueue()
            let audioSession = AVAudioSession.sharedInstance()
            let builtIn = audioSession.currentRoute.inputs.first?.portType == .builtInMic
            return Self.aacChannelCount(builtIn: builtIn, routeChannels: audioSession.inputNumberOfChannels)
        }
    }

    static func aacChannelCount(builtIn: Bool, routeChannels: Int) -> Int {
        // Unknown layouts keep the established stereo writer configuration.
        builtIn || routeChannels != 1 ? 2 : 1
    }

    private func attachAudioDevice(_ mic: AVCaptureDevice) throws {
        let input = try AVCaptureDeviceInput(device: mic)
        configureStereoCaptureInput(input)
        guard session.canAddInput(input) else {
            throw NSError(domain: "OwLens", code: 6, userInfo: [NSLocalizedDescriptionKey: "Cannot add mic input"])
        }
        session.addInput(input)
        self.audioInput = input
        captureLock.withLock { audioInputAttached = true }
    }

    private static func preferredBayerFormat(from formats: [OSType]) -> OSType? {
        let fourteenBit: Set<OSType> = [
            kCVPixelFormatType_14Bayer_RGGB,
            kCVPixelFormatType_14Bayer_GRBG,
            kCVPixelFormatType_14Bayer_GBRG,
            kCVPixelFormatType_14Bayer_BGGR
        ]
        if let match = formats.first(where: { fourteenBit.contains($0) }) {
            return match
        }
        return formats.first
    }

    static func cfaPattern(forBayerFormat format: OSType) -> Int32 {
        cfaPatternOptional(forBayerFormat: format) ?? DeviceCapabilities.defaultBayerPattern.rawValue
    }

    /// nil if FourCC not a known Bayer layout (caller may apply device override).
    static func cfaPatternOptional(forBayerFormat format: OSType) -> Int32? {
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB: return 0
        case kCVPixelFormatType_14Bayer_GRBG: return 1
        case kCVPixelFormatType_14Bayer_GBRG: return 2
        case kCVPixelFormatType_14Bayer_BGGR: return 3
        default:
            let s = fourCCString(format).lowercased()
            if s.contains("rggb") || s.contains("rgg4") { return 0 }
            if s.contains("grbg") || s.contains("grb4") { return 1 }
            if s.contains("gbrg") || s.contains("gbr4") { return 2 }
            if s.contains("bggr") || s.contains("bgg4") { return 3 }
            return nil
        }
    }

    /// Optional per-device CFA override from DeviceCapabilities (nil = use live OSType/DNG).
    var bayerPatternOverride: Int32?


    var activeDevice: AVCaptureDevice? { device }

    // MARK: - Focus API

    // Lens position is session-local. Reapply it on capture graph rebuilds.
    static let farthestFocus: Float = 1
    private var requestedFocus = CaptureController.farthestFocus

    static func supportsManualFocus(_ device: AVCaptureDevice) -> Bool {
        device.isLockingFocusWithCustomLensPositionSupported && device.isFocusModeSupported(.locked)
    }

    // Protected by captureLock. Slider events replace the target, so the
    // capture queue never has to replay a backlog of finger movements.
    struct RecordingFocus {
        private var pending: Float?
        private(set) var inFlight = false
        private(set) var pull: FocusPull?
        private(set) var last: Float?
        private var step = 0
        private var lastFrame: Int?

        mutating func start(_ move: FocusPull) {
            pending = nil
            pull = move
            step = 0
            lastFrame = nil
            last = move.from
        }

        mutating func clearTargets() {
            pending = nil
            pull = nil
            last = nil
        }

        mutating func request(_ position: Float) {
            guard position.isFinite else { return }
            pull = nil
            pending = min(1, max(0, position))
        }

        // Advance by at most one 24 fps step per delivered frame. If a
        // callback is late, extend the move instead of jumping ahead.
        mutating func samplePull(frame: Int?) -> Float? {
            guard !inFlight, let move = pull else { return nil }
            if let frame, frame == lastFrame { return nil }
            lastFrame = frame
            let count = max(1, Int((move.duration * 24).rounded()))
            step += 1
            let target = step >= count ? move.to :
                move.position(at: move.start + move.duration * Double(step) / Double(count))
            if step >= count { pull = nil }
            guard target != last else { return nil }
            last = target
            inFlight = true
            return target
        }

        mutating func take() -> Float? {
            guard !inFlight else { return nil }
            guard let target = pending else { return nil }
            pending = nil
            guard target != last else { return nil }
            last = target
            inFlight = true
            return target
        }

        mutating func complete(failed: Bool = false) {
            inFlight = false
            if failed { last = nil }
        }
    }

    private var recordingFocus = RecordingFocus()

    func startFocusPull(_ move: FocusPull) {
        captureLock.withLock { recordingFocus.start(move) }
    }

    var pullProgress: (position: Float?, finished: Bool) {
        captureLock.withLock {
            (recordingFocus.last, recordingFocus.pull == nil && !recordingFocus.inFlight)
        }
    }

    func cancelFocusPull() -> Float? {
        captureLock.withLock {
            let position = recordingFocus.last
            recordingFocus.clearTargets()
            return position
        }
    }

    var recordingSensorAspect: CGFloat {
        captureLock.withLock {
            recordingRawHeight > 0 ? CGFloat(recordingRawWidth) / CGFloat(recordingRawHeight) : 4.0 / 3.0
        }
    }

    // Accessed only on captureQueue. One-shot AF returns to locked mode
    // after its scan. Bound the wait and never change exposure metering.
    private struct Refocus {
        let camera: AVCaptureDevice
        let point: CGPoint
        let deadline: Double
        let completion: @Sendable (Float?, Bool) -> Void
        var started = false
    }
    private var refocus: Refocus?

    func refocusOnce(at point: CGPoint, completion: @escaping @Sendable (Float?, Bool) -> Void) {
        let session = activeRecordingSessionID
        captureQueue.async { [weak self] in
            guard let self, self.activeRecordingSessionID == session,
                  self.refocus == nil, let camera = self.device,
                  camera.isFocusPointOfInterestSupported, camera.isFocusModeSupported(.autoFocus),
                  Self.supportsManualFocus(camera) else { completion(nil, false); return }
            self.captureLock.withLock { self.recordingFocus.clearTargets() }
            self.refocus = Refocus(camera: camera, point: point, deadline: CACurrentMediaTime() + 2,
                                   completion: completion)
            self.advanceRefocus()
        }
    }

    private func advanceRefocus() {
        guard let scan = refocus else { return }
        let camera = scan.camera
        guard camera === device, CACurrentMediaTime() < scan.deadline else {
            finishRefocus(success: false)
            return
        }
        if scan.started {
            if camera.focusMode == .locked && !camera.isAdjustingFocus {
                finishRefocus(success: true)
            }
            return
        }
        guard !captureLock.withLock({ recordingFocus.inFlight }) else { return }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            camera.focusPointOfInterest = scan.point
            camera.focusMode = .autoFocus
            refocus?.started = true
        } catch { finishRefocus(success: false) }
    }

    private func finishRefocus(success: Bool) {
        guard let scan = refocus else { return }
        refocus = nil
        let camera = scan.camera
        guard camera === device else { scan.completion(nil, false); return }
        if scan.started && camera.focusMode != .locked {
            do {
                try camera.lockForConfiguration()
                camera.focusMode = .locked
                camera.unlockForConfiguration()
            } catch { scan.completion(nil, false); return }
        }
        let value = camera.lensPosition
        guard (0...1).contains(value) else { scan.completion(nil, false); return }
        requestedFocus = value
        scan.completion(value, success)
    }

    func requestRecordingFocus(_ position: Float) {
        captureLock.withLock {
            if currentRecordingSessionID != 0 { recordingFocus.request(position) }
        }
    }

    // RAW submissions take priority over lens configuration.
    private func applyFocusIfNeeded() {
        if refocus != nil {
            advanceRefocus()
            return
        }
        guard let (session, position) = captureLock.withLock({ () -> (UInt64, Float)? in
            let frame = currentRecordingSessionID == 0 ? nil : recordingRawFrames
            guard let target = recordingFocus.take() ?? recordingFocus.samplePull(frame: frame) else { return nil }
            return (currentRecordingSessionID, target)
        }) else { return }
        guard let device, Self.supportsManualFocus(device) else {
            captureLock.withLock { recordingFocus.complete(failed: true) }
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            requestedFocus = position
            device.setFocusModeLocked(lensPosition: position) { [weak self] _ in
                guard let self else { return }
                self.captureLock.withLock {
                    if self.currentRecordingSessionID == session { self.recordingFocus.complete() }
                }
            }
        } catch {
            captureLock.withLock { recordingFocus.complete(failed: true) }
            print("[CaptureController] Manual recording focus failed: \(error)")
        }
    }


    func setManualFocus(lensPosition: Float) {
        guard lensPosition.isFinite else { return }
        captureQueue.async { [weak self] in
            guard let self, let device = self.device, Self.supportsManualFocus(device) else { return }
            self.captureLock.withLock { self.recordingFocus.clearTargets() }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                self.requestedFocus = min(1, max(0, lensPosition))
                device.setFocusModeLocked(lensPosition: self.requestedFocus, completionHandler: nil)
            } catch {
                print("[CaptureController] Error setting manual focus: \(error)")
            }
        }
    }

    func setMeteringMode(_ mode: MeteringMode, at point: CGPoint? = nil) {
        captureQueue.async { [weak self] in
            guard let self, let device = self.activeDevice ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return }
            guard device.isExposurePointOfInterestSupported else { return }
            do {
                try device.lockForConfiguration()
                switch mode {
                case .matrix, .centerWeighted:
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                case .spot:
                    device.exposurePointOfInterest = point ?? CGPoint(x: 0.5, y: 0.5)
                }
                device.unlockForConfiguration()
            } catch {
                print("[CaptureController] Failed to set metering mode: \(error)")
            }
        }
    }

    // MARK: - Session Lifecycle

    func startSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured, self.device != nil, self.rawPixelFormat != 0 else { return }
            self.wantsRunningSession = true
            if !self.session.isRunning {
                self.session.startRunning()
                if self.audioInput != nil {
                    let audioSession = AVAudioSession.sharedInstance()
                    if let port = audioSession.currentRoute.inputs.first {
                        self.configureStereoRoute(port, session: audioSession)
                        self.requestNativeAudioChannels(session: audioSession)
                        self.applyStereoAudioOptionsOnQueue()
                    }
                }
            }
            self.setAudioDeliveryEnabledOnQueue(self.session.isRunning)
            self.startFrameTimer()
        }
    }

    func stopSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.captureLock.withLock { self.recordingFocus.clearTargets() }
            self.finishRefocus(success: false)
            self.wantsRunningSession = false
            self.setAudioDeliveryEnabledOnQueue(false)
            self.captureTimer?.cancel()
            self.captureTimer = nil
            self.timerGeneration &+= 1
            self.captureTickID &+= 1
            self.invalidatePendingCaptures()
            if self.session.isRunning { self.session.stopRunning() }
            self.clearObservedAudioFormat()
        }
    }

    // Call on captureQueue after cancelling the timer, before changing the
    // camera graph. Waiting for this lock lets a callback already processing
    // finish; subsequent callbacks cannot touch the replacement lens's state.
    private func invalidatePendingCaptures() {
        photoProcessingLock.lock()
        defer { photoProcessingLock.unlock() }
        captureLock.withLock {
            sensorActiveIDs.removeAll()
            activeCaptureIDs.removeAll()
            captureSessionIDs.removeAll()
            shotStates.removeAll()
            pendingSlotWakeTick = nil
            pendingWideWake = nil
        }
    }

    func lockCaptureTo24FPS() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.captureTimer?.cancel()
            self.captureTimer = nil
            if let camera = self.device {
                self.lockSensorToTargetFPS(on: camera, fps: self.targetFPS)
            }
            self.startFrameTimer()
        }
    }

    // Pause preview submissions during writer setup. Existing sensor requests
    // finish normally. No recording or audio timestamps are retimed.
    private var drainingPreview = false
    // Telephoto can switch from buffered to live exposures six requests
    // into startup, even with regular submission times. Start the writer
    // on the live side of that transition.
    static func previewFlushCount(telephoto: Bool) -> Int { telephoto ? 6 : 3 }
    private var previewLeadIn = 0

    // Processing can release the ISP slot before didFinishCaptureFor. Wait
    // for the last standby request to finish and bound the warm-up overlap.
    static func canSubmitLeadIn(remaining: Int, unfinished: Int, telephoto: Bool) -> Bool {
        if remaining == 0 { return true }
        if remaining == previewFlushCount(telephoto: telephoto) { return unfinished == 0 }
        // Telephoto final callbacks can lag sensor release by a full tick.
        // Use the same sensor and ISP limits as recording once standby drains.
        return telephoto || unfinished < 2
    }

    var hasUnfinishedShots: Bool {
        captureLock.withLock { !shotStates.isEmpty }
    }

    var hasPendingRAWDelivery: Bool {
        captureLock.withLock { !activeCaptureIDs.isEmpty }
    }

    func setPreviewDraining(_ draining: Bool) {
        captureQueue.sync { drainingPreview = draining }
    }

    /// Adjust capture pipeline behavior for recording.
    /// Maintains a deep pipeline so sensor exposure and RAW delivery overlap.
    /// Must be called from the main thread.
    func setRecordingMode(_ recording: Bool, drainTail: Bool = false, onStarted: (@Sendable (UInt64) -> Void)? = nil) {
        // Serialize session tagging and ID publication with RAW submissions.
        captureQueue.sync {
        finishRefocus(success: false)
        captureLock.withLock {
            pendingWideWake = nil
            recordingFocus = RecordingFocus()
            isRecordingMode = recording
            if recording {
                recordingCaptureRequests = 0
                recordingSensorBusyTicks = 0
                recordingSensorLimit = 0
                recordingPeakSensorRequests = 0
                recordingReadinessAttempts.removeAll(keepingCapacity: true)
                recordingReadinessSubmissions.removeAll(keepingCapacity: true)
                recordingReadinessDeferredTicks = 0
                recordingWideRetryAttempts = 0
                recordingWideRetryExpiredTicks = 0
                recordingCaptureErrorCodes.removeAll(keepingCapacity: true)
                recordingFailedSubmissionReadiness.removeAll(keepingCapacity: true)
                recordingSensorReleaseCount = 0
                #if DEBUG
                timings = StageTimings()
                unlockedRequests = 0
                #endif
                recordingSensorReleaseMs = 0
                recordingSensorReleaseMaxMs = 0
                recordingFinishErrors = 0
                recordingISPBusyTicks = 0
                recordingRecoveredTicks = 0
                recordingRawFrames = 0
                recordingPhotoCallbacks = 0
                recordingLeadInFailures.removeAll(keepingCapacity: true)
                recordingPhotoErrors = 0
                recordingCopyFailures = 0
                firstRequestHostTime = nil
                lastRequestHostTime = nil
                firstPhotoTimestamp = .invalid
                lastPhotoTimestamp = .invalid
                recordingLensName = ""
                recordingRawWidth = 0
                recordingRawHeight = 0
                recordingLastExposureSeconds = 0
                recordingVideoMinDuration = 0
                recordingVideoMaxDuration = 0
                recordingCopyMethods.removeAll(keepingCapacity: true)
                recordingCopyMilliseconds = 0
                recordingMaxCopyMilliseconds = 0
                recordingMetadataMilliseconds = 0
                recordingExposureGaps = 0
                firstRecordingExposure = .invalid
                lastRecordingExposure = .invalid
                recordingSessionCounter &+= 1
                currentRecordingSessionID = recordingSessionCounter
            } else {
                if currentRecordingSessionID > 0 {
                    let meanCopy = recordingCopyMilliseconds / Double(max(1, recordingRawFrames))
                    let duration = CMTimeSubtract(lastRecordingExposure, firstRecordingExposure).seconds
                    let deliveredFPS = duration.isFinite && duration > 0 ? Double(max(0, recordingRawFrames - 1)) / duration : 0
                    let meanMetadata = recordingMetadataMilliseconds / Double(max(1, recordingRawFrames))
                    print("[CaptureController] lens=\(device?.deviceType.rawValue ?? "unknown") RAW requests=\(recordingCaptureRequests) delivered=\(recordingRawFrames) actualFPS=\(deliveredFPS) sensorBusy=\(recordingSensorBusyTicks) ispBusy=\(recordingISPBusyTicks) recoveredTicks=\(recordingRecoveredTicks) exposureGaps=\(recordingExposureGaps) copyMsMean=\(meanCopy) copyMsMax=\(recordingMaxCopyMilliseconds) metadataMsMean=\(meanMetadata)")
                }
                // Stop tagging new requests. Already submitted captures retain
                // their recording ID until delivery or explicit invalidation.
                currentRecordingSessionID = 0
            }
        }
            // Publish the writer's session ID before the capture queue is released.
            drainingPreview = !recording && drainTail
            previewLeadIn = 0
            if recording, let camera = device,
               Self.supportsReadinessPacing(hardware: hardwareModel, lens: camera.deviceType) {
                // Flush the buffered exposures from before the writer started.
                previewLeadIn = Self.previewFlushCount(telephoto: camera.deviceType == .builtInTelephotoCamera)
            }
            if recording { onStarted?(captureLock.withLock { currentRecordingSessionID }) }
        }
    }

    /// Read after the recording tail has drained, not at the stop-button tap.
    func recordingPerformanceSummary() -> [String: String] {
        captureLock.withLock {
            let duration = CMTimeSubtract(lastPhotoTimestamp, firstPhotoTimestamp).seconds
            let sensorFPS = duration.isFinite && duration > 0
                ? Double(max(0, recordingPhotoCallbacks - 1)) / duration : 0
            let requestDuration = (lastRequestHostTime ?? 0) - (firstRequestHostTime ?? 0)
            let requestFPS = requestDuration > 0
                ? Double(max(0, recordingCaptureRequests - 1)) / requestDuration : 0
            let report = [
                "lens": recordingLensName,
                "rawWidth": String(recordingRawWidth), "rawHeight": String(recordingRawHeight),
                "requested": String(recordingCaptureRequests), "requestFPS": String(requestFPS),
                "photoCallbacks": String(recordingPhotoCallbacks), "sensorFPS": String(sensorFPS),
                "leadInFailures": String(recordingLeadInFailures.count),
                "photoErrors": String(recordingPhotoErrors), "copyFailures": String(recordingCopyFailures),
                "rawDelivered": String(recordingRawFrames),
                "sensorBusyTicks": String(recordingSensorBusyTicks), "ispBusyTicks": String(recordingISPBusyTicks),
                "sensorRequestLimit": String(recordingSensorLimit),
                "peakSensorRequests": String(recordingPeakSensorRequests),
                "readinessAttempts": Self.readinessSummary(recordingReadinessAttempts),
                "readinessSubmissions": Self.readinessSummary(recordingReadinessSubmissions),
                "readinessDeferredTicks": String(recordingReadinessDeferredTicks),
                "wideRetryAttempts": String(recordingWideRetryAttempts),
                "wideRetryExpiredTicks": String(recordingWideRetryExpiredTicks),
                "captureErrorCodes": recordingCaptureErrorCodes.keys.sorted().map {
                    "\($0)=\(recordingCaptureErrorCodes[$0, default: 0])"
                }.joined(separator: ", "),
                "failedSubmissionReadiness": Self.readinessSummary(recordingFailedSubmissionReadiness),
                "meanSensorReleaseMs": String(recordingSensorReleaseMs / Double(max(1, recordingSensorReleaseCount))),
                "maxSensorReleaseMs": String(recordingSensorReleaseMaxMs),
                "sensorReleaseCount": String(recordingSensorReleaseCount),
                "finishErrors": String(recordingFinishErrors),
                "recoveredTicks": String(recordingRecoveredTicks), "exposureGaps": String(recordingExposureGaps),
                "copyMethods": recordingCopyMethods.keys.sorted().map { "\($0)=\(recordingCopyMethods[$0, default: 0])" }.joined(separator: ","),
                "meanCopyMs": String(recordingCopyMilliseconds / Double(max(1, recordingRawFrames))),
                "maxCopyMs": String(recordingMaxCopyMilliseconds),
                "meanMetadataMs": String(recordingMetadataMilliseconds / Double(max(1, recordingRawFrames))),
                "exposureSeconds": String(recordingLastExposureSeconds),
                "activeVideoMinFrameDuration": String(recordingVideoMinDuration),
                "activeVideoMaxFrameDuration": String(recordingVideoMaxDuration)
            ]
            #if DEBUG
            var measured = report.merging(timings.report) { old, _ in old }
            measured["unlockedRequests"] = String(unlockedRequests)
            return measured
            #else
            return report
            #endif
        }
    }

    private static func readinessSummary(_ counts: [Int: Int]) -> String {
        let names = ["sessionNotRunning", "ready", "notReadyMomentarily", "waitingForCapture", "waitingForProcessing"]
        return counts.keys.sorted().map { key in
            let label = names.indices.contains(key) ? names[key] : "unknown(\(key))"
            return "\(label)=\(counts[key, default: 0])"
        }.joined(separator: ", ")
    }

    /// Keep the nominal 24 Hz phase when a request runs slightly late, without
    /// issuing a burst of back-to-back requests after a long stall.
    static func nextCaptureDeadline(previous: UInt64, submitted: UInt64,
                                    interval: UInt64) -> (phase: UInt64, deadline: UInt64) {
        guard interval > 0 else { return (submitted, submitted) }
        let nominal = previous + interval
        // A delay longer than a complete period is not recoverable as a
        // normal phase correction. Re-anchor rather than chasing old ticks.
        let phase = nominal <= submitted ? submitted + interval : nominal
        return (phase, max(phase, submitted + interval * 3 / 4))
    }

    /// Retry a blocked wide/telephoto tick briefly, without creating a burst
    /// or pushing the next nominal timer tick late. No retry after the window.
    static func wideRetryDeadline(tickStart: UInt64, now: UInt64,
                                  lastSubmitted: UInt64, interval: UInt64) -> UInt64? {
        guard interval > 0, now >= tickStart else { return nil }
        let latest = tickStart + interval * 3 / 4
        let earliest = max(now + 1_000_000, lastSubmitted + interval * 3 / 4)
        return earliest <= latest ? earliest : nil
    }

    private func scheduleWideRetry(tickID: UInt64, recordingID: UInt64) {
        let interval = UInt64(minFrameInterval * 1_000_000_000)
        guard let retry = Self.wideRetryDeadline(tickStart: wideTickStartedAt,
                now: DispatchTime.now().uptimeNanoseconds,
                lastSubmitted: lastWideSubmissionAt, interval: interval) else {
            captureLock.withLock {
                if currentRecordingSessionID == recordingID { recordingWideRetryExpiredTicks += 1 }
            }
            return
        }
        let generation = timerGeneration
        // Only one retry is scheduled from each failed attempt. An intervening
        // timer tick, graph restart or recording stop invalidates this work.
        captureQueue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: retry)) { [weak self] in
            guard let self, self.timerGeneration == generation,
                  self.captureTickID == tickID else { return }
            self.captureOneRawFrame(tickID: tickID, recoveringSlot: true,
                                    wideRetrySessionID: recordingID)
        }
    }

    /// Keep the request away from the boundary between adjacent sensor frames.
    /// Use phase modulo one period because RAW callbacks can arrive several frames late.
    static func phaseCorrection(now: Double, exposure: Double?, interval: Double,
                                telephoto: Bool = false) -> Double {
        guard let exposure, interval.isFinite, interval > 0, now.isFinite, exposure.isFinite,
              now >= exposure, now - exposure < 6 * interval else { return 0 }
        let phase = (now - exposure).truncatingRemainder(dividingBy: interval)
        let offset = (interval * (telephoto ? 0.20 : 0.48) - phase).remainder(dividingBy: interval)
        guard abs(offset) > 0.001 else { return 0 }
        return min(0.002, max(-0.002, offset))
    }

    // MARK: - Continuous RAW Capture Loop

    private func startFrameTimer() {
        // Don't start if session isn't running (can happen during configuration changes)
        guard isConfigured, wantsRunningSession, session.isRunning, !session.isInterrupted, let camera = device, rawPixelFormat != 0 else { return }
        captureTimer?.cancel()
        captureTimer = nil
        guard restoreRequestedExposure(on: camera) else { return }
        captureTickID &+= 1
        timerGeneration &+= 1
        let generation = timerGeneration
        let slotDriven = usesLowLatencyPath(for: camera)
        captureLock.withLock {
            pendingSlotWakeTick = nil
            pendingWideWake = nil
            latestWideExposure = nil
        }
        let trackPhase = Self.supportsReadinessPacing(hardware: hardwareModel, lens: camera.deviceType)
        let telephoto = camera.deviceType == .builtInTelephotoCamera
        nextUltraWideCaptureAt = .now()
        ultraWidePhaseDeadline = nextUltraWideCaptureAt
        wideTickStartedAt = 0
        // Timer replacement (e.g. audio route setup) must not reset pacing.
        if !trackPhase { lastWideSubmissionAt = 0 }
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        if slotDriven {
            timer.schedule(deadline: nextUltraWideCaptureAt, leeway: .nanoseconds(500_000))
        } else {
            timer.schedule(deadline: .now(), repeating: minFrameInterval, leeway: .nanoseconds(500_000))
        }
        timer.setEventHandler { [weak self] in
            guard let self, self.timerGeneration == generation else { return }
            if slotDriven {
                let now = DispatchTime.now()
                // A handler queued before a reschedule must not issue another
                // request early. Keep a watchdog for missed delegate wakes.
                let deadline = now < self.nextUltraWideCaptureAt
                    ? self.nextUltraWideCaptureAt : now + self.minFrameInterval
                self.captureTimer?.schedule(deadline: deadline, leeway: .nanoseconds(500_000))
                guard now >= self.nextUltraWideCaptureAt else { return }
            }
            if trackPhase {
                if self.drainingPreview { return }
                let exposure = self.captureLock.withLock { self.latestWideExposure }
                let correction = Self.phaseCorrection(now: CACurrentMediaTime(), exposure: exposure,
                                                      interval: self.minFrameInterval, telephoto: telephoto)
                if correction != 0 {
                    self.captureTimer?.schedule(deadline: .now() + (self.minFrameInterval + correction),
                                                repeating: self.minFrameInterval, leeway: .microseconds(250))
                }
            }
            self.captureTickID &+= 1
            self.wideTickStartedAt = DispatchTime.now().uptimeNanoseconds
            self.captureOneRawFrame(tickID: self.captureTickID)
            self.applyFocusIfNeeded()
        }
        timer.resume()
        captureTimer = timer
        print("[CaptureController] Capture burst → \(targetFPS) fps (interval \(String(format: "%.3f", minFrameInterval))s)")
    }

    private func captureOneRawFrame(tickID: UInt64, recoveringSlot: Bool = false,
                                    wideRetrySessionID: UInt64? = nil) {
        if isReconfiguringAudio { return }
        guard isConfigured, wantsRunningSession, session.isRunning, !session.isInterrupted, !isReconfiguringSession, captureTimer != nil,
              tickID == captureTickID, let camera = device else { return }
        let slotDriven = usesLowLatencyPath(for: camera)
        if slotDriven && DispatchTime.now() < nextUltraWideCaptureAt { return }

        // AVFoundation may reset its exposure mode when rebuilding a graph.
        // Never submit auto-exposed frames into the manual RAW video pipeline.
        if camera.exposureMode != .custom {
            let now = CACurrentMediaTime()
            if now - lastExposureRestoreAttempt >= 0.5 {
                lastExposureRestoreAttempt = now
                print("[CaptureController] Exposure mode changed unexpectedly; restoring manual ISO and shutter")
                _ = restoreRequestedExposure(on: camera)
            }
            return
        }

        if rawPixelFormat == 0 {
            if let first = Self.preferredBayerFormat(
                from: photoOutput.availableRawPhotoPixelFormatTypes.filter {
                    AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
                }
            ) {
                rawPixelFormat = first
                formatCFAPattern = Self.cfaPattern(forBayerFormat: first)
            } else {
                return
            }
        }

        // Only captureQueue submits requests; delegates only release slots.
        // Avoid constructing settings or reading device metadata when busy.
        let lensType = camera.deviceType
        let measureWide = Self.supportsReadinessPacing(hardware: hardwareModel, lens: lensType)
        let wideRecordingID: UInt64 = measureWide ? captureLock.withLock { currentRecordingSessionID } : 0
        let gateWide = wideRecordingID != 0
        let now = DispatchTime.now().uptimeNanoseconds
        let period = UInt64(minFrameInterval * 1_000_000_000)
        if measureWide && !gateWide, let limit = previewRequestInterval?(), limit > 0,
           now < lastWideSubmissionAt + UInt64(limit * 1_000_000_000) {
            // Avoid acquiring and copying RAW buffers the hot preview would discard.
            return
        }
        if previewLeadIn > 0 && !captureLock.withLock({
            Self.canSubmitLeadIn(remaining: previewLeadIn, unfinished: shotStates.count,
                                 telephoto: lensType == .builtInTelephotoCamera)
        }) {
            return
        }
        if let retryID = wideRetrySessionID {
            guard gateWide, retryID == wideRecordingID else { return }
            let inWindow = now <= wideTickStartedAt + period * 3 / 4
            captureLock.withLock {
                if currentRecordingSessionID == retryID {
                    recordingWideRetryAttempts += 1
                    if !inWindow { recordingWideRetryExpiredTicks += 1 }
                }
            }
            guard inWindow else { return }
        }
        // The ultrawide's readiness is normally notReadyMomentarily; preserve
        // its existing policy. Use readiness gating for wide and telephoto recording.
        let readiness = (slotDriven || measureWide) ? Int(photoOutput.captureReadiness.rawValue) : nil
        let ready = readiness == Int(AVCapturePhotoOutput.CaptureReadiness.ready.rawValue)
        let tooSoon = measureWide && lastWideSubmissionAt > 0 &&
            now < lastWideSubmissionAt + period * 3 / 4
        let (canCapture, sensorLimit, awaitingRelease) = captureLock.withLock {
            pendingWideWake = nil
            let sensorLimit = Self.sensorRequestLimit(hardware: hardwareModel,
                lens: lensType, recording: isRecordingMode, baseline: maxSensorInFlight)
            if isRecordingMode, let readiness {
                recordingReadinessAttempts[readiness, default: 0] += 1
            }
            let sensorBusy = sensorActiveIDs.count >= sensorLimit
            let ispBusy = activeCaptureIDs.count >= maxISPInFlight
            let readinessBlocked = measureWide && !ready

            if sensorBusy || ispBusy || readinessBlocked || tooSoon {
                if isRecordingMode && !recoveringSlot {
                    if sensorBusy { recordingSensorBusyTicks += 1 }
                    if ispBusy { recordingISPBusyTicks += 1 }
                    if readinessBlocked { recordingReadinessDeferredTicks += 1 }
                }
                if slotDriven { pendingSlotWakeTick = tickID }
                if gateWide && sensorBusy {
                    pendingWideWake = (tickID, wideRecordingID)
                }
                return (false, sensorLimit, gateWide && sensorBusy)
            }
            pendingSlotWakeTick = nil
            return (true, sensorLimit, false)
        }
        guard canCapture else {
            if gateWide && !awaitingRelease { scheduleWideRetry(tickID: tickID, recordingID: wideRecordingID) }
            return
        }

        // Unique settings object every shot (required). Type matches prepared array.
        let settings = makeRAWPhotoSettings()
        let iso = camera.iso
        let exposure = camera.exposureDuration.seconds
        let gains = camera.deviceWhiteBalanceGains
        let minDuration = camera.activeVideoMinFrameDuration.seconds
        let maxDuration = camera.activeVideoMaxFrameDuration.seconds
        let submittedAt = DispatchTime.now()
        let submittedHostTime = CACurrentMediaTime()
        let shot = ShotState(camera: camera, iso: iso,
                             exposureDuration: exposure,
                             gains: gains,
                             submittedHostTime: submittedHostTime,
                             readinessAtSubmission: readiness,
                             leadInSession: previewLeadIn > 0 ? wideRecordingID : nil)
        // A queued retry must never be converted into a request for a newer
        // recording or for standby after the user stops.
        let accepted = captureLock.withLock {
            if let retryID = wideRetrySessionID, retryID != currentRecordingSessionID { return false }
            _ = activeCaptureIDs.insert(settings.uniqueID)
            _ = sensorActiveIDs.insert(settings.uniqueID)
            shotStates[settings.uniqueID] = shot
            if previewLeadIn > 0 {
                previewLeadIn -= 1
            } else if isRecordingMode && currentRecordingSessionID > 0 {
                captureSessionIDs[settings.uniqueID] = currentRecordingSessionID
                recordingCaptureRequests += 1
                recordingSensorLimit = sensorLimit
                recordingPeakSensorRequests = max(recordingPeakSensorRequests, sensorActiveIDs.count)
                if let readiness { recordingReadinessSubmissions[readiness, default: 0] += 1 }
                if firstRequestHostTime == nil { firstRequestHostTime = submittedHostTime }
                lastRequestHostTime = submittedHostTime
                recordingLensName = camera.deviceType.rawValue
                #if DEBUG
                let target = 1.0 / 24.0
                if !(abs(minDuration - target) < 1e-6 && abs(maxDuration - target) < 1e-6) {
                    unlockedRequests += 1
                }
                #endif
                recordingVideoMinDuration = minDuration
                recordingVideoMaxDuration = maxDuration
                if recoveringSlot { recordingRecoveredTicks += 1 }
            }
            return true
        }
        guard accepted else { return }
        if measureWide { lastWideSubmissionAt = submittedAt.uptimeNanoseconds }
        if slotDriven {
            let next = Self.nextCaptureDeadline(
                previous: ultraWidePhaseDeadline.uptimeNanoseconds,
                submitted: submittedAt.uptimeNanoseconds,
                interval: UInt64(minFrameInterval * 1_000_000_000))
            ultraWidePhaseDeadline = DispatchTime(uptimeNanoseconds: next.phase)
            nextUltraWideCaptureAt = DispatchTime(uptimeNanoseconds: next.deadline)
            captureTimer?.schedule(deadline: nextUltraWideCaptureAt, leeway: .nanoseconds(500_000))
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func releaseSensorSlot(for uniqueID: Int64) {
        let now = CACurrentMediaTime()
        let (wake, wideWake): (UInt64?, (tick: UInt64, session: UInt64)?) = captureLock.withLock {
            guard sensorActiveIDs.remove(uniqueID) != nil else { return (nil, nil) }
            if captureSessionIDs[uniqueID] == recordingSessionCounter,
               let shot = shotStates[uniqueID] {
                let milliseconds = (now - shot.submittedHostTime) * 1000
                #if DEBUG
                timings.add("sensorSlot", milliseconds)
                #endif
                recordingSensorReleaseCount += 1
                recordingSensorReleaseMs += milliseconds
                recordingSensorReleaseMaxMs = max(recordingSensorReleaseMaxMs, milliseconds)
            }
            let pending = pendingWideWake
            pendingWideWake = nil
            let tick = pendingSlotWakeTick
            pendingSlotWakeTick = nil
            return (tick, pending)
        }
        if let wideWake {
            captureQueue.async { [weak self] in
                self?.captureOneRawFrame(tickID: wideWake.tick, recoveringSlot: true,
                                         wideRetrySessionID: wideWake.session)
            }
        }
        wakeCaptureSlot(tickID: wake)
    }

    private func releaseISPSlot(for uniqueID: Int64) {
        let wake: UInt64? = captureLock.withLock {
            guard activeCaptureIDs.remove(uniqueID) != nil else { return nil }
            let tick = pendingSlotWakeTick
            pendingSlotWakeTick = nil
            return tick
        }
        wakeCaptureSlot(tickID: wake)
    }

    private func wakeCaptureSlot(tickID: UInt64?) {
        guard let tickID else { return }
        captureQueue.async { [weak self] in
            self?.captureOneRawFrame(tickID: tickID, recoveringSlot: true)
        }
    }

    private func waitForInFlightClear(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let n = captureLock.withLock { sensorActiveIDs.count + activeCaptureIDs.count }
            if n == 0 || Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func prewarmBayerBufferPool(width: Int, height: Int, format: OSType) {
        guard bayerBufferPool == nil || bayerPoolW != width || bayerPoolH != height || bayerPoolFormat != format else { return }
        // Enough ownership for the photo delivery queue, three Metal slots, and
        // the encoder to overlap without recycling a RAW IOSurface in use.
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 32
        ]
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var newPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            nil,
            poolAttrs as CFDictionary,
            pbAttrs as CFDictionary,
            &newPool
        )
        if status == kCVReturnSuccess {
            bayerBufferPool = newPool
            bayerPoolW = width
            bayerPoolH = height
            bayerPoolFormat = format
        }
    }

    static func prefersCPUCopy(hardware: String, width: Int, height: Int, recording: Bool) -> Bool {
        recording && hardware == "iPhone13,3" && height == 3024 && (width == 4032 || width == 4224)
    }

    #if DEBUG
    // Explicit benchmarks retain a GPU control even on devices using CPU copies by default.
    private static let interleave = ProcessInfo.processInfo.arguments.contains("-OwLensInterleave")
    private static let copyOverride: Bool? = {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-OwLensCPUCopy") || args.contains("-OwLensCombinedExperiment") { return true }
        return args.contains("-OwLensLiveCopyTest") && !args.contains("-OwLensTestDefaults") ? false : nil
    }()
    #endif

    /// Release AVCapture's surface promptly. Both paths finish copying before publishing the buffer.
    private func copyBayerPixelBuffer(_ src: CVPixelBuffer, recording: Bool, method: inout String) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(src)
        let height = CVPixelBufferGetHeight(src)
        let format = CVPixelBufferGetPixelFormatType(src)

        prewarmBayerBufferPool(width: width, height: height, format: format)

        var dst: CVPixelBuffer?
        if let pool = bayerBufferPool {
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst)
            if status != kCVReturnSuccess {
                dst = nil
            }
        }

        if dst == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, format,
                attrs as CFDictionary, &dst
            )
            guard status == kCVReturnSuccess, let _ = dst else { return nil }
        }

        guard let dst else { return nil }

        var preferCPU = Self.prefersCPUCopy(hardware: hardwareModel, width: width, height: height, recording: recording)
        #if DEBUG
        if let override = Self.copyOverride { preferCPU = override }
        if Self.interleave && recording {
            preferCPU = captureLock.withLock { ((recordingPhotoCallbacks - 1) / 6) % 2 == 1 }
        }
        #endif
        if preferCPU, Self.copyBayerCPU(src, to: dst) {
            method = "cpu"
            return dst
        }

        // Baseline GPU blit via Metal IOSurface binding.
        // Use dedicated blit queue so DMA copy never waits behind heavy Metal compute kernels
        let queue = blitCommandQueue ?? sharedCommandQueue
        if let device = metalDevice,
           let queue,
           let srcSurfaceRef = CVPixelBufferGetIOSurface(src),
           let dstSurfaceRef = CVPixelBufferGetIOSurface(dst) {
            let srcSurface = srcSurfaceRef.takeUnretainedValue()
            let dstSurface = dstSurfaceRef.takeUnretainedValue()

            let desc: MTLTextureDescriptor
            let dstDesc: MTLTextureDescriptor
            if let cached = bayerBlitDescriptors, cached.width == width, cached.height == height {
                desc = cached.source
                dstDesc = cached.destination
            } else {
                desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
                desc.storageMode = .shared
                desc.usage = [.shaderRead]
                dstDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
                dstDesc.storageMode = .shared
                dstDesc.usage = [.shaderRead, .shaderWrite]
                bayerBlitDescriptors = (width, height, desc, dstDesc)
            }

            if let srcTex = device.makeTexture(descriptor: desc, iosurface: srcSurface, plane: 0),
               let dstTex = device.makeTexture(descriptor: dstDesc, iosurface: dstSurface, plane: 0),
               let cb = queue.makeCommandBuffer(),
               let blit = cb.makeBlitCommandEncoder() {
                blit.copy(
                    from: srcTex,
                    sourceSlice: 0, sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: width, height: height, depth: 1),
                    to: dstTex,
                    destinationSlice: 0, destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
                cb.commit()
                // The photo framework may recycle `src` immediately after its
                // delegate returns. Do not publish `dst` until this DMA copy is
                // complete; otherwise the queued frames contend for/reuse an
                // IOSurface and the RAW burst collapses under load.
                cb.waitUntilCompleted()
                if cb.status == .completed { method = "gpu"; return dst }
            }
        }

        // CPU fallback for unsupported surfaces or a failed blit.
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }

        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let dstBPR = CVPixelBufferGetBytesPerRow(dst)
        let copyW = min(srcBPR, dstBPR)

        if srcBPR == dstBPR {
            memcpy(dstBase, srcBase, srcBPR * height)
        } else {
            for y in 0..<height {
                memcpy(
                    dstBase.advanced(by: y * dstBPR),
                    srcBase.advanced(by: y * srcBPR),
                    copyW
                )
            }
        }
        method = "cpuFallback"
        return dst
    }

    static func copyBayerCPU(_ src: CVPixelBuffer, to dst: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(src)
        let height = CVPixelBufferGetHeight(src)
        guard width > 0, height > 0, width <= Int.max / 2,
              !CVPixelBufferIsPlanar(src), !CVPixelBufferIsPlanar(dst),
              CVPixelBufferGetWidth(dst) == width, CVPixelBufferGetHeight(dst) == height,
              CVPixelBufferGetPixelFormatType(src) == CVPixelBufferGetPixelFormatType(dst) else { return false }
        switch CVPixelBufferGetPixelFormatType(src) {
        case kCVPixelFormatType_14Bayer_RGGB, kCVPixelFormatType_14Bayer_GRBG,
             kCVPixelFormatType_14Bayer_GBRG, kCVPixelFormatType_14Bayer_BGGR: break
        default: return false
        }
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else { return false }
        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let dstBPR = CVPixelBufferGetBytesPerRow(dst)
        let copyW = width * 2
        guard srcBPR >= copyW, dstBPR >= copyW,
              srcBPR <= CVPixelBufferGetDataSize(src) / height,
              dstBPR <= CVPixelBufferGetDataSize(dst) / height else { return false }
        if srcBPR == copyW && dstBPR == copyW {
            memcpy(dstBase, srcBase, copyW * height)
        } else {
            for y in 0..<height {
                memcpy(dstBase.advanced(by: y * dstBPR), srcBase.advanced(by: y * srcBPR), copyW)
            }
        }
        return true
    }
}

// MARK: - Photo delegate

extension CaptureController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        AudioServicesDisposeSystemSoundID(1108)
        // Snapshot as close to exposure as AVFoundation permits. A later RAW
        // processing callback may arrive several frames after auto controls change.
        let id = resolvedSettings.uniqueID
        guard var state = captureLock.withLock({ shotStates[id] }) else { return }
        state.iso = state.camera.iso
        state.exposureDuration = state.camera.exposureDuration.seconds
        state.gains = state.camera.deviceWhiteBalanceGains
        let snapshot = state
        captureLock.withLock {
            #if DEBUG
            if captureSessionIDs[id] == recordingSessionCounter {
                timings.add("submitToWillCapture", (CACurrentMediaTime() - snapshot.submittedHostTime) * 1000)
            }
            #endif
            if shotStates[id] != nil { shotStates[id] = snapshot }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        AudioServicesDisposeSystemSoundID(1108)
        // Release the sensor slot as soon as exposure/readout finishes so
        // another request can start while the RAW callback is still pending.
        releaseSensorSlot(for: resolvedSettings.uniqueID)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            captureLock.withLock {
                if shotStates[resolvedSettings.uniqueID]?.leadInSession == recordingSessionCounter {
                    recordingLeadInFailures.insert(resolvedSettings.uniqueID)
                }
                if captureSessionIDs[resolvedSettings.uniqueID] == recordingSessionCounter {
                    recordingFinishErrors += 1
                    let nsError = error as NSError
                    let key = "finish:\(nsError.domain):\(nsError.code)"
                    recordingCaptureErrorCodes[key, default: 0] += 1
                }
            }
            print("[CaptureController] didFinishCaptureFor error: \(error.localizedDescription)")
        }
        // Fallback cleanups in case didCapturePhotoFor or didFinishProcessingPhoto were skipped
        releaseSensorSlot(for: resolvedSettings.uniqueID)
        releaseISPSlot(for: resolvedSettings.uniqueID)
        captureLock.withLock {
            #if DEBUG
            if captureSessionIDs[resolvedSettings.uniqueID] == recordingSessionCounter,
               let shot = shotStates[resolvedSettings.uniqueID] {
                timings.add("submitToFinish", (CACurrentMediaTime() - shot.submittedHostTime) * 1000)
            }
            #endif
            _ = captureSessionIDs.removeValue(forKey: resolvedSettings.uniqueID)
            _ = shotStates.removeValue(forKey: resolvedSettings.uniqueID)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        #if DEBUG
        let arrived = CACurrentMediaTime()
        #endif
        photoProcessingLock.lock()
        #if DEBUG
        let acquired = CACurrentMediaTime()
        #endif
        defer { photoProcessingLock.unlock() }
        let requestID = photo.resolvedSettings.uniqueID
        guard let shot = captureLock.withLock({
            activeCaptureIDs.contains(requestID) ? shotStates[requestID] : nil
        }) else { return }
        let camera = shot.camera
        let lensID = camera.uniqueID
        // Processing cannot precede sensor readout. Recover the slot even if
        // AVFoundation omitted didCapturePhotoFor for a failed capture.
        releaseSensorSlot(for: requestID)
        defer {
            releaseISPSlot(for: photo.resolvedSettings.uniqueID)
        }

        if let error {
            captureLock.withLock {
                if shot.leadInSession == recordingSessionCounter { recordingLeadInFailures.insert(requestID) }
                if captureSessionIDs[requestID] == recordingSessionCounter {
                    recordingPhotoErrors += 1
                    let nsError = error as NSError
                    let key = "photo:\(nsError.domain):\(nsError.code)"
                    recordingCaptureErrorCodes[key, default: 0] += 1
                    if let readiness = shot.readinessAtSubmission {
                        recordingFailedSubmissionReadiness[readiness, default: 0] += 1
                    }
                }
            }
            let failure = error as NSError
            let underlying = (failure.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
            let stage = captureLock.withLock {
                shot.leadInSession != nil ? "lead-in" : (captureSessionIDs[requestID] == nil ? "preview" : "recording")
            }
            print("[CaptureController] RAW request \(requestID) failed stage=\(stage): \(failure.domain) \(failure.code)\(underlying)")
            return
        }

        guard photo.isRawPhoto, let systemBuffer = photo.pixelBuffer else {
            captureLock.withLock {
                if shot.leadInSession == recordingSessionCounter { recordingLeadInFailures.insert(requestID) }
                if captureSessionIDs[requestID] == recordingSessionCounter { recordingPhotoErrors += 1 }
            }
            print("[CaptureController] Missing pixel buffer or unexpected processed photo")
            return
        }

        let photoTime = photo.timestamp
        let photoWidth = CVPixelBufferGetWidth(systemBuffer)
        let photoHeight = CVPixelBufferGetHeight(systemBuffer)
        let trackPhase = Self.supportsReadinessPacing(hardware: hardwareModel, lens: camera.deviceType)
        let recordingFrame = captureLock.withLock {
            if trackPhase, photoTime.isNumeric { latestWideExposure = photoTime.seconds }
            if captureSessionIDs[requestID] == recordingSessionCounter {
                recordingPhotoCallbacks += 1
                recordingRawWidth = photoWidth
                recordingRawHeight = photoHeight
                if photoTime.isNumeric {
                    if !firstPhotoTimestamp.isNumeric || photoTime < firstPhotoTimestamp { firstPhotoTimestamp = photoTime }
                    if !lastPhotoTimestamp.isNumeric || photoTime > lastPhotoTimestamp { lastPhotoTimestamp = photoTime }
                }
                return true
            }
            return false
        }
        // CRITICAL: copy into our pooled buffer so system can recycle systemBuffer.
        let copyStart = CACurrentMediaTime()
        var copyMethod = "unknown"
        guard let owned = copyBayerPixelBuffer(systemBuffer, recording: recordingFrame, method: &copyMethod) else {
            captureLock.withLock {
                if captureSessionIDs[requestID] == recordingSessionCounter { recordingCopyFailures += 1 }
            }
            print("[CaptureController] Failed to copy Bayer buffer")
            return
        }

        let completedCopyMethod = copyMethod
        let copyMilliseconds = (CACurrentMediaTime() - copyStart) * 1000
        let metadataStart = CACurrentMediaTime()
        // Bridge the AVFoundation metadata dictionary once per frame, then
        // share it across the calibration and exposure readers.
        let metadata = photo.metadata
        let dngMetadata = metadata["{DNG}"] as? [String: Any]

        let bufferFormat = CVPixelBufferGetPixelFormatType(owned)
        // Priority: device-model override → cached pattern → DNG metadata → OSType FourCC → session default → RGGB
        let cfa: Int32
        if let override = bayerPatternOverride {
            cfa = override
        } else if let cached = cachedCFAPattern {
            cfa = cached
        } else if let metaCFA = extractCFAPattern(from: metadata, dngMetadata: dngMetadata) {
            cfa = metaCFA
            cachedCFAPattern = metaCFA
        } else if let fromFourCC = (AVCapturePhotoOutput.isBayerRAWPixelFormat(bufferFormat) ? Self.cfaPatternOptional(forBayerFormat: bufferFormat) : nil) {
            cfa = fromFourCC
            cachedCFAPattern = fromFourCC
        } else {
            cfa = formatCFAPattern
            cachedCFAPattern = formatCFAPattern
        }
        let exif = metadata["{Exif}"] as? [String: Any]
        let metadataISO = Self.floatFromMetadata(exif?["ISOSpeedRatings"]) ??
            Self.floatFromMetadata(exif?["PhotographicSensitivity"])
        let currentISO = metadataISO.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? shot.iso
        let metadataExposure = Self.floatFromMetadata(exif?["ExposureTime"])
        let exposureDuration = metadataExposure.flatMap { $0.isFinite && $0 > 0 ? Double($0) : nil } ?? shot.exposureDuration
        let levels: (Float, Float)
        
        if let cb = cachedBlackLevel, let cw = cachedWhiteLevel, let ci = cachedISO, abs(ci - currentISO) < 1.0 {
            levels = (cb, cw)
        } else {
            levels = extractBlackWhiteLevels(from: metadata, dngMetadata: dngMetadata, pixelFormat: bufferFormat)
            cachedBlackLevel = levels.0
            cachedWhiteLevel = levels.1
            cachedISO = currentISO
        }
        
        let black = levels.0
        let white = levels.1
        let baselineExposure = Self.floatFromMetadata(dngMetadata?["BaselineExposure"]) ?? 0
        let baselineOffset = Self.floatFromMetadata(dngMetadata?["BaselineExposureOffset"]) ?? 0
        let exposureStops = baselineExposure + baselineOffset
        let baselineExposureStops = exposureStops.isFinite ? exposureStops : 0

        let lsc = cachedLSC
        let rawW = CVPixelBufferGetWidth(owned)
        let rawH = CVPixelBufferGetHeight(owned)
        let activeGainMap = extractGainMapIfNeeded(
            from: photo,
            dngMetadata: dngMetadata,
            lensID: lensID,
            cfaPattern: cfa,
            rawWidth: rawW,
            rawHeight: rawH
        )

        let activeGains = Self.clampWhiteBalanceGains(shot.gains, for: camera)
        if lastWBGains.map({
            abs($0.redGain - activeGains.redGain) >= 0.005 ||
            abs($0.greenGain - activeGains.greenGain) >= 0.005 ||
            abs($0.blueGain - activeGains.blueGain) >= 0.005
        }) ?? true {
            let values = camera.temperatureAndTintValues(for: activeGains)
            lastWBGains = activeGains
            targetKelvin = values.temperature
            targetTint = values.tint
        }
        // Keep converging to the target even after the gains stop changing.
        if let targetKelvin, let targetTint {
            cachedKelvin = (cachedKelvin ?? targetKelvin) * 0.85 + targetKelvin * 0.15
            cachedTint = (cachedTint ?? targetTint) * 0.85 + targetTint * 0.15
        }
        let smoothedKelvin = cachedKelvin
        let smoothedTint = cachedTint

        let colorMatrices = extractColorMatrices(dngMetadata: dngMetadata, kelvin: smoothedKelvin)
        if colorMatrices.bt2020 != nil {
            cachedColorMatrices = colorMatrices
        }

        let metadataMilliseconds = (CACurrentMediaTime() - metadataStart) * 1000
        let shotSessionID: UInt64 = captureLock.withLock {
            // Keep the recording association until didFinishCaptureFor,
            // which may still report a finalization error after RAW delivery.
            let id = captureSessionIDs[requestID] ?? 0
            if id > 0 && id == recordingSessionCounter {
                recordingRawFrames += 1
                recordingLastExposureSeconds = exposureDuration
                recordingCopyMethods[completedCopyMethod, default: 0] += 1
                #if DEBUG
                timings.add("submitToRAW", (arrived - shot.submittedHostTime) * 1000)
                timings.add("callbackLock", (acquired - arrived) * 1000)
                timings.add("copy", copyMilliseconds)
                if Self.interleave { timings.add(completedCopyMethod + "Copy", copyMilliseconds) }
                timings.add("metadata", metadataMilliseconds)
                #endif
                recordingCopyMilliseconds += copyMilliseconds
                recordingMaxCopyMilliseconds = max(recordingMaxCopyMilliseconds, copyMilliseconds)
                recordingMetadataMilliseconds += metadataMilliseconds
                if lastRecordingExposure.isNumeric, photoTime.isNumeric,
                   CMTimeSubtract(photoTime, lastRecordingExposure).seconds > 1.5 * minFrameInterval {
                    recordingExposureGaps += 1
                }
                if photoTime.isNumeric {
                    if !firstRecordingExposure.isNumeric || CMTimeCompare(photoTime, firstRecordingExposure) < 0 {
                        firstRecordingExposure = photoTime
                    }
                    if !lastRecordingExposure.isNumeric || CMTimeCompare(photoTime, lastRecordingExposure) > 0 {
                        lastRecordingExposure = photoTime
                    }
                }
            }
            return id
        }

        guard captureLock.withLock({ activeCaptureIDs.contains(requestID) }), lensID == device?.uniqueID else { return }
        let frameData = RawFrameData(
            pixelBuffer: owned,
            whiteBalanceGains: activeGains,
            cfaPattern: cfa,
            blackLevel: black,
            whiteLevel: white,
            pixelFormat: bufferFormat,
            lscCoefficients: lsc,
            gainMap: activeGainMap,
            iso: currentISO,
            baselineExposureStops: baselineExposureStops,
            exposureDurationSeconds: exposureDuration,
            colorMatrix: colorMatrices.bt2020 ?? cachedColorMatrices?.bt2020,
            sgamutMatrix: colorMatrices.sgamut ?? cachedColorMatrices?.sgamut,
            appleWideGamutMatrix: colorMatrices.appleWideGamut ?? cachedColorMatrices?.appleWideGamut,
            timestamp: photoTime,
            recordingSessionID: shotSessionID,
            lensID: lensID,
            kelvin: smoothedKelvin,
            tint: smoothedTint,
            isLowLatencyUltraWide: usesLowLatencyPath(for: camera)
        )

        onRawFrameData?(frameData)
    }

    private func extractColorMatrices(dngMetadata: [String: Any]?, kelvin: Float? = nil) -> (bt2020: simd_float3x3?, sgamut: simd_float3x3?, appleWideGamut: simd_float3x3?) {
        if let k = kelvin, let lastK = lastComputedMatrixKelvin, abs(k - lastK) < 25, let cached = cachedColorMatrices {
            return cached
        }

        // Standard CIE XYZ D50 to ITU-R BT.2020 (D65) matrix (CIE XYZ D65 -> BT.2020 * Bradford D50 -> D65):
        let mD50to2020 = simd_float3x3(
            SIMD3<Float>( 1.647184, -0.682664,  0.029669), // column 0
            SIMD3<Float>(-0.393683,  1.647714, -0.062927), // column 1
            SIMD3<Float>(-0.235960,  0.012817,  1.253558)  // column 2
        )

        // Standard CIE XYZ D50 to Sony S-Gamut3.Cine (D65) matrix (XYZ D65 -> S-Gamut3.Cine * Bradford D50 -> D65):
        let mD50toSGamut = simd_float3x3(
            SIMD3<Float>( 1.776877, -0.458267,  0.049283), // column 0
            SIMD3<Float>(-0.569584,  1.279227, -0.002952), // column 1
            SIMD3<Float>(-0.174344,  0.197160,  1.157947)  // column 2
        )

        // CIE XYZ D50 -> Apple Wide Gamut (D65), derived from the Apple Log 2
        // profile primaries and the same Bradford adaptation used above.
        let mD50toAppleWideGamut = simd_float3x3(
            SIMD3<Float>( 1.661564, -0.582667,  0.026745),
            SIMD3<Float>(-0.516901,  1.410576,  0.014736),
            SIMD3<Float>(-0.103427,  0.183355,  1.162852)
        )

        // Standard CIE XYZ D65 to ITU-R BT.2020 matrix (stored column-major):
        let mXYZto2020 = simd_float3x3(
            SIMD3<Float>( 1.716651, -0.666684,  0.017640),
            SIMD3<Float>(-0.355671,  1.616481, -0.042771),
            SIMD3<Float>(-0.253366,  0.015769,  0.942103)
        )

        // Standard CIE XYZ D65 to Sony S-Gamut3.Cine matrix (stored column-major):
        let mXYZtoSGamut = simd_float3x3(
            SIMD3<Float>( 1.846779, -0.444153,  0.040855),
            SIMD3<Float>(-0.525986,  1.259443,  0.015641),
            SIMD3<Float>(-0.210545,  0.149400,  0.868207)
        )

        // CIE XYZ D65 -> Apple Wide Gamut, from Apple Wide Gamut primaries.
        let mXYZtoAppleWideGamut = simd_float3x3(
            SIMD3<Float>( 1.726844, -0.570496,  0.017715),
            SIMD3<Float>(-0.475386,  1.386473,  0.032715),
            SIMD3<Float>(-0.152336,  0.143022,  0.872724)
        )

        // Priority 1: DNG ForwardMatrix (Dual-Illuminant Interpolation between Standard Light A ~2856K and D65 ~6504K)
        let fm1Vals: [Float]?
        let fm2Vals: [Float]?
        let dngDict: [String: Any]?
        if let c1 = cachedFM1, let c2 = cachedFM2 {
            fm1Vals = c1
            fm2Vals = c2
            dngDict = nil
        } else {
            dngDict = dngMetadata
            if let dng = dngDict {
                if cachedFM1 == nil {
                    let fm1Raw = dng["ForwardMatrix1"] as? [Any]
                    cachedFM1 = fm1Raw.flatMap(Self.parseMatrixFloats)
                }
                if cachedFM2 == nil {
                    let fm2Raw = dng["ForwardMatrix2"] as? [Any]
                    cachedFM2 = fm2Raw.flatMap(Self.parseMatrixFloats)
                }
            }
            fm1Vals = cachedFM1
            fm2Vals = cachedFM2
        }

        var finalFMVals: [Float]? = nil
        if let fm1Vals, let fm2Vals, let kelvin {
            // DNG spec interpolation based on correlated color temperature
            let t1: Float = 2856.0
            let t2: Float = 6504.0
            let t = simd_clamp(kelvin, 2000.0, 10000.0)
            let g = simd_clamp((1.0 / t - 1.0 / t2) / (1.0 / t1 - 1.0 / t2), 0.0, 1.0)
            var blended = [Float](repeating: 0, count: 9)
            for i in 0..<9 {
                blended[i] = g * fm1Vals[i] + (1.0 - g) * fm2Vals[i]
            }
            finalFMVals = blended
        } else {
            finalFMVals = fm2Vals ?? fm1Vals
        }

        if let fmVals = finalFMVals, fmVals.count == 9 {
            let fmMatrix = simd_float3x3(
                SIMD3<Float>(fmVals[0], fmVals[3], fmVals[6]), // column 0
                SIMD3<Float>(fmVals[1], fmVals[4], fmVals[7]), // column 1
                SIMD3<Float>(fmVals[2], fmVals[5], fmVals[8])  // column 2
            )
            if abs(fmMatrix.determinant) > 1e-5 {
                // A DNG ForwardMatrix already maps white-balanced camera RGB to
                // XYZ D50. Do not normalize its rows: that alters calibrated hue
                // and exposure relationships.
                let camTo2020 = mD50to2020 * fmMatrix
                let camToSGamut = mD50toSGamut * fmMatrix
                let camToAppleWideGamut = mD50toAppleWideGamut * fmMatrix
                lastComputedMatrixKelvin = kelvin
                let result = (camTo2020, camToSGamut, camToAppleWideGamut)
                cachedColorMatrices = result
                return result
            }
        }

        // Priority 2: DNG ColorMatrix2 (D65) or ColorMatrix1 (Standard Light A).
        // ColorMatrix maps XYZ D65 to raw (un-white-balanced) camera native RGB.
        // To apply to white-balanced camera RGB, we must invert ColorMatrix and multiply
        // by the inverse of the sensor's native D65 white-balance gains D^-1.
        let dng = dngDict ?? dngMetadata
        let cmRaw = (dng?["ColorMatrix2"] as? [Any]) ?? (dng?["ColorMatrix1"] as? [Any])
        if let cm = cmRaw, let cmVals = Self.parseMatrixFloats(cm), cmVals.count == 9 {
            let cmMatrix = simd_float3x3(
                SIMD3<Float>(cmVals[0], cmVals[3], cmVals[6]), // column 0
                SIMD3<Float>(cmVals[1], cmVals[4], cmVals[7]), // column 1
                SIMD3<Float>(cmVals[2], cmVals[5], cmVals[8])  // column 2
            )
            guard abs(cmMatrix.determinant) > 1e-5 else { return (nil, nil, nil) }

            // Compute sensor native white balance under D65:
            let d65White = SIMD3<Float>(0.95047, 1.00000, 1.08883)
            let rawWhite = cmMatrix * d65White
            let wbR = rawWhite.y / max(rawWhite.x, 1e-4)
            let wbB = rawWhite.y / max(rawWhite.z, 1e-4)
            let dInv = simd_float3x3(
                SIMD3<Float>(1.0 / wbR, 0, 0),
                SIMD3<Float>(0, 1.0, 0),
                SIMD3<Float>(0, 0, 1.0 / wbB)
            )
            let camToXYZ = cmMatrix.inverse * dInv

            let camTo2020 = mXYZto2020 * camToXYZ
            let camToSGamut = mXYZtoSGamut * camToXYZ
            let camToAppleWideGamut = mXYZtoAppleWideGamut * camToXYZ
            lastComputedMatrixKelvin = kelvin
            let result = (camTo2020, camToSGamut, camToAppleWideGamut)
            cachedColorMatrices = result
            return result
        }

        return cachedColorMatrices ?? (nil, nil, nil)
    }

    private static func parseMatrixFloats(_ raw: [Any]) -> [Float]? {
        var vals = [Float]()
        for item in raw {
            if let f = floatFromAny(item) { vals.append(f) }
        }
        return vals.count == 9 ? vals : nil
    }

    static func clampWhiteBalanceGains(_ gains: AVCaptureDevice.WhiteBalanceGains, for device: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        let maxGain = device.maxWhiteBalanceGain
        let r = gains.redGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.redGain))
        let g = gains.greenGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.greenGain))
        let b = gains.blueGain.isNaN ? 1.0 : max(1.0, min(maxGain, gains.blueGain))
        return AVCaptureDevice.WhiteBalanceGains(redGain: r, greenGain: g, blueGain: b)
    }

    private func extractBlackWhiteLevels(from metadata: [String: Any], dngMetadata: [String: Any]?, pixelFormat: OSType) -> (Float, Float) {
        let fullScale: Float = 65535.0
        var blackRaw: Float = 0
        
        // Dynamically guess fallback based on format, in case metadata fails
        var whiteRaw: Float = 16383 // Assume 14-bit
        if pixelFormat == kCVPixelFormatType_14Bayer_RGGB || pixelFormat == kCVPixelFormatType_14Bayer_GRBG ||
           pixelFormat == kCVPixelFormatType_14Bayer_GBRG || pixelFormat == kCVPixelFormatType_14Bayer_BGGR {
            whiteRaw = 16383
        } else {
            // If it's a 10 or 12 bit bayer format (or custom), fallback appropriately (though iOS prefers 14)
            // But realistically, if DNG metadata exists, it overrides this anyway.
        }

        if let dng = dngMetadata {
            if let bl = Self.floatFromMetadata(dng["BlackLevel"]) {
                blackRaw = bl
            } else if let bls = dng["BlackLevel"] as? [Any], let first = Self.floatFromAny(bls.first) {
                blackRaw = first
            }
            if let wl = Self.floatFromMetadata(dng["WhiteLevel"]) {
                whiteRaw = wl
            } else if let wls = dng["WhiteLevel"] as? [Any], let first = Self.floatFromAny(wls.first) {
                whiteRaw = first
            }
        }

        if blackRaw == 0, let tiff = metadata["{TIFF}"] as? [String: Any],
           let bl = Self.floatFromMetadata(tiff["BlackLevel"]) {
            blackRaw = bl
        }

        if blackRaw == 0, let cb = cachedBlackLevel {
            blackRaw = cb * fullScale
        }
        if whiteRaw == 16383, let cw = cachedWhiteLevel {
            whiteRaw = cw * fullScale
        }

        let black = max(0, blackRaw / fullScale)
        var white = whiteRaw / fullScale
        if white <= black + 1e-6 {
            white = 16383.0 / fullScale
        }
        return (black, white)
    }

    private static func floatFromMetadata(_ value: Any?) -> Float? {
        floatFromAny(value)
    }

    private static func floatFromAny(_ value: Any?) -> Float? {
        switch value {
        case let f as Float: return f
        case let d as Double: return Float(d)
        case let i as Int: return Float(i)
        case let n as NSNumber: return n.floatValue
        case let str as String:
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let direct = Float(trimmed) { return direct }
            let parts = trimmed.split(separator: "/")
            if parts.count == 2, let num = Float(parts[0]), let den = Float(parts[1]), abs(den) > 1e-6 {
                return num / den
            }
            return nil
        case let arr as [Any]: return floatFromAny(arr.first)
        default: return nil
        }
    }

    private func extractCFAPattern(from metadata: [String: Any], dngMetadata: [String: Any]?) -> Int32? {
        let cfaArray: [Int]? = {
            if let dng = dngMetadata { return Self.intArray(from: dng["CFAPattern"]) }
            if let tiff = metadata["{TIFF}"] as? [String: Any] { return Self.intArray(from: tiff["CFAPattern"]) }
            if let exif = metadata["{Exif}"] as? [String: Any] { return Self.intArray(from: exif["CFAPattern"]) }
            return nil
        }()
        guard let pattern = cfaArray, pattern.count >= 4 else { return nil }
        let p4 = Array(pattern.prefix(4))
        if p4 == [0, 1, 1, 2] { return 0 }
        if p4 == [1, 0, 2, 1] { return 1 }
        if p4 == [1, 2, 0, 1] { return 2 }
        if p4 == [2, 1, 1, 0] { return 3 }
        return nil
    }

    private static func intArray(from value: Any?) -> [Int]? {
        switch value {
        case let arr as [Int]: return arr
        case let arr as [NSNumber]: return arr.map { $0.intValue }
        case let arr as [Any]: return arr.compactMap { ($0 as? NSNumber)?.intValue ?? ($0 as? Int) }
        case let data as Data: return data.map { Int($0) }
        default: return nil
        }
    }
}

// MARK: - Audio delegate

extension CaptureController: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return }
        let accepted = captureLock.withLock {
            guard audioInputAttached, audioDeliveryEnabled else { return false }
            latestAudioFormat = format
            latestAudioFormatHostTime = CACurrentMediaTime()
            return true
        }
        guard accepted else { return }
        onAudioSample?(sampleBuffer)
    }
}

// MARK: - FourCC helpers

private func fourCC(_ type: OSType) -> String {
    fourCCString(type)
}

private func fourCCString(_ type: OSType) -> String {
    let chars: [UInt8] = [
        UInt8((type >> 24) & 0xFF),
        UInt8((type >> 16) & 0xFF),
        UInt8((type >> 8) & 0xFF),
        UInt8(type & 0xFF)
    ]
    let s = String(bytes: chars, encoding: .ascii) ?? String(type)
    return "'\(s)' (0x\(String(type, radix: 16)))"
}
