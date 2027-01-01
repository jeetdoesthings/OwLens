import AVFoundation
import CoreVideo
import VideoToolbox
import QuartzCore
import UIKit

enum AudioCodecOption: String, CaseIterable, Identifiable, Sendable {
    case aac
    case pcm

    var id: String { rawValue }
    var displayName: String { self == .aac ? "AAC" : "PCM" }
}

/// Fixed-capacity FIFO. The writer lock serializes access. Pop releases the
/// packet immediately without moving later packets during encoder stalls.
struct AudioPacketQueue<Packet> {
    private var slots: [Packet?]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        slots = Array(repeating: nil, count: capacity)
    }

    var isFull: Bool { count == slots.count }
    var first: Packet? { slots[head] }

    mutating func append(_ packet: Packet) {
        precondition(!isFull)
        slots[(head + count) % slots.count] = packet
        count += 1
    }

    @discardableResult
    mutating func popFirst() -> Packet? {
        guard count > 0 else { return nil }
        let packet = slots[head]
        slots[head] = nil
        head = (head + 1) % slots.count
        count -= 1
        return packet
    }

    mutating func removeAll() {
        while count > 0 { popFirst() }
    }
}

/// AVAssetWriter — video + optional AAC or native PCM at a constant 24 fps.
///
/// Capture often delivers fewer real RAW frames than target. We still write a
/// true CFR timeline: missing slots **hold the last real frame**.
/// Result: file reports 24 fps with a wall-clock-aligned timeline.
final class VideoWriter: @unchecked Sendable {
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var metadataInput: AVAssetWriterInput?
    private var metadataFormatDesc: CMFormatDescription?
    let gyroRecorder = GyroMotionRecorder()
    private var hevc422: HEVC422Encoder?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var frameCount: Int64 = 0
    private var realFrameCount: Int64 = 0
    private var lastWrittenSlot: Int64 = -1
    private var width: Int = 0
    private var height: Int = 0
    private let targetFPS = CaptureFrameRate.fps24.rawValue
    private let frameDuration = CMTime(value: 1, timescale: 24)
    private var captureClock: CMClock?
    private var sessionStartTime: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastAudioEndPTS: CMTime = .invalid
    private var hasStartedSession = false
    private var hasStartedWriterTimeline = false
    private var lastPixelBuffer: CVPixelBuffer?
    // Bound both packet count and duration for short PCM packets.
    private var pendingAudioBuffers = AudioPacketQueue<CMSampleBuffer>(capacity: 1024)
    private let maxPendingAudioSeconds = 3.0
    private var prerollAudioBuffers = AudioPacketQueue<CMSampleBuffer>(capacity: 256)
    private var timings: [CMSampleTimingInfo] = []
    /// The codec the writer actually accepted. This can differ from the requested
    /// codec when VideoToolbox declines ProRes and we fall back to HEVC.
    private(set) var activeCodec: VideoCodecOption = .hevc
    private var expectedPixelFormat: OSType = 0
    private let lock = NSLock()

    var onLowDiskSpace: (@Sendable () -> Void)?
    var onWriterFailure: (@Sendable (String) -> Void)?
    private var didReportWriterFailure = false
    var isRecording = false
    private var isFinalizing = false
    private(set) var droppedFrames: Int = 0
    private var backpressureEvents = 0
    private var slotCollisionDrops = 0
    private var audioDrops = 0
    private var encodedAudioChannels = 0
    private var selectedAudioCodec: AudioCodecOption?
    private var pcmFormat: CMFormatDescription?
    private var writtenPCMFormat: CapturedAudioFormat?
    private var writtenAudioPackets = 0
    struct CapturedAudioFormat: Hashable {
        let channels: UInt32
        let rate: Double
        let bits: UInt32
        let flags: AudioFormatFlags
        let bytesPerFrame: UInt32
        init(_ description: AudioStreamBasicDescription) {
            channels = description.mChannelsPerFrame
            rate = description.mSampleRate
            bits = description.mBitsPerChannel
            flags = description.mFormatFlags
            bytesPerFrame = description.mBytesPerFrame
        }
        var label: String {
            let sampleType = flags & kAudioFormatFlagIsFloat != 0 ? "float" : "integer"
            return "\(channels)ch/\(rate)Hz/\(bits)bit \(sampleType)"
        }
    }
    private var capturedAudioFormats: [CapturedAudioFormat: Int] = [:]
    private let maxRecoverableGapSlots: Int64 = 48

