import AVFoundation
import CoreGraphics
import Foundation

/// The screen remains visible. Never raise brightness when enabling dimming,
/// and don't overwrite a manual/system brightness change on restoration.
enum CameraScreenDimming {
    static let preferenceKey = "OwLens.ScreenDimmingEnabled.v1"
    static let brightnessCap: CGFloat = 0.15
    static func isRememberedEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: preferenceKey)
    }
    static func rememberEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: preferenceKey)
    }
    static func dimmedBrightness(from current: CGFloat) -> CGFloat {
        min(current, brightnessCap)
    }
    static func shouldRestore(current: CGFloat, applied: CGFloat) -> Bool {
        abs(current - applied) <= 0.005
    }
}

/// Capture / encode frame rate — locked to cinema 24 fps for the RAW pipeline.
enum CaptureFrameRate: Double, CaseIterable, Identifiable {
    case fps24 = 24

    var id: Double { rawValue }

    var label: String {
        "24"
    }

    var displayName: String { "\(label) fps" }
}

/// Output framing + encode resolution.
enum RecordingFormat: String, CaseIterable, Identifiable {
    case openGate = "openGate"
    case hd169 = "hd169"
    case gate27
    case uhd
    case gate4K

    var openAspect: Bool { self != .hd169 && self != .uhd }
    var requiresHEVC: Bool { self != .hd169 }

    // Only offer formats covered by the actual, unzoomed Bayer frame.
    static func available(width: Int, height: Int, encodable: Set<RecordingFormat>,
                          lowLatencyUltraWide: Bool) -> [RecordingFormat] {
        allCases.filter { format in
            guard width >= format.width, height >= format.height else { return false }
            if format == .openGate || format == .hd169 { return true }
            return !lowLatencyUltraWide && encodable.contains(format)
        }
    }

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .openGate: return 2016
        case .hd169: return 1920
        case .gate27: return 2688
        case .uhd: return 3840
        case .gate4K: return 4032
        }
    }

    var height: Int {
        switch self {
        case .openGate: return 1512
        case .hd169: return 1080
        case .gate27: return 2016
        case .uhd: return 2160
        case .gate4K: return 3024
        }
    }

    var aspectRatio: CGFloat {
        CGFloat(width) / CGFloat(height)
    }

    var shortLabel: String {
        switch self {
        case .openGate: return "OG"
        case .hd169: return "1080"
        case .gate27: return "2.7K"
        case .uhd: return "UHD"
        case .gate4K: return "4K"
        }
    }

    var displayName: String {
        switch self {
        case .openGate: return "Open Gate 4:3"
        case .hd169: return "1080p 16:9"
        case .gate27: return "2.7K OG"
        case .uhd: return "4K UHD"
        case .gate4K: return "4K OG"
        }
    }

    var detailLabel: String { "\(width)×\(height)" }

    var suggestedBitratePreset: BitratePreset { width > 2016 ? .mbps150 : .mbps100 }

    var maxBitratePreset: BitratePreset {
        // 200Mbps exceeds HEVC realtime encoder limits on iPhone — cap all at 150Mbps.
        .mbps150
    }
}

enum BitratePreset: Int, CaseIterable, Identifiable {
    case mbps50 = 50
    case mbps80 = 80
    case mbps100 = 100
    case mbps150 = 150

    var id: Int { rawValue }
    var label: String { "\(rawValue)" }
    var displayName: String { "\(rawValue) Mbps" }
    var bitsPerSecond: Int { rawValue * 1_000_000 }
}

enum VideoSaveDestination: String, CaseIterable, Identifiable {
    case photos = "photos"
    case files = "files"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .photos: return "Photos"
        case .files: return "Files"
        }
    }
}

/// Mic option from AVAudioSession ports (Off / iPhone / external by name).
struct AudioSourceOption: Identifiable, Hashable {
    let id: String
    let name: String
    /// nil = Off (no audio track). Otherwise AVAudioSessionPortDescription.uid
    let portUID: String?

