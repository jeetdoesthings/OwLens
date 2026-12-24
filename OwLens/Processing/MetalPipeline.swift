import Metal
import MetalKit
import CoreVideo
import simd
import os

/// Wraps a non-Sendable value so it can be captured by a `@Sendable` closure
/// (e.g. `MTLTexture`, `CVPixelBuffer?`, or completion callbacks inside
/// `addCompletedHandler`). The wrapped value is only read from the callback's
/// serialized execution context, so `@unchecked` isolation is sound. This
/// mirrors the codebase's existing `SendablePixelBuffer` idiom.
struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// A log surface is reusable only after its compute, display, and scope
/// consumers have released their references.
final class LogFrameTexture: @unchecked Sendable {
    let texture: MTLTexture
    let curve: LogCurveType
    private let recycle: (MTLTexture) -> Void

    init(texture: MTLTexture, curve: LogCurveType, recycle: @escaping (MTLTexture) -> Void) {
        self.texture = texture
        self.curve = curve
        self.recycle = recycle
    }

    deinit { recycle(texture) }
}

struct DebayerParams {
    var bayerPattern: Int32
    var blackLevel: Float
    var whiteLevel: Float
    var lscCoefficients: SIMD4<Float>
}

struct DefectPixelParams {
    var shotCoeff: Float
    var readCoeff: Float
    var denoiseStrength: Float
}

struct WhiteBalanceParams {
    var gains: SIMD3<Float>
    var colorMatrix: simd_float3x3

    static let identity = WhiteBalanceParams(
        gains: SIMD3<Float>(1, 1, 1),
        colorMatrix: matrix_identity_float3x3
    )

    /// Calibrated CCM mapping white-balanced iPhone Sony Bayer sensor RGB to ITU-R BT.2020 container (D65).
    /// Calibrated so that DaVinci Resolve CST (BT.2020 -> Rec.709) produces natural, un-distorted skin tones
    /// and preserves neutral white balance (row sums equal 1.0).
    static let defaultSensorToBT2020 = simd_float3x3(
        SIMD3<Float>( 0.8595, -0.0380, -0.0073), // column 0
        SIMD3<Float>( 0.1842,  1.1232, -0.0569), // column 1
        SIMD3<Float>(-0.0437, -0.0852,  1.0643)  // column 2
    )

    /// Sony S-Gamut3.Cine primaries, D65 white, derived from Sony's published
    /// xy coordinates and the normalized BT.2020 primary matrix. Column-major.
    static let bt2020ToSGamut3Cine = simd_float3x3(
        SIMD3<Float>(1.038144062, 0.047948922, 0.030132054),
        SIMD3<Float>(-0.095452692, 0.793861849, 0.040885793),
        SIMD3<Float>(0.057308630, 0.158189229, 0.928982153)
    )

    // Same calibrated sensor fallback, expressed in the new recording gamut.
    static let defaultSensorToSGamut3Cine = bt2020ToSGamut3Cine * defaultSensorToBT2020

    /// Fallback only until the first DNG ForwardMatrix arrives. Production
    /// frames use the live DNG-derived Apple Wide Gamut transform instead.
    static let defaultSensorToAppleWideGamut = simd_float3x3(
        SIMD3<Float>( 0.840227, -0.033017,  0.008419),
        SIMD3<Float>( 0.087485,  0.960004,  0.006004),
        SIMD3<Float>( 0.072299,  0.073026,  0.985671)
    )
}

/// Matches `FusedParams` in Debayer.metal — must be identical layout.
struct FusedParams {
    var bayerPattern: Int32
    var blackLevel: Float
    var whiteLevel: Float
    var curveType: Int32
    var wbGains: SIMD3<Float>
    var lscCoefficients: SIMD4<Float>
    var greenBalance: Float
    var headroomScale: Float
}

struct LSCParams {
    var radialR: Float
    var radialG: Float
    var radialB: Float
    var radial4R: Float
    var radial4G: Float
    var radial4B: Float
    var azimuthR: Float
    var azimuthG: Float
    var azimuthB: Float
    var radialRolloff: Float = 0
    var outputScale: Float = 1
    var useGainMap: Int32 = 0
    var gainMapScaleOffset: SIMD4<Float> = SIMD4<Float>(1, 1, 0, 0)
}

struct CropParams {
    var scaleX: Float
    var scaleY: Float
    var startX: Float
    var startY: Float
    var flip180: Int32
    var preserveClipping: Int32 = 0
    var rawBinScale: Int32 = 1
    var blackLevel: Float = 0
    var whiteLevel: Float = 1
}

enum ProcessingQuality {
    /// Lower latency, skips expensive passes. Used for preview when not recording.
    case previewFast
    /// Full quality. Used when recording or when user explicitly wants highest quality.
    case recordQuality
}

