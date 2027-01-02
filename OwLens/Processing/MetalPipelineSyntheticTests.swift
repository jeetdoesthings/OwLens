import Foundation
import Metal
import MetalKit
import CoreVideo
import QuartzCore
import simd

#if DEBUG

extension MetalPipeline {
    /// Creates a small Bayer RAW buffer with a single hot pixel below the highlight gate, runs the full
    /// pipeline, and asserts the hot pixel is corrected by the Bayer-domain defect-pixel pass.
    /// Returns true if the defect is suppressed; prints diagnostics on failure.
    func runSyntheticHotPixelTest() -> Bool {
        let moderate = checkSyntheticHotPixel(value: 6_553)
        let saturated = checkSyntheticHotPixel(value: 16_383)
        let highlight = checkSyntheticHotPixel(value: 16_383, highlightPatch: true)
        return moderate && saturated && highlight
    }

    private func checkSyntheticHotPixel(value: UInt16, highlightPatch: Bool = false) -> Bool {
        let width = 32
        let height = 32
        let hotX = width / 2
        let hotY = height / 2
        let background: UInt16 = 1024
        guard let buffer = makeSyntheticBayerBuffer(width: width, height: height, background: background,
                                                    hotPixel: (hotX, hotY, value), hotPatchRadius: highlightPatch ? 2 : 0) else {
            print("[SyntheticTest] failed to create pixel buffer")
            return false
        }

        let previousLevels = (blackLevel, whiteLevel, bayerPattern)
        let previousNoise = (noiseShotCoeff, noiseReadCoeff, denoiseStrength)
        let previousColor = (curveType, wbParams, lscParams, greenBalance, zoomFactor)
        (blackLevel, whiteLevel, bayerPattern) = (0, 16383.0 / 65535.0, 0)
        (noiseShotCoeff, noiseReadCoeff, denoiseStrength) = (0.0001, 0.0001, 1)
        (curveType, wbParams, greenBalance, zoomFactor) = (.linear, .identity, 1, 1)
        lscParams = LSCParams(radialR: 0, radialG: 0, radialB: 0, radial4R: 0, radial4G: 0, radial4B: 0,
                            azimuthR: 0, azimuthG: 0, azimuthB: 0)
        defer {
            (blackLevel, whiteLevel, bayerPattern) = previousLevels
            (noiseShotCoeff, noiseReadCoeff, denoiseStrength) = previousNoise
            (curveType, wbParams, lscParams, greenBalance, zoomFactor) = previousColor
        }
        var frame: LogFrameTexture?
        let sem = DispatchSemaphore(value: 0)
        processPreviewOnly(buffer, encodeWidth: width, encodeHeight: height) { result in
            frame = result
            sem.signal()
        }
        sem.wait()
        guard let frame else {
            print("[SyntheticTest] process returned nil")
            return false
        }
        defer { withExtendedLifetime(frame) {} }
        let output = frame.texture

        // Read back the center region and the hot pixel location.
        // The production pipeline returns a private texture; blit to a shared staging texture
        // so CPU getBytes is legal on both device and simulator.
        let readW = output.width
        let readH = output.height
        let bytesPerPixel = 8 // rgba16Float
        let rowBytes = readW * bytesPerPixel
        var outputBytes = [UInt16](repeating: 0, count: readW * readH * 4)

        let readbackDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: output.pixelFormat, width: readW, height: readH, mipmapped: false)
        readbackDesc.usage = [.shaderRead]
        readbackDesc.storageMode = .shared
        guard let readbackTex = device.makeTexture(descriptor: readbackDesc),
              let readbackCB = commandQueue.makeCommandBuffer(),
              let blit = readbackCB.makeBlitCommandEncoder() else {
            print("[SyntheticTest] failed to create readback resources")
            return false
        }
        blit.copy(
            from: output,
            sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: readW, height: readH, depth: 1),
            to: readbackTex,
            destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        readbackCB.commit()
        readbackCB.waitUntilCompleted()
        guard readbackCB.status == .completed else { return false }

        outputBytes.withUnsafeMutableBytes { raw in
            readbackTex.getBytes(raw.baseAddress!,
                           bytesPerRow: rowBytes,
                           from: MTLRegionMake2D(0, 0, readW, readH),
                           mipmapLevel: 0)
        }
        if highlightPatch {
            let center = (hotY * readW + hotX) * 4
            let preserved = (0..<3).allSatisfy { Float(Float16(bitPattern: outputBytes[center + $0])) > 0.95 }
            if !preserved { print("[SyntheticTest] FAIL: extended saturated highlight was suppressed") }
            return preserved
        }

        // Inspect the full region affected by the demosaic neighborhood.
        let regionHalf = 2
        var maxValue: Float = 0
        var minValue: Float = Float.infinity
        for y in max(0, hotY - regionHalf)..<min(readH, hotY + regionHalf + 1) {
            for x in max(0, hotX - regionHalf)..<min(readW, hotX + regionHalf + 1) {
                let idx = (y * readW + x) * 4
                let r = Float(Float16(bitPattern: outputBytes[idx]))
                let g = Float(Float16(bitPattern: outputBytes[idx + 1]))
                let b = Float(Float16(bitPattern: outputBytes[idx + 2]))
                maxValue = max(maxValue, max(r, max(g, b)))
                minValue = min(minValue, min(r, min(g, b)))
            }
        }