    static let none = AudioSourceOption(id: "none", name: "Off", portUID: nil)
}

/// User intent is independent of temporary route discovery or attachment failure.
struct AudioInputPreference: Equatable {
    var preferredUID: String? = nil
    var muted = false

    func resolve(sources: [AudioSourceOption], activeUID: String?) -> AudioSourceOption? {
        if muted { return .none as AudioSourceOption }
        let available = sources.filter { $0.portUID != nil }
        if let preferredUID, let match = available.first(where: { $0.portUID == preferredUID }) {
            return match
        }
        if preferredUID == nil, let activeUID,
           let active = available.first(where: { $0.portUID == activeUID }) { return active }
        return available.first(where: { $0.name == "Built-in Mic" }) ?? available.first
    }
}

/// Back-camera lens discovered on this device (dynamic per iPhone model).
struct LensOption: Identifiable, Hashable {
    let id: String
    let name: String
    let shortLabel: String
    let deviceType: AVCaptureDevice.DeviceType
    let uniqueID: String
    var baseMultiplier: Float = 1.0
}

// MARK: - Storage Estimator

/// Utilities for querying free device storage and estimating remaining recording time.
enum StorageEstimator {
    /// Safety reserve (500 MB) left untouched so AVAssetWriter can finalize moov atoms and PhotoKit can save.
    static let safetyReserveBytes: Int64 = 500 * 1024 * 1024

    /// Queries the currently available disk capacity suitable for important user recordings.
    static func availableDiskSpaceBytes() -> Int64 {
        do {
            let values = try URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ])
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let normal = values.volumeAvailableCapacity, normal > 0 {
                return Int64(normal)
            }
        } catch {}
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let freeSize = attrs[.systemFreeSize] as? NSNumber {
            return freeSize.int64Value
        }
        return 0
    }

    /// Estimates bytes written per second for the given recording configuration.
    static func estimatedBytesPerSecond(
        format: RecordingFormat,
        fps: CaptureFrameRate,
        codec: VideoCodecOption,
        bitratePreset: BitratePreset,
        includeAudio: Bool,
        audioBitsPerSecond: Double = 256_000
    ) -> Double {
        let audioBps = includeAudio ? max(0, audioBitsPerSecond) : 0
        let videoBps: Double
        switch codec {
        case .hevc:
            let effective = min(bitratePreset.bitsPerSecond, format.maxBitratePreset.bitsPerSecond)
            videoBps = Double(effective)
        case .proRes422:
            let baseRate: Double
            switch format {
            case .openGate, .gate27, .uhd, .gate4K: baseRate = 156_000_000.0
            case .hd169: baseRate = 117_000_000.0
            }
            videoBps = baseRate * (fps.rawValue / 24.0)
        case .proRes422HQ:
            let baseRate: Double
            switch format {
            case .openGate, .gate27, .uhd, .gate4K: baseRate = 235_000_000.0
            case .hd169: baseRate = 176_000_000.0
            }
            videoBps = baseRate * (fps.rawValue / 24.0)
        }
        return (videoBps + audioBps) / 8.0
    }

    /// Free space must cover the rest of the recording and any export copy,
    /// including footage already written to the temporary MOV.
    static func estimatedRemainingSeconds(
        availableBytes: Int64,
        bytesPerSecond: Double,
        destination: VideoSaveDestination = .files,
        copiesToChosenFolder: Bool = false,
        recordedBytes: Int64 = 0
    ) -> Int {
        let needsCopy = destination == .photos || copiesToChosenFolder
        let usable = max(0, Double(availableBytes) - Double(safetyReserveBytes)
                         - (needsCopy ? Double(max(0, recordedBytes)) : 0))
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return 0 }
        let seconds = usable / (bytesPerSecond * (needsCopy ? 2 : 1))
        return seconds >= Double(Int.max) ? Int.max : Int(seconds)
    }

    /// Formats remaining seconds into a concise display string (e.g. "45:12" or "1h 20m").
    static func formatRemainingTime(seconds: Int) -> String {
        if seconds <= 0 { return "00:00" }
        let hours = seconds / 3600
        let mins = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, mins)
        } else {
            return String(format: "%02d:%02d", mins, secs)
        }
    }
}