/// Metal pipeline: Bayer → (optional CFA-safe phase-preserving 2× reduce) → (optional defect pixel correction)
/// → fused debayer / LSC / WB / CCM (scene-linear RGB) → (optional crop & area-integrating scale)
/// → official log OETF → 10-bit YCbCr 4:2:2 (ProRes) / 4:2:0 (HEVC) / BGRA (linear).
///
///   • Single-pass demosaic + optical LSC + WB keeps intermediate passes and VRAM traffic low
///   • Pre-allocated texture pool — zero per-frame allocations
///   • Asynchronous GPU command buffer dispatch with zero CPU stalling
final class MetalPipeline: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let scopeCommandQueue: MTLCommandQueue
    private let binPipeline: MTLComputePipelineState
    private let debayerFusedPipeline: MTLComputePipelineState
    private let debayerRegionPipeline: MTLComputePipelineState?
    private let convertFormatPipeline: MTLComputePipelineState
    private let convertYpCbCr10Pipeline: MTLComputePipelineState
    private let convertYpCbCr422Pipeline: MTLComputePipelineState
    private let cropAndResamplePipeline: MTLComputePipelineState
    private let logEncodePipeline: MTLComputePipelineState
    private let defectPixelPipeline: MTLComputePipelineState
    private let defectRegionPipeline: MTLComputePipelineState?
    private let binThreads: MTLSize
    private let debayerFusedThreads: MTLSize
    private let debayerRegionThreads: MTLSize?
    private let convertFormatThreads: MTLSize
    private let convertYpCbCr10Threads: MTLSize
    private let convertYpCbCr422Threads: MTLSize
    private let cropAndResampleThreads: MTLSize
    private let logEncodeThreads: MTLSize
    private let defectPixelThreads: MTLSize
    private let defectRegionThreads: MTLSize?
    private let fusedLogPackingPipeline: MTLComputePipelineState?
    private let fusedPackingDisabledAfterError = OSAllocatedUnfairLock(initialState: false)
    #if DEBUG
    var benchmarkEnableFusedLogPacking = ProcessInfo.processInfo.arguments.contains("-OwLensFusedLogPacking")
    // Two six-frame copy blocks per shader variant on the serial submission queue.
    private let interleave = ProcessInfo.processInfo.arguments.contains("-OwLensInterleave")
        && DeviceCapabilities.hardwareMachineIdentifier() == "iPhone13,3"
    private var benchmarkFrame = 0
    private var interleaveCandidate = false
    private let combinedExperiment = ProcessInfo.processInfo.arguments.contains("-OwLensCombinedExperiment")
    private let livePackingCounts = OSAllocatedUnfairLock(initialState: [String: Int]())
    private let liveTiming = OSAllocatedUnfairLock(initialState: StageTimings())
    var timingReport: [String: String] { liveTiming.withLock { $0.report } }
    func resetLivePackingCounts() {
        livePackingCounts.withLock { $0.removeAll(keepingCapacity: true) }
        liveTiming.withLock { $0 = StageTimings() }
    }
    var livePackingSummary: String { livePackingCounts.withLock { counts in counts.keys.sorted().map { "\($0)=\(counts[$0, default: 0])" }.joined(separator: ",") } }
    static func selectiveFusionEligible(machine: String, sceneWidth: Int, sceneHeight: Int, width: Int, height: Int, crop: CropParams, curve: LogCurveType, is422: Bool) -> Bool {
        guard machine == "iPhone13,3", !is422,
              curve == .sLog3Cine || curve == .appleLog2,
              crop.scaleX == 1, crop.scaleY == 1, crop.startY == 0.5 else { return false }
        // Actual ultrawide RAW 4224x3024, binned to 2112x1512,
        // then a centered 2016x1512 crop (48 texels per side).
        if sceneWidth == 2112, sceneHeight == 1512,
           width == 2016, height == 1512, crop.rawBinScale == 2 {
            return crop.startX == 48.5
        }
        // Full native unbinned output was faster in all three synthetic runs.
        // Native binned 2016x1512 was mixed; leave it on the stable path.
        return sceneWidth == 4032 && sceneHeight == 3024 && width == 4032 && height == 3024
            && crop.rawBinScale == 1 && crop.startX == 0.5
    }
    var benchmarkHasFusedLogPacking: Bool { fusedLogPackingPipeline != nil }
    private(set) var benchmarkUsedFusedLogPacking = false
    var benchmarkThreadgroup: MTLSize?
    var benchmarkFusedThreadgroup: MTLSize?
    private let alignedCropPipeline: MTLComputePipelineState?
    private let alignedDisabled = OSAllocatedUnfairLock(initialState: false)
    var benchmarkEnableAlignedCrop = ProcessInfo.processInfo.arguments.contains("-OwLensTestAlignedCrop")
        && DeviceCapabilities.hardwareMachineIdentifier() == "iPhone13,3"
    private(set) var benchmarkUsedAlignedCrop = false
    var benchmarkDisableCropRegion = false
    var benchmarkDisableDefectRegion = false
    var benchmarkHasCropRegion: Bool { debayerRegionPipeline != nil }
    var benchmarkHasDefectRegion: Bool { defectRegionPipeline != nil }
    private(set) var benchmarkUsedDefectRegion = false
    private let benchmarkGPUTime = OSAllocatedUnfairLock(initialState: Double(0))
    var benchmarkGPUTimeMs: Double { benchmarkGPUTime.withLock { $0 } }
    #endif
    // Only accessed on the serial submission queue, like the texture pools.
    // Cache immutable descriptions, never the camera or encoder IOSurfaces.
    private var rawDescriptor: MTLTextureDescriptor?
    private var yDescriptor: MTLTextureDescriptor?
    private var uvDescriptor: MTLTextureDescriptor?
    private var bgraDescriptor: MTLTextureDescriptor?

    private static func surfaceDescriptor(_ slot: inout MTLTextureDescriptor?,
                                          _ format: MTLPixelFormat, _ width: Int, _ height: Int,
                                          _ usage: MTLTextureUsage) -> MTLTextureDescriptor {
        if let cached = slot, cached.width == width, cached.height == height,
           cached.pixelFormat == format, cached.usage == usage { return cached }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        slot = descriptor
        return descriptor
    }

    private var textureCache: CVMetalTextureCache?

    // ── Texture pool (avoids per-frame allocation, triple-buffered for concurrent in-flight frames) ──
    private let poolSlotCount = 3
    private var pooledRawTex: [MTLTexture?] = [nil, nil, nil]
    private var pooledRawW: [Int] = [0, 0, 0]
    private var pooledRawH: [Int] = [0, 0, 0]
    private var pooledBinTex: [MTLTexture?] = [nil, nil, nil]
    private var pooledBinW: [Int] = [0, 0, 0]
    private var pooledBinH: [Int] = [0, 0, 0]
    private var lastRawWidth = 0
    private var lastRawHeight = 0
    private var pooledFusedTex: [MTLTexture?] = [nil, nil, nil]
    private var pooledFusedW: [Int] = [0, 0, 0]
    private var pooledFusedH: [Int] = [0, 0, 0]

    private let availableLogTextures = OSAllocatedUnfairLock(initialState: [SendableBox<MTLTexture>]())

    private var pooledCorrectedBayerTex: [MTLTexture?] = [nil, nil, nil]
    private var pooledCorrectedBayerW: [Int] = [0, 0, 0]
    private var pooledCorrectedBayerH: [Int] = [0, 0, 0]

    private var pooledScopeTex: MTLTexture?
    private var pooledScopeW: Int = 0
    private var pooledScopeH: Int = 0
    private let scopeInFlight = OSAllocatedUnfairLock(initialState: false)
    
    private var pixelBufferPool: CVPixelBufferPool?
    private var pixelBufferPoolW: Int = 0
    private var pixelBufferPoolH: Int = 0
    private var pixelBufferPoolFormat: OSType = 0

    var curveType: LogCurveType = .sLog3Cine
    /// Unused. Retained only so `FusedParams` keeps a stable memory layout. The log OETFs
    /// are now anchored directly to scene-linear reflectance with no shoulder or pre-gain.
    var headroomScale: Float = 1.0
    var wbParams: WhiteBalanceParams = .identity
    var bayerPattern: Int32 = 0
    var blackLevel: Float = 0
    var whiteLevel: Float = 16383.0 / 65535.0
    var lscCoefficients: SIMD4<Float> = SIMD4<Float>(repeating: 0)
    var lscParams: LSCParams = LSCParams(
        radialR: 0, radialG: 0, radialB: 0,
        radial4R: 0, radial4G: 0, radial4B: 0,
        azimuthR: 0, azimuthG: 0, azimuthB: 0)
    private let neutralGainMapTexture: MTLTexture?
    private var cachedGainMapTexture: MTLTexture?
    private var cachedGainMapID: String?
    var greenBalance: Float = 1.0
    var iso: Float = 0
    var noiseShotCoeff: Float = 0.012
    var noiseReadCoeff: Float = 0.0004
    var isAutoWBEnabled: Bool = true
    /// Quality mode for the next process() call. Set before calling process().
    var processingQuality: ProcessingQuality = .previewFast

    /// Device thermal state for dynamic workload shedding (.serious / .critical).
    var thermalState: ProcessInfo.ThermalState = .nominal

    /// Sensor noise reduction strength (0.0 = raw grain, 1.0 = clean calibrated denoising).
    var denoiseStrength: Float = 1.0

    /// When true the recording output is encoded as 10-bit 4:2:2 (HEVC Main42210 or ProRes).
    /// When false the output is 10-bit 4:2:0 (HEVC) or 8-bit BGRA (Linear preview/debug).
    var use422Encoding: Bool = false

    /// Dynamic sensor-crop zoom factor (1.0 = native full sensor, up to 2.0 = lossless 1:1 sensor crop).
    var zoomFactor: Float = 1.0


    init?(customLibraryURL: URL? = nil) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        // An explicitly requested regression library must never silently
        // resolve to the production library after a load failure.
        let requestedLibrary: MTLLibrary?
        if let customLibraryURL {
            requestedLibrary = try? device.makeLibrary(URL: customLibraryURL)
        } else {
            requestedLibrary = device.makeDefaultLibrary()
        }
        guard let library = requestedLibrary,
              let binFunc = library.makeFunction(name: "binBayerCFA"),
              let debayerFusedFunc = library.makeFunction(name: "debayerFusedLog"),
              let convertFormatFunc = library.makeFunction(name: "convertRgba16FloatToBgra8"),
              let convertYpCbCr10Func = library.makeFunction(name: "convertRgbTo420YpCbCr10"),
              let convertYpCbCr422Func = library.makeFunction(name: "convertRgbTo422YpCbCr10"),
              let defectPixelFunc = library.makeFunction(name: "correctDefectPixelsBayer"),
              let logEncodeFunc = library.makeFunction(name: "cropAndEncodeLog"),
              let cropAndResampleFunc = library.makeFunction(name: "sampleScopePixels") else {
            return nil
        }
        guard let scopeQueue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.scopeCommandQueue = scopeQueue
        do {
            let bin = try device.makeComputePipelineState(function: binFunc)
            let logEncode = try device.makeComputePipelineState(function: logEncodeFunc)
            let debayer = try device.makeComputePipelineState(function: debayerFusedFunc)
            let convertFormat = try device.makeComputePipelineState(function: convertFormatFunc)
            let convertYp = try device.makeComputePipelineState(function: convertYpCbCr10Func)
            let convertYp422 = try device.makeComputePipelineState(function: convertYpCbCr422Func)
            let crop = try device.makeComputePipelineState(function: cropAndResampleFunc)
            let defect = try device.makeComputePipelineState(function: defectPixelFunc)

            self.binPipeline = bin
            self.logEncodePipeline = logEncode
            self.fusedLogPackingPipeline = library.makeFunction(name: "cropAndPack420Experiment")
                .flatMap { try? device.makeComputePipelineState(function: $0) }
            #if DEBUG
            self.alignedCropPipeline = library.makeFunction(name: "cropAndEncodeLogAligned2xExperiment")
                .flatMap { try? device.makeComputePipelineState(function: $0) }
            #endif
            self.debayerFusedPipeline = debayer
            let region = library.makeFunction(name: "debayerFusedRegion").flatMap { try? device.makeComputePipelineState(function: $0) }
            self.debayerRegionPipeline = region
            self.debayerRegionThreads = region.map { Self.computeThreadsPerGroup(for: $0) }
            self.convertFormatPipeline = convertFormat
            self.convertYpCbCr10Pipeline = convertYp
            self.convertYpCbCr422Pipeline = convertYp422
            self.cropAndResamplePipeline = crop
            self.defectPixelPipeline = defect
            let defectRegion = library.makeFunction(name: "correctDefectPixelsRegion").flatMap { try? device.makeComputePipelineState(function: $0) }
            self.defectRegionPipeline = defectRegion
            self.defectRegionThreads = defectRegion.map { Self.computeThreadsPerGroup(for: $0) }

            self.binThreads = Self.computeThreadsPerGroup(for: bin)
            self.logEncodeThreads = Self.computeThreadsPerGroup(for: logEncode)
            self.debayerFusedThreads = Self.computeThreadsPerGroup(for: debayer)
            self.convertFormatThreads = Self.computeThreadsPerGroup(for: convertFormat)
            self.convertYpCbCr10Threads = Self.computeThreadsPerGroup(for: convertYp)
            self.convertYpCbCr422Threads = Self.computeThreadsPerGroup(for: convertYp422)
            self.cropAndResampleThreads = Self.computeThreadsPerGroup(for: crop)
            self.defectPixelThreads = Self.computeThreadsPerGroup(for: defect)
        } catch {
            print("[MetalPipeline] Failed to create compute pipelines: \(error)")
            return nil
        }
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        let neutralDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        neutralDesc.usage = [.shaderRead]
        neutralDesc.storageMode = .shared
        if let neutralTex = device.makeTexture(descriptor: neutralDesc) {
            let one = Float16(1.0).bitPattern
            var pixel: [UInt16] = [one, one, one, one]
            neutralTex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 8)
            self.neutralGainMapTexture = neutralTex
        } else {
            self.neutralGainMapTexture = nil
        }
    }

    @discardableResult
    func updateGainMap(_ map: DNGGainMap?) -> Bool {
        guard let map else {
            cachedGainMapTexture = nil
            cachedGainMapID = nil
            return false
        }
        if map.cacheID == cachedGainMapID, cachedGainMapTexture != nil {
            return true
        }
        cachedGainMapTexture = nil
        cachedGainMapID = nil
        guard map.width >= 2, map.height >= 2, map.rgbaGains.count == map.width * map.height * 4 else {
            return false
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: map.width, height: map.height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return false }
        var packed = [UInt16](repeating: Float16(1.0).bitPattern, count: map.rgbaGains.count)
        for i in 0..<map.rgbaGains.count {
            packed[i] = Float16(map.rgbaGains[i]).bitPattern
        }
        packed.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, map.width, map.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: map.width * 8
                )
            }
        }
        cachedGainMapTexture = tex
        cachedGainMapID = map.cacheID
        return true
    }

    // MARK: - Texture pool helpers

    private func getOrCreateBinTexture(width: Int, height: Int, slot: Int = 0) -> MTLTexture? {
        let i = slot % poolSlotCount
        if let tex = pooledBinTex[i], pooledBinW[i] == width, pooledBinH[i] == height {
            return tex
        }
        let tex = makeR16Texture(width: width, height: height)
        pooledBinTex[i] = tex
        pooledBinW[i] = width
        pooledBinH[i] = height
        return tex
    }

    private func getOrCreateFusedTexture(width: Int, height: Int, slot: Int = 0) -> MTLTexture? {
        let i = slot % poolSlotCount
        if let tex = pooledFusedTex[i], pooledFusedW[i] == width, pooledFusedH[i] == height {
            return tex
        }
        let tex = makePrivateTexture(width: width, height: height)
        pooledFusedTex[i] = tex
        pooledFusedW[i] = width
        pooledFusedH[i] = height
        return tex
    }

    private func acquireLogTexture(width: Int, height: Int, curve: LogCurveType) -> LogFrameTexture? {
        let cached = availableLogTextures.withLock { textures -> SendableBox<MTLTexture>? in
            guard let index = textures.lastIndex(where: { $0.value.width == width && $0.value.height == height }) else {
                return nil
            }
            textures.swapAt(index, textures.count - 1)
            return textures.removeLast()
        }
        guard let texture = cached?.value ?? makePrivateTexture(width: width, height: height) else { return nil }
        return LogFrameTexture(texture: texture, curve: curve) { [weak self] returned in
            guard let self else { return }
            let box = SendableBox(value: returned)
            self.availableLogTextures.withLock { textures in
                if textures.count == self.poolSlotCount { textures.removeFirst() }
                textures.append(box)
            }
        }
    }

    private func getOrCreateCorrectedBayerTexture(width: Int, height: Int, slot: Int = 0) -> MTLTexture? {
        let i = slot % poolSlotCount
        if let tex = pooledCorrectedBayerTex[i], pooledCorrectedBayerW[i] == width, pooledCorrectedBayerH[i] == height { return tex }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        let tex = device.makeTexture(descriptor: desc)
        pooledCorrectedBayerTex[i] = tex
        pooledCorrectedBayerW[i] = width
        pooledCorrectedBayerH[i] = height
        return tex
    }

    /// Releases recording textures to reduce VRAM and cache pressure when idle or stopping recording.
    func trimMemory() {
        pooledRawTex = Array(repeating: nil, count: poolSlotCount)
        pooledRawW = Array(repeating: 0, count: poolSlotCount)
        pooledRawH = Array(repeating: 0, count: poolSlotCount)

        pooledBinTex = Array(repeating: nil, count: poolSlotCount)
        pooledBinW = Array(repeating: 0, count: poolSlotCount)
        pooledBinH = Array(repeating: 0, count: poolSlotCount)

        pooledCorrectedBayerTex = Array(repeating: nil, count: poolSlotCount)
        pooledCorrectedBayerW = Array(repeating: 0, count: poolSlotCount)
        pooledCorrectedBayerH = Array(repeating: 0, count: poolSlotCount)

        pooledFusedTex = Array(repeating: nil, count: poolSlotCount)
        pooledFusedW = Array(repeating: 0, count: poolSlotCount)
        pooledFusedH = Array(repeating: 0, count: poolSlotCount)

        availableLogTextures.withLock { $0.removeAll() }

        pixelBufferPool = nil
        pixelBufferPoolW = 0
        pixelBufferPoolH = 0
        pixelBufferPoolFormat = 0

        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private func getOrCreateScopeTexture(width: Int, height: Int) -> MTLTexture? {
        if let tex = pooledScopeTex, pooledScopeW == width, pooledScopeH == height {
            return tex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        let tex = device.makeTexture(descriptor: desc)
        pooledScopeTex = tex
        pooledScopeW = width
        pooledScopeH = height
        return tex
    }

    private func getOrCreatePixelBuffer(width: Int, height: Int, format: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBuffer? {
        if pixelBufferPool == nil || pixelBufferPoolW != width || pixelBufferPoolH != height || pixelBufferPoolFormat != format {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 16
            ]
            var pool: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(
                nil,
                poolAttrs as CFDictionary,
                attrs as CFDictionary,
                &pool
            )
            guard status == kCVReturnSuccess else { return nil }
            pixelBufferPool = pool
            pixelBufferPoolW = width
            pixelBufferPoolH = height
            pixelBufferPoolFormat = format
        }

        guard let pixelBufferPool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &pixelBuffer)
        guard status == kCVReturnSuccess else { return nil }
        return pixelBuffer
    }

    /// Pre-allocates the CVPixelBufferPool and Metal texture pools ahead of recording so Frame 0 doesn't stall allocating on the fly.
    func prewarm(width: Int, height: Int, curveType: LogCurveType, preferBinnedRAW: Bool = false) {
        let format: OSType
        if use422Encoding {
            format = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        } else if curveType == .linear {
            format = kCVPixelFormatType_32BGRA
        } else {
            format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
        _ = getOrCreatePixelBuffer(width: width, height: height, format: format)
        let rawW = lastRawWidth
        let rawH = lastRawHeight
        let halfW = (rawW / 2) & ~1
        let halfH = (rawH / 2) & ~1
        let policy = Self.rawProcessingPolicy(recording: true, thermal: thermalState,
                                              preferBinnedRAW: preferBinnedRAW, rawWidth: rawW, rawHeight: rawH,
                                              outputWidth: width, outputHeight: height, zoom: zoomFactor,
                                              denoise: denoiseStrength)
        let bin = policy.bin
        for s in 0..<poolSlotCount {
            if rawW > 0 && rawH > 0 {
                if bin { _ = getOrCreateBinTexture(width: halfW, height: halfH, slot: s) }
                let workW = bin ? halfW : rawW
                let workH = bin ? halfH : rawH
                if policy.defectCorrection {
                    _ = getOrCreateCorrectedBayerTexture(width: workW, height: workH, slot: s)
                }
                _ = getOrCreateFusedTexture(width: workW, height: workH, slot: s)
            }
        }
        let divisor = width == 4032 && height == 3024 && curveType != .linear ? 2 : 1
        _ = (0..<poolSlotCount).compactMap { _ in acquireLogTexture(width: width / divisor, height: height / divisor, curve: curveType) }
    }

    /// Attaches standard NCLC color primaries, matrix, and transfer function metadata to pixel buffers.
    static func attachColorMetadata(to pixelBuffer: CVPixelBuffer, curveType: LogCurveType) {
        // The output pool is shared by both log curves. Never leave a previous
        // profile attached when the same pixel buffer is used again.
        if #available(iOS 17.2, *) {
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferLogTransferFunctionKey)
        } else {
            CVBufferRemoveAttachment(pixelBuffer, "LogTransferFunction" as CFString)
        }
        switch curveType {
        case .linear:
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_Linear, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        case .appleLog2:
            // Apple Log 2 is Apple Wide Gamut, not BT.2020. Apple supplies no
            // NCLC primaries identifier for Apple Wide Gamut; the Log 2 attachment
            // identifies the complete profile. BT.2020 is retained only for the
            // profile-defined Y′CbCr conversion matrix.
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey)
            if #available(iOS 26.0, *) {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferLogTransferFunctionKey, kCVImageBufferLogTransferFunction_AppleLog2, .shouldPropagate)
            }
            // Never mis-tag Apple Log 2 as ordinary Apple Log on an older OS.
            // The clip remains a custom stream interpreted manually when grading.
        case .sLog3Cine:
            // No standardized H.273 primaries or transfer ID for this profile.
            // BT.2020 NCL describes only the reversible Y'CbCr transport matrix,
            // not the RGB primaries. Never misidentify this as Rec.2020 RGB.
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey)
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
    }

    /// Encodes an RGB texture into a recording CVPixelBuffer.
    /// For Linear: encodes to 8-bit BGRA (`kCVPixelFormatType_32BGRA`).
    /// For HEVC Main42210 or ProRes: true 10-bit Video Range BT.2020 YCbCr 4:2:2
    /// (`kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange`).
    /// For HEVC Main10: true 10-bit Video Range BT.2020 YCbCr 4:2:0
    /// (`kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`) via direct Metal kernel dispatch.
    /// Returns the pixel buffer along with CVMetalTextures that must be retained until GPU completion.
    private func encodeOutputPixelBuffer(
        from sourceTexture: MTLTexture,
        encodeWidth: Int,
        encodeHeight: Int,
        curveType: LogCurveType,
        cb: MTLCommandBuffer
    ) -> (CVPixelBuffer?, [Any]) {
        if use422Encoding {
            guard let pb = getOrCreatePixelBuffer(width: encodeWidth, height: encodeHeight, format: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange) else {
                return (nil, [])
            }
            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)

            if let unmanaged = CVPixelBufferGetIOSurface(pb) {
                let ioSurface = unmanaged.takeUnretainedValue()
                let descY = Self.surfaceDescriptor(&yDescriptor, .r16Unorm, yW, yH, .shaderWrite)
                let descUV = Self.surfaceDescriptor(&uvDescriptor, .rg16Unorm, uvW, uvH, .shaderWrite)
                if let yTex = device.makeTexture(descriptor: descY, iosurface: ioSurface, plane: 0),
                   let uvTex = device.makeTexture(descriptor: descUV, iosurface: ioSurface, plane: 1),
                   let enc = cb.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(convertYpCbCr422Pipeline)
                    enc.setTexture(sourceTexture, index: 0)
                    enc.setTexture(yTex, index: 1)
                    enc.setTexture(uvTex, index: 2)
                    var cType = Int32(curveType.rawValue)
                    enc.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 0)
                    dispatch(enc, width: uvW, height: uvH, threadsPerGroup: convertYpCbCr422Threads)
                    enc.endEncoding()

                    // Always refresh metadata: pixel buffers are recycled by the pool and may
                    // still carry attachments from a previous curve/codec selection.
                    Self.attachColorMetadata(to: pb, curveType: curveType)
                    return (pb, [])
                }
            }

            guard let texCache = textureCache else { return (nil, []) }
            var cvYOut: CVMetalTexture?
            let statusY = CVMetalTextureCacheCreateTextureFromImage(
                nil, texCache, pb, nil, .r16Unorm, yW, yH, 0, &cvYOut)

            var cvUVOut: CVMetalTexture?
            let statusUV = CVMetalTextureCacheCreateTextureFromImage(
                nil, texCache, pb, nil, .rg16Unorm, uvW, uvH, 1, &cvUVOut)

            guard statusY == kCVReturnSuccess, statusUV == kCVReturnSuccess,
                  let cvY = cvYOut, let yTex = CVMetalTextureGetTexture(cvY),
                  let cvUV = cvUVOut, let uvTex = CVMetalTextureGetTexture(cvUV),
                  let enc = cb.makeComputeCommandEncoder() else {
                return (nil, [])
            }

            enc.setComputePipelineState(convertYpCbCr422Pipeline)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(yTex, index: 1)
            enc.setTexture(uvTex, index: 2)
            var cType = Int32(curveType.rawValue)
            enc.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 0)
            dispatch(enc, width: uvW, height: uvH, threadsPerGroup: convertYpCbCr422Threads)
            enc.endEncoding()

            // Always refresh metadata: pooled buffers may carry stale attachments.
            Self.attachColorMetadata(to: pb, curveType: curveType)
            return (pb, [cvY, cvUV])
        }

        if curveType == .linear {
            guard let pb = getOrCreatePixelBuffer(width: encodeWidth, height: encodeHeight, format: kCVPixelFormatType_32BGRA) else {
                return (nil, [])
            }
            if let unmanaged = CVPixelBufferGetIOSurface(pb) {
                let ioSurface = unmanaged.takeUnretainedValue()
                let desc = Self.surfaceDescriptor(&bgraDescriptor, .bgra8Unorm, encodeWidth, encodeHeight, .shaderWrite)
                if let bgraTex = device.makeTexture(descriptor: desc, iosurface: ioSurface, plane: 0),
                   let enc = cb.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(convertFormatPipeline)
                    enc.setTexture(sourceTexture, index: 0)
                    enc.setTexture(bgraTex, index: 1)
                    dispatch(enc, width: encodeWidth, height: encodeHeight, threadsPerGroup: convertFormatThreads)
                    enc.endEncoding()

                    // Always refresh metadata: pixel buffers are recycled by the pool and may
                    // still carry attachments from a previous curve/codec selection.
                    Self.attachColorMetadata(to: pb, curveType: curveType)
                    return (pb, [])
                }
            }

            guard let texCache = textureCache else { return (nil, []) }
            var cvTexOut: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, texCache, pb, nil, .bgra8Unorm, encodeWidth, encodeHeight, 0, &cvTexOut)
            guard status == kCVReturnSuccess, let cvTex = cvTexOut,
                  let bgraTex = CVMetalTextureGetTexture(cvTex),
                  let enc = cb.makeComputeCommandEncoder() else {
                return (nil, [])
            }
            enc.setComputePipelineState(convertFormatPipeline)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(bgraTex, index: 1)
            dispatch(enc, width: encodeWidth, height: encodeHeight, threadsPerGroup: convertFormatThreads)
            enc.endEncoding()

            // Always refresh metadata: pooled buffers may carry stale attachments.
            Self.attachColorMetadata(to: pb, curveType: curveType)
            return (pb, [cvTex])
        } else {
            guard let pb = getOrCreatePixelBuffer(width: encodeWidth, height: encodeHeight, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) else {
                return (nil, [])
            }
            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)

            if let unmanaged = CVPixelBufferGetIOSurface(pb) {
                let ioSurface = unmanaged.takeUnretainedValue()
                let descY = Self.surfaceDescriptor(&yDescriptor, .r16Unorm, yW, yH, .shaderWrite)
                let descUV = Self.surfaceDescriptor(&uvDescriptor, .rg16Unorm, uvW, uvH, .shaderWrite)
                if let yTex = device.makeTexture(descriptor: descY, iosurface: ioSurface, plane: 0),
                   let uvTex = device.makeTexture(descriptor: descUV, iosurface: ioSurface, plane: 1),
                   let enc = cb.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(convertYpCbCr10Pipeline)
                    enc.setTexture(sourceTexture, index: 0)
                    enc.setTexture(yTex, index: 1)
                    enc.setTexture(uvTex, index: 2)
                    var cType = Int32(curveType.rawValue)
                    enc.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 0)
                    dispatch(enc, width: uvW, height: uvH, threadsPerGroup: convertYpCbCr10Threads)
                    enc.endEncoding()

                    // Always refresh metadata: pixel buffers are recycled by the pool and may
                    // still carry attachments from a previous curve/codec selection.
                    Self.attachColorMetadata(to: pb, curveType: curveType)
                    return (pb, [])
                }
            }

            guard let texCache = textureCache else { return (nil, []) }
            var cvYOut: CVMetalTexture?
            let statusY = CVMetalTextureCacheCreateTextureFromImage(
                nil, texCache, pb, nil, .r16Unorm, yW, yH, 0, &cvYOut)

            var cvUVOut: CVMetalTexture?
            let statusUV = CVMetalTextureCacheCreateTextureFromImage(
                nil, texCache, pb, nil, .rg16Unorm, uvW, uvH, 1, &cvUVOut)

            guard statusY == kCVReturnSuccess, statusUV == kCVReturnSuccess,
                  let cvY = cvYOut, let yTex = CVMetalTextureGetTexture(cvY),
                  let cvUV = cvUVOut, let uvTex = CVMetalTextureGetTexture(cvUV),
                  let enc = cb.makeComputeCommandEncoder() else {
                return (nil, [])
            }

            enc.setComputePipelineState(convertYpCbCr10Pipeline)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(yTex, index: 1)
            enc.setTexture(uvTex, index: 2)
            var cType = Int32(curveType.rawValue)
            enc.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 0)
            dispatch(enc, width: uvW, height: uvH, threadsPerGroup: convertYpCbCr10Threads)
            enc.endEncoding()

            // Always refresh metadata: pooled buffers may carry stale attachments.
            Self.attachColorMetadata(to: pb, curveType: curveType)
            return (pb, [cvY, cvUV])
        }
    }

    /// Combined Main10 conversion for full-resolution recording. No GPU work is encoded until every output binding is valid.
    /// A nil result leaves the caller free to use the original two-pass path.
    private func tryFusedLogPacking(
        scene: MTLTexture, log: MTLTexture, fullRaw: MTLTexture, width: Int, height: Int,
        crop: CropParams, curve: LogCurveType, cb: MTLCommandBuffer
    ) -> (CVPixelBuffer, [Any])? {
        var enabled = log.width * 2 == width && log.height * 2 == height
        #if DEBUG
        enabled = enabled || benchmarkEnableFusedLogPacking || ((combinedExperiment || interleaveCandidate) && Self.selectiveFusionEligible(machine: DeviceCapabilities.hardwareMachineIdentifier(), sceneWidth: scene.width, sceneHeight: scene.height, width: width, height: height, crop: crop, curve: curve, is422: use422Encoding))
        #endif
        let uvHeight = use422Encoding ? height : height / 2
        guard enabled,
              !fusedPackingDisabledAfterError.withLock({ $0 }),
              (!use422Encoding || log.width * 2 == width), curve != .linear,
              width > 0, height > 0, width % 2 == 0, height % 2 == 0,
              let pipeline = fusedLogPackingPipeline,
              let pb = getOrCreatePixelBuffer(width: width, height: height,
                  format: use422Encoding ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
              CVPixelBufferGetPlaneCount(pb) == 2,
              CVPixelBufferGetWidthOfPlane(pb, 0) == width,
              CVPixelBufferGetHeightOfPlane(pb, 0) == height,
              CVPixelBufferGetWidthOfPlane(pb, 1) == width / 2,
              CVPixelBufferGetHeightOfPlane(pb, 1) == uvHeight else { return nil }

        func encode(y: MTLTexture, uv: MTLTexture) -> Bool {
            guard y.width == width, y.height == height,
                  uv.width == width / 2, uv.height == uvHeight,
                  let enc = cb.makeComputeCommandEncoder() else { return false }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(scene, index: 0)
            enc.setTexture(log, index: 1)
            enc.setTexture(fullRaw, index: 2)
            enc.setTexture(y, index: 3)
            enc.setTexture(uv, index: 4)
            var cropParams = crop
            var cType = Int32(curve.rawValue)
            enc.setBytes(&cropParams, length: MemoryLayout<CropParams>.stride, index: 0)
            enc.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 1)
            // Each thread handles four output pixels. Start with 64 threads
            // rather than the standard 256 to limit register pressure.
            var tile = pipeline.maxTotalThreadsPerThreadgroup >= 64
                ? MTLSize(width: 8, height: 8, depth: 1)
                : Self.computeThreadsPerGroup(for: pipeline)
            #if DEBUG
            if let candidate = benchmarkFusedThreadgroup, candidate.width > 0, candidate.height > 0,
               candidate.depth == 1, candidate.width * candidate.height <= pipeline.maxTotalThreadsPerThreadgroup {
                tile = candidate
            }
            #endif
            dispatch(enc, width: width / 2, height: height / 2, threadsPerGroup: tile)
            enc.endEncoding()
            Self.attachColorMetadata(to: pb, curveType: curve)
            #if DEBUG
            benchmarkUsedFusedLogPacking = true
            #endif
            return true
        }

        if let unmanaged = CVPixelBufferGetIOSurface(pb) {
            let ioSurface = unmanaged.takeUnretainedValue()
            let descY = Self.surfaceDescriptor(&yDescriptor, .r16Unorm, width, height, .shaderWrite)
            let descUV = Self.surfaceDescriptor(&uvDescriptor, .rg16Unorm, width / 2, uvHeight, .shaderWrite)
            if let y = device.makeTexture(descriptor: descY, iosurface: ioSurface, plane: 0),
               let uv = device.makeTexture(descriptor: descUV, iosurface: ioSurface, plane: 1),
               encode(y: y, uv: uv) {
                return (pb, [])
            }
        }
        guard let cache = textureCache else { return nil }
        var cvY: CVMetalTexture?
        var cvUV: CVMetalTexture?
        let statusY = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pb, nil, .r16Unorm, width, height, 0, &cvY)
        let statusUV = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pb, nil, .rg16Unorm, width / 2, uvHeight, 1, &cvUV)
        guard statusY == kCVReturnSuccess, statusUV == kCVReturnSuccess,
              let yWrapper = cvY, let uvWrapper = cvUV,
              let y = CVMetalTextureGetTexture(yWrapper),
              let uv = CVMetalTextureGetTexture(uvWrapper),
              encode(y: y, uv: uv) else { return nil }
        return (pb, [yWrapper, uvWrapper])
    }


    // MARK: - Main process (single-pass fused pipeline)

    func process(_ pixelBuffer: CVPixelBuffer,
                 encodeWidth: Int = 2016,
                 encodeHeight: Int = 1512,
                 encodeAsBGRA: Bool = false,
                 slot: Int = 0,
                 flip180: Bool = false,
                 preferBinnedRAW: Bool = false,
                 preserveClipping: Bool = false,
                 compactMonitor: Bool = false,
                 completion: @escaping (LogFrameTexture?, CVPixelBuffer?) -> Void) {
        #if DEBUG
        let t0 = CACurrentMediaTime()
        benchmarkUsedDefectRegion = false
        benchmarkUsedFusedLogPacking = false
        benchmarkUsedAlignedCrop = false
        interleaveCandidate = interleave && encodeAsBGRA && (benchmarkFrame / 12) % 2 == 1
        if interleave && encodeAsBGRA { benchmarkFrame &+= 1 }
        #endif
        let fullW = CVPixelBufferGetWidth(pixelBuffer)
        let fullH = CVPixelBufferGetHeight(pixelBuffer)
        let frameCurve = curveType
        guard fullW >= 3, fullH >= 3, encodeWidth > 0, encodeHeight > 0,
              (0..<poolSlotCount).contains(slot),
              !CVPixelBufferIsPlanar(pixelBuffer) else { completion(nil, nil); return }
        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_14Bayer_RGGB, kCVPixelFormatType_14Bayer_GRBG,
             kCVPixelFormatType_14Bayer_GBRG, kCVPixelFormatType_14Bayer_BGGR:
            break
        default:
            completion(nil, nil); return
        }
        guard let gainMap = cachedGainMapTexture ?? neutralGainMapTexture else {
            completion(nil, nil); return
        }
        lastRawWidth = fullW
        lastRawHeight = fullH

        guard let raw = makeRawTexture(from: pixelBuffer, slot: slot) else {
            print("[MetalPipeline] Failed to create input texture")
            completion(nil, nil); return
        }
        let fullBayer = raw.texture

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { completion(nil, nil); return }

        // Bin compatible Bayer phases before demosaic when the result can
        // cover the output without upscaling. Preserve full RAW for zoom.
        var bayerIn: MTLTexture
        let bayerW: Int
        let bayerH: Int
        let halfW = (fullW / 2) & ~1
        let halfH = (fullH / 2) & ~1
        let policy = Self.rawProcessingPolicy(recording: encodeAsBGRA || processingQuality == .recordQuality,
                                              thermal: thermalState, preferBinnedRAW: preferBinnedRAW,
                                              rawWidth: fullW, rawHeight: fullH, outputWidth: encodeWidth,
                                              outputHeight: encodeHeight, zoom: zoomFactor, denoise: denoiseStrength)
        let shouldBinRaw = policy.bin
        if shouldBinRaw {
            guard let halfTex = getOrCreateBinTexture(width: halfW, height: halfH, slot: slot),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { completion(nil, nil); return }
            enc.setComputePipelineState(binPipeline)
            enc.setTexture(fullBayer, index: 0)
            enc.setTexture(halfTex, index: 1)
            dispatch(enc, width: halfW, height: halfH, threadsPerGroup: binThreads)
            enc.endEncoding()
            bayerIn = halfTex
            bayerW = halfW
            bayerH = halfH
        } else {
            bayerIn = fullBayer
            bayerW = fullW
            bayerH = fullH
        }

        var crop = cropParameters(sourceWidth: bayerW, sourceHeight: bayerH,
                                  width: encodeWidth, height: encodeHeight, flip180: flip180)
        crop.preserveClipping = preserveClipping ? 1 : 0
        crop.rawBinScale = shouldBinRaw ? 2 : 1
        crop.blackLevel = blackLevel
        crop.whiteLevel = whiteLevel

        var region = Self.cropWorkRegion(sourceWidth: bayerW, sourceHeight: bayerH,
                                         outputWidth: encodeWidth, outputHeight: encodeHeight, crop: crop)
        #if DEBUG
        if benchmarkDisableCropRegion { region = nil }
        #endif
        let selectedRegion = region.flatMap { rect in
            debayerRegionPipeline.flatMap { pipeline in debayerRegionThreads.map { (rect, pipeline, $0) } }
        }

        // Defect pixel correction: eliminates hot/stuck sensor photosites using an adaptive
        // 4-element sorting network median filter. Runs when denoiseStrength > 0 and not in critical thermal state.
        let shouldRunDPC = policy.defectCorrection
        if shouldRunDPC {
            // Defect pixel correction operates on (possibly binned) Bayer data.
            guard let correctedBayerPass = getOrCreateCorrectedBayerTexture(width: bayerW, height: bayerH, slot: slot),
                  let encDPC = commandBuffer.makeComputeCommandEncoder() else { completion(nil, nil); return }
            var defectRegion = selectedRegion.flatMap { (rect, _, tile) in
                defectRegionThreads.flatMap { defectTile in
                    Self.defectWorkRegion(sourceWidth: bayerW, sourceHeight: bayerH,
                                          demosaicRegion: rect, demosaicTile: effectiveThreadsPerGroup(tile),
                                          defectTile: effectiveThreadsPerGroup(defectTile))
                }
            }
            #if DEBUG
            if benchmarkDisableDefectRegion { defectRegion = nil }
            #endif
            let selectedDefectRegion = defectRegion.flatMap { rect in
                defectRegionPipeline.flatMap { pipeline in defectRegionThreads.map { (rect, pipeline, $0) } }
            }
            encDPC.setComputePipelineState(selectedDefectRegion?.1 ?? defectPixelPipeline)
            encDPC.setTexture(bayerIn, index: 0)
            encDPC.setTexture(correctedBayerPass, index: 1)
            var debayerParams = DebayerParams(
                bayerPattern: bayerPattern,
                blackLevel: blackLevel,
                whiteLevel: max(whiteLevel, blackLevel + 1e-6),
                lscCoefficients: lscCoefficients
            )
            var defectNoiseParams = DefectPixelParams(shotCoeff: noiseShotCoeff, readCoeff: noiseReadCoeff, denoiseStrength: denoiseStrength)
            encDPC.setBytes(&debayerParams, length: MemoryLayout<DebayerParams>.stride, index: 0)
            encDPC.setBytes(&defectNoiseParams, length: MemoryLayout<DefectPixelParams>.stride, index: 1)
            if let (rect, _, tile) = selectedDefectRegion {
                #if DEBUG
                benchmarkUsedDefectRegion = true
                #endif
                var origin = SIMD2<UInt32>(UInt32(rect.x), UInt32(rect.y))
                encDPC.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 2)
                dispatch(encDPC, width: rect.width, height: rect.height, threadsPerGroup: tile)
            } else {
                dispatch(encDPC, width: bayerW, height: bayerH, threadsPerGroup: defectPixelThreads)
            }
            encDPC.endEncoding()
            bayerIn = correctedBayerPass
        }


        var params = FusedParams(
            bayerPattern: bayerPattern, blackLevel: blackLevel,
            whiteLevel: max(whiteLevel, blackLevel + 1e-6), curveType: Int32(frameCurve.rawValue),
            wbGains: wbParams.gains, lscCoefficients: lscCoefficients, greenBalance: greenBalance, headroomScale: 1.0
        )
        var cMatrix = wbParams.colorMatrix
        // ── Single-Pass Fused Debayer: Demosaic + LSC + WB + CCM in ONE kernel ──
        // Emits scene-linear RGB so crop/scale works cleanly in linear space;
        // the official log OETF is applied as part of the final crop pass.
        guard let fusedOut = getOrCreateFusedTexture(width: bayerW, height: bayerH, slot: slot),
              let enc = commandBuffer.makeComputeCommandEncoder() else {
            completion(nil, nil); return
        }
        do {
            enc.setComputePipelineState(selectedRegion?.1 ?? debayerFusedPipeline)
            enc.setTexture(bayerIn, index: 0)
            enc.setTexture(fusedOut, index: 1)
            enc.setTexture(gainMap, index: 2)
            enc.setBytes(&params, length: MemoryLayout<FusedParams>.stride, index: 0)
            enc.setBytes(&lscParams, length: MemoryLayout<LSCParams>.stride, index: 1)
            enc.setBytes(&cMatrix, length: MemoryLayout<simd_float3x3>.stride, index: 2)
            if let (region, _, regionThreads) = selectedRegion {
                var origin = SIMD2<UInt32>(UInt32(region.x), UInt32(region.y))
                enc.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 3)
                dispatch(enc, width: region.width, height: region.height, threadsPerGroup: regionThreads)
            } else {
                dispatch(enc, width: bayerW, height: bayerH, threadsPerGroup: debayerFusedThreads)
            }
            enc.endEncoding()
        }

        var outputPB: CVPixelBuffer?
        var retainedCVTextures: [Any] = []
        // Only the monitor is reduced. All four independent log samples
        // feed the full-resolution P010 encoder planes before preview averaging.
        let compact = compactMonitor && encodeAsBGRA &&
            frameCurve != .linear && encodeWidth == 4032 && encodeHeight == 3024
        let divisor = compact ? 2 : 1
        guard let monitor = acquireLogTexture(width: encodeWidth / divisor, height: encodeHeight / divisor, curve: frameCurve) else {
            completion(nil, nil); return
        }
        let logFrame: LogFrameTexture
        if encodeAsBGRA,
           let fused = tryFusedLogPacking(scene: fusedOut, log: monitor.texture,
               fullRaw: fullBayer, width: encodeWidth, height: encodeHeight, crop: crop, curve: frameCurve, cb: commandBuffer) {
            logFrame = monitor
            outputPB = fused.0
            retainedCVTextures = fused.1
        } else {
            if compact {
                guard let full = acquireLogTexture(width: encodeWidth, height: encodeHeight, curve: frameCurve) else {
                    completion(nil, nil); return
                }
                logFrame = full
            } else { logFrame = monitor }
            guard let logEncoder = commandBuffer.makeComputeCommandEncoder() else {
                completion(nil, nil); return
            }
            var selectedLogPipeline = logEncodePipeline
            var selectedLogThreads = logEncodeThreads
            #if DEBUG
            if benchmarkEnableAlignedCrop || interleaveCandidate, encodeAsBGRA, !use422Encoding,
               frameCurve == .appleLog2 || frameCurve == .sLog3Cine,
               encodeWidth == 2016, encodeHeight == 1512,
               !alignedDisabled.withLock({ $0 }), let aligned = alignedCropPipeline,
               crop.rawBinScale == 1, crop.scaleX == 2, crop.scaleY == 2,
               crop.startX == 1, crop.startY == 1,
               fusedOut.width == encodeWidth * 2, fusedOut.height == encodeHeight * 2 {
                selectedLogPipeline = aligned
                selectedLogThreads = Self.computeThreadsPerGroup(for: aligned)
                benchmarkUsedAlignedCrop = true
            }
            #endif
            logEncoder.setComputePipelineState(selectedLogPipeline)
            logEncoder.setTexture(fusedOut, index: 0)
            logEncoder.setTexture(logFrame.texture, index: 1)
            logEncoder.setTexture(fullBayer, index: 2)
            logEncoder.setBytes(&crop, length: MemoryLayout<CropParams>.stride, index: 0)
            var cType = Int32(logFrame.curve.rawValue)
            logEncoder.setBytes(&cType, length: MemoryLayout<Int32>.stride, index: 1)
            dispatch(logEncoder, width: encodeWidth, height: encodeHeight, threadsPerGroup: selectedLogThreads)
            logEncoder.endEncoding()

            if encodeAsBGRA {
                let encoded = encodeOutputPixelBuffer(
                    from: logFrame.texture,
                    encodeWidth: encodeWidth,
                    encodeHeight: encodeHeight,
                    curveType: frameCurve,
                    cb: commandBuffer
                )
                outputPB = encoded.0
                retainedCVTextures = encoded.1
            }

        }

        let outputPBBox = SendableBox(value: outputPB)
        let retainedTexturesBox = SendableBox(value: retainedCVTextures)
        let rawLifetime = SendableBox(value: (pixelBuffer, raw.wrapper))
        let completionBox = SendableBox(value: completion)
        #if DEBUG
        let compareStages = interleave
        let usedAligned = benchmarkUsedAlignedCrop
        let usedFusedPackingInFrame = benchmarkUsedFusedLogPacking
        #else
        let usedFusedPackingInFrame = compact && logFrame.texture.width != encodeWidth
        #endif
        commandBuffer.addCompletedHandler { [weak self] cb in
            defer {
                withExtendedLifetime(rawLifetime) {}
                withExtendedLifetime(retainedTexturesBox) {}
            }
            #if DEBUG
            let dtMs = (CACurrentMediaTime() - t0) * 1000.0
            let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            self?.benchmarkGPUTime.withLock { $0 = gpuMs }
            if encodeAsBGRA {
                let method = usedFusedPackingInFrame ? "fused" : (usedAligned ? "aligned" : "baseline")
                let key = cb.status == .completed ? method : method + "Failed"
                if usedAligned && cb.status != .completed { self?.alignedDisabled.withLock { $0 = true } }
                let paired = compareStages && cb.status == .completed
                let validGPUTime = cb.gpuStartTime > 0 && gpuMs > 0
                self?.liveTiming.withLock {
                    $0.add("processingWall", dtMs)
                    if paired {
                        $0.add(method + "Wall", dtMs)
                        if validGPUTime { $0.add(method + "GPU", gpuMs) }
                    }
                    if validGPUTime { $0.add("gpuExecution", gpuMs) }
                }
                self?.livePackingCounts.withLock { $0[key, default: 0] += 1 }
            }
            #endif
            if let error = cb.error {
                print("[MetalPipeline] ERROR: Command buffer failed: \(error.localizedDescription)")
            }
            if usedFusedPackingInFrame, cb.status != .completed {
                self?.fusedPackingDisabledAfterError.withLock { $0 = true }
                print("[MetalPipeline] Experimental fused packing disabled after GPU failure")
            }
            if cb.status == .completed {
                completionBox.value(logFrame, outputPBBox.value)
            } else {
                completionBox.value(nil, nil)
            }
        }
        commandBuffer.commit()
    }

    // MARK: - Preview-Only (lightweight capture path)

    /// Thermal pressure may change monitoring work, never the nominal recording recipe.
    /// Explicit lens-specific binning remains identical to the nominal reference.
    static func rawProcessingPolicy(recording: Bool, thermal: ProcessInfo.ThermalState,
                                    preferBinnedRAW: Bool, rawWidth: Int, rawHeight: Int,
                                    outputWidth: Int, outputHeight: Int, zoom: Float,
                                    denoise: Float) -> (bin: Bool, defectCorrection: Bool) {
        let elevated = thermal == .serious || thermal == .critical
        let bin = (preferBinnedRAW || (!recording && elevated)) &&
            canBinRAW(rawWidth: rawWidth, rawHeight: rawHeight, outputWidth: outputWidth,
                      outputHeight: outputHeight, zoom: zoom)
        let workWidth = bin ? (rawWidth / 2) & ~1 : rawWidth
        return (bin, (recording || !elevated) && workWidth <= 4096 && denoise > 0.001)
    }

    /// The half-resolution Bayer texture must cover both requested output axes.
    /// This is equivalent to checking the largest centered aspect-ratio crop:
    /// if either axis is too small, that crop would require upsampling.
    static func canBinRAW(rawWidth: Int, rawHeight: Int, outputWidth: Int,
                          outputHeight: Int, zoom: Float) -> Bool {
        guard rawWidth >= 4, rawHeight >= 4, outputWidth > 0, outputHeight > 0,
              zoom <= 1.001 else { return false }
        let halfWidth = (rawWidth / 2) & ~1
        let halfHeight = (rawHeight / 2) & ~1
        return halfWidth >= outputWidth && halfHeight >= outputHeight
    }

    /// Fast preview path: delegates to process with encodeAsBGRA: false.
    /// Runs single-pass fused debayer + crop/scale + log OETF with zero CVPixelBuffer allocation.
    func processPreviewOnly(_ pixelBuffer: CVPixelBuffer,
                            encodeWidth: Int = 2016,
                            encodeHeight: Int = 1512,
                            slot: Int = 0,
                            preferBinnedPreview: Bool = false,
                            preserveClipping: Bool = false,
                            completion: @escaping (LogFrameTexture?) -> Void) {
        process(pixelBuffer, encodeWidth: encodeWidth, encodeHeight: encodeHeight,
                encodeAsBGRA: false, slot: slot, preferBinnedRAW: preferBinnedPreview,
                preserveClipping: preserveClipping) { texture, _ in
            completion(texture)
        }
    }

    private func cropParameters(sourceWidth: Int, sourceHeight: Int, width: Int, height: Int, flip180: Bool) -> CropParams {
        let srcW = Float(sourceWidth), srcH = Float(sourceHeight)
        let dstW = Float(width), dstH = Float(height)
        let srcAspect = srcW / srcH, dstAspect = dstW / dstH

        var cropW = srcW
        var cropH = srcH
        if srcAspect > dstAspect + 0.001 {
            cropW = (srcH * dstAspect).rounded(.toNearestOrEven)
        } else if srcAspect < dstAspect - 0.001 {
            cropH = (srcW / dstAspect).rounded(.toNearestOrEven)
        }

        let exactNativeSize = sourceWidth == width && sourceHeight == height && !flip180 && zoomFactor <= 1.001
        let zoom = exactNativeSize ? 1 : max(1, min(2, zoomFactor))
        cropW = (cropW / zoom).rounded(.toNearestOrEven)
        cropH = (cropH / zoom).rounded(.toNearestOrEven)
        let scaleX = cropW / dstW, scaleY = cropH / dstH
        return CropParams(scaleX: scaleX, scaleY: scaleY,
                          startX: (srcW - cropW) * 0.5 + 0.5 * scaleX,
                          startY: (srcH - cropH) * 0.5 + 0.5 * scaleY,
                          flip180: flip180 ? 1 : 0)
    }

    /// Conservative union of all source texels sampled by cropAndEncodeLog.
    /// Its four bilinear taps extend by scale/4 plus filter support; the
    /// clipping scan extends by scale/2. A four-texel guard covers both and
    /// GPU floating-point/coordinate rounding. Reversing output order does
    /// not change the union. DPC uses a separately expanded region when safe.
    static func cropWorkRegion(sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int,
                               crop: CropParams) -> (x: Int, y: Int, width: Int, height: Int)? {
        func axis(source: Int, output: Int, start: Float, scale: Float) -> (Int, Int)? {
            guard source > 0, source <= 32768, output > 0, output <= 32768,
                  start.isFinite, scale.isFinite, scale > 0, scale <= Float(source) else { return nil }
            let first = Double(start)
            let last = first + Double(output - 1) * Double(scale)
            let guardBand = Double(scale) * 0.5 + 4
            let low = max(0, min(Double(source - 1), floor(first - guardBand)))
            let high = max(low + 1, min(Double(source), ceil(last + guardBand) + 1))
            // Align the leading edge to the default tile for locality.
            let lo = Int(low) & ~15
            let hi = min(source, (Int(high) + 15) & ~15)
            return (lo, hi - lo)
        }
        guard let (x, w) = axis(source: sourceWidth, output: outputWidth, start: crop.startX, scale: crop.scaleX),
              let (y, h) = axis(source: sourceHeight, output: outputHeight, start: crop.startY, scale: crop.scaleY),
              w > 0, h > 0, Double(w) * Double(h) < 0.9 * Double(sourceWidth) * Double(sourceHeight) else { return nil }
        return (x, y, w, h)
    }

    // The demosaic region kernel bounds-checks against the full texture, not
    // the region. Include its padded dispatch threads, then a two-texel halo
    // for every reflected Bayer read. Bin (if present) still fills its entire
    // texture; clipping still reads the original full RAW where required.
    static func defectWorkRegion(sourceWidth: Int, sourceHeight: Int,
                                 demosaicRegion: (x: Int, y: Int, width: Int, height: Int),
                                 demosaicTile: MTLSize, defectTile: MTLSize) -> (x: Int, y: Int, width: Int, height: Int)? {
        func axis(source: Int, origin: Int, length: Int, demosaicStep: Int, defectStep: Int) -> (Int, Int)? {
            guard source > 0, source <= 32768, origin >= 0, origin < source,
                  length > 0, length <= source - origin,
                  demosaicStep > 0, demosaicStep <= 32768, defectStep > 0, defectStep <= 32768 else { return nil }
            let dispatchedEnd = min(source, origin + ((length + demosaicStep - 1) / demosaicStep) * demosaicStep)
            let lo = max(0, origin - 2) / defectStep * defectStep
            let haloEnd = min(source, dispatchedEnd + 2)
            let hi = min(source, ((haloEnd + defectStep - 1) / defectStep) * defectStep)
            return (lo, hi - lo)
        }
        guard let (x, w) = axis(source: sourceWidth, origin: demosaicRegion.x, length: demosaicRegion.width,
                                demosaicStep: demosaicTile.width, defectStep: defectTile.width),
              let (y, h) = axis(source: sourceHeight, origin: demosaicRegion.y, length: demosaicRegion.height,
                                demosaicStep: demosaicTile.height, defectStep: defectTile.height),
              w > 0, h > 0, Double(w) * Double(h) < 0.9 * Double(sourceWidth) * Double(sourceHeight) else { return nil }
        return (x, y, w, h)
    }

    func makeScopeData(from frame: LogFrameTexture,
                       sampleWidth: Int = 96,
                       sampleHeight: Int = 54,
                       completion: @escaping (ScopeData?) -> Void) {
        let canSample = scopeInFlight.withLock { busy in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard canSample else { completion(nil); return }
        // Take four stratified point samples per original scope cell. Keeping
        // source values rather than averaging them avoids inventing midtones.
        let width = max(16, sampleWidth) * 2
        let height = max(16, sampleHeight) * 2
        guard let output = getOrCreateScopeTexture(width: width, height: height),
              let cb = scopeCommandQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            scopeInFlight.withLock { $0 = false }
            completion(nil)
            return
        }

        let texture = frame.texture
        enc.setComputePipelineState(cropAndResamplePipeline)
        enc.setTexture(texture, index: 0)
        enc.setTexture(output, index: 1)
        dispatch(enc, width: width, height: height, threadsPerGroup: cropAndResampleThreads)
        enc.endEncoding()
        let outputBox = SendableBox(value: output)
        let completionBox = SendableBox(value: completion)
        cb.addCompletedHandler { [weak self, frame] command in
            defer {
                self?.scopeInFlight.withLock { $0 = false }
                withExtendedLifetime(frame) {}
            }
            guard command.status == .completed else { completionBox.value(nil); return }
            let componentsPerPixel = 4
            let bytesPerComponent = MemoryLayout<UInt16>.stride
            let bytesPerRow = width * componentsPerPixel * bytesPerComponent
            let totalElements = width * height * componentsPerPixel
            withUnsafeTemporaryAllocation(of: UInt16.self, capacity: totalElements) { buffer in
                if let base = buffer.baseAddress {
                    outputBox.value.getBytes(
                        base,
                        bytesPerRow: bytesPerRow,
                        from: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0
                    )
                    let scope = ScopeData.make(
                        fromHalfRGBAPointer: base,
                        count: totalElements,
                        width: width,
                        height: height,
                        curve: frame.curve
                    )
                    completionBox.value(scope)
                } else {
                    completionBox.value(nil)
                }
            }
        }
        cb.commit()
    }

    // MARK: - Texture helpers

    private func makeRawTexture(from pixelBuffer: CVPixelBuffer, slot: Int = 0) -> (texture: MTLTexture, wrapper: CVMetalTexture?)? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // 1. Direct zero-copy IOSurface binding (instantaneous, bypasses CVMetalTextureCache overhead)
        if let unmanaged = CVPixelBufferGetIOSurface(pixelBuffer) {
            let ioSurface = unmanaged.takeUnretainedValue()
            let desc = Self.surfaceDescriptor(&rawDescriptor, .r16Unorm, width, height, .shaderRead)
            if let tex = device.makeTexture(descriptor: desc, iosurface: ioSurface, plane: 0) {
                return (tex, nil)
            }
        }

        // 2. CVMetalTextureCache fallback
        if let textureCache {
            var cvTextureIn: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil,
                .r16Unorm, width, height, 0, &cvTextureIn)
            if status == kCVReturnSuccess,
               let cvTextureIn,
               let tex = CVMetalTextureGetTexture(cvTextureIn) {
                return (tex, cvTextureIn)
            }
        }
        guard let tex = copyBayerToTexture(pixelBuffer, slot: slot) else { return nil }
        return (tex, nil)
    }

    private func copyBayerToTexture(_ pixelBuffer: CVPixelBuffer, slot: Int = 0) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let i = slot % poolSlotCount
        let texture: MTLTexture
        if let pooled = pooledRawTex[i], pooledRawW[i] == width, pooledRawH[i] == height {
            texture = pooled
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let newTex = device.makeTexture(descriptor: desc) else { return nil }
            pooledRawTex[i] = newTex
            pooledRawW[i] = width
            pooledRawH[i] = height
            texture = newTex
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= width * MemoryLayout<UInt16>.stride else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: base,
            bytesPerRow: bytesPerRow)
        return texture
    }

    private func makeR16Texture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func makePrivateTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private static func computeThreadsPerGroup(for state: MTLComputePipelineState) -> MTLSize {
        // Optimal 16x16 2D tile (256 threads) on Apple Silicon maximizes GPU EU occupancy
        // and L1 texture cache locality while preventing register spilling.
        if state.maxTotalThreadsPerThreadgroup >= 256 {
            return MTLSize(width: 16, height: 16, depth: 1)
        } else {
            let tw = state.threadExecutionWidth
            let th = max(1, state.maxTotalThreadsPerThreadgroup / tw)
            return MTLSize(width: tw, height: th, depth: 1)
        }
    }

    private func effectiveThreadsPerGroup(_ threadsPerGroup: MTLSize) -> MTLSize {
        var tile = threadsPerGroup
        #if DEBUG
        if let candidate = benchmarkThreadgroup, candidate.width > 0, candidate.height > 0,
           candidate.depth == 1, candidate.width * candidate.height <= tile.width * tile.height {
            tile = candidate
        }
        #endif
        return tile
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, width: Int, height: Int, threadsPerGroup: MTLSize) {
        let tile = effectiveThreadsPerGroup(threadsPerGroup)
        let tw = tile.width
        let th = tile.height
        let groups = MTLSize(
            width: (width + tw - 1) / tw,
            height: (height + th - 1) / th,
            depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tile)
    }
}