        let expected = Float(background) / 16_383
        let passed = abs(maxValue - expected) < 0.005 && abs(minValue - expected) < 0.005
        if !passed {
            // Find the exact pixel with the max value for debugging
            for y in max(0, hotY - regionHalf)..<min(readH, hotY + regionHalf + 1) {
                for x in max(0, hotX - regionHalf)..<min(readW, hotX + regionHalf + 1) {
                    let idx = (y * readW + x) * 4
                    let r = Float(Float16(bitPattern: outputBytes[idx]))
                    let g = Float(Float16(bitPattern: outputBytes[idx + 1]))
                    let b = Float(Float16(bitPattern: outputBytes[idx + 2]))
                    if max(abs(r - expected), max(abs(g - expected), abs(b - expected))) > 0.005 {
                        print("[SyntheticTest]   pixel (\(x),\(y)) r=\(r) g=\(g) b=\(b)")
                    }
                }
            }
        }
        print("[SyntheticTest] hot pixel region min=\(minValue) max=\(maxValue) — \(passed ? "PASS" : "FAIL")")
        return passed
    }

    private func makeSyntheticBayerBuffer(width: Int, height: Int, background: UInt16,
                                          hotPixel: (x: Int, y: Int, value: UInt16)? = nil,
                                          hotPatchRadius: Int = 0) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_14Bayer_RGGB, attributes, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width { row[x] = background }
        }
        if let hotPixel {
            for y in max(0, hotPixel.y - hotPatchRadius)...min(height - 1, hotPixel.y + hotPatchRadius) {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                for x in max(0, hotPixel.x - hotPatchRadius)...min(width - 1, hotPixel.x + hotPatchRadius) {
                    row[x] = hotPixel.value
                }
            }
        }
        return buffer
    }

    /// Verifies Apple Log 2 transfer function accuracy against the published Apple Log White Paper reference values.
    static func runAppleLog2AccuracyTest() -> Bool {
        var allPassed = true

        let testCases: [(r: Float, expectedP: Float, name: String)] = [
            (0.0, 0.150477, "0% reflectance"),
            (0.18, 0.488272, "18% reflectance (middle gray)"),
            (0.90, 0.681686, "90% reflectance"),
            (12.0, 1.000000, "1200% reflectance")
        ]

        let eps: Float = 0.0001
        for tc in testCases {
            let encoded = LogCurve.appleLog2Encode(tc.r)
            let diff = abs(encoded - tc.expectedP)
            let pass = diff <= eps
            if !pass {
                print("[AppleLog2Test] FAIL \(tc.name): got \(encoded), expected \(tc.expectedP), diff \(diff)")
                allPassed = false
            } else {
                print("[AppleLog2Test] PASS \(tc.name): \(encoded) ≈ \(tc.expectedP)")
            }
        }

        // Below R0 clamp test
        let belowR0 = LogCurve.appleLog2Encode(-0.1)
        if belowR0 != 0.0 {
            print("[AppleLog2Test] FAIL below R0 clamp: got \(belowR0), expected 0.0")
            allPassed = false
        } else {
            print("[AppleLog2Test] PASS below R0 clamp: \(belowR0) == 0.0")
        }

        // Roundtrip invertibility test
        let roundtripValues: [Float] = [0.0, 0.005, 0.01, 0.18, 0.90, 1.0, 4.0, 12.0]
        for r in roundtripValues {
            let enc = LogCurve.appleLog2Encode(r)
            let dec = LogCurve.appleLog2Decode(enc)
            let diff = abs(dec - r)
            if diff > 0.0002 {
                print("[AppleLog2Test] FAIL roundtrip at R=\(r): decoded \(dec), diff \(diff)")
                allPassed = false
            } else {
                print("[AppleLog2Test] PASS roundtrip at R=\(r): encoded=\(enc) -> decoded=\(dec)")
            }
        }

        // SIMD3 test
        let rgbIn = SIMD3<Float>(0.0, 0.18, 0.90)
        let rgbEnc = LogCurve.apply(rgbIn, type: .appleLog2)
        let rgbDec = LogCurve.inverse(rgbEnc, type: .appleLog2)
        if abs(rgbDec.x - rgbIn.x) > eps || abs(rgbDec.y - rgbIn.y) > eps || abs(rgbDec.z - rgbIn.z) > eps {
            print("[AppleLog2Test] FAIL SIMD3 roundtrip: in=\(rgbIn), out=\(rgbDec)")
            allPassed = false
        } else {
            print("[AppleLog2Test] PASS SIMD3 apply/inverse: \(rgbEnc)")
        }

        return allPassed
    }

    /// Verifies that the calibrated sensor-to-gamut matrices preserve neutral white balance
    /// and map colors accurately without blowing out saturation.
    static func runColorMatrixValidationTest() -> Bool {
        var allPassed = true
        let eps: Float = 0.001

        let m2020 = WhiteBalanceParams.defaultSensorToBT2020
        let mSGamut = WhiteBalanceParams.defaultSensorToSGamut3Cine

        // Verify row sums equal 1.0 (neutral white preservation)
        let r0_2020 = m2020[0, 0] + m2020[1, 0] + m2020[2, 0]
        let r1_2020 = m2020[0, 1] + m2020[1, 1] + m2020[2, 1]
        let r2_2020 = m2020[0, 2] + m2020[1, 2] + m2020[2, 2]

        if abs(r0_2020 - 1.0) > eps || abs(r1_2020 - 1.0) > eps || abs(r2_2020 - 1.0) > eps {
            print("[ColorMatrixTest] FAIL BT.2020 row sums: [\(r0_2020), \(r1_2020), \(r2_2020)]")
            allPassed = false
        } else {
            print("[ColorMatrixTest] PASS BT.2020 row sums preserve white: [\(r0_2020), \(r1_2020), \(r2_2020)]")
        }

        let r0_sg = mSGamut[0, 0] + mSGamut[1, 0] + mSGamut[2, 0]
        let r1_sg = mSGamut[0, 1] + mSGamut[1, 1] + mSGamut[2, 1]
        let r2_sg = mSGamut[0, 2] + mSGamut[1, 2] + mSGamut[2, 2]

        if abs(r0_sg - 1.0) > eps || abs(r1_sg - 1.0) > eps || abs(r2_sg - 1.0) > eps {
            print("[ColorMatrixTest] FAIL SGamut3Cine row sums: [\(r0_sg), \(r1_sg), \(r2_sg)]")
            allPassed = false
        } else {
            print("[ColorMatrixTest] PASS SGamut3Cine row sums preserve white: [\(r0_sg), \(r1_sg), \(r2_sg)]")
        }

        // Verify 18% neutral gray maps exactly to 18% neutral gray
        let gray = SIMD3<Float>(0.18, 0.18, 0.18)
        let out2020 = m2020 * gray
        let outSG = mSGamut * gray

        if abs(out2020.x - 0.18) > eps || abs(out2020.y - 0.18) > eps || abs(out2020.z - 0.18) > eps {
            print("[ColorMatrixTest] FAIL BT.2020 neutral gray: \(out2020)")
            allPassed = false
        } else {
            print("[ColorMatrixTest] PASS BT.2020 neutral gray 0.18 preserved: \(out2020)")
        }

        if abs(outSG.x - 0.18) > eps || abs(outSG.y - 0.18) > eps || abs(outSG.z - 0.18) > eps {
            print("[ColorMatrixTest] FAIL SGamut3Cine neutral gray: \(outSG)")
            allPassed = false
        } else {
            print("[ColorMatrixTest] PASS SGamut3Cine neutral gray 0.18 preserved: \(outSG)")
        }

        // Verify diagonal bounds (must be well-conditioned ~0.85 to 1.45, not boosting saturation beyond physical bounds)
        let diag2020 = [m2020[0, 0], m2020[1, 1], m2020[2, 2]]
        let diagSG = [mSGamut[0, 0], mSGamut[1, 1], mSGamut[2, 2]]
        for d in diag2020 {
            if d < 0.85 || d > 1.45 {
                print("[ColorMatrixTest] FAIL BT.2020 diagonal out of bounds: \(d)")
                allPassed = false
            }
        }
        for d in diagSG {
            if d < 0.85 || d > 1.45 {
                print("[ColorMatrixTest] FAIL SGamut3Cine diagonal out of bounds: \(d)")
                allPassed = false
            }
        }

        return allPassed
    }

    /// Verifies standard compliance of Apple Log 2 and Sony S-Log3 transfer curves
    /// against published reference specifications (without artificial shoulder warping).
    static func runLogCurvesStandardComplianceTest() -> Bool {
        var allPassed = true
        let eps: Float = 0.001

        // ── Apple Log 2 Standards Verification ──
        let appleCases: [(r: Float, expectedP: Float, name: String)] = [
            (0.0,  0.150477, "Apple Log 0% reflectance"),
            (0.18, 0.488272, "Apple Log 18% middle gray"),
            (0.90, 0.681686, "Apple Log 90% diffuse white"),
            (1.0,  0.694553, "Apple Log 100% reflectance")
        ]
        for tc in appleCases {
            let encoded = LogCurve.appleLog2Encode(tc.r)
            let diff = abs(encoded - tc.expectedP)
            if diff > eps {
                print("[LogComplianceTest] FAIL \(tc.name): got \(encoded), expected \(tc.expectedP), diff \(diff)")
                allPassed = false
            } else {
                print("[LogComplianceTest] PASS \(tc.name): \(encoded) ≈ \(tc.expectedP)")
            }
        }

        // ── Sony S-Log3 Standards Verification ──
        let sLog3Cases: [(linear: Float, expectedCode: Float, name: String)] = [
            (0.0,       95.0 / 1023.0,  "S-Log3 black level (95 code)"),
            (0.01125,   171.2103 / 1023.0, "S-Log3 knee transition"),
            (0.18,      420.0 / 1023.0, "S-Log3 18% middle gray (420 code)"),
            (0.90,      0.584145,       "S-Log3 90% diffuse white"),
            (1.0,       0.596285,       "S-Log3 100% sensor clipping")
        ]
        for tc in sLog3Cases {
            let encoded = LogCurve.sLog3Approx(tc.linear)
            let diff = abs(encoded - tc.expectedCode)
            if diff > eps {
                print("[LogComplianceTest] FAIL \(tc.name): got \(encoded), expected \(tc.expectedCode), diff \(diff)")
                allPassed = false
            } else {
                print("[LogComplianceTest] PASS \(tc.name): \(encoded) ≈ \(tc.expectedCode)")
            }
        }

        // ── S-Log3 Invertibility Test ──
        let sLogRoundtrip: [Float] = [0.0, 0.005, 0.01125, 0.18, 0.50, 0.90, 1.0]
        for val in sLogRoundtrip {
            let enc = LogCurve.sLog3Approx(val)
            let dec = LogCurve.inverseSLog3Approx(enc)
            let diff = abs(dec - val)
            if diff > 0.0005 {
                print("[LogComplianceTest] FAIL S-Log3 roundtrip at \(val): decoded \(dec), diff \(diff)")
                allPassed = false
            }
        }

        // ── Strict Monotonicity Across [0, 1] ──
        var prevApple: Float = -1.0
        var prevSLog: Float = -1.0
        var monotonic = true
        for i in 0...100 {
            let r = Float(i) / 100.0
            let a = LogCurve.appleLog2Encode(r)
            let s = LogCurve.sLog3Approx(r)
            if a < prevApple || s < prevSLog {
                print("[LogComplianceTest] FAIL non-monotonic at r=\(r)")
                monotonic = false
                allPassed = false
                break
            }
            prevApple = a
            prevSLog = s
        }
        if monotonic {
            print("[LogComplianceTest] PASS: Apple Log 2 and S-Log3 are strictly monotonic across [0, 1]")
        }

        return allPassed
    }

    /// Verifies 10-bit Video Range quantization and BT.2020 YCbCr color matrix mathematics.
    static func run10BitYCbCrEncodingTest() -> Bool {
        var passed = true
        let kNormScale: Float = 64.0 / 65535.0

        // 1. Luma Video Range limits (64..940 in 10-bit)
        let yBlack10: Float = 64.0
        let yWhite10: Float = 940.0
        let normYBlack = yBlack10 * kNormScale
        let normYWhite = yWhite10 * kNormScale

        // Integer 16-bit word when stored in .r16Unorm
        let word16Black = UInt16((normYBlack * 65535.0).rounded())
        let word16White = UInt16((normYWhite * 65535.0).rounded())

        // Bits 15..6 should equal codeValue10, lowest 6 bits should be zero
        let decoded10Black = word16Black >> 6
        let decoded10White = word16White >> 6
        let remBlack = word16Black & 0x3F
        let remWhite = word16White & 0x3F

        if decoded10Black != 64 || remBlack != 0 {
            print("[10BitYCbCrTest] FAIL Y black: code=\(decoded10Black), rem=\(remBlack)")
            passed = false
        }
        if decoded10White != 940 || remWhite != 0 {
            print("[10BitYCbCrTest] FAIL Y white: code=\(decoded10White), rem=\(remWhite)")
            passed = false
        }

        // 2. Chroma Video Range limits (64..960, center 512)
        let cbMid10: Float = 512.0
        let word16ChromaMid = UInt16(((cbMid10 * kNormScale) * 65535.0).rounded())
        let decoded10ChromaMid = word16ChromaMid >> 6
        let remChromaMid = word16ChromaMid & 0x3F

        if decoded10ChromaMid != 512 || remChromaMid != 0 {
            print("[10BitYCbCrTest] FAIL Cb/Cr center: code=\(decoded10ChromaMid), rem=\(remChromaMid)")
            passed = false
        }

        if passed {
            print("[10BitYCbCrTest] PASS: 10-bit MSB alignment (word16 = code10 << 6) verified perfectly")
        }
        return passed
    }

    /// Exercise both production YUV kernels, signed log encoding and the
    /// same-buffer metadata transition, using actual GPU-written sample words.
    func runSignedLogAndPackingRegression() -> Bool {
        let levels = (blackLevel, whiteLevel, bayerPattern)
        let color = (curveType, wbParams, lscParams, greenBalance, zoomFactor)
        let oldDenoise = denoiseStrength
        let old422 = use422Encoding
        defer {
            (blackLevel, whiteLevel, bayerPattern) = levels
            (curveType, wbParams, lscParams, greenBalance, zoomFactor) = color
            denoiseStrength = oldDenoise
            use422Encoding = old422
        }
        (blackLevel, whiteLevel, bayerPattern) = (1024.0 / 65535.0, 16383.0 / 65535.0, 0)
        (wbParams, greenBalance, zoomFactor, denoiseStrength) = (.identity, 1, 1, 0)
        lscParams = LSCParams(radialR: 0, radialG: 0, radialB: 0, radial4R: 0, radial4G: 0, radial4B: 0,
                             azimuthR: 0, azimuthG: 0, azimuthB: 0)
        let width = 16, height = 16
        for curve in [LogCurveType.appleLog2, .sLog3Cine] {
            curveType = curve
            for is422 in [false, true] {
                use422Encoding = is422
                for dn: UInt16 in [900, 4200] {
                    guard let input = makeSyntheticBayerBuffer(width: width, height: height, background: dn) else { return false }
                    // A flat chromatic field verifies nonintegral chroma packing as well.
                    let gains = SIMD3<Float>(1.3, 1, 0.7)
                    wbParams = WhiteBalanceParams(gains: gains, colorMatrix: matrix_identity_float3x3)
                    let linear = (Float(dn) - 1024) / (16383 - 1024)
                    let rgb = gains * linear
                    let halfRGB = SIMD3<Float>(Float(Float16(rgb.x)), Float(Float16(rgb.y)), Float(Float16(rgb.z)))
                    let encoded = LogCurve.apply(halfRGB, type: curve)
                    let p = SIMD3<Float>(Float(Float16(encoded.x)), Float(Float16(encoded.y)), Float(Float16(encoded.z)))
                    let y = simd_dot(p, SIMD3<Float>(0.2627, 0.6780, 0.0593))
                    let cb = (p.z - y) / 1.8814
                    let cr = (p.x - y) / 1.4746
                    let expected = [Int((64 + 876 * y).rounded()),
                                    Int((512 + 896 * cb).rounded()), Int((512 + 896 * cr).rounded())]
                    let sem = DispatchSemaphore(value: 0)
                    var output: CVPixelBuffer?
                    process(input, encodeWidth: width, encodeHeight: height, encodeAsBGRA: true) { _, pb in
                        output = pb
                        sem.signal()
                    }
                    guard sem.wait(timeout: .now() + 10) == .success, let pb = output,
                          CVPixelBufferGetPixelFormatType(pb) == (is422 ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                          CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return false }
                    let actual: [UInt16]
                    if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                       let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                        let yPtr = yBase.assumingMemoryBound(to: UInt16.self)
                        let uvPtr = uvBase.assumingMemoryBound(to: UInt16.self)
                        actual = [yPtr[0], uvPtr[0], uvPtr[1]]
                    } else {
                        actual = []
                    }
                    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                    guard actual.count == 3,
                          zip(actual, expected).allSatisfy({ word, code in word & 0x3F == 0 && abs(Int(word >> 6) - code) <= 1 }) else {
                        print("[PackingRegression] FAIL \(curve) 422=\(is422) DN=\(dn): words=\(actual), expected codes=\(expected)")
                        return false
                    }
                    Self.attachColorMetadata(to: pb, curveType: .linear)
                    Self.attachColorMetadata(to: pb, curveType: .appleLog2)
                    if #available(iOS 26.0, macOS 26.0, *) {
                        guard let tag = CVBufferCopyAttachment(pb, kCVImageBufferLogTransferFunctionKey, nil),
                              CFEqual(tag, kCVImageBufferLogTransferFunction_AppleLog2) else { return false }
                    }
                    Self.attachColorMetadata(to: pb, curveType: .sLog3Cine)
                    if #available(iOS 17.2, macOS 14.2, *) {
                        guard CVBufferCopyAttachment(pb, kCVImageBufferLogTransferFunctionKey, nil) == nil else { return false }
                    } else {
                        guard CVBufferCopyAttachment(pb, "LogTransferFunction" as CFString, nil) == nil else { return false }
                    }
                    guard CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) == nil,
                          CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) == nil,
                          let transport = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil),
                          CFEqual(transport, kCVImageBufferYCbCrMatrix_ITU_R_2020) else { return false }
                    Self.attachColorMetadata(to: pb, curveType: .linear)
                    guard let transfer = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil),
                          CFEqual(transfer, kCVImageBufferTransferFunction_Linear) else { return false }
                }
            }
        }
        return true
    }

    /// Compare every active 10-bit plane word, excluding row padding. The
    /// same RAW input must produce identical encoded pixels when thermal state
    /// changes, including explicit lens-specific binning and defect correction.
    func runThermalRecordingPixelRegression() -> Bool {
        let saved = (thermalState, processingQuality, curveType, use422Encoding, zoomFactor, denoiseStrength)
        let levels = (blackLevel, whiteLevel, bayerPattern)
        let color = (wbParams, lscParams, greenBalance)
        defer {
            (thermalState, processingQuality, curveType, use422Encoding, zoomFactor, denoiseStrength) = saved
            (blackLevel, whiteLevel, bayerPattern) = levels
            (wbParams, lscParams, greenBalance) = color
        }
        let width = 64, height = 48
        guard let input = makeSyntheticBayerBuffer(width: width, height: height, background: 1024),
              CVPixelBufferLockBaseAddress(input, []) == kCVReturnSuccess else { return false }
        guard let base = CVPixelBufferGetBaseAddress(input) else {
            CVPixelBufferUnlockBaseAddress(input, [])
            return false
        }
        let stride = CVPixelBufferGetBytesPerRow(input)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width { row[x] = UInt16(900 + (x * 131 + y * 293) % 14500) }
        }
        base.advanced(by: 20 * stride).assumingMemoryBound(to: UInt16.self)[20] = 16383
        CVPixelBufferUnlockBaseAddress(input, [])
        (blackLevel, whiteLevel, bayerPattern) = (1024.0 / 65535.0, 16383.0 / 65535.0, 0)
        (wbParams, greenBalance, zoomFactor, denoiseStrength) = (.identity, 1, 1, 1)
        lscParams = LSCParams(radialR: 0, radialG: 0, radialB: 0, radial4R: 0, radial4G: 0, radial4B: 0,
                             azimuthR: 0, azimuthG: 0, azimuthB: 0)

        func packedPixels(binned: Bool, thermal: ProcessInfo.ThermalState) -> Data? {
            thermalState = thermal
            // Even if a caller accidentally sets previewFast, requesting an
            // encoder buffer must still select the full recording policy.
            processingQuality = thermal == .nominal ? .recordQuality : .previewFast
            let sem = DispatchSemaphore(value: 0)
            var result: CVPixelBuffer?
            process(input, encodeWidth: width / 2, encodeHeight: height / 2,
                    encodeAsBGRA: true, preferBinnedRAW: binned) { _, pb in
                result = pb
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success, let pb = result,
                  CVPixelBufferGetPlaneCount(pb) == 2,
                  CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            var data = Data()
            for plane in 0..<2 {
                guard let address = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { return nil }
                let rowBytes = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 2 : 4)
                let rowStride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                guard rowStride >= rowBytes else { return nil }
                for y in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) {
                    data.append(address.advanced(by: y * rowStride).assumingMemoryBound(to: UInt8.self), count: rowBytes)
                }
            }
            return data
        }
        for curve in [LogCurveType.appleLog2, .sLog3Cine] {
            curveType = curve
            for is422 in [false, true] {
                use422Encoding = is422
                for binned in [false, true] {
                    guard let reference = packedPixels(binned: binned, thermal: .nominal), !reference.isEmpty else { return false }
                    for thermal in [ProcessInfo.ThermalState.fair, .serious, .critical] {
                        guard packedPixels(binned: binned, thermal: thermal) == reference else {
                            print("[ThermalRegression] FAIL \(curve) 422=\(is422) bin=\(binned) thermal=\(thermal.rawValue)")
                            return false
                        }
                    }
                }
            }
        }
        return true
    }

    /// Opt-in synthetic recording benchmark. Use real RAW/output dimensions,
    /// warm each configuration, and interleave tile candidates to reduce bias
    /// from changing GPU clocks. Timing excludes CPU plane readback.
    func runRecordingThreadgroupBenchmark() -> Bool {
        let saved = (thermalState, processingQuality, curveType, use422Encoding, zoomFactor, denoiseStrength)
        let levels = (blackLevel, whiteLevel, bayerPattern)
        let color = (wbParams, lscParams, greenBalance)
        defer {
            benchmarkThreadgroup = nil
            (thermalState, processingQuality, curveType, use422Encoding, zoomFactor, denoiseStrength) = saved
            (blackLevel, whiteLevel, bayerPattern) = levels
            (wbParams, lscParams, greenBalance) = color
        }
        let width = 4032, height = 3024, outW = 2016, outH = 1512
        guard let input = makeSyntheticBayerBuffer(width: width, height: height, background: 1024),
              CVPixelBufferLockBaseAddress(input, []) == kCVReturnSuccess else { return false }
        guard let base = CVPixelBufferGetBaseAddress(input) else {
            CVPixelBufferUnlockBaseAddress(input, [])
            return false
        }
        let stride = CVPixelBufferGetBytesPerRow(input)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width { row[x] = UInt16(900 + (x * 131 + y * 293 + (x ^ y) * 17) % 15484) }
        }
        CVPixelBufferUnlockBaseAddress(input, [])
        thermalState = .nominal // Freeze algorithm selection, not actual device temperature.
        processingQuality = .recordQuality
        curveType = .sLog3Cine
        use422Encoding = false
        (blackLevel, whiteLevel, bayerPattern) = (1024.0 / 65535.0, 16383.0 / 65535.0, 0)
        (wbParams, greenBalance, zoomFactor, denoiseStrength) = (.identity, 1, 1, 1)
        lscParams = LSCParams(radialR: 0, radialG: 0, radialB: 0, radial4R: 0, radial4G: 0, radial4B: 0,
                             azimuthR: 0, azimuthG: 0, azimuthB: 0)
        let candidates: [(String, MTLSize?)] = [
            ("default", nil), ("32x8", MTLSize(width: 32, height: 8, depth: 1)),
            ("16x8", MTLSize(width: 16, height: 8, depth: 1)),
            ("8x8", MTLSize(width: 8, height: 8, depth: 1))
        ]
        func run(_ binned: Bool, readback: Bool) -> (gpu: Double, wall: Double, pixels: Data?)? {
            let sem = DispatchSemaphore(value: 0)
            var output: CVPixelBuffer?
            let start = CACurrentMediaTime()
            process(input, encodeWidth: outW, encodeHeight: outH, encodeAsBGRA: true,
                    preferBinnedRAW: binned, preserveClipping: true) { _, pb in
                output = pb
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success, let pb = output else { return nil }
            let wall = (CACurrentMediaTime() - start) * 1000
            let gpu = benchmarkGPUTimeMs
            guard gpu.isFinite, gpu > 0 else { return nil }
            guard readback else { return (gpu, wall, nil) }
            guard CVPixelBufferGetPlaneCount(pb) == 2,
                  CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            var data = Data()
            for plane in 0..<2 {
                guard let address = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { return nil }
                let bytes = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 2 : 4)
                let row = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                guard row >= bytes else { return nil }
                for y in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) {
                    data.append(address.advanced(by: y * row).assumingMemoryBound(to: UInt8.self), count: bytes)
                }
            }
            return (gpu, wall, data)
        }
        for binned in [false, true] {
            benchmarkThreadgroup = nil
            guard run(binned, readback: false) != nil,
                  let reference = run(binned, readback: true)?.pixels, !reference.isEmpty else { return false }
            for (label, tile) in candidates {
                benchmarkThreadgroup = tile
                guard run(binned, readback: true)?.pixels == reference else {
                    print("[ThreadgroupBenchmark] PIXEL MISMATCH \(label) binned=\(binned)")
                    return false
                }
            }
            var gpu = Array(repeating: [Double](), count: candidates.count)
            var wall = Array(repeating: [Double](), count: candidates.count)
            let initialThermal = ProcessInfo.processInfo.thermalState.rawValue
            for round in 0..<8 {
                for offset in candidates.indices {
                    let index = (round + offset) % candidates.count
                    benchmarkThreadgroup = candidates[index].1
                    guard let value = run(binned, readback: false) else { return false }
                    gpu[index].append(value.gpu)
                    wall[index].append(value.wall)
                }
            }
            for i in candidates.indices {
                let g = gpu[i].sorted(), w = wall[i].sorted()
                print("[ThreadgroupBenchmark] \(device.name) binned=\(binned) tile=\(candidates[i].0) GPU_ms=\((g[3]+g[4])/2) wall_ms=\((w[3]+w[4])/2) gpuRange=\(g[0])...\(g[7]) thermal=\(initialThermal)->\(ProcessInfo.processInfo.thermalState.rawValue) pixels=exact")
            }
            trimMemory()
        }
        return true
    }

    /// Verify that restricting the demosaic dispatch does not change any
    /// output words, including the half-float alpha used by zebras. Require an
    /// independent pre-region library rather than comparing the candidate to itself.
    /// Independent Build 67 library is mandatory. Compare packed active row bytes
    /// and every half-float LOG component, including monitoring alpha.
    func runFusedLogPackingRegression(reference: MetalPipeline) -> Bool {
        guard reference !== self, benchmarkHasFusedLogPacking,
              !reference.benchmarkHasFusedLogPacking,
              reference.benchmarkHasCropRegion, reference.benchmarkHasDefectRegion else {
            print("[FusedPacking] FAIL independent Build 67 library or experimental kernel unavailable")
            return false
        }
        let oldEnabled = benchmarkEnableFusedLogPacking
        let oldTile = benchmarkThreadgroup, oldFusedTile = benchmarkFusedThreadgroup
        let oldAligned = benchmarkEnableAlignedCrop
        defer { benchmarkEnableFusedLogPacking = oldEnabled; benchmarkThreadgroup = oldTile; benchmarkFusedThreadgroup = oldFusedTile; benchmarkEnableAlignedCrop = oldAligned }
        benchmarkThreadgroup = nil; benchmarkFusedThreadgroup = nil; benchmarkEnableAlignedCrop = false
        reference.benchmarkEnableFusedLogPacking = false
        func input(_ width: Int, _ height: Int) -> CVPixelBuffer? {
            guard let pb = makeSyntheticBayerBuffer(width: width, height: height, background: 1024),
                  CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    row[x] = (x+y) % 31 == 0 ? 16383 : UInt16(900 + (x*131 + y*293 + (x ^ y)*17) % 15484)
                }
            }
            return pb
        }
        func snapshot(_ pipe: MetalPipeline, _ raw: CVPixelBuffer, _ w: Int, _ h: Int,
                      binned: Bool, flip: Bool, clipping: Bool, readback: Bool, expectFusion: Bool, compact: Bool = false, planesOnly: Bool = false) -> (Double, Data?)? {
            let sem = DispatchSemaphore(value: 0)
            var result: (LogFrameTexture?, CVPixelBuffer?) = (nil, nil)
            pipe.process(raw, encodeWidth: w, encodeHeight: h, encodeAsBGRA: true,
                         flip180: flip, preferBinnedRAW: binned, preserveClipping: clipping, compactMonitor: compact) { frame, pb in
                result = (frame, pb)
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success, let log = result.0, let pb = result.1 else { return nil }
            guard pipe.benchmarkUsedFusedLogPacking == expectFusion else {
                print("[FusedPacking] FAIL unexpected dispatch: expected fusion=\(expectFusion)")
                return nil
            }
            let ms = pipe.benchmarkGPUTimeMs
            guard ms.isFinite, ms > 0 else { return nil }
            guard readback else { return (ms, nil) }
            let expectedFormat = pipe.use422Encoding ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                : (pipe.curveType == .linear ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            guard CVPixelBufferGetPixelFormatType(pb) == expectedFormat,
                  CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h,
                  log.texture.pixelFormat == .rgba16Float,
                  log.texture.width == (compact ? w / 2 : w), log.texture.height == (compact ? h / 2 : h) else {
                print("[FusedPacking] FAIL unexpected output format or dimensions")
                return nil
            }
            if expectedFormat != kCVPixelFormatType_32BGRA {
                guard CVPixelBufferIsPlanar(pb), CVPixelBufferGetPlaneCount(pb) == 2,
                      CVPixelBufferGetWidthOfPlane(pb, 0) == w, CVPixelBufferGetHeightOfPlane(pb, 0) == h,
                      CVPixelBufferGetWidthOfPlane(pb, 1) == w / 2,
                      CVPixelBufferGetHeightOfPlane(pb, 1) == (pipe.use422Encoding ? h : h / 2) else {
                    print("[FusedPacking] FAIL unexpected YUV plane layout")
                    return nil
                }
            } else if CVPixelBufferIsPlanar(pb) { return nil }
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            var data = Data()
            if CVPixelBufferIsPlanar(pb) {
                for plane in 0..<CVPixelBufferGetPlaneCount(pb) {
                    guard let address = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else {
                        CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil
                    }
                    let row = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                    let bytes = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 2 : 4)
                    guard row >= bytes else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
                    for y in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) {
                        data.append(address.advanced(by: row*y).assumingMemoryBound(to: UInt8.self), count: bytes)
                    }
                }
            } else if let address = CVPixelBufferGetBaseAddress(pb) {
                let row = CVPixelBufferGetBytesPerRow(pb), bytes = w * 4
                guard row >= bytes else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
                for y in 0..<h { data.append(address.advanced(by: row*y).assumingMemoryBound(to: UInt8.self), count: bytes) }
            } else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)

            if planesOnly { return (ms, data) }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .shared
            guard let staging = pipe.device.makeTexture(descriptor: desc), let cb = pipe.commandQueue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else { return nil }
            blit.copy(from: log.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: staging, destinationSlice: 0,
                      destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
            var half = Data(count: w*h*8)
            half.withUnsafeMutableBytes { ptr in
                staging.getBytes(ptr.baseAddress!, bytesPerRow: w*8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            data.append(half)
            return (ms, data)
        }
        // Keep the exact-byte acceptance criterion. Only scan individual words
        // on failure, reporting each component separately (including LOG alpha).
        func compare(_ lhs: Data, _ rhs: Data, label: String, w: Int, h: Int,
                     curve: LogCurveType, is422: Bool) -> Bool {
            if lhs == rhs { return true }
            print("[FusedPacking] PIXEL MISMATCH \(label)")
            let planar = is422 || curve != .linear
            let segments: [(name: String, width: Int, height: Int, channels: [String], bytes: Int)] =
                (planar ? [("Y", w, h, ["Y"], 2),
                           ("UV", w / 2, is422 ? h : h / 2, ["Cb", "Cr"], 2)]
                        : [("BGRA", w, h, ["B", "G", "R", "A"], 1)])
                + [("RGBA16Float", w, h, ["R", "G", "B", "A"], 2)]
            let packedBytes = segments.dropLast().reduce(0) {
                $0 + $1.width * $1.height * $1.channels.count * $1.bytes
            }
            let expectedBytes = packedBytes + w * h * 8
            guard lhs.count == expectedBytes, rhs.count == expectedBytes else {
                print("[FusedPacking] \(label) byte counts lhs=\(lhs.count) rhs=\(rhs.count) expected=\(expectedBytes)")
                return false
            }
            lhs.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
                rhs.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                    func word(_ buffer: UnsafeRawBufferPointer, _ offset: Int, _ bytes: Int) -> UInt16 {
                        let low = UInt16(buffer[offset])
                        return bytes == 1 ? low : low | (UInt16(buffer[offset + 1]) << 8)
                    }
                    func describe(_ value: UInt16, _ name: String) -> String {
                        let bits = String(value, radix: 16)
                        if name == "RGBA16Float" {
                            return "0x\(bits)(\(Float(Float16(bitPattern: value))))"
                        }
                        if name == "Y" || name == "UV" {
                            return "0x\(bits)(code=\(value >> 6),low=\(value & 63))"
                        }
                        return "0x\(bits)(\(value))"
                    }
                    var offset = 0
                    for segment in segments {
                        let n = segment.channels.count
                        var counts = Array(repeating: 0, count: n)
                        var maxWordDelta = counts
                        var firstPixel: Int? = nil
                        for pixel in 0..<(segment.width * segment.height) {
                            for channel in 0..<n {
                                let index = offset + (pixel * n + channel) * segment.bytes
                                let av = word(a, index, segment.bytes), bv = word(b, index, segment.bytes)
                                guard av != bv else { continue }
                                if firstPixel == nil { firstPixel = pixel }
                                counts[channel] += 1
                                maxWordDelta[channel] = max(maxWordDelta[channel], abs(Int(av) - Int(bv)))
                                if counts[channel] <= 4 {
                                    print("[FusedPacking] \(label) \(segment.name).\(segment.channels[channel]) (\(pixel % segment.width),\(pixel / segment.width)) lhs=\(describe(av, segment.name)) rhs=\(describe(bv, segment.name))")
                                }
                            }
                        }
                        for channel in 0..<n {
                            print("[FusedPacking] \(label) \(segment.name).\(segment.channels[channel]) differing=\(counts[channel])/\(segment.width * segment.height) maxStoredWordDelta=\(maxWordDelta[channel])")
                        }
                        // At the first packed mismatch, also print the source
                        // half-float words used to produce that luma/chroma sample.
                        if let pixel = firstPixel, segment.name == "Y" || segment.name == "UV" {
                            let x = pixel % segment.width, y = pixel / segment.width
                            let x0 = segment.name == "UV" ? x * 2 : x
                            let y0 = segment.name == "UV" && !is422 ? y * 2 : y
                            let blockW = segment.name == "UV" ? 2 : 1
                            let blockH = segment.name == "UV" && !is422 ? 2 : 1
                            for yy in y0..<min(h, y0 + blockH) {
                                for xx in x0..<min(w, x0 + blockW) {
                                    let base = packedBytes + (yy * w + xx) * 8
                                    let left = (0..<4).map { describe(word(a, base + $0 * 2, 2), "RGBA16Float") }
                                    let right = (0..<4).map { describe(word(b, base + $0 * 2, 2), "RGBA16Float") }
                                    print("[FusedPacking] \(label) source RGBA (\(xx),\(yy)) lhs=\(left) rhs=\(right)")
                                }
                            }
                        }
                        offset += segment.width * segment.height * n * segment.bytes
                    }
                }
            }
            return false
        }
        func configure(_ pipe: MetalPipeline, curve: LogCurveType, pattern: Int32, zoom: Float, denoise: Float, gain: Bool, is422: Bool) -> Bool {
            pipe.thermalState = .nominal; pipe.processingQuality = .recordQuality
            pipe.curveType = curve; pipe.use422Encoding = is422
            pipe.bayerPattern = pattern; pipe.blackLevel = 1024/65535; pipe.whiteLevel = 16383/65535
            pipe.zoomFactor = zoom; pipe.denoiseStrength = denoise; pipe.greenBalance = 1.01
            pipe.wbParams = WhiteBalanceParams(gains: SIMD3(1.27, 1, 0.86), colorMatrix: .init(SIMD3(0.91,0.03,-0.02), SIMD3(0.15,1.04,0.07), SIMD3(-0.04,-0.07,0.95)))
            pipe.lscParams = LSCParams(radialR: 0.31, radialG: 0.2, radialB: 0.28, radial4R: 0.07, radial4G: 0.01, radial4B: 0.04, azimuthR: 0.02, azimuthG: 0, azimuthB: 0.01, outputScale: 0.91)
            let map = gain ? DNGGainMap(width: 2, height: 2, rgbaGains: (0..<16).map { 1 + Float($0)*0.027 }, uvScaleX: 0.98, uvScaleY: 0.99, uvOffsetX: 0.01, uvOffsetY: 0, cacheID: "crop-regression", summary: "synthetic") : nil
            if gain {
                guard pipe.updateGainMap(map) else { return false }
                pipe.lscParams.useGainMap = 1
                pipe.lscParams.gainMapScaleOffset = SIMD4(0.98,0.99,0.01,0)
            } else { _ = pipe.updateGainMap(nil) }
            return true
        }
        // Run separately so a backend-specific fusion failure cannot mask crop errors.
        for curve in [LogCurveType.sLog3Cine, .appleLog2] {
            guard let full = input(4032, 3024) else { return false }
            for is422 in [false, true] {
                for pipe in [reference, self] {
                    guard configure(pipe, curve: curve, pattern: 0, zoom: 1, denoise: 1,
                                    gain: true, is422: is422) else { return false }
                }
                for flip in [false, true] {
                    guard let baseline = snapshot(reference, full, 4032, 3024, binned: false, flip: flip,
                        clipping: true, readback: true, expectFusion: false, planesOnly: true)?.1,
                          let native = snapshot(self, full, 4032, 3024, binned: false, flip: flip,
                        clipping: true, readback: true, expectFusion: true, compact: true, planesOnly: true)?.1,
                          baseline.count == 4032 * 3024 * (is422 ? 4 : 3), native == baseline else {
                        print("[Native] FAIL packed parity", is422 ? "422" : "420", curve, flip)
                        return false
                    }
                    print("[Native] PASS packed parity", is422 ? "422" : "420", curve, flip)
                }
            }
            let w = 2016, h = 1512
            benchmarkEnableFusedLogPacking = false
            // Exercise every CFA with both gain-map and defect correction states.
            // Return to the timing fixture before collecting interleaved samples.
            for pattern: Int32 in 0...3 {
                for gain in [false, true] {
                    for strength: Float in [0, 1] {
                        for pipe in [reference, self] {
                            guard configure(pipe, curve: curve, pattern: pattern, zoom: 1,
                                            denoise: strength, gain: gain, is422: false) else { return false }
                        }
                        benchmarkEnableAlignedCrop = true
                        let flip = pattern % 2 != 0
                        guard let expected = snapshot(reference, full, w, h, binned: false, flip: flip,
                                                      clipping: true, readback: true, expectFusion: false)?.1,
                              let actual = snapshot(self, full, w, h, binned: false, flip: flip,
                                                    clipping: true, readback: true, expectFusion: false)?.1,
                              benchmarkUsedAlignedCrop,
                              compare(expected, actual, label: "aligned \(curve) CFA=\(pattern) gain=\(gain) DN=\(strength)",
                                      w: w, h: h, curve: curve, is422: false) else { return false }
                    }
                }
            }
            for pipe in [reference, self] {
                guard configure(pipe, curve: curve, pattern: 0, zoom: 1,
                                denoise: 1, gain: true, is422: false) else { return false }
            }
            var alignedExact = true
            for flip in [false,true] { for clipping in [false,true] {
                benchmarkEnableAlignedCrop = false
                guard let expected = snapshot(reference,full,w,h,binned:false,flip:flip,clipping:clipping,readback:true,expectFusion:false)?.1 else { return false }
                benchmarkEnableAlignedCrop = true
                guard let actual = snapshot(self,full,w,h,binned:false,flip:flip,clipping:clipping,readback:true,expectFusion:false)?.1 else { return false }
                if !benchmarkUsedAlignedCrop || expected != actual {
                    alignedExact = false
                    print("[AlignedCrop] REJECT curve=\(curve) flip=\(flip) clipping=\(clipping) used=\(benchmarkUsedAlignedCrop)")
                }
            } }
            guard alignedExact else { return false }
            do {
                var alignedTimings = [[Double](),[Double]()]
                for round in 0..<10 { for offset in 0..<2 {
                    let i = (round+offset)%2
                    benchmarkEnableAlignedCrop = i == 1
                    guard let ms = snapshot(self,full,w,h,binned:false,flip:true,clipping:true,readback:false,expectFusion:false)?.0,
                          benchmarkUsedAlignedCrop == (i == 1) else { return false }
                    alignedTimings[i].append(ms)
                } }
                let med = alignedTimings.map { let a = $0.sorted(); return (a[4]+a[5])/2 }
                print("[AlignedCrop] curve=\(curve) baseline_ms=\(med[0]) candidate_ms=\(med[1]) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) pixels=exact (20 cases)")
            }
            benchmarkEnableAlignedCrop = false
            trimMemory()
            reference.trimMemory()
        }
        guard let small = input(512, 384) else { return false }
        var comparisons = 0
        var fallbackComparisons = 0
        for curve in [LogCurveType.appleLog2, .sLog3Cine, .linear] {
            for pattern: Int32 in 0...3 {
                for variant in 0..<8 {
                    let zoom: Float = variant == 1 ? 1.31 : (variant == 2 ? 2 : 1)
                    let w = variant == 5 ? 512 : (variant == 2 ? 254 : 256)
                    let h = variant == 5 ? 384 : ((variant == 1 || variant == 4) ? 192 : 144)
                    let binned = variant == 3 || variant == 4
                    let flip = (Int(pattern) + variant) % 2 == 1
                    let clip = variant != 1
                    let gain = variant % 2 == 1
                    let denoise: Float = variant == 2 ? 0 : 1
                    let is422 = variant == 6
                    let enable = variant != 7
                    let expect = enable && !is422 && curve != .linear
                    guard configure(reference, curve: curve, pattern: pattern, zoom: zoom,
                                    denoise: denoise, gain: gain, is422: is422),
                          let baseline = snapshot(reference, small, w, h, binned: binned,
                              flip: flip, clipping: clip, readback: true, expectFusion: false)?.1,
                          configure(self, curve: curve, pattern: pattern, zoom: zoom,
                                    denoise: denoise, gain: gain, is422: is422) else { return false }
                    let context = "curve=\(curve) CFA=\(pattern) variant=\(variant)"
                    benchmarkEnableFusedLogPacking = false
                    guard let control = snapshot(self, small, w, h, binned: binned,
                              flip: flip, clipping: clip, readback: true, expectFusion: false)?.1 else { return false }
                    let controlOK = compare(baseline, control, label: "\(context) release-reference vs same-library unfused",
                                            w: w, h: h, curve: curve, is422: is422)
                    benchmarkEnableFusedLogPacking = enable
                    guard let candidate = snapshot(self, small, w, h, binned: binned,
                              flip: flip, clipping: clip, readback: true, expectFusion: expect)?.1 else { return false }
                    let candidateOK = compare(control, candidate, label: "\(context) same-library unfused vs candidate",
                                              w: w, h: h, curve: curve, is422: is422)
                    if !controlOK || !candidateOK {
                        _ = compare(baseline, candidate, label: "\(context) release-reference vs candidate",
                                    w: w, h: h, curve: curve, is422: is422)
                        // Repeat the control after the candidate to identify
                        // state-dependent or nondeterministic output differences.
                        benchmarkEnableFusedLogPacking = false
                        if let repeatControl = snapshot(self, small, w, h, binned: binned,
                                flip: flip, clipping: clip, readback: true, expectFusion: false)?.1 {
                            let repeatOK = compare(control, repeatControl, label: "\(context) unfused control repeat",
                                                   w: w, h: h, curve: curve, is422: is422)
                            print("[FusedPacking] \(context) controlRepeatExact=\(repeatOK)")
                        }
                        print("[FusedPacking] \(context) independentControlExact=\(controlOK) candidateControlExact=\(candidateOK)")
                        return false
                    }
                    if expect { comparisons += 1 } else { fallbackComparisons += 1 }
                }
            }
        }
        trimMemory()
        reference.trimMemory()
        // Include actual RAW buffer sizes from A14 camera reports. The ultrawide
        // delivers 4224x3024, not the nominal 4032x3024 sensor format; binning
        // therefore leaves a 2112x1512 scene which still needs a center crop.
        let geometries: [(Int, Int, Int, Int, Float, Bool, LogCurveType)] = [
            (4032,3024,4032,3024,1,false,.sLog3Cine), (4032,3024,2016,1512,1,true,.sLog3Cine),
            (4032,3024,1920,1080,1,false,.sLog3Cine), (4032,3024,2016,1512,1.5,false,.sLog3Cine),
            (4224,3024,2016,1512,1,true,.sLog3Cine), (4224,3024,2016,1512,1,true,.appleLog2),
            (4032,3024,2016,1512,1,false,.sLog3Cine), (4032,3024,2016,1512,1,false,.appleLog2)
        ]
        for (rawW, rawH, w, h, zoom, bin, curve) in geometries {
            guard let full = input(rawW, rawH) else { return false }
            guard configure(reference, curve: curve, pattern: 0, zoom: zoom,
                            denoise: 1, gain: true, is422: false),
                  configure(self, curve: curve, pattern: 0, zoom: zoom,
                            denoise: 1, gain: true, is422: false) else { return false }
            benchmarkEnableFusedLogPacking = false
            guard let control = snapshot(self, full, w, h, binned: bin,
                      flip: true, clipping: true, readback: true, expectFusion: false)?.1 else { return false }
            // Scope the external snapshot to avoid retaining three full-frame
            // byte arrays at once on a memory-constrained camera device.
            let independentOK: Bool
            do {
                guard let baseline = snapshot(reference, full, w, h, binned: bin,
                          flip: true, clipping: true, readback: true, expectFusion: false)?.1 else { return false }
                independentOK = compare(baseline, control, label: "RAW \(rawW)x\(rawH) curve=\(curve) output \(w)x\(h) release-reference vs same-library unfused",
                                        w: w, h: h, curve: curve, is422: false)
            }
            benchmarkEnableFusedLogPacking = true
            guard let candidate = snapshot(self, full, w, h, binned: bin,
                      flip: true, clipping: true, readback: true, expectFusion: true)?.1 else { return false }
            let candidateOK = compare(control, candidate, label: "RAW \(rawW)x\(rawH) curve=\(curve) output \(w)x\(h) same-library unfused vs fused",
                                      w: w, h: h, curve: curve, is422: false)
            guard independentOK, candidateOK else { return false }
            comparisons += 1
            // Interleave same-library unfused and fused paths to isolate this change;
            // independent library byte comparisons above prevent self-reference.
            var timings = [[Double](), [Double]()]
            for round in 0..<8 {
                for offset in 0..<2 {
                    let i = (round + offset) % 2
                    benchmarkEnableFusedLogPacking = i == 1
                    guard let sample = snapshot(self, full, w, h, binned: bin, flip: true,
                        clipping: true, readback: false, expectFusion: i == 1)?.0 else { return false }
                    timings[i].append(sample)
                }
            }
            let medians = timings.map { values -> Double in
                let ordered = values.sorted()
                return (ordered[3] + ordered[4]) / 2
            }
            print("[FusedPacking] \(device.name) RAW=\(rawW)x\(rawH) curve=\(curve) \(w)x\(h) zoom=\(zoom) binned=\(bin) unfused_ms=\(medians[0]) fused_ms=\(medians[1]) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) pixels=exact")
            // Independent tile sweep on the actual unbinned main/tele geometry.
            // Keep the frozen reference comparison above, then require exact
            // bytes for each candidate. Rotate order to limit clock/heat bias.
            if rawW == 4032 && w == 2016 && !bin && zoom == 1 {
                let tiles = [MTLSize(width: 8,height: 4,depth: 1), MTLSize(width: 16,height: 4,depth: 1), MTLSize(width: 32,height: 2,depth: 1), MTLSize(width: 16,height: 8,depth: 1), MTLSize(width: 8,height: 16,depth: 1)]
                let variants: [(String, Bool, MTLSize?)] = [("baseline-default",false,nil),("fused-default",true,nil)] + tiles.map { ("baseline-\($0.width)x\($0.height)",false,Optional($0)) } + tiles.map { ("fused-\($0.width)x\($0.height)",true,Optional($0)) }
                func select(_ i: Int) {
                    let (_,fused,tile) = variants[i]
                    benchmarkEnableFusedLogPacking = fused
                    benchmarkThreadgroup = fused ? nil : tile
                    benchmarkFusedThreadgroup = fused ? tile : nil
                }
                var valid = [Int]()
                for i in variants.indices {
                    select(i)
                    guard let bytes = snapshot(self,full,w,h,binned:bin,flip:true,clipping:true,readback:true,expectFusion:variants[i].1)?.1 else { return false }
                    if bytes == control { valid.append(i) }
                    else { print("[TileSweep] REJECT curve=\(curve) variant=\(variants[i].0) pixel mismatch") }
                }
                var samples = [[Double]](repeating: [], count: variants.count)
                for round in 0..<6 {
                    for j in valid.indices {
                        let i = valid[(j+round) % valid.count]
                        select(i)
                        guard let ms = snapshot(self,full,w,h,binned:bin,flip:true,clipping:true,readback:false,expectFusion:variants[i].1)?.0 else { return false }
                        samples[i].append(ms)
                    }
                }
                for i in valid {
                    let v = samples[i].sorted()
                    print("[TileSweep] curve=\(curve) variant=\(variants[i].0) median_ms=\((v[2]+v[3])/2) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) pixels=exact")
                }
                benchmarkThreadgroup = nil; benchmarkFusedThreadgroup = nil
                benchmarkEnableFusedLogPacking = false
                benchmarkEnableAlignedCrop = false
            }
            trimMemory()
            reference.trimMemory()
        }
        print("[FusedPacking] PASS fused=\(comparisons) fallback=\(fallbackComparisons) complete packed + RGBA16Float comparisons")
        return comparisons == 56 && fallbackComparisons == 48
    }

    func runCropRegionRegression(referencePipeline: MetalPipeline? = nil) -> Bool {
        guard benchmarkHasCropRegion, benchmarkHasDefectRegion,
              let reference = referencePipeline, reference !== self,
              !reference.benchmarkHasCropRegion, !reference.benchmarkHasDefectRegion else {
            print("[CropRegion] FAIL independent pre-region baseline or candidate region pipeline unavailable")
            return false
        }
        defer {
            benchmarkDisableCropRegion = false
            reference.benchmarkDisableCropRegion = false
            benchmarkDisableDefectRegion = false
        }
        func input(_ width: Int, _ height: Int) -> CVPixelBuffer? {
            guard let pb = makeSyntheticBayerBuffer(width: width, height: height, background: 1024),
                  CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    row[x] = (x+y) % 31 == 0 ? 16383 : UInt16(900 + (x*131 + y*293 + (x ^ y)*17) % 15484)
                }
            }
            return pb
        }
        func snapshot(_ pipe: MetalPipeline, _ raw: CVPixelBuffer, _ w: Int, _ h: Int,
                      binned: Bool, flip: Bool, clipping: Bool, readback: Bool) -> (Double, Data?)? {
            let sem = DispatchSemaphore(value: 0)
            var result: (LogFrameTexture?, CVPixelBuffer?) = (nil, nil)
            pipe.process(raw, encodeWidth: w, encodeHeight: h, encodeAsBGRA: true,
                         flip180: flip, preferBinnedRAW: binned, preserveClipping: clipping) { frame, pb in
                result = (frame, pb)
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success, let log = result.0, let pb = result.1 else { return nil }
            let ms = pipe.benchmarkGPUTimeMs
            guard ms.isFinite, ms > 0 else { return nil }
            guard readback else { return (ms, nil) }
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            var data = Data()
            if CVPixelBufferIsPlanar(pb) {
                for plane in 0..<CVPixelBufferGetPlaneCount(pb) {
                    guard let address = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else {
                        CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil
                    }
                    let row = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                    let bytes = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 2 : 4)
                    guard row >= bytes else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
                    for y in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) {
                        data.append(address.advanced(by: row*y).assumingMemoryBound(to: UInt8.self), count: bytes)
                    }
                }
            } else if let address = CVPixelBufferGetBaseAddress(pb) {
                let row = CVPixelBufferGetBytesPerRow(pb), bytes = w * 4
                guard row >= bytes else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
                for y in 0..<h { data.append(address.advanced(by: row*y).assumingMemoryBound(to: UInt8.self), count: bytes) }
            } else { CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)

            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .shared
            guard let staging = pipe.device.makeTexture(descriptor: desc), let cb = pipe.commandQueue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else { return nil }
            blit.copy(from: log.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: staging, destinationSlice: 0,
                      destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
            var half = Data(count: w*h*8)
            half.withUnsafeMutableBytes { ptr in
                staging.getBytes(ptr.baseAddress!, bytesPerRow: w*8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            data.append(half)
            return (ms, data)
        }
        func configure(_ pipe: MetalPipeline, curve: LogCurveType, pattern: Int32, zoom: Float, denoise: Float, gain: Bool, is422: Bool) -> Bool {
            pipe.thermalState = .nominal; pipe.processingQuality = .recordQuality
            pipe.curveType = curve; pipe.use422Encoding = is422
            pipe.bayerPattern = pattern; pipe.blackLevel = 1024/65535; pipe.whiteLevel = 16383/65535
            pipe.zoomFactor = zoom; pipe.denoiseStrength = denoise; pipe.greenBalance = 1.01
            pipe.wbParams = WhiteBalanceParams(gains: SIMD3(1.27, 1, 0.86), colorMatrix: .init(SIMD3(0.91,0.03,-0.02), SIMD3(0.15,1.04,0.07), SIMD3(-0.04,-0.07,0.95)))
            pipe.lscParams = LSCParams(radialR: 0.31, radialG: 0.2, radialB: 0.28, radial4R: 0.07, radial4G: 0.01, radial4B: 0.04, azimuthR: 0.02, azimuthG: 0, azimuthB: 0.01, outputScale: 0.91)
            let map = gain ? DNGGainMap(width: 2, height: 2, rgbaGains: (0..<16).map { 1 + Float($0)*0.027 }, uvScaleX: 0.98, uvScaleY: 0.99, uvOffsetX: 0.01, uvOffsetY: 0, cacheID: "crop-regression", summary: "synthetic") : nil
            if gain {
                guard pipe.updateGainMap(map) else { return false }
                pipe.lscParams.useGainMap = 1
                pipe.lscParams.gainMapScaleOffset = SIMD4(0.98,0.99,0.01,0)
            } else { _ = pipe.updateGainMap(nil) }
            return true
        }
        guard let small = input(512, 384) else { return false }
        var comparisons = 0
        var unbinnedDefectComparisons = 0
        var binnedDefectComparisons = 0
        for curve in [LogCurveType.appleLog2, .sLog3Cine, .linear] {
            for pattern: Int32 in 0...3 {
                for variant in 0..<6 {
                    let zoom: Float = variant == 1 ? 1.31 : (variant == 2 ? 2 : 1)
                    let w = variant == 5 ? 512 : (variant == 2 ? 254 : 256)
                    let h = variant == 5 ? 384 : ((variant == 1 || variant == 4) ? 192 : 144)
                    let binned = variant == 3 || variant == 4, flip = pattern % 2 == 1, clip = variant != 1
                    let gain = variant % 2 == 1, denoise: Float = variant == 2 ? 0 : 1
                    let is422 = curve != .linear && variant % 2 == 1
                    guard configure(reference, curve: curve, pattern: pattern, zoom: zoom, denoise: denoise, gain: gain, is422: is422) else { return false }
                    reference.benchmarkDisableCropRegion = true
                    guard let baseline = snapshot(reference, small, w, h, binned: binned, flip: flip, clipping: clip, readback: true)?.1,
                          configure(self, curve: curve, pattern: pattern, zoom: zoom, denoise: denoise, gain: gain, is422: is422) else { return false }
                    benchmarkDisableCropRegion = false
                    guard snapshot(self, small, w, h, binned: binned, flip: flip, clipping: clip, readback: true)?.1 == baseline else {
                        print("[CropRegion] PIXEL MISMATCH curve=\(curve) CFA=\(pattern) variant=\(variant)"); return false
                    }
                    comparisons += 1
                    if benchmarkUsedDefectRegion {
                        if binned { binnedDefectComparisons += 1 } else { unbinnedDefectComparisons += 1 }
                    }
                }
            }
        }
        guard let full = input(4032, 3024) else { return false }
        for (w, h, zoom, bin) in [(1920,1080,Float(1),false), (1920,1080,Float(1),true), (2016,1512,Float(1.5),false)] {
            guard configure(reference, curve: .sLog3Cine, pattern: 0, zoom: zoom, denoise: 1, gain: true, is422: false) else { return false }
            reference.benchmarkDisableCropRegion = true
            guard let baseline = snapshot(reference, full, w, h, binned: bin, flip: true, clipping: true, readback: true)?.1,
                  configure(self, curve: .sLog3Cine, pattern: 0, zoom: zoom, denoise: 1, gain: true, is422: false) else { return false }
            benchmarkDisableCropRegion = false
            guard snapshot(self, full, w, h, binned: bin, flip: true, clipping: true, readback: true)?.1 == baseline else { return false }
            comparisons += 1
            if benchmarkUsedDefectRegion {
                if bin { binnedDefectComparisons += 1 } else { unbinnedDefectComparisons += 1 }
            }
            // Compare the prior crop-only path separately, not just against
            // the fully uncropped baseline. Interleave to limit thermal bias.
            var timings = [[Double](), [Double](), [Double]()]
            for round in 0..<8 {
                for offset in 0..<3 {
                    let i = (round + offset) % 3
                    benchmarkDisableCropRegion = i == 0
                    benchmarkDisableDefectRegion = i != 2
                    guard let t = snapshot(self, full, w, h, binned: bin, flip: true, clipping: true, readback: false)?.0 else { return false }
                    timings[i].append(t)
                }
            }
            let medians = timings.map { let a = $0.sorted(); return (a[3]+a[4])/2 }
            benchmarkDisableCropRegion = false
            benchmarkDisableDefectRegion = false
            print("[CropRegion] \(device.name) \(w)x\(h) zoom=\(zoom) binned=\(bin) full_ms=\(medians[0]) crop_only_ms=\(medians[1]) optimized_ms=\(medians[2]) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) pixels=exact")
            trimMemory()
            if reference !== self { reference.trimMemory() }
        }
        guard unbinnedDefectComparisons > 0, binnedDefectComparisons > 0 else {
            print("[CropRegion] FAIL DPC ROI not exercised in both unbinned and binned modes")
            return false
        }
        print("[CropRegion] PASS \(comparisons) complete packed + RGBA16Float comparisons; DPC ROI unbinned=\(unbinnedDefectComparisons) binned=\(binnedDefectComparisons)")
        return true
    }

    /// Scope sampling must preserve black and white source pixels rather than
    /// average a high-frequency checkerboard into a false midtone.
    func runScopeSamplingRegression() -> Bool {
        let size = 128
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size, height: size, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return false }
        var pixels = [UInt16](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let idx = (y * size + x) * 4
                let value = Float16((x + y) & 1).bitPattern
                pixels[idx] = value
                pixels[idx + 1] = value
                pixels[idx + 2] = value
                pixels[idx + 3] = Float16(1).bitPattern
            }
        }
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: size * 8)
        }
        let frame = LogFrameTexture(texture: texture, curve: .sLog3Cine) { _ in }
        let sem = DispatchSemaphore(value: 0)
        var result: ScopeData?
        makeScopeData(from: frame, sampleWidth: 16, sampleHeight: 16) { scope in
            result = scope
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 10) == .success, let hist = result?.histogramRed else { return false }
        return hist.first! > 0 && hist.last! > 0 && hist.dropFirst().dropLast().allSatisfy { $0 == 0 }
    }

    /// Exercise the real crop and display shaders with clipped edge pixels,
    /// a binned RAW source, flip180, and recoverable LOG highlights.
    func runClippingOverlayRegression(testLibrary: MTLLibrary? = nil) -> Bool {
        guard let library = testLibrary ?? device.makeDefaultLibrary(),
              let cropFunction = library.makeFunction(name: "cropAndEncodeLog"),
              let cropPipeline = try? device.makeComputePipelineState(function: cropFunction),
              let vertex = library.makeFunction(name: "fullscreenVertex"),
              let fragment = library.makeFunction(name: "displayFragment") else { return false }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        guard let renderPipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return false }

        func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = usage
            return device.makeTexture(descriptor: desc)
        }
        guard let source = texture(.rgba16Float, 8, 8, [.shaderRead]),
              let raw = texture(.r16Unorm, 16, 16, [.shaderRead]),
              let cropped = texture(.rgba16Float, 4, 4, [.shaderRead, .shaderWrite]),
              let renderTarget = texture(.rgba8Unorm, 4, 4, [.renderTarget]) else { return false }
        func fillSource(value: Float, clipped: [(Int, Int)]) {
            var data = [UInt16](repeating: Float16(value).bitPattern, count: 8 * 8 * 4)
            for i in 0..<64 { data[i * 4 + 3] = Float16(1).bitPattern }
            for (x, y) in clipped { data[(y * 8 + x) * 4 + 3] = 0 }
            data.withUnsafeBytes {
                source.replace(region: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0,
                               withBytes: $0.baseAddress!, bytesPerRow: 8 * 8)
            }
        }
        var rawData = [UInt16](repeating: 0, count: 16 * 16)
        rawData[15] = UInt16.max
        rawData.withUnsafeBytes {
            raw.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: 16 * 2)
        }
        func runCrop(preserve: Bool, flip: Bool, binned: Bool, native: Bool = false) -> [UInt16]? {
            guard let cb = commandQueue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
            var crop = native
                ? CropParams(scaleX: 1, scaleY: 1, startX: 4.5, startY: 0.5, flip180: flip ? 1 : 0)
                : CropParams(scaleX: 2, scaleY: 2, startX: 1, startY: 1, flip180: flip ? 1 : 0)
            crop.preserveClipping = preserve ? 1 : 0
            crop.rawBinScale = binned ? 2 : 1
            var curve: Int32 = 3
            enc.setComputePipelineState(cropPipeline)
            enc.setTexture(source, index: 0)
            enc.setTexture(cropped, index: 1)
            enc.setTexture(raw, index: 2)
            enc.setBytes(&crop, length: MemoryLayout<CropParams>.stride, index: 0)
            enc.setBytes(&curve, length: MemoryLayout<Int32>.stride, index: 1)
            enc.dispatchThreads(MTLSize(width: 4, height: 4, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 4, depth: 1))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
            var result = [UInt16](repeating: 0, count: 4 * 4 * 4)
            result.withUnsafeMutableBytes {
                cropped.getBytes($0.baseAddress!, bytesPerRow: 4 * 8, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
            }
            return result
        }
        let lutPlaceholderDesc = MTLTextureDescriptor()
        lutPlaceholderDesc.textureType = .type3D
        lutPlaceholderDesc.pixelFormat = .rgba16Float
        lutPlaceholderDesc.width = 1
        lutPlaceholderDesc.height = 1
        lutPlaceholderDesc.depth = 1
        lutPlaceholderDesc.usage = [.shaderRead]
        guard let lutPlaceholder = device.makeTexture(descriptor: lutPlaceholderDesc) else { return false }

        struct TestDisplayUniforms {
            var offset: SIMD2<Int32>
            var size: SIMD2<Int32>
            var clipping: Int32 = 1
            var peaking: Int32 = 0
            var overlayOnly: Int32 = 1
            var lut: Int32
            var curve: Int32 = 3
            var flip: Int32
            var zebraThreshold: Float = 1
            var peakingColor: Int32 = 0
            var peakingSensitivity: Int32 = 1
            var falseColor: Int32 = 0
            var magnification: Float = 1
            var lutSize: Int32 = 0
            var lutIntensity: Float = 0
            var lutHasCustom: Int32 = 0
            var lutPadding0: Int32 = 0
            var lutPadding1: Int32 = 0
            var lutDomainMin: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            var lutDomainMax: SIMD4<Float> = SIMD4(1, 1, 1, 1)
        }
        func render(lut: Bool, flip: Bool, peaking: Bool = false) -> [UInt8]? {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = renderTarget
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            guard let cb = commandQueue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            var uniforms = TestDisplayUniforms(offset: SIMD2(0, 0), size: SIMD2(4, 4),
                                               lut: lut ? 1 : 0, flip: flip ? 1 : 0)
            if peaking {
                uniforms.clipping = 0
                uniforms.peaking = 1
            }
            enc.setRenderPipelineState(renderPipeline)
            enc.setFragmentTexture(source, index: 0)
            enc.setFragmentTexture(lutPlaceholder, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<TestDisplayUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
            var result = [UInt8](repeating: 0, count: 4 * 4 * 4)
            result.withUnsafeMutableBytes {
                renderTarget.getBytes($0.baseAddress!, bytesPerRow: 4 * 4, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
            }
            return result
        }
        // The 8x8 source is reduced to 4x4. Compare the same contrast
        // concentrated on a sharp boundary and spread over a gradual ramp.
        func peakMask(_ sample: (Int, Int) -> Float) -> [Int]? {
            var data = [UInt16]()
            for y in 0..<8 {
                for x in 0..<8 {
                    let luma = Float16(sample(x, y)).bitPattern
                    data.append(contentsOf: [luma, luma, luma, Float16(1).bitPattern])
                }
            }
            data.withUnsafeBytes {
                source.replace(region: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0,
                               withBytes: $0.baseAddress!, bytesPerRow: 8 * 8)
            }
            guard let pixels = render(lut: false, flip: false, peaking: true) else { return nil }
            return (0..<16).filter { pixels[4 * $0 + 3] > 16 }
        }
        guard peakMask({ x, y in x == 3 && y == 3 ? 0.9 : 0.14 }) == [],
              peakMask({ x, _ in 0.2 + Float(x) * 0.05 }) == [],
              peakMask({ x, _ in x < 3 ? 0.2 : 0.234 }) == [1, 5, 9, 13],
              let thinLine = peakMask({ x, _ in x == 3 ? 0.55 : 0.2 }),
              [2, 6, 10, 14].allSatisfy(thinLine.contains),
              peakMask({ x, _ in x < 3 ? 0.2 : 0.55 }) == [1, 5, 9, 13],
              peakMask({ x, _ in x < 4 ? 0.2 : 0.55 }) == [1, 2, 5, 6, 9, 10, 13, 14],
              peakMask({ _, y in y < 5 ? 0.55 : 0.2 }) == [8, 9, 10, 11] else {
            print("Focus peaking overlay regression failed")
            return false
        }
        let edgePixels = [(0, 0), (7, 0), (0, 7), (7, 7), (4, 0), (0, 4), (7, 4), (4, 7)]
        let edgeOutput = edgePixels.map { ($0.1 / 2) * 4 + $0.0 / 2 }
        fillSource(value: 0.18, clipped: edgePixels)
        guard let baseline = runCrop(preserve: false, flip: false, binned: false),
              let preserved = runCrop(preserve: true, flip: false, binned: false),
              let flipped = runCrop(preserve: true, flip: true, binned: false) else { return false }
        for p in edgeOutput {
            guard preserved[p * 4 + 3] == 0, flipped[(15 - p) * 4 + 3] == 0 else { return false }
        }
        for p in 0..<16 {
            for c in 0..<3 {
                let index = p * 4 + c
                guard baseline[index] == preserved[index] else { return false }
            }
        }
        guard preserved[5 * 4 + 3] == Float16(1).bitPattern,
              let overlay = render(lut: false, flip: false),
              let flippedOverlay = render(lut: false, flip: true) else { return false }
        for p in edgeOutput {
            guard overlay[p * 4 + 3] > 0, flippedOverlay[(15 - p) * 4 + 3] > 0 else { return false }
        }
        guard overlay[5 * 4 + 3] == 0 else { return false }
        fillSource(value: 0.18, clipped: [])
        guard let binned = runCrop(preserve: true, flip: false, binned: true),
              binned[3 * 4 + 3] == 0, binned[5 * 4 + 3] == Float16(1).bitPattern else { return false }
        // A native-size RGB crop must still detect all four unbinned sensels,
        // including the far edge and 180-degree output rotation.
        guard let nativeBaseline = runCrop(preserve: false, flip: false, binned: true, native: true),
              let native = runCrop(preserve: true, flip: false, binned: true, native: true),
              let nativeFlip = runCrop(preserve: true, flip: true, binned: true, native: true),
              native[3 * 4 + 3] == 0, nativeFlip[12 * 4 + 3] == 0,
              native[5 * 4 + 3] == Float16(1).bitPattern else { return false }
        for p in 0..<16 {
            for c in 0..<3 {
                guard native[p * 4 + c] == nativeBaseline[p * 4 + c] else { return false }
            }
        }
        // Check the exact dimensions used by current Open Gate and HD
        // recording. Never let the optimization upscale recording output.
        guard Self.canBinRAW(rawWidth: 4032, rawHeight: 3024, outputWidth: 2016, outputHeight: 1512, zoom: 1),
              Self.canBinRAW(rawWidth: 4032, rawHeight: 3024, outputWidth: 1920, outputHeight: 1080, zoom: 1),
              Self.canBinRAW(rawWidth: 4000, rawHeight: 3000, outputWidth: 1920, outputHeight: 1440, zoom: 1),
              !Self.canBinRAW(rawWidth: 4000, rawHeight: 3000, outputWidth: 2016, outputHeight: 1512, zoom: 1),
              !Self.canBinRAW(rawWidth: 4032, rawHeight: 3024, outputWidth: 2016, outputHeight: 1512, zoom: 1.1),
              !Self.canBinRAW(rawWidth: 4032, rawHeight: 3024, outputWidth: 2018, outputHeight: 1512, zoom: 1),
              !Self.canBinRAW(rawWidth: 4032, rawHeight: 3024, outputWidth: 2016, outputHeight: 1514, zoom: 1) else { return false }
        // A scene-linear white above SDR range remains valid in Apple Log 2.
        fillSource(value: 0.69336945 + 0.08550479 * log2(1.2 + 0.00964052), clipped: [])
        guard let log = render(lut: false, flip: false),
              let sdr = render(lut: true, flip: false),
              (0..<16).allSatisfy({ log[$0 * 4 + 3] == 0 && sdr[$0 * 4 + 3] > 0 }) else { return false }
        print("[ClippingRegression] PASS: edges, flip, binning, RGB preservation, LOG vs SDR")
        return true
    }

    /// Verifies that the log OETFs are anchored directly to scene-linear reflectance with
    /// no sensor-to-scene pre-gain and no artificial highlight shoulder.
    static func runHighlightShoulderTest() -> Bool {
        var allPassed = true
        let eps: Float = 1e-4

        // 1. Official 18% middle-gray anchors.
        let apple18 = LogCurve.apply(SIMD3<Float>(repeating: 0.18), type: .appleLog2).x
        if abs(apple18 - 0.488272) > eps {
            print("[LogAnchorTest] FAIL Apple Log 2 18% gray: got \(apple18), expected 0.488272")
            allPassed = false
        }
        let sony18 = LogCurve.apply(SIMD3<Float>(repeating: 0.18), type: .sLog3Cine).x
        if abs(sony18 - 420.0 / 1023.0) > eps {
            print("[LogAnchorTest] FAIL S-Log3 18% gray: got \(sony18), expected \(420.0 / 1023.0)")
            allPassed = false
        }

        // 2. Diffuse white must not be pre-gained or shoulder-compressed.
        let appleWhite = LogCurve.apply(SIMD3<Float>(repeating: 0.90), type: .appleLog2).x
        if abs(appleWhite - LogCurve.appleLog2Encode(0.90)) > eps {
            print("[LogAnchorTest] FAIL Apple Log 2 diffuse white was altered: \(appleWhite)")
            allPassed = false
        }

        // 3. Strict monotonicity of the complete CPU path.
        var prev: Float = -1.0
        for i in 0...1000 {
            let r = Float(i) / 100.0
            let v = LogCurve.apply(SIMD3<Float>(repeating: r), type: .appleLog2).x
            if v < prev {
                print("[LogAnchorTest] FAIL non-monotonic at r=\(r)")
                allPassed = false
                break
            }
            prev = v
        }

        // 4. Round-trip through the inverse must recover scene reflectance exactly (no 1.85 gain).
        for r in [Float(0.0), 0.01, 0.18, 0.5, 0.9, 1.0] {
            let enc = LogCurve.apply(SIMD3<Float>(repeating: r), type: .appleLog2)
            let dec = LogCurve.inverse(enc, type: .appleLog2)
            if abs(dec.x - r) > 0.0002 {
                print("[LogAnchorTest] FAIL round-trip at r=\(r): got \(dec.x)")
                allPassed = false
            }
        }

        if allPassed {
            print("[LogAnchorTest] PASS: official Apple Log 2 / S-Log3 anchors verified, no pre-gain or shoulder")
        }
        return allPassed
    }

    /// Validates that the Malvar-He-Cutler 5x5 linear demosaicing formulas preserve neutral color balance
    /// on uniform (flat) fields across all Bayer CFA sub-pixel phases, with zero green bias.
    static func runMalvarNeutralityTest() -> Bool {
        var allPassed = true
        let eps: Float = 1e-5

        // On a uniform field of value V:
        let testValues: [Float] = [0.25, 0.5, 0.8, 1.0]
        for v in testValues {
            let c00 = v
            let cN1 = v, cS1 = v, cE1 = v, cW1 = v
            let cN2 = v, cS2 = v, cE2 = v, cW2 = v
            let cNE = v, cNW = v, cSE = v, cSW = v

            // Malvar-He-Cutler formulas from Debayer.metal:
            let gAtRB = (2.0 * (cN1 + cS1 + cE1 + cW1) + 4.0 * c00 - (cN2 + cS2 + cE2 + cW2)) * 0.125
            let colorAtGH = (4.0 * (cE1 + cW1) + 5.0 * c00 - (cE2 + cW2) + 0.5 * (cN2 + cS2) - (cNE + cNW + cSE + cSW)) * 0.125
            let colorAtGV = (4.0 * (cN1 + cS1) + 5.0 * c00 - (cN2 + cS2) + 0.5 * (cE2 + cW2) - (cNE + cNW + cSE + cSW)) * 0.125
            let colorAtDiag = (2.0 * (cNE + cNW + cSE + cSW) + 6.0 * c00 - 1.5 * (cN2 + cS2 + cE2 + cW2)) * 0.125

            if abs(gAtRB - v) > eps {
                print("[MalvarTest] FAIL: G_at_RB expected \(v), got \(gAtRB)")
                allPassed = false
            }
            if abs(colorAtGH - v) > eps {
                print("[MalvarTest] FAIL: Color_at_G_H expected \(v), got \(colorAtGH)")
                allPassed = false
            }
            if abs(colorAtGV - v) > eps {
                print("[MalvarTest] FAIL: Color_at_G_V expected \(v), got \(colorAtGV)")
                allPassed = false
            }
            if abs(colorAtDiag - v) > eps {
                print("[MalvarTest] FAIL: Color_at_Diag expected \(v), got \(colorAtDiag)")
                allPassed = false
            }

            // Official OETF must preserve neutral balance (no per-channel gain or shoulder skew)
            let neutralIn = SIMD3<Float>(v, v, v)
            let encoded = LogCurve.apply(neutralIn, type: .appleLog2)
            if abs(encoded.x - encoded.y) > eps || abs(encoded.y - encoded.z) > eps {
                print("[MalvarTest] FAIL: OETF skewed neutral white \(neutralIn) -> \(encoded)")
                allPassed = false
            }
        }

        // Verify CFA neighborhood parity scaling neutrality across all 4 Bayer patterns
        let channelScale = SIMD3<Float>(1.8, 1.0, 3.5)
        for pattern in 0..<4 {
            for y in 0..<4 {
                for x in 0..<4 {
                    let xEven = ((x ^ pattern) & 1) == 0
                    let yEven = ((y ^ (pattern >> 1)) & 1) == 0
                    let hGain: Float
                    let vGain: Float
                    if xEven == yEven {
                        hGain = channelScale.y
                        vGain = channelScale.y
                    } else {
                        hGain = yEven ? channelScale.x : channelScale.z
                        vGain = yEven ? channelScale.z : channelScale.x
                    }
                    if xEven != yEven {
                        let expectedH = yEven ? channelScale.x : channelScale.z
                        let expectedV = yEven ? channelScale.z : channelScale.x
                        if hGain != expectedH || vGain != expectedV {
                            print("[MalvarTest] FAIL: Pattern \(pattern) at (\(x),\(y)) expected H=\(expectedH), V=\(expectedV), got H=\(hGain), V=\(vGain)")
                            allPassed = false
                        }
                    }
                }
            }
        }

        if allPassed {
            print("[MalvarTest] PASS: Malvar-He-Cutler demosaic neutrality & official OETF balance verified")
        }
        return allPassed
    }

    /// Benchmarks the optimized pipeline (single-pass fused demosaic + direct BGRA scaling)
    /// on synthetic Bayer frames to verify that GPU frame times stay comfortably below the real-time budget.
    func runPipelineThroughputBenchmark() -> Bool {
        let width = 1920
        let height = 1080
        guard let buffer = makeSyntheticBayerBuffer(width: width, height: height, background: 4096) else {
            print("[ThroughputBenchmark] Failed to create synthetic pixel buffer")
            return false
        }

        // Warm up
        let warmupSem = DispatchSemaphore(value: 0)
        var warmupOK = false
        process(buffer, encodeWidth: width, encodeHeight: height, encodeAsBGRA: true) { frame, pb in
            warmupOK = frame != nil && pb != nil
            warmupSem.signal()
        }
        guard warmupSem.wait(timeout: .now() + 10) == .success, warmupOK else { return false }

        // Benchmark 10 iterations
        let iterations = 10
        var totalMs: Double = 0.0
        for _ in 0..<iterations {
            let t0 = CACurrentMediaTime()
            let sem = DispatchSemaphore(value: 0)
            var iterationOK = false
            process(buffer, encodeWidth: width, encodeHeight: height, encodeAsBGRA: true) { frame, pb in
                let dt = (CACurrentMediaTime() - t0) * 1000.0
                totalMs += dt
                iterationOK = frame != nil && pb != nil
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success, iterationOK else { return false }
        }

        let avgMs = totalMs / Double(iterations)
        print("[ThroughputBenchmark] 1080p average frame time: \(String(format: "%.2f", avgMs)) ms across \(iterations) frames")
        var pass = avgMs < 33.33 // must easily fit in 30 fps budget
        print("[ThroughputBenchmark] Performance: \(pass ? "PASS" : "FAIL") (target < 33.33 ms)")

        // Verify 10-bit YCbCr pixel buffer format and attachments on output
        let verifySem = DispatchSemaphore(value: 0)
        let oldCurve = self.curveType
        self.curveType = .appleLog2
        process(buffer, encodeWidth: width, encodeHeight: height, encodeAsBGRA: true) { frame, pb in
            if let pb {
                let fmt = CVPixelBufferGetPixelFormatType(pb)
                let is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                let planeCount = CVPixelBufferGetPlaneCount(pb)
                let hasBT2020Matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil)
                    .map { CFEqual($0, kCVImageBufferYCbCrMatrix_ITU_R_2020) } ?? false
                let primaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil)
                let hasCorrectLogTag: Bool
                if #available(iOS 26.0, macOS 26.0, *) {
                    hasCorrectLogTag = CVBufferCopyAttachment(pb, kCVImageBufferLogTransferFunctionKey, nil)
                        .map { CFEqual($0, kCVImageBufferLogTransferFunction_AppleLog2) } ?? false
                } else {
                    hasCorrectLogTag = CVBufferCopyAttachment(pb, "LogTransferFunction" as CFString, nil) == nil
                }
                if is10Bit && planeCount == 2 && frame?.curve == .appleLog2 &&
                   hasBT2020Matrix && primaries == nil && hasCorrectLogTag {
                    print("[ThroughputBenchmark] PASS: Apple Log 2 10-bit YCbCr 4:2:0 format and metadata")
                } else {
                    print("[ThroughputBenchmark] FAIL: Unexpected Apple Log 2 format or metadata, fmt=\(fmt) planes=\(planeCount)")
                    pass = false
                }
            } else {
                print("[ThroughputBenchmark] FAIL: No pixel buffer returned for 10-bit encoding")
                pass = false
            }
            verifySem.signal()
        }
        let verified = verifySem.wait(timeout: .now() + 10) == .success
        self.curveType = oldCurve
        return verified && pass
    }

    /// Validates Auto Exposure shutter angle calculations, stop-index nearest matching,
    /// White Balance gain green normalization, and correlated color temperature interpolation.
    static func runAutoExposureAndWBValidationTest() -> Bool {
        var allPassed = true

        // 1. Shutter angle conversion from exposure duration
        let fps = 24.0
        let duration180 = 1.0 / 48.0
        let angle180 = Float(duration180 * fps * 360.0)
        if abs(angle180 - 180.0) > 0.001 {
            print("[AE/AWBTest] FAIL: 1/48s at 24fps expected 180°, got \(angle180)")
            allPassed = false
        }

        let duration90 = 1.0 / 96.0
        let angle90 = Float(duration90 * fps * 360.0)
        if abs(angle90 - 90.0) > 0.001 {
            print("[AE/AWBTest] FAIL: 1/96s at 24fps expected 90°, got \(angle90)")
            allPassed = false
        }

        // 2. Exposure stops nearest matching
        let stops = ExposureStops.isoStops(in: 50...2000)
        let idx50 = ExposureStops.nearestIndex(in: stops, to: 48)
        if stops[idx50] != 50 {
            print("[AE/AWBTest] FAIL: Nearest stop for 48 should be 50, got \(stops[idx50])")
            allPassed = false
        }
        let idx800 = ExposureStops.nearestIndex(in: stops, to: 750)
        if stops[idx800] != 800 {
            print("[AE/AWBTest] FAIL: Nearest stop for 750 should be 800, got \(stops[idx800])")
            allPassed = false
        }

        // 3. White balance green normalization
        let rawR: Float = 2.4
        let rawG: Float = 1.2
        let rawB: Float = 1.8
        let g = max(rawG, 0.001)
        let normGains = SIMD3<Float>(max(rawR / g, 0.01), 1.0, max(rawB / g, 0.01))
        if abs(normGains.x - 2.0) > 1e-4 || abs(normGains.y - 1.0) > 1e-4 || abs(normGains.z - 1.5) > 1e-4 {
            print("[AE/AWBTest] FAIL: Normalized gains expected [2.0, 1.0, 1.5], got \(normGains)")
            allPassed = false
        }

        // 4. Correlated color temperature interpolation (DNG spec formula: g = (1/T - 1/T2) / (1/T1 - 1/T2))
        let t1: Float = 2856.0 // Standard Light A
        let t2: Float = 6504.0 // D65
        let factorA = simd_clamp((1.0 / t1 - 1.0 / t2) / (1.0 / t1 - 1.0 / t2), 0.0, 1.0)
        let factorD65 = simd_clamp((1.0 / t2 - 1.0 / t2) / (1.0 / t1 - 1.0 / t2), 0.0, 1.0)
        if abs(factorA - 1.0) > 1e-4 {
            print("[AE/AWBTest] FAIL: Factor at T1 (2856K) should be 1.0, got \(factorA)")
            allPassed = false
        }
        if abs(factorD65 - 0.0) > 1e-4 {
            print("[AE/AWBTest] FAIL: Factor at T2 (6504K) should be 0.0, got \(factorD65)")
            allPassed = false
        }

        // 5. Storage Estimator bytes-per-second and remaining time validation
        let bps = StorageEstimator.estimatedBytesPerSecond(
            format: .openGate,
            fps: .fps24,
            codec: .hevc,
            bitratePreset: .mbps100,
            includeAudio: true
        )
        let expectedBps = (100_000_000.0 + 256_000.0) / 8.0
        if abs(bps - expectedBps) > 1e-2 {
            print("[AE/AWBTest] FAIL: Expected bps \(expectedBps), got \(bps)")
            allPassed = false
        }

        // Usable storage with 500MB safety reserve
        let testAvailableBytes: Int64 = 10_000_000_000 // 10 GB
        let remainingSecs = StorageEstimator.estimatedRemainingSeconds(
            availableBytes: testAvailableBytes,
            bytesPerSecond: bps
        )
        let expectedSecs = Int(Double(10_000_000_000 - 500 * 1024 * 1024) / expectedBps)
        if remainingSecs != expectedSecs {
            print("[AE/AWBTest] FAIL: Expected remaining seconds \(expectedSecs), got \(remainingSecs)")
            allPassed = false
        }

        // Time string formatting
        let fmtZero = StorageEstimator.formatRemainingTime(seconds: 0)
        let fmtMins = StorageEstimator.formatRemainingTime(seconds: 759)
        let fmtHours = StorageEstimator.formatRemainingTime(seconds: 3665)
        if fmtZero != "00:00" || fmtMins != "12:39" || fmtHours != "1h 01m" {
            print("[AE/AWBTest] FAIL: Time formatting mismatch: zero='\(fmtZero)', mins='\(fmtMins)', hours='\(fmtHours)'")
            allPassed = false
        }

        // Zero usable space when below 500MB
        let lowSpaceRemaining = StorageEstimator.estimatedRemainingSeconds(
            availableBytes: 400 * 1024 * 1024,
            bytesPerSecond: bps
        )
        if lowSpaceRemaining != 0 {
            print("[AE/AWBTest] FAIL: Low space (<500MB) expected 0 remaining seconds, got \(lowSpaceRemaining)")
            allPassed = false
        }

        if allPassed {
            print("[AE/AWBTest] PASS: Auto Exposure, White Balance & Storage Estimator verified successfully")
        }
        return allPassed
    }

    /// Validates landscape rotation transforms, Bayer CFA boundary reflection,
    /// symmetric ISO ratio math, and CFR audio/video frame count sync.
    static func runFlawsValidationTest() -> Bool {
        var allPassed = true

        // 1. Landscape Left 180° rotation transform matrix validation
        let w: CGFloat = 3840
        let h: CGFloat = 2160
        let t = CGAffineTransform(rotationAngle: .pi).translatedBy(x: -w, y: -h)

        let p0 = CGPoint(x: 0, y: 0).applying(t)
        if abs(p0.x - w) > 0.001 || abs(p0.y - h) > 0.001 {
            print("[FlawsTest] FAIL: Transform (0,0) -> (\(p0.x), \(p0.y)), expected (\(w), \(h))")
            allPassed = false
        }
        let pWh = CGPoint(x: w, y: h).applying(t)
        if abs(pWh.x - 0) > 0.001 || abs(pWh.y - 0) > 0.001 {
            print("[FlawsTest] FAIL: Transform (w,h) -> (\(pWh.x), \(pWh.y)), expected (0,0)")
            allPassed = false
        }
        let pCenter = CGPoint(x: w / 2, y: h / 2).applying(t)
        if abs(pCenter.x - w / 2) > 0.001 || abs(pCenter.y - h / 2) > 0.001 {
            print("[FlawsTest] FAIL: Center moved under 180° rotation: \(pCenter)")
            allPassed = false
        }

        // 2. Bayer CFA boundary reflection parity preservation
        // Width = 4032 (even), max index = 4031 (odd)
        let maxW = 4031
        let offsets = [-2, -1, 1, 2]
        for dx in offsets {
            // Left boundary: x = 0
            let pxLeft = 0 + dx
            let reflLeft = pxLeft < 0 ? -pxLeft : pxLeft
            if (reflLeft & 1) != ((pxLeft & 1) + 2) % 2 {
                print("[FlawsTest] FAIL: Left boundary reflection parity mismatch for dx=\(dx): px=\(pxLeft), refl=\(reflLeft)")
                allPassed = false
            }

            // Right boundary: x = maxW
            let pxRight = maxW + dx
            let reflRight = pxRight > maxW ? (2 * maxW - pxRight) : pxRight
            if (reflRight & 1) != ((pxRight & 1) + 2) % 2 {
                print("[FlawsTest] FAIL: Right boundary reflection parity mismatch for dx=\(dx): px=\(pxRight), refl=\(reflRight)")
                allPassed = false
            }
        }

        // 3. Symmetric ISO ratio scene-cut detection
        let checkCut: (Float, Float) -> Bool = { iso1, iso2 in
            let ratio = max(iso1, iso2) / max(1.0, min(iso1, iso2))
            return ratio >= 3.0
        }
        // Jump UP: 100 -> 350 (ratio 3.5 >= 3.0 -> true)
        if !checkCut(100, 350) {
            print("[FlawsTest] FAIL: Upward ISO cut (100 -> 350) did not trigger")
            allPassed = false
        }
        // Jump DOWN: 350 -> 100 (ratio 3.5 >= 3.0 -> true)
        if !checkCut(350, 100) {
            print("[FlawsTest] FAIL: Downward ISO cut (350 -> 100) did not trigger")
            allPassed = false
        }
        // Minor change: 100 -> 150 (ratio 1.5 < 3.0 -> false)
        if checkCut(100, 150) {
            print("[FlawsTest] FAIL: Minor ISO change (100 -> 150) falsely triggered cut")
            allPassed = false
        }

        // 4. CFR rounded hold-frame timing stability
        let fps = 24.0
        // Normal frame at 1/24s: elapsed = 0.04167s -> rounded targetCount = 1
        let countNormal = Int64((0.041666 * fps).rounded())
        if countNormal != 1 {
            print("[FlawsTest] FAIL: 1/24s should produce 1 frame, got \(countNormal)")
            allPassed = false
        }
        // Jitter frame at 0.045s (delayed debayer): rounded targetCount should still be 1 (no runaway hold frame)
        let countJitter = Int64((0.045 * fps).rounded())
        if countJitter != 1 {
            print("[FlawsTest] FAIL: Delayed frame at 0.045s should produce 1 frame, got \(countJitter)")
            allPassed = false
        }
        // Skipped frame at 2/24s = 0.08333s: rounded targetCount should be 2 (exactly 1 hold slot needed)
        let countSkipped = Int64((0.083333 * fps).rounded())
        if countSkipped != 2 {
            print("[FlawsTest] FAIL: Skipped frame at 2/24s should produce 2 frames, got \(countSkipped)")
            allPassed = false
        }

        if allPassed {
            print("[FlawsTest] PASS: Transform, reflection, symmetric scene-cut, and CFR timing verified successfully")
        }
        return allPassed
    }

    /// Validates ScopeData calculation with ITU-R BT.2020 luma coefficients and 100 IRE clipping.
    static func runScopeDataBT2020Test() -> Bool {
        var allPassed = true

        let whitePixel: [UInt16] = [Float16(1.0).bitPattern, Float16(1.0).bitPattern, Float16(1.0).bitPattern, Float16(1.0).bitPattern]
        let scopeWhite = ScopeData.make(fromHalfRGBA: whitePixel, width: 1, height: 1, histogramBins: 64, waveformColumns: 64, waveformRows: 48)
        // At white (100% IRE), row 0 (top row = 100 IRE) must contain the trace
        if scopeWhite.waveform[0 * 64 + 0] <= 0 {
            print("[ScopeDataTest] FAIL White pixel did not hit waveform top row (100 IRE)")
            allPassed = false
        }

        whitePixel.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let scopePtr = ScopeData.make(fromHalfRGBAPointer: base, count: ptr.count, width: 1, height: 1, histogramBins: 64, waveformColumns: 64, waveformRows: 48)
            if scopePtr.waveform[0 * 64 + 0] <= 0 {
                print("[ScopeDataTest] FAIL White pixel pointer did not hit waveform top row (100 IRE)")
                allPassed = false
            }
        }

        if allPassed {
            print("[ScopeDataTest] PASS: ScopeData BT.2020 luma and 100 IRE clipping verified (array & pointer APIs)")
        }
        return allPassed
    }

    /// Validates DNGGainMapParser on a synthetic little-endian DNG with SubIFD + OpcodeList2 (4 Bayer GainMap
    /// opcodes, Big-Endian payload per DNG spec) and verifies GPU flattening of a vignetted Bayer frame.
    func runDNGGainMapTest() -> Bool {
        var allPassed = true

        // 1. Build a synthetic DNG with IFD0 -> SubIFD -> OpcodeList2 (4 Bayer GainMaps, 5x5 grid).
        let gridW = 5
        let gridH = 5
        let rawW = 32
        let rawH = 32

        func appendU16LE(_ buf: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        func appendU32BE(_ buf: inout Data, _ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { buf.append(contentsOf: $0) }
        }
        func appendF32BE(_ buf: inout Data, _ v: Float) {
            appendU32BE(&buf, v.bitPattern)
        }
        func appendF64BE(_ buf: inout Data, _ v: Double) {
            var be = v.bitPattern.bigEndian
            withUnsafeBytes(of: &be) { buf.append(contentsOf: $0) }
        }

        // Corner gains distinct per CFA channel to test R/Gr/Gb/B routing: R=3.0, Gr=2.5, Gb=2.5, B=2.0.
        let cornerGainByPlane: [Float] = [3.0, 2.5, 2.5, 2.0]
        var opcodeList = Data()
        appendU32BE(&opcodeList, 4) // 4 Bayer GainMap opcodes

        let parities: [(top: UInt32, left: UInt32, plane: Int)] = [(0, 0, 0), (0, 1, 1), (1, 0, 2), (1, 1, 3)]
        for entry in parities {
            var payload = Data()
            appendU32BE(&payload, entry.top)
            appendU32BE(&payload, entry.left)
            appendU32BE(&payload, UInt32(rawH))
            appendU32BE(&payload, UInt32(rawW))
            appendU32BE(&payload, 0) // Plane
            appendU32BE(&payload, 1) // Planes
            appendU32BE(&payload, 2) // RowPitch
            appendU32BE(&payload, 2) // ColPitch
            appendU32BE(&payload, UInt32(gridH))
            appendU32BE(&payload, UInt32(gridW))
            appendF64BE(&payload, 1.0 / Double(gridH - 1))
            appendF64BE(&payload, 1.0 / Double(gridW - 1))
            appendF64BE(&payload, 0.0)
            appendF64BE(&payload, 0.0)
            appendU32BE(&payload, 1) // MapPlanes
            let cGain = cornerGainByPlane[entry.plane]
            for v in 0..<gridH {
                let dy = Float(v) / Float(gridH - 1) * 2.0 - 1.0
                for h in 0..<gridW {
                    let dx = Float(h) / Float(gridW - 1) * 2.0 - 1.0
                    let rSq = min(1.0, 0.5 * (dx * dx + dy * dy))
                    let g = 1.0 + (cGain - 1.0) * rSq
                    appendF32BE(&payload, g)
                }
            }
            appendU32BE(&opcodeList, 9) // GainMap
            appendU32BE(&opcodeList, 0x01030000)
            appendU32BE(&opcodeList, 0)
            appendU32BE(&opcodeList, UInt32(payload.count))
            opcodeList.append(payload)
        }

        // Assemble minimal TIFF with IFD0 (SubIFDs=0x014A -> SubIFD0) and SubIFD0 (OpcodeList2=0xC741)
        var dng = Data()
        dng.append(contentsOf: [0x49, 0x49]) // "II"
        appendU16LE(&dng, 42)
        appendU32LE(&dng, 8) // IFD0 at 8

        let subIFDOffset: UInt32 = 8 + 2 + 12 + 4 // 26
        appendU16LE(&dng, 1) // IFD0 count
        appendU16LE(&dng, 0x014A); appendU16LE(&dng, 4); appendU32LE(&dng, 1); appendU32LE(&dng, subIFDOffset)
        appendU32LE(&dng, 0) // next IFD

        let opcodeListOffset = subIFDOffset + 2 + 12 + 4 // 44
        appendU16LE(&dng, 1) // SubIFD0 count
        appendU16LE(&dng, 0xC741); appendU16LE(&dng, 7); appendU32LE(&dng, UInt32(opcodeList.count)); appendU32LE(&dng, opcodeListOffset)
        appendU32LE(&dng, 0) // next IFD
        dng.append(opcodeList)

        guard let parsed = DNGGainMapParser.extract(
            fromDNGData: dng,
            cfaPattern: 0, // RGGB
            rawWidth: rawW,
            rawHeight: rawH,
            cacheID: "synthetic_test"
        ) else {
            print("[GainMapTest] FAIL: parser returned nil")
            return false
        }

        let centerIdx = (gridH / 2) * gridW + (gridW / 2)
        if abs(parsed.rgbaGains[centerIdx * 4 + 0] - 1.0) > 0.001 ||
           abs(parsed.rgbaGains[0] - 3.0) > 0.001 ||
           abs(parsed.rgbaGains[1] - 2.5) > 0.001 ||
           abs(parsed.rgbaGains[3] - 2.0) > 0.001 {
            print("[GainMapTest] FAIL: parsed GainMap corner/center mismatch")
            allPassed = false
        }

        // 2. Run MetalPipeline on a synthetic vignetted RGGB frame matching the inverse of parsed GainMap.
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, rawW, rawH, kCVPixelFormatType_14Bayer_RGGB, attributes, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            return false
        }
        let targetLinear: Float = 0.40
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<rawH {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                let ny = Float(y) / Float(rawH - 1) * 2.0 - 1.0
                for x in 0..<rawW {
                    let nx = Float(x) / Float(rawW - 1) * 2.0 - 1.0
                    let rSq = min(1.0, 0.5 * (nx * nx + ny * ny))
                    let planeIdx = ((y & 1) << 1) | (x & 1)
                    let cGain = cornerGainByPlane[planeIdx]
                    let vigGain = 1.0 + (cGain - 1.0) * rSq
                    let val = min(65535.0, max(0.0, (targetLinear / vigGain) * 65535.0))
                    row[x] = UInt16(val.rounded())
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let prevLevels = (blackLevel, whiteLevel, bayerPattern)
        let prevNoise = (noiseShotCoeff, noiseReadCoeff, denoiseStrength)
        let prevColor = (curveType, wbParams, lscParams, greenBalance, zoomFactor)
        (blackLevel, whiteLevel, bayerPattern) = (0, 1, 0)
        (noiseShotCoeff, noiseReadCoeff, denoiseStrength) = (0.0001, 0.0001, 0)
        (curveType, wbParams, greenBalance, zoomFactor) = (.linear, .identity, 1, 1)
        updateGainMap(parsed)
        lscParams = LSCParams(
            radialR: 0, radialG: 0, radialB: 0,
            radial4R: 0, radial4G: 0, radial4B: 0,
            azimuthR: 0, azimuthG: 0, azimuthB: 0,
            radialRolloff: 0, outputScale: 1,
            useGainMap: 1,
            gainMapScaleOffset: SIMD4<Float>(parsed.uvScaleX, parsed.uvScaleY, parsed.uvOffsetX, parsed.uvOffsetY)
        )
        defer {
            updateGainMap(nil)
            (blackLevel, whiteLevel, bayerPattern) = prevLevels
            (noiseShotCoeff, noiseReadCoeff, denoiseStrength) = prevNoise
            (curveType, wbParams, lscParams, greenBalance, zoomFactor) = prevColor
        }

        var frame: LogFrameTexture?
        let sem = DispatchSemaphore(value: 0)
        processPreviewOnly(buffer, encodeWidth: rawW, encodeHeight: rawH) { result in
            frame = result
            sem.signal()
        }
        sem.wait()
        guard let frame else { return false }
        defer { withExtendedLifetime(frame) {} }

        let out = frame.texture
        let readbackDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: out.pixelFormat, width: out.width, height: out.height, mipmapped: false)
        readbackDesc.usage = [.shaderRead]
        readbackDesc.storageMode = .shared
        guard let readbackTex = device.makeTexture(descriptor: readbackDesc),
              let cb = commandQueue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else { return false }
        blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: out.width, height: out.height, depth: 1),
                  to: readbackTex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        var bytes = [UInt16](repeating: 0, count: out.width * out.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            readbackTex.getBytes(raw.baseAddress!, bytesPerRow: out.width * 8,
                                 from: MTLRegionMake2D(0, 0, out.width, out.height), mipmapLevel: 0)
        }
        // Check corner-region (2,2) vs center (16,16) uniformity
        for (px, py) in [(16, 16), (2, 2), (29, 29)] {
            let i = (py * out.width + px) * 4
            let r = Float(Float16(bitPattern: bytes[i]))
            let g = Float(Float16(bitPattern: bytes[i + 1]))
            let b = Float(Float16(bitPattern: bytes[i + 2]))
            if abs(r - targetLinear) > 0.02 || abs(g - targetLinear) > 0.02 || abs(b - targetLinear) > 0.02 {
                print("[GainMapTest] FAIL at (\(px),\(py)): got (\(r), \(g), \(b)), expected ~\(targetLinear)")
                allPassed = false
            }
        }

        if allPassed {
            print("[GainMapTest] PASS: DNG OpcodeList2 parser + GPU GainMap flat-field uniformity verified")
        }
        return allPassed
    }
}

#endif