// MARK: - Persistent preferences and camera configurations

struct CameraPreferences: Codable, Equatable {
    static let storageKey = "OwLens.Preferences.v1"
    var rememberSettings = true
    // The format is a camera control, not an independent always-on preference.
    // Build 45 stored it here; preserve that selection when memory is enabled.
    var audioCodec = "aac"

    var savedValue: Self {
        var value = self
        if !value.rememberSettings || !["aac", "pcm"].contains(value.audioCodec) {
            value.audioCodec = "aac"
        }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(savedValue) {
            defaults.set(data, forKey: Self.storageKey)
        }
        if !rememberSettings {
            defaults.removeObject(forKey: CameraConfiguration.storageKey)
            defaults.removeObject(forKey: "OwLens.DenoiseStrength")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> CameraPreferences {
        // Codable ignores the retired Build 45 fields.
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value.savedValue
    }
}

struct CameraConfiguration: Codable, Equatable {
    static let storageKey = "OwLens.LastConfiguration.v1"
    var curve = LogCurveType.sLog3Cine.rawValue
    var format = RecordingFormat.openGate.rawValue
    var codec = VideoCodecOption.hevc.rawValue
    var bitrate = BitratePreset.mbps100.rawValue
    var lensID: String? = nil
    var zoom: Double = 1
    var iso: Float = 100
    var shutter: Float = 180
    var kelvin: Float = 5600
    var tint: Float = 0
    var autoWB = false
    var denoise: Float = 1
    var metering = MeteringMode.matrix.rawValue
    var grid = false
    var level = false
    var zebras = false
    var peaking = false
    var scopes = true
    var displayAssist = false
    var micID: String? = nil
    var micMuted = false
    // Old snapshots could persist Off due to transient route discovery failures.
    // Only an explicit mute recorded by the new UI is trusted as intentional.
    var micMuteConfirmed: Bool? = nil

    var audioInputPreference: AudioInputPreference {
        AudioInputPreference(preferredUID: micID, muted: micMuted && micMuteConfirmed == true)
    }
    var destination = VideoSaveDestination.photos.rawValue
    var audioCodec = "aac"

    mutating func validate() {
        if !LogCurveType.uiCases.contains(where: { $0.rawValue == curve }) { curve = LogCurveType.sLog3Cine.rawValue }
        if RecordingFormat(rawValue: format) == nil { format = RecordingFormat.openGate.rawValue }
        if VideoCodecOption(rawValue: codec) == nil || RecordingFormat(rawValue: format)?.requiresHEVC == true { codec = VideoCodecOption.hevc.rawValue }
        if BitratePreset(rawValue: bitrate) == nil { bitrate = BitratePreset.mbps100.rawValue }
        if VideoSaveDestination(rawValue: destination) == nil { destination = VideoSaveDestination.photos.rawValue }
        if MeteringMode(rawValue: metering) == nil { metering = MeteringMode.matrix.rawValue }
        if !["aac", "pcm"].contains(audioCodec) { audioCodec = "aac" }
        zoom = zoom.isFinite ? min(2, max(1, zoom)) : 1
        iso = iso.isFinite ? min(100_000, max(1, iso)) : 100
        shutter = shutter.isFinite ? min(360, max(1, shutter)) : 180
        kelvin = kelvin.isFinite ? min(10_000, max(2000, kelvin)) : 5600
        tint = tint.isFinite ? min(50, max(-50, tint)) : 0
        denoise = denoise.isFinite ? min(1, max(0, denoise)) : 1
    }

    static func load(from defaults: UserDefaults = .standard) -> CameraConfiguration? {
        guard let data = defaults.data(forKey: storageKey), var config = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        config.validate()
        return config
    }
}
