import AVFoundation
import CoreVideo
import XCTest
@testable import OwLens

final class OwLensRegressionTests: XCTestCase {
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
        XCTAssertTrue(CameraViewModel.removeExportedTemporaryRecording(at: movie))
        XCTAssertFalse(files.fileExists(atPath: movie.path))
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
        XCTAssertTrue(CameraViewModel.removeExportedTemporaryRecording(at: movie))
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
        XCTAssertTrue(pipeline.runDNGGainMapTest())
        #endif
    }
}