    /// Whether the writer is ready to accept a new frame without backpressure dropping.
    /// Check before queuing BGRA conversion + append.
    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRecording && (videoInput?.isReadyForMoreMediaData ?? false)
    }

    struct RecordingProgress {
        let duration: Double
        let uniqueFrames: Int64

        // Cumulative fresh frames per timeline second, including sub-second clips.
        var uniqueFPS: Double? {
            guard duration > 0, duration.isFinite else { return nil }
            return Double(uniqueFrames) / duration
        }
    }

    var recordingProgress: RecordingProgress {
        lock.lock()
        defer { lock.unlock() }
        return RecordingProgress(duration: hasStartedSession ? Double(frameCount) / targetFPS : 0,
                                 uniqueFrames: realFrameCount)
    }

    func recordingPerformanceSummary() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        let duration = Double(frameCount) / targetFPS
        return [
            "timelineFrames": String(frameCount),
            "uniqueFrames": String(realFrameCount),
            "heldFrames": String(frameCount - realFrameCount),
            "uniqueFPS": String(RecordingProgress(duration: duration, uniqueFrames: realFrameCount).uniqueFPS ?? 0),
            "durationSeconds": String(duration),
            "writerDrops": String(droppedFrames),
            "slotCollisionDrops": String(slotCollisionDrops),
            "backpressureEvents": String(backpressureEvents),
            "audioDrops": String(audioDrops),
            "audioOutputChannels": String(selectedAudioCodec == .pcm ? Int(writtenPCMFormat?.channels ?? 0) : encodedAudioChannels),
            "audioOutputCodec": selectedAudioCodec?.displayName ?? "off",
            "audioOutputSampleRate": selectedAudioCodec == .pcm ? String(writtenPCMFormat?.rate ?? 0) : (encodedAudioChannels > 0 ? "48000" : "0"),
            "audioOutputBitDepth": selectedAudioCodec == .pcm ? String(writtenPCMFormat?.bits ?? 0) : "n/a",
            "audioOutputPCMFormat": writtenPCMFormat?.label ?? "n/a",
            "audioWrittenPackets": String(writtenAudioPackets),
            "audioInputFormats": capturedAudioFormats.map { "\($0.key.label): \($0.value) packets" }.sorted().joined(separator: ", ")
        ]
    }

    static func movieTransform(portrait: Bool, height: Int) -> CGAffineTransform {
        portrait ? CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) : .identity
    }

    func start(
        outputURL: URL,
        width: Int,
        height: Int,
        bitrate: Int = 100_000_000,
        captureClock: CMClock?,
        includeAudio: Bool = true,
        audioChannels: Int = 2,
        audioCodec: AudioCodecOption = .aac,
        audioSourceFormat: CMFormatDescription? = nil,
        curveType: LogCurveType = .sLog3Cine,
        codec: VideoCodecOption = .hevc,
        prefer422: Bool = false,
        orientation: UIInterfaceOrientation = .landscapeRight
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRecording, !isFinalizing else {
            throw NSError(domain: "OwLens", code: 100, userInfo: [NSLocalizedDescriptionKey: "A recording is already active or finalizing"])
        }
        guard !FileManager.default.fileExists(atPath: outputURL.path) else {
            throw NSError(domain: "OwLens", code: 104, userInfo: [NSLocalizedDescriptionKey: "Recording file already exists"])
        }

        let fps = targetFPS
        let allowFrameReordering = DeviceCapabilities.chipTier(
            for: DeviceCapabilities.hardwareMachineIdentifier()
        ) != .a14

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        var didStart = false
        defer {
            if !didStart {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: outputURL)
            }
        }
        self.width = width
        self.height = height
        self.captureClock = captureClock

        var videoSettings: [String: Any] = [
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]

        if codec == .proRes422 || codec == .proRes422HQ {
            videoSettings[AVVideoCodecKey] = codec.avCodecType
        } else {
            let profileLevel: String
            switch curveType {
            case .linear:
                profileLevel = kVTProfileLevel_HEVC_Main_AutoLevel as String
            case .appleLog2, .sLog3Cine:
                profileLevel = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }

            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                kVTCompressionPropertyKey_ProfileLevel as String: profileLevel,
                kVTCompressionPropertyKey_RealTime as String: true as NSNumber,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoAverageNonDroppableFrameRateKey: Int(fps),
                // Restore the lower-latency encode path on A14, where the RAW
                // burst and the encoder compete for real-time throughput.
                AVVideoMaxKeyFrameIntervalKey: Int(fps * 2),
                AVVideoAllowFrameReorderingKey: allowFrameReordering as NSNumber
            ]
            videoSettings[AVVideoCodecKey] = AVVideoCodecType.hevc
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }

        switch curveType {
        case .linear:
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_Linear,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .appleLog2, .sLog3Cine:
            // AVAssetWriterInput strictly requires AVVideoTransferFunctionKey to be one of:
            // [ITU_R_2100_HLG, IEC_sRGB, SMPTE_ST_2084_PQ, Linear, ITU_R_709_2].
            // Passing custom or log transfer functions causes an NSInvalidArgumentException crash.
            // For log profiles, omitting
            // AVVideoColorPropertiesKey allows VideoToolbox to derive the exact 10-bit color
            // primaries, matrix, and Apple Log transfer function metadata directly from the
            // propagated CVPixelBuffer attachments (kCVImageBufferLogTransferFunctionKey).
            break
        }

        var resolvedCodec = codec
        let use422 = prefer422 && codec == .hevc && curveType != .linear
        var vInput = AVAssetWriterInput(mediaType: .video, outputSettings: use422 ? nil : videoSettings)
        let encoder = use422 ? try HEVC422Encoder(width: width, height: height, bitrate: bitrate, input: vInput) : nil
        vInput.expectsMediaDataInRealTime = true
        vInput.mediaTimeScale = CMTimeScale(fps * 1000)
        // Keep native Bayer dimensions and chroma sampling. The track matrix
        // rotates playback clockwise once, fixed for the duration of this take.
        let transform = Self.movieTransform(portrait: orientation == .portrait, height: height)
        vInput.transform = transform

        // Match the selected encoder directly to the Metal output planes.
        let isProRes = (resolvedCodec == .proRes422 || resolvedCodec == .proRes422HQ)
        var pixelFormatType: OSType
        if isProRes || use422 {
            pixelFormatType = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        } else if curveType == .linear {
            pixelFormatType = kCVPixelFormatType_32BGRA
        } else {
            pixelFormatType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }

        var adaptor: AVAssetWriterInputPixelBufferAdaptor? = use422 ? nil : AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormatType,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ])

        // Hardware ProRes encoder on iOS only supports 16:9 standard broadcast resolutions (1080p).
        // If writer.canAdd rejects ProRes, gracefully fall back to 10-bit HEVC so recording never fails.
        if !writer.canAdd(vInput) && (resolvedCodec == .proRes422 || resolvedCodec == .proRes422HQ) {
            print("[VideoWriter] ProRes (\(resolvedCodec.displayName)) rejected by VideoToolbox for \(width)x\(height). Falling back to HEVC 10-bit.")
            resolvedCodec = .hevc
            let profileLevel: String
            switch curveType {
            case .linear:
                profileLevel = kVTProfileLevel_HEVC_Main_AutoLevel as String
            case .appleLog2, .sLog3Cine:
                profileLevel = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }
            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                kVTCompressionPropertyKey_ProfileLevel as String: profileLevel,
                kVTCompressionPropertyKey_RealTime as String: true as NSNumber,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoAverageNonDroppableFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps * 2),
                AVVideoAllowFrameReorderingKey: allowFrameReordering as NSNumber
            ]
            var fallbackSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: compression
            ]
            if curveType == .linear {
                fallbackSettings[AVVideoColorPropertiesKey] = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_Linear,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            }
            let fallbackInput = AVAssetWriterInput(mediaType: .video, outputSettings: fallbackSettings)
            fallbackInput.expectsMediaDataInRealTime = true
            fallbackInput.mediaTimeScale = CMTimeScale(fps * 1000)
            fallbackInput.transform = transform
            let fallbackPixelFormat = (curveType == .linear) ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            let fallbackAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: fallbackInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: fallbackPixelFormat,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
                ])
            vInput = fallbackInput
            adaptor = fallbackAdaptor
            pixelFormatType = fallbackPixelFormat
        }

        guard writer.canAdd(vInput) else {
            throw NSError(domain: "RawLogCam", code: 10, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input (\(resolvedCodec.displayName))"])
        }
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if includeAudio {
            let input: AVAssetWriterInput
            switch audioCodec {
            case .aac:
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aacSettings(channels: audioChannels))
            case .pcm:
                // MOV supports passthrough PCM. Let the first actual packet
                // establish the format: a preview hint may be stale after
                // an orientation or route change. No audio converter is used.
                if let audioSourceFormat, let format = Self.nativePCMFormat(audioSourceFormat) {
                    print("[VideoWriter] Preview PCM format: \(format.label)")
                }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            }
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw NSError(domain: "OwLens", code: 105, userInfo: [NSLocalizedDescriptionKey: "Cannot configure the requested audio track"])
            }
            writer.add(input)
            aInput = input
        }

        // Gyroflow motion logging & embedded CAMM metadata track
        self.metadataFormatDesc = nil
        var formatDesc: CMFormatDescription?
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.google.camm",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_RawData as String
        ]
        let metaStatus = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &formatDesc
        )
        var mInput: AVAssetWriterInput?
        if metaStatus == noErr, let formatDesc {
            let meta = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: formatDesc)
            meta.expectsMediaDataInRealTime = true
            if writer.canAdd(meta) {
                writer.add(meta)
                mInput = meta
                self.metadataFormatDesc = formatDesc
            }
        }

        writer.metadata = Self.makeMetadataItems(curveType: curveType, codec: resolvedCodec, fps: fps, width: width, height: height)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "RawLogCam", code: 11, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed to start"])
        }
        didStart = true
        gyroRecorder.start(orientation: orientation, fps: fps)

        self.assetWriter = writer
        self.activeCodec = resolvedCodec
        self.expectedPixelFormat = pixelFormatType
        self.videoInput = vInput
        self.audioInput = aInput
        self.metadataInput = mInput
        self.hevc422 = encoder
        self.pixelBufferAdaptor = adaptor
        self.frameCount = 0
        self.realFrameCount = 0
        self.lastWrittenSlot = -1
        self.droppedFrames = 0
        self.backpressureEvents = 0
        self.slotCollisionDrops = 0
        self.audioDrops = 0
        self.selectedAudioCodec = includeAudio ? audioCodec : nil
        self.encodedAudioChannels = includeAudio && audioCodec == .aac ? max(1, min(2, audioChannels)) : 0
        self.pcmFormat = nil
        self.writtenPCMFormat = nil
        self.writtenAudioPackets = 0
        self.capturedAudioFormats.removeAll(keepingCapacity: true)
        self.sessionStartTime = .invalid
        self.lastVideoPTS = .invalid
        self.lastAudioEndPTS = .invalid
        self.hasStartedSession = false
        self.hasStartedWriterTimeline = false
        self.lastPixelBuffer = nil
        self.prerollAudioBuffers.removeAll()
        self.pendingAudioBuffers.removeAll()
        self.lastDiskCheckTime = 0
        self.cachedHasSpace = true
        self.didReportWriterFailure = false
        self.isRecording = true

        print("[VideoWriter] CFR \(Int(fps))fps \(width)x\(height) codec=\(resolvedCodec.displayName) bitrate=\(bitrate) orientation=\(orientation.rawValue)")
    }

    static func aacSettings(channels: Int) -> [String: Any] {
        let count = max(1, min(2, channels))
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: count,
            AVEncoderBitRateKey: count == 2 ? 256_000 : 128_000
        ]
    }

    /// Only capture-delivered LPCM with a valid precision/rate is eligible for
    /// passthrough. MOV receives the existing sample data, not a synthetic
    /// 24-bit or resampled 48 kHz version of that data.
    static func nativePCMFormat(_ description: CMFormatDescription) -> CapturedAudioFormat? {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0, asbd.mBitsPerChannel > 0,
              asbd.mBytesPerFrame > 0 else { return nil }
        return CapturedAudioFormat(asbd)
    }

    private func appendAudioPacketLocked(_ buffer: CMSampleBuffer, to input: AVAssetWriterInput) -> Bool {
        guard input.append(buffer) else { return false }
        writtenAudioPackets += 1
        if selectedAudioCodec == .pcm, writtenPCMFormat == nil,
           let description = CMSampleBufferGetFormatDescription(buffer) {
            writtenPCMFormat = Self.nativePCMFormat(description)
        }
        return true
    }

    private func reportFailureLocked() {
        guard !didReportWriterFailure, let writer = assetWriter,
              writer.status == .failed || writer.status == .cancelled else { return }
        didReportWriterFailure = true
        onWriterFailure?(writer.error?.localizedDescription ?? "Video encoder stopped unexpectedly")
    }

    private func reportCaptureStallLocked() {
        guard !didReportWriterFailure else { return }
        didReportWriterFailure = true
        onWriterFailure?("Capture stalled for more than two seconds; saved the contiguous video recorded so far.")
    }

    /// PCM packet duration expressed in the capture clock. AudioDataOutput
    /// delivers PCM, so count samples rather than estimating fractions of packets.
    static func audioEndTime(_ buffer: CMSampleBuffer) -> CMTime {
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard pts.isNumeric,
              let rate = audioSampleRate(buffer) else { return .invalid }
        return CMTimeAdd(pts, CMTime(value: Int64(CMSampleBufferGetNumSamples(buffer)), timescale: rate))
    }

    private static func audioSampleRate(_ buffer: CMSampleBuffer) -> CMTimeScale? {
        guard let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mSampleRate <= Double(Int32.max),
              asbd.mSampleRate.rounded() == asbd.mSampleRate else { return nil }
        return CMTimeScale(asbd.mSampleRate)
    }

    /// Select only whole PCM samples inside the half-open interval [start, end).
    /// No timestamp rebasing or time stretching is performed here.
    static func trimAudioBuffer(_ source: CMSampleBuffer, start: CMTime? = nil, end: CMTime? = nil) -> CMSampleBuffer? {
        let pts = CMSampleBufferGetPresentationTimeStamp(source)
        let count = CMSampleBufferGetNumSamples(source)
        guard pts.isNumeric, count > 0, let rate = audioSampleRate(source) else { return nil }
        var lower = 0
        var upper = count
        if let start, start.isNumeric, start > pts {
            let offset = CMTimeConvertScale(CMTimeSubtract(start, pts), timescale: rate, method: .roundTowardPositiveInfinity)
            guard offset.isNumeric else { return nil }
            lower = Int(min(Int64(count), max(0, offset.value)))
        }
        if let end, end.isNumeric {
            let offset = CMTimeConvertScale(CMTimeSubtract(end, pts), timescale: rate, method: .roundTowardNegativeInfinity)
            guard offset.isNumeric else { return nil }
            upper = Int(min(Int64(count), max(0, offset.value)))
        }
        guard upper > lower else { return nil }
        if lower == 0 && upper == count { return source }
        var result: CMSampleBuffer?
        guard CMSampleBufferCopySampleBufferForRange(
            allocator: kCFAllocatorDefault, sampleBuffer: source,
            sampleRange: CFRange(location: lower, length: upper - lower),
            sampleBufferOut: &result
        ) == noErr else { return nil }
        return result
    }

    private func drainPendingAudioBuffersLocked(trimFinalBuffer: Bool = false) {
        guard let input = audioInput, lastVideoPTS.isNumeric else { return }
        let videoEnd = CMTimeAdd(lastVideoPTS, frameDuration)
        while let buffer = pendingAudioBuffers.first {
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let end = Self.audioEndTime(buffer)
            guard end.isNumeric else {
                audioDrops += 1
                pendingAudioBuffers.popFirst()
                continue
            }
            if pts >= videoEnd { break }
            if end > videoEnd {
                guard trimFinalBuffer, input.isReadyForMoreMediaData else { break }
                if let trimmed = Self.trimAudioBuffer(buffer, end: videoEnd) {
                    if appendAudioPacketLocked(trimmed, to: input) { pendingAudioBuffers.popFirst() }
                } else {
                    pendingAudioBuffers.popFirst()
                }
                break
            }
            guard input.isReadyForMoreMediaData, appendAudioPacketLocked(buffer, to: input) else { break }
            pendingAudioBuffers.popFirst()
        }
    }

    private func drainPrerollAudioBuffersLocked() {
        while let buffer = prerollAudioBuffers.popFirst() {
            _ = enqueueRetimedAudioLocked(buffer)
        }
    }

    private var lastDiskCheckTime: CFTimeInterval = 0
    private var cachedHasSpace = true

    private func hasSufficientDiskSpace() -> Bool {
        let now = CACurrentMediaTime()
        if now - lastDiskCheckTime < 1.0 {
            return cachedHasSpace
        }
        lastDiskCheckTime = now
        guard let outputURL = assetWriter?.outputURL else { return true }
        do {
            let values = try outputURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let available = values.volumeAvailableCapacityForImportantUsage {
                // If less than 500 MB left, notify handler to stop recording safely and refuse further frames
                if available <= 500 * 1024 * 1024 {
                    onLowDiskSpace?()
                    cachedHasSpace = false
                    return false
                }
                cachedHasSpace = true
                return true
            }
        } catch {}
        cachedHasSpace = true
        return true
    }

    private func submitVideoLocked(_ buffer: CVPixelBuffer, withPresentationTime pts: CMTime) -> Bool {
        if let hevc422 {
            guard hevc422.append(buffer, pts: pts) else {
                if !didReportWriterFailure {
                    didReportWriterFailure = true
                    onWriterFailure?("HEVC 4:2:2 could not keep up. Try 4:2:0.")
                }
                return false
            }
            return true
        }
        return pixelBufferAdaptor?.append(buffer, withPresentationTime: pts) ?? false
    }

    /// Fill missing CFR slots by holding the previous frame.
    @discardableResult
    func appendFrame(pixelBuffer: CVPixelBuffer, captureTime: CMTime) -> Bool {
        lock.lock()
        defer { reportFailureLocked(); lock.unlock() }

        guard isRecording, !didReportWriterFailure, captureTime.isNumeric,
              pixelBufferAdaptor != nil || hevc422 != nil,
              let input = videoInput,
              hasSufficientDiskSpace() else {
            droppedFrames += 1
            return false
        }

        let pbW = CVPixelBufferGetWidth(pixelBuffer)
        let pbH = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if pbW != width || pbH != height || pixelFormat != expectedPixelFormat {
            print("[VideoWriter] Rejecting frame: got \(pbW)x\(pbH) format=\(pixelFormat), expected \(width)x\(height) format=\(expectedPixelFormat) for \(activeCodec.displayName)")
            droppedFrames += 1
            return false
        }

        // Metal attaches the selected profile before submission. Log buffers
        // intentionally omit standard primaries, so their absence is valid.
        if !hasStartedSession {
            // VideoToolbox initialization on Frame 0 can take 10-30ms.
            // Patient spin-wait (up to 150ms) ensures Frame 0 is NEVER dropped.
            if !input.isReadyForMoreMediaData { backpressureEvents += 1 }
            var spinAttempts = 0
            while !input.isReadyForMoreMediaData && spinAttempts < 50 {
                lock.unlock()
                usleep(3000) // 3ms sleep outside lock
                lock.lock()
                guard isRecording, !didReportWriterFailure, videoInput === input else {
                    droppedFrames += 1
                    return false
                }
                spinAttempts += 1
            }

            guard input.isReadyForMoreMediaData else {
                print("[VideoWriter] VideoToolbox not ready for Frame 0 after 150ms")
                droppedFrames += 1
                return false
            }

            if !hasStartedWriterTimeline {
                assetWriter?.startSession(atSourceTime: .zero)
                hasStartedWriterTimeline = true
            }
            let firstPTS = CMTime(value: 0, timescale: frameDuration.timescale)
            guard submitVideoLocked(pixelBuffer, withPresentationTime: firstPTS) else {
                print("[VideoWriter] Failed to append Frame 0 to pixelBufferAdaptor: \(String(describing: assetWriter?.error))")
                droppedFrames += 1
                return false
            }

            // Frame 0 successfully committed at PTS .zero!
            hasStartedSession = true
            sessionStartTime = captureTime
            lastVideoPTS = firstPTS
            lastWrittenSlot = 0
            frameCount = 1
            realFrameCount = 1
            lastPixelBuffer = pixelBuffer

            if let captureClock {
                let hostTime = CMSyncConvertTime(captureTime, from: captureClock, to: CMClockGetHostTimeClock())
                if hostTime.isNumeric {
                    gyroRecorder.anchorSession(startHostTime: hostTime.seconds)
                }
            }
            appendGyroMetadataLocked(elapsedSeconds: 0)

            // DRAIN PREROLL AUDIO NOW: Video Frame 0 is committed at PTS .zero, so audio begins precisely at .zero
            drainPrerollAudioBuffersLocked()
            drainPendingAudioBuffersLocked()
            return true
        }

        let elapsed = CMTimeSubtract(captureTime, sessionStartTime)
        guard elapsed.isNumeric else {
            droppedFrames += 1
            return false
        }
        let targetSlot = CMTimeConvertScale(elapsed, timescale: frameDuration.timescale,
                                            method: .roundHalfAwayFromZero).value

        // If targetSlot has already been written, this frame is an intra-slot burst/duplicate.
        // Drop it so subsequent frames are NEVER shifted forward in time.
        if targetSlot <= lastWrittenSlot {
            droppedFrames += 1
            slotCollisionDrops += 1
            return false
        }
        // Don't lock the writer into an unbounded duplicate-frame catch-up
        // after a camera interruption or severe processing stall.
        guard targetSlot - lastWrittenSlot <= maxRecoverableGapSlots else {
            droppedFrames += 1
            reportCaptureStallLocked()
            return false
        }

        // Drain any pending audio buffers now that video input might have made room
        drainPendingAudioBuffersLocked()

        // VideoToolbox backpressure handling:
        // Hardware encoder occasionally takes 1-4ms to complete a GOP slice.
        // Spin-wait briefly outside lock before discarding to eliminate spurious frame drops.
        if !input.isReadyForMoreMediaData { backpressureEvents += 1 }
        var spinAttempts = 0
        while !input.isReadyForMoreMediaData && spinAttempts < 15 {
            lock.unlock()
            usleep(2000) // 2ms sleep outside lock
            lock.lock()
            guard isRecording, !didReportWriterFailure, videoInput === input else {
                droppedFrames += 1
                return false
            }
            spinAttempts += 1
        }

        // Fill missing CFR slots within the recoverable gap. Longer interruptions
        // finalize the contiguous track rather than generate seconds of frozen video.
        if let hold = lastPixelBuffer, targetSlot > lastWrittenSlot + 1 {
            var slotToFill = lastWrittenSlot + 1
            while slotToFill < targetSlot {
                if !input.isReadyForMoreMediaData { backpressureEvents += 1 }
                var holdSpin = 0
                while !input.isReadyForMoreMediaData && holdSpin < 5 {
                    lock.unlock()
                    usleep(1500)
                    lock.lock()
                    guard isRecording, !didReportWriterFailure, videoInput === input else { return false }
                    holdSpin += 1
                }
                guard input.isReadyForMoreMediaData else {
                    droppedFrames += 1
                    return false
                }
                let holdPTS = CMTime(value: slotToFill, timescale: frameDuration.timescale)
                let holdElapsed = Double(slotToFill) / targetFPS
                if submitVideoLocked(hold, withPresentationTime: holdPTS) {
                    lastVideoPTS = holdPTS
                    appendGyroMetadataLocked(elapsedSeconds: holdElapsed)
                    lastWrittenSlot = slotToFill
                    frameCount = slotToFill + 1
                    slotToFill += 1
                } else {
                    droppedFrames += 1
                    return false
                }
            }
        }

        // Current real frame
        guard targetSlot == lastWrittenSlot + 1, input.isReadyForMoreMediaData else {
            droppedFrames += 1
            return false
        }

        let currentPTS = CMTime(value: targetSlot, timescale: frameDuration.timescale)
        let currentElapsed = Double(targetSlot) / targetFPS

        if submitVideoLocked(pixelBuffer, withPresentationTime: currentPTS) {
            lastVideoPTS = currentPTS
            appendGyroMetadataLocked(elapsedSeconds: currentElapsed)
            lastWrittenSlot = targetSlot
            frameCount = targetSlot + 1
            realFrameCount += 1
            lastPixelBuffer = pixelBuffer
            drainPendingAudioBuffersLocked()
            return true
        } else {
            droppedFrames += 1
            return false
        }
    }

    private func appendGyroMetadataLocked(elapsedSeconds: Double) {
        guard let mInput = metadataInput,
              let formatDesc = metadataFormatDesc else { return }

        let samples = gyroRecorder.pendingSamples(upToElapsedSeconds: elapsedSeconds)
        for sample in samples {
            guard mInput.isReadyForMoreMediaData else { break }

            let cammData = sample.toCAMMData()
            var blockBuffer: CMBlockBuffer?
            let bbStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: cammData.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: cammData.count,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard bbStatus == noErr, let bb = blockBuffer else { break }

            let copyStatus = cammData.withUnsafeBytes { rawBuffer -> OSStatus in
                if let ptr = rawBuffer.baseAddress {
                    return CMBlockBufferReplaceDataBytes(
                        with: ptr,
                        blockBuffer: bb,
                        offsetIntoDestination: 0,
                        dataLength: cammData.count
                    )
                }
                return -1
            }
            guard copyStatus == noErr else { break }

            let samplePTS = CMTime(seconds: sample.timeMs / 1000.0, preferredTimescale: 24000)
            let duration = CMTime(value: 10, timescale: 1000)
            var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: samplePTS, decodeTimeStamp: .invalid)

            var sampleBuffer: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: bb,
                formatDescription: formatDesc,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: [cammData.count],
                sampleBufferOut: &sampleBuffer
            )
            guard sbStatus == noErr, let sampleBuffer else { break }
            guard mInput.append(sampleBuffer) else { break }
            gyroRecorder.acknowledgeSample()
        }
    }

    @discardableResult
    func appendAudio(sampleBuffer: CMSampleBuffer) -> Bool {
        lock.lock()
        defer { reportFailureLocked(); lock.unlock() }

        // A capture stall may still have valid trailing audio for frames already
        // written. Accept it while the writer remains healthy and trim at finish.
        guard isRecording, assetWriter?.status == .writing, audioInput != nil,
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetPresentationTimeStamp(sampleBuffer).isNumeric else { return false }

        // Measure the actual incoming PCM format, not just the writer's
        // channel count (a mono source can be encoded into a stereo file).
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            let captured = CapturedAudioFormat(description)
            capturedAudioFormats[captured, default: 0] += 1
        }

        if !hasStartedSession {
            if prerollAudioBuffers.isFull {
                prerollAudioBuffers.popFirst()
            }
            prerollAudioBuffers.append(sampleBuffer)
            return true
        }

        drainPendingAudioBuffersLocked()
        return enqueueRetimedAudioLocked(sampleBuffer)
    }

    private func enqueueRetimedAudioLocked(_ source: CMSampleBuffer) -> Bool {
        guard audioInput != nil, assetWriter?.status == .writing, sessionStartTime.isNumeric else { return false }
        let sourceEnd = Self.audioEndTime(source)
        guard sourceEnd.isNumeric else { audioDrops += 1; return false }
        let earliest = lastAudioEndPTS.isNumeric
            ? CMTimeAdd(sessionStartTime, lastAudioEndPTS) : sessionStartTime
        // Drop wholly pre-roll/duplicate packets, but retain the non-overlapping
        // samples in a packet that straddles the anchor or the last queued packet.
        if sourceEnd <= earliest { return true }
        guard let buffer = Self.trimAudioBuffer(source, start: earliest) else {
            audioDrops += 1
            return false
        }

        if selectedAudioCodec == .pcm {
            // A single MOV track has a fixed PCM format. Preserve the native
            // precision and channel layout by stopping on incompatible input
            // rather than converting or appending incorrectly described bytes.
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let nativeFormat = Self.nativePCMFormat(format),
                  pcmFormat.map({ CMFormatDescriptionEqual($0, otherFormatDescription: format) }) ?? true else {
                audioDrops += 1
                if !didReportWriterFailure {
                    didReportWriterFailure = true
                    onWriterFailure?("Native PCM input format changed or is unsupported; recording stopped to preserve audio.")
                }
                return false
            }
            if pcmFormat == nil {
                pcmFormat = format
                print("[VideoWriter] Native PCM passthrough: \(nativeFormat.label)")
            }
        }

        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil,
                                                     entriesNeededOut: &count) == noErr, count > 0 else { audioDrops += 1; return false }
        if timings.count != count {
            timings = Array(repeating: CMSampleTimingInfo(duration: .invalid,
                presentationTimeStamp: .invalid, decodeTimeStamp: .invalid), count: count)
        }
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timings,
                                                     entriesNeededOut: nil) == noErr else { audioDrops += 1; return false }

        var previousPTS = CMTime.invalid
        for index in timings.indices {
            let pts = CMTimeSubtract(timings[index].presentationTimeStamp, sessionStartTime)
            guard pts.isNumeric, pts >= .zero, !previousPTS.isNumeric || pts > previousPTS else { audioDrops += 1; return false }
            timings[index].presentationTimeStamp = pts
            if timings[index].decodeTimeStamp.isNumeric {
                timings[index].decodeTimeStamp = CMTimeSubtract(timings[index].decodeTimeStamp, sessionStartTime)
            }
            previousPTS = pts
        }

        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: buffer,
            sampleTimingEntryCount: count, sampleTimingArray: &timings, sampleBufferOut: &retimed
        ) == noErr, let retimed else { audioDrops += 1; return false }

        let end = Self.audioEndTime(retimed)
        guard end.isNumeric else { audioDrops += 1; return false }
        let firstPTS = pendingAudioBuffers.first.map { CMSampleBufferGetPresentationTimeStamp($0) }
            ?? CMSampleBufferGetPresentationTimeStamp(retimed)
        guard !pendingAudioBuffers.isFull,
              CMTimeSubtract(end, firstPTS).seconds <= maxPendingAudioSeconds else {
            audioDrops += 1
            if !didReportWriterFailure {
                didReportWriterFailure = true
                onWriterFailure?("Audio backlog exceeded the recoverable window; recording stopped to preserve sync.")
            }
            return false
        }
        pendingAudioBuffers.append(retimed)
        lastAudioEndPTS = end
        drainPendingAudioBuffersLocked()
        return true
    }

    func finish(completion: @Sendable @escaping (URL?, Error?, Bool) -> Void) {
        lock.lock()
        guard isRecording else {
            lock.unlock()
            completion(nil, NSError(domain: "OwLens", code: 100, userInfo: [NSLocalizedDescriptionKey: "Recording was not active"]), false)
            return
        }

        isRecording = false
        isFinalizing = true

        let videoComplete = hevc422?.drain() ?? true
        hevc422 = nil

        // Tail freeze elimination:
        // Video track duration ends at lastVideoPTS + 1 nominal frame.
        // Drain pending audio buffers strictly up to videoEndTime and discard any trailing audio
        // that extends beyond videoEndTime so the audio track NEVER outlasts the video track
        // (which causes video players to freeze on the final frame).
        let videoEndTime: CMTime
        if lastVideoPTS.isValid {
            videoEndTime = CMTimeAdd(lastVideoPTS, frameDuration)
        } else {
            videoEndTime = .invalid
        }

        var undrainedAudioPackets = 0
        if videoEndTime.isNumeric {
            let deadline = CACurrentMediaTime() + 0.25
            while let first = pendingAudioBuffers.first,
                  CMSampleBufferGetPresentationTimeStamp(first) < videoEndTime,
                  assetWriter?.status == .writing {
                let before = pendingAudioBuffers.count
                drainPendingAudioBuffersLocked(trimFinalBuffer: true)
                if CACurrentMediaTime() >= deadline { break }
                if pendingAudioBuffers.count == before { usleep(2000) }
            }
            while let packet = pendingAudioBuffers.popFirst() {
                if CMSampleBufferGetPresentationTimeStamp(packet) < videoEndTime { undrainedAudioPackets += 1 }
            }
            audioDrops += undrainedAudioPackets
        }
        pendingAudioBuffers.removeAll()
        prerollAudioBuffers.removeAll()
        timings.removeAll()

        let url = assetWriter?.outputURL
        isRecording = false
        sessionStartTime = .invalid
        lastVideoPTS = .invalid
        lastAudioEndPTS = .invalid
        captureClock = nil
        hasStartedSession = false
        lastPixelBuffer = nil
        lastWrittenSlot = -1
        let writer = assetWriter
        let vIn = videoInput
        let aIn = audioInput
        let mIn = metadataInput
        let total = frameCount
        let real = realFrameCount
        let drops = droppedFrames
        let stalls = backpressureEvents
        let lostAudio = audioDrops
        let audioError: Error?
        if !videoComplete {
            audioError = NSError(domain: "OwLens", code: 423, userInfo: [NSLocalizedDescriptionKey: "Incomplete HEVC 4:2:2 recording. Check the preserved movie in Files."])
        } else if selectedAudioCodec != nil && writtenAudioPackets == 0 {
            audioError = NSError(domain: "OwLens", code: 118, userInfo: [NSLocalizedDescriptionKey: "No audio packets were written; recording preserved in Files"])
        } else if undrainedAudioPackets > 0 {
            audioError = NSError(domain: "OwLens", code: 119, userInfo: [NSLocalizedDescriptionKey: "Some audio could not be finalized; recording preserved in Files"])
        } else {
            audioError = nil
        }
        let fps = targetFPS
        let videoDurationSeconds = (videoEndTime.isValid && videoEndTime.seconds > 0) ? videoEndTime.seconds : (Double(total) / fps)

        gyroRecorder.finishSampling(upToElapsedSeconds: videoDurationSeconds)
        let gyroEnd = max(0, videoDurationSeconds - 0.01)
        let gyroDeadline = CACurrentMediaTime() + 0.15
        while metadataInput != nil, assetWriter?.status == .writing {
            appendGyroMetadataLocked(elapsedSeconds: gyroEnd)
            if gyroRecorder.pendingSamples(upToElapsedSeconds: gyroEnd).isEmpty || CACurrentMediaTime() >= gyroDeadline { break }
            usleep(2000)
        }

        let gyroCoverage = gyroRecorder.embeddedGyroCoverage(upToElapsedSeconds: gyroEnd)

        if let writer = assetWriter, writer.status == .writing, videoEndTime.isValid {
            writer.endSession(atSourceTime: videoEndTime)
        }

        lock.unlock()

        // `writer` (AVAssetWriter) is non-Sendable; box it so the @Sendable
        // finishWriting callback can capture it. If there is no writer there is
        // nothing to finalize — report failure instead of silently never
        // invoking completion (which would hang the caller).
        guard let writer else {
            gyroRecorder.stop()
            clearFinalizedWriter()
            completion(nil, NSError(domain: "OwLens", code: 101, userInfo: [NSLocalizedDescriptionKey: "No active asset writer"]), false)
            return
        }

        if real == 0 {
            print("[VideoWriter] No real frames were appended to the video timeline.")
            if writer.status == .writing { writer.cancelWriting() }
            gyroRecorder.stop()
            if let url {
                try? FileManager.default.removeItem(at: url)
            }
            clearFinalizedWriter()
            completion(nil, NSError(domain: "OwLens", code: 102, userInfo: [NSLocalizedDescriptionKey: "Recording ended with no frames"]), false)
            return
        }
        guard writer.status == .writing else {
            let motionError = persistMotionData(for: writer.outputURL)
            let writerError = writer.error ?? NSError(domain: "OwLens", code: 103, userInfo: [
                NSLocalizedDescriptionKey: "Video writer failed to finalize file"
            ])
            clearFinalizedWriter()
            completion(url, Self.combinedFinalizationError(writerError, motionError), false)
            return
        }
        vIn?.markAsFinished()
        aIn?.markAsFinished()
        mIn?.markAsFinished()
        let boxedWriter = SendableBox(value: writer)
        writer.finishWriting {
            let status = boxedWriter.value.status
            let duration = videoDurationSeconds
            let freshFPS = duration > 0 ? Double(real) / duration : 0
            print("[VideoWriter] Done. slots=\(total) unique=\(real) held=\(total - real) drops=\(drops) audioDrops=\(lostAudio) backpressure=\(stalls) freshFPS=\(freshFPS) \(String(format: "%.2f", duration))s @ \(Int(fps))fps status=\(String(describing: status))")
            let outputURL = boxedWriter.value.outputURL
            let motionError = self.persistMotionData(for: outputURL)
            if status != .completed {
                let err = boxedWriter.value.error ?? NSError(domain: "OwLens", code: 103, userInfo: [NSLocalizedDescriptionKey: "Video writer failed to finalize file"])
                print("[VideoWriter] Error: \(err)")
                self.clearFinalizedWriter()
                completion(outputURL, Self.combinedFinalizationError(err, motionError), false)
            } else {
                let complete = gyroCoverage.expected > 0 && gyroCoverage.accepted == gyroCoverage.expected &&
                    Self.patchMebxToCamm(at: outputURL, minimumSampleCount: gyroCoverage.expected)
                let finalError = audioError.map { Self.combinedFinalizationError($0, motionError) } ?? motionError
                self.clearFinalizedWriter()
                completion(url, finalError, complete)
            }
        }
    }

    /// Release the previous session before allowing the next recording to start.
    /// Keep performance counters intact for the completion callback's diagnostics.
    private func clearFinalizedWriter() {
        lock.lock()
        defer { lock.unlock() }
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        metadataInput = nil
        metadataFormatDesc = nil
        pixelBufferAdaptor = nil
        pcmFormat = nil
        hasStartedWriterTimeline = false
        isFinalizing = false
    }

    /// Finalization has stopped sampling. Preserve it before clearing the recorder,
    /// irrespective of the AVAssetWriter status.
    private func persistMotionData(for url: URL) -> Error? {
        let data = gyroRecorder.exportGCSVData(videoFileName: url.lastPathComponent)
        defer { gyroRecorder.stop() }
        var sidecarError: Error?
        do {
            try Self.writeMotionSidecar(data, beside: url)
        } catch {
            sidecarError = error
        }
        guard let sidecarError else { return nil }
        let fallback = GyroMotionRecorder.saveGCSVFile(data: data, videoFileName: url.lastPathComponent)
        let detail = fallback != nil
            ? "Motion data saved separately in OwLens Gyro."
            : "Motion data could not be saved."
        return NSError(domain: "OwLens", code: 113, userInfo: [
            NSLocalizedDescriptionKey: "\(detail) Companion GCSV write failed: \(sidecarError.localizedDescription)",
            NSUnderlyingErrorKey: sidecarError
        ])
    }

    static func writeMotionSidecar(_ data: Data, beside url: URL) throws {
        let target = url.deletingPathExtension().appendingPathExtension("gcsv")
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        try data.write(to: target, options: .atomic)
    }

    private static func combinedFinalizationError(_ writer: Error, _ motion: Error?) -> Error {
        guard let motion else { return writer }
        return NSError(domain: "OwLens", code: 114, userInfo: [
            NSLocalizedDescriptionKey: "\(writer.localizedDescription). \(motion.localizedDescription)",
            NSUnderlyingErrorKey: writer
        ])
    }

    /// In-place patch to replace AVFoundation's default 'mebx' sample entry identifier
    /// in the metadata track's 'stsd' box with 'camm' (Google Camera Motion Metadata).
    /// This enables standard Gyroflow and DaVinci Resolve OpenFX plugin to natively detect
    /// and parse the embedded gyroscope stream with zero external sidecar files.
    @discardableResult
    static func patchMebxToCamm(at url: URL, minimumSampleCount: Int) -> Bool {
        guard let file = try? FileHandle(forUpdating: url) else { return false }
        defer { try? file.close() }

        func fourCC(_ text: String) -> UInt32 {
            text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
        }

        func read(at offset: UInt64, count: Int) throws -> Data? {
            try file.seek(toOffset: offset)
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { return nil }
            return bytes
        }

        struct Box {
            let type: UInt32
            let body: UInt64
            let end: UInt64
        }

        func box(at offset: UInt64, through limit: UInt64) throws -> Box? {
            guard offset <= limit, limit - offset >= 8,
                  let header = try read(at: offset, count: 8) else { return nil }
            let size32 = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
            let type = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
            let headerSize: UInt64 = size32 == 1 ? 16 : 8
            let size: UInt64
            if size32 == 1 {
                guard limit - offset >= headerSize, let bytes = try read(at: offset + 8, count: 8) else { return nil }
                size = bytes.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
            } else {
                size = size32 == 0 ? limit - offset : UInt64(size32)
            }
            guard size >= headerSize, size <= limit - offset else { return nil }
            return Box(type: type, body: offset + headerSize, end: offset + size)
        }

        let mebx = fourCC("mebx"), camm = fourCC("camm")
        func findEntry(from start: UInt64, through limit: UInt64, path: ArraySlice<UInt32>) throws -> (offset: UInt64, samples: Int)? {
            if let child = path.first {
                var offset = start
                while let atom = try box(at: offset, through: limit) {
                    if atom.type == child,
                       let found = try findEntry(from: atom.body, through: atom.end, path: path.dropFirst()) {
                        return found
                    }
                    offset = atom.end
                }
            } else {
                // Inspect the stsd and stsz in the same sample table. A tag
                // alone is not proof that the movie contains motion samples.
                var cursor = start
                var entryOffset: UInt64?
                var sampleCount = 0
                while let atom = try box(at: cursor, through: limit) {
                    if atom.type == fourCC("stsd"), atom.end - atom.body >= 8,
                       let header = try read(at: atom.body, count: 8) {
                        let count = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
                        var offset = atom.body + 8
                        for _ in 0..<count {
                            guard let entry = try box(at: offset, through: atom.end) else { return nil }
                            if (entry.type == mebx || entry.type == camm), entry.end - entry.body >= 8 {
                                entryOffset = offset + 4
                                break
                            }
                            offset = entry.end
                        }
                    } else if atom.type == fourCC("stsz"), atom.end - atom.body >= 12,
                              let header = try read(at: atom.body, count: 12) {
                        let sampleSize = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
                        let count = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
                        // The writer generates only 16-byte gyro packets. For
                        // variable-size tables verify the entries actually fit.
                        if sampleSize == 16 {
                            sampleCount = Int(count)
                        } else if sampleSize == 0, UInt64(count) * 4 <= atom.end - atom.body - 12 {
                            var remaining = Int(count)
                            var position = atom.body + 12
                            var valid = true
                            while remaining > 0 {
                                let batch = min(remaining, 1024)
                                guard let sizes = try read(at: position, count: batch * 4),
                                      sizes.withUnsafeBytes({ bytes in
                                          (0..<batch).allSatisfy { UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) == 16 }
                                      }) else { valid = false; break }
                                remaining -= batch
                                position += UInt64(batch * 4)
                            }
                            if valid { sampleCount = Int(count) }
                        }
                    }
                    cursor = atom.end
                }
                if let entryOffset { return (entryOffset, sampleCount) }
            }
            return nil
        }

        do {
            let size = try file.seekToEnd()
            let path = ["moov", "trak", "mdia", "minf", "stbl"].map(fourCC)
            guard minimumSampleCount > 0,
                  let found = try findEntry(from: 0, through: size, path: path[...]),
                  found.samples >= minimumSampleCount else { return false }
            try file.seek(toOffset: found.offset)
            try file.write(contentsOf: Data("camm".utf8))
            try file.synchronize()
            return try read(at: found.offset, count: 4) == Data("camm".utf8)
        } catch {
            print("[VideoWriter] Could not tag CAMM metadata: \(error.localizedDescription)")
            return false
        }
    }

    /// Validate the encoder's final format rather than assuming it honored
    /// the pixel-buffer attachments. S-Gamut3.Cine/S-Log3 are custom RGB
    /// characteristics, with BT.2020 NCL used only to pack video-range YCbCr.
    static func hasCompatibleCineColorSignaling(_ format: CMFormatDescription) -> Bool {
        let properties = CMFormatDescriptionGetExtensions(format) as NSDictionary? ?? [:]
        let primaries = properties[kCMFormatDescriptionExtension_ColorPrimaries] as? String
        let transfer = properties[kCMFormatDescriptionExtension_TransferFunction] as? String
        let matrix = properties[kCMFormatDescriptionExtension_YCbCrMatrix] as? String
        let fullRange = (properties[kCMFormatDescriptionExtension_FullRangeVideo] as? NSNumber)?.boolValue ?? false
        // CoreMedia returns no string for the H.273 unspecified code point.
        // Unknown textual values are also unspecified, not a substitute gamut.
        let primariesCode = CVColorPrimariesGetIntegerCodePointForString(primaries.map { $0 as CFString })
        let transferCode = CVTransferFunctionGetIntegerCodePointForString(transfer.map { $0 as CFString })
        return primariesCode == 2 && transferCode == 2 &&
            matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) && !fullRange
    }

    private static func makeMetadataItems(
        curveType: LogCurveType,
        codec: VideoCodecOption = .hevc,
        fps: Double,
        width: Int,
        height: Int
    ) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        let gamut = curveType.gamutName
        let gamma = curveType.gammaName

        // 1. Common Description
        let desc = AVMutableMetadataItem()
        desc.keySpace = .common
        desc.key = AVMetadataKey.commonKeyDescription as (NSCopying & NSObjectProtocol)
        desc.value = "\(gamma) · \(gamut) · \(codec.displayName)" as (NSCopying & NSObjectProtocol)
        items.append(desc)

        // 2. QuickTime User Data Description
        let qtDesc = AVMutableMetadataItem()
        qtDesc.keySpace = .quickTimeUserData
        qtDesc.key = AVMetadataKey.quickTimeUserDataKeyDescription as (NSCopying & NSObjectProtocol)
        qtDesc.value = "\(gamma) · \(gamut) · \(codec.displayName)" as (NSCopying & NSObjectProtocol)
        items.append(qtDesc)

        // 3. QuickTime Software
        let software = AVMutableMetadataItem()
        software.keySpace = .quickTimeUserData
        software.key = AVMetadataKey.quickTimeUserDataKeySoftware as (NSCopying & NSObjectProtocol)
        software.value = "OwLens Cinema Camera \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")" as (NSCopying & NSObjectProtocol)
        items.append(software)

        // 4. QuickTime Make
        let make = AVMutableMetadataItem()
        make.keySpace = .quickTimeUserData
        make.key = AVMetadataKey.quickTimeUserDataKeyMake as (NSCopying & NSObjectProtocol)
        make.value = "Apple / \(gamma)" as (NSCopying & NSObjectProtocol)
        items.append(make)

        // 5. QuickTime Model / Profile
        let model = AVMutableMetadataItem()
        model.keySpace = .quickTimeUserData
        model.key = AVMetadataKey.quickTimeUserDataKeyModel as (NSCopying & NSObjectProtocol)
        model.value = "\(gamma) / \(gamut) 10-Bit" as (NSCopying & NSObjectProtocol)
        items.append(model)

        // 6. Detailed Comment for DaVinci Resolve / FCP NLEs
        let comment = AVMutableMetadataItem()
        comment.keySpace = .quickTimeUserData
        comment.key = AVMetadataKey.quickTimeUserDataKeyComment as (NSCopying & NSObjectProtocol)
        let transport = curveType == .linear ? "" : " | YCbCr: BT.2020 NCL | Data Levels: Video (normalized log)"
        comment.value = "Color Space: \(gamut) | Gamma: \(gamma)\(transport) | Frame Rate: \(Int(fps)) fps | Format: \(width)x\(height) \(codec.displayName)" as (NSCopying & NSObjectProtocol)
        items.append(comment)

        return items
    }
}

