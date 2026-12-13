// Run on macOS with swift Tools/inspect-recording.swift original.mov [more.mov ...]
// Read every compressed sample independently of the app's counters.
import AVFoundation

enum InspectionError: Error { case missingTracks, unreadable, invalidCadence }
func inspect(_ path: String) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let tracks = try await asset.load(.tracks)
    guard let video = tracks.first(where: { $0.mediaType == .video }),
          let audio = tracks.first(where: { $0.mediaType == .audio }) else { throw InspectionError.missingTracks }
    let vr = try await video.load(.timeRange), ar = try await audio.load(.timeRange)
    print(path, "audio offsets ms", (ar.start - vr.start).seconds * 1000, (ar.end - vr.end).seconds * 1000)
    for track in tracks {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw InspectionError.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw InspectionError.unreadable }
        var stamps = [CMTime](), bytes = 0
        while let sample = output.copyNextSampleBuffer() {
            // Segment boundary markers carry no media samples.
            guard sample.numSamples > 0 else { continue }
            guard sample.presentationTimeStamp.isNumeric else { throw InspectionError.unreadable }
            stamps.append(sample.presentationTimeStamp)
            bytes += sample.totalSampleSize
        }
        guard reader.status == .completed, !stamps.isEmpty else { throw InspectionError.unreadable }
        stamps.sort()
        let range = try await track.load(.timeRange)
        let desc = try await track.load(.formatDescriptions).first
        let codec = desc.map { String(describing: $0.mediaSubType) } ?? "unknown"
        let gaps = zip(stamps.dropFirst(), stamps).map { ($0 - $1).seconds }
        print(track.mediaType.rawValue, codec, "buffers", stamps.count, "duration", range.duration.seconds,
              "Mbps", Double(bytes) * 8e-6 / range.duration.seconds, "max gap ms", (gaps.max() ?? 0) * 1000)
        if track == video {
            print("size", try await track.load(.naturalSize))
            if let desc, CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_HEVC {
                guard let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                      let config = atoms["hvcC"] as? Data, config.count >= 19 else { throw InspectionError.unreadable }
                print("HEVC luma/chroma bits", 8 + (config[17] & 7), 8 + (config[18] & 7))
            }
            guard gaps.allSatisfy({ abs($0 - 1.0/24) < 0.00001 }),
                  abs(Double(stamps.count)/24 - range.duration.seconds) < 0.00001 else {
                throw InspectionError.invalidCadence
            }
        }
    }
}
for path in CommandLine.arguments.dropFirst() {
    do { try await inspect(path) } catch { print(path, error); exit(1) }
}