// AVAssetWriter rejects the Main42210 compression profile. Feed the MOV
// muxer compressed samples at the same PTS as the regular CFR adaptor.
private final class HEVC422Encoder: @unchecked Sendable {
    private let session: VTCompressionSession
    private let input: AVAssetWriterInput
    private let slots = DispatchSemaphore(value: 5)
    private let output = DispatchQueue(label: "OwLens.HEVC422.output", qos: .userInitiated)
    private var written = 0
    private var failed = false
    private var submitted = 0

    init(width: Int, height: Int, bitrate: Int, input: AVAssetWriterInput) throws {
        self.input = input
        let error = NSError(domain: "OwLens", code: 422, userInfo: [NSLocalizedDescriptionKey:
            "Hardware HEVC 4:2:2 unavailable. Select 4:2:0 in Codec & Bitrate."])
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        guard #available(iOS 17.4, *) else { throw error }
        var result: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &result) == noErr,
            let result else { throw error }
        session = result
        let properties: [String: Any] = [
            kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_HEVC_Main42210_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: 24,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: 48,
            kVTCompressionPropertyKey_AverageBitRate as String: bitrate,
            kVTCompressionPropertyKey_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_2020]
        guard VTSessionSetProperties(result, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(result) == noErr else { throw error }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func append(_ buffer: CVPixelBuffer, pts: CMTime) -> Bool {
        guard !output.sync(execute: { failed }),
              slots.wait(timeout: .now() + 0.04) == .success else { return false }
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
            presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: 24),
            frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            // Never take the recorder lock here. Finish drains while holding it.
            self.output.sync {
                defer { self.slots.signal() }
                guard !self.failed, status == noErr, let sample,
                      sample.presentationTimeStamp == pts else { self.failed = true; return }
                if self.written == 0 {
                    let atoms = sample.formatDescription.flatMap {
                        CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                    } as? [String: Data]
                    guard let c = atoms?["hvcC"], c.count > 18, c[16] & 3 == 2,
                          c[17] & 7 == 2, c[18] & 7 == 2 else { self.failed = true; return }
                }
                let deadline = CACurrentMediaTime() + 0.15
                while !self.input.isReadyForMoreMediaData && CACurrentMediaTime() < deadline { usleep(500) }
                guard self.input.isReadyForMoreMediaData, self.input.append(sample) else {
                    self.failed = true
                    return
                }
                self.written += 1
            }
        }
        guard status == noErr else { slots.signal(); return false }
        submitted += 1
        return true
    }

    func drain() -> Bool {
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return output.sync { status == noErr && !failed && written == submitted }
    }
}
