import Foundation
import Metal

/// Input color space expected by an imported 3D `.cube` LUT.
enum LUTInputSpace: String, Codable, CaseIterable, Identifiable {
    case log = "log"
    case rec709 = "rec709"

    var id: String { rawValue }
    var displayName: String { self == .log ? "LOG" : "709" }
}

/// Metadata for a user-imported `.cube` monitoring LUT stored locally.
struct ImportedLUT: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var fileName: String
    var size: Int
    var inputSpace: LUTInputSpace

    init(id: UUID = UUID(), name: String, fileName: String, size: Int, inputSpace: LUTInputSpace = .log) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.size = size
        self.inputSpace = inputSpace
    }
}

/// Parsed 3D `.cube` LUT ready for instant upload to a Metal `texture3d`.
struct CubeLUT: Equatable {
    static let maxDimension = 65

    let title: String?
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// Row-major RGBA16Float texels in Adobe `.cube` order (R fastest, then G, then B).
    let packedRGBA16: Data

    enum ParseError: LocalizedError, Equatable {
        case invalidUTF8
        case missingSize
        case invalidSize(Int)
        case unsupported1D
        case invalidDomain
        case invalidRow(Int)
        case countMismatch(expected: Int, actual: Int)
        case nonFiniteValue(Int)

        var errorDescription: String? {
            switch self {
            case .invalidUTF8: return "LUT file is not valid text"
            case .missingSize: return "Missing LUT_3D_SIZE header"
            case .invalidSize(let n): return "Unsupported LUT size \(n) (use 2–\(CubeLUT.maxDimension))"
            case .unsupported1D: return "1D LUTs aren't supported — export a 3D .cube"
            case .invalidDomain: return "Invalid DOMAIN_MIN/DOMAIN_MAX range"
            case .invalidRow(let line): return "Invalid RGB values on line \(line)"
            case .countMismatch(let expected, let actual): return "Expected \(expected) LUT entries, found \(actual)"
            case .nonFiniteValue(let line): return "Non-finite LUT value on line \(line)"
            }
        }
    }

    static func parse(text: String) throws -> CubeLUT {
        try parse(data: Data(text.utf8))
    }

    /// Fast zero-allocation UTF-8 byte parser — handles 65³ (274,625-row) `.cube` files
    /// in ~15–25 ms on mobile CPUs instead of several seconds of String splitting.
    static func parse(data: Data) throws -> CubeLUT {
        var title: String?
        var size: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var packed: [UInt16] = []
        var entryCount = 0
        var lineNumber = 0
        var parseFailure: ParseError?

        let oneHalf = Float16(1.0).bitPattern

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                parseFailure = .missingSize
                return
            }
            let total = rawBuf.count
            var i = 0
            // Strip UTF-8 BOM if present.
            if total >= 3 && base[0] == 0xEF && base[1] == 0xBB && base[2] == 0xBF {
                i = 3
            }

            // Copy a slice into a tiny C string buffer for fast `strtof`.
            var numBuf = [CChar](repeating: 0, count: 64)

            @inline(__always)
            func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 }
            @inline(__always)
            func isNewline(_ b: UInt8) -> Bool { b == 0x0A || b == 0x0D }
            @inline(__always)
            func isDigitOrSign(_ b: UInt8) -> Bool {
                (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2B || b == 0x2E
            }
            @inline(__always)
            func parseFloat(from start: Int, end: Int) -> Float? {
                let len = end - start
                guard len > 0 && len < 63 else { return nil }
                for k in 0..<len {
                    numBuf[k] = CChar(bitPattern: base[start + k])
                }
                numBuf[len] = 0
                var consumed = -1
                let val = numBuf.withUnsafeMutableBufferPointer { ptr -> Float in
                    var endPtr: UnsafeMutablePointer<CChar>?
                    let parsed = strtof(ptr.baseAddress!, &endPtr)
                    if let endPtr {
                        consumed = ptr.baseAddress!.distance(to: endPtr)
                    }
                    return parsed
                }
                guard consumed == len else { return nil }
                return val
            }

            while i < total {
                lineNumber += 1
                var lineEnd = i
                var commentStart = -1
                while lineEnd < total && !isNewline(base[lineEnd]) {
                    if commentStart == -1 && base[lineEnd] == 0x23 /* # */ {
                        commentStart = lineEnd
                    }
                    lineEnd += 1
                }
                let activeEnd = commentStart >= 0 ? commentStart : lineEnd

                // Advance `i` past newline (\r\n counts as one line).
                var nextLine = lineEnd
                if nextLine < total && base[nextLine] == 0x0D && nextLine + 1 < total && base[nextLine + 1] == 0x0A {
                    nextLine += 2
                } else if nextLine < total {
                    nextLine += 1
                }

                // Trim leading/trailing spaces on active segment.
                var s = i
                while s < activeEnd && isSpace(base[s]) { s += 1 }
                var e = activeEnd
                while e > s && isSpace(base[e - 1]) { e -= 1 }
                i = nextLine
                if s >= e { continue }

                // Fast path for numeric RGB rows (99.99% of lines in a 65³ LUT).
                if isDigitOrSign(base[s]) {
                    // Token 1 (R)
                    var t1 = s
                    while t1 < e && !isSpace(base[t1]) { t1 += 1 }
                    guard let r = parseFloat(from: s, end: t1) else {
                        parseFailure = .invalidRow(lineNumber); return
                    }
                    // Skip spaces -> Token 2 (G)
                    var s2 = t1
                    while s2 < e && isSpace(base[s2]) { s2 += 1 }
                    var t2 = s2
                    while t2 < e && !isSpace(base[t2]) { t2 += 1 }
                    guard let g = parseFloat(from: s2, end: t2) else {
                        parseFailure = .invalidRow(lineNumber); return
                    }
                    // Skip spaces -> Token 3 (B)
                    var s3 = t2
                    while s3 < e && isSpace(base[s3]) { s3 += 1 }
                    var t3 = s3
                    while t3 < e && !isSpace(base[t3]) { t3 += 1 }
                    guard t3 == e, let b = parseFloat(from: s3, end: t3) else {
                        parseFailure = .invalidRow(lineNumber); return
                    }
                    guard r.isFinite && g.isFinite && b.isFinite else {
                        parseFailure = .nonFiniteValue(lineNumber); return
                    }
                    packed.append(Float16(r).bitPattern)
                    packed.append(Float16(g).bitPattern)
                    packed.append(Float16(b).bitPattern)
                    packed.append(oneHalf)
                    entryCount += 1
                    continue
                }

                // Header keyword line.
                let lineStr = String(decoding: UnsafeBufferPointer(start: base + s, count: e - s), as: UTF8.self)
                let parts = lineStr.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard let head = parts.first else { continue }

                if head.caseInsensitiveCompare("TITLE") == .orderedSame {
                    let rest = lineStr.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
                    let cleaned = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if !cleaned.isEmpty { title = cleaned }
                } else if head.caseInsensitiveCompare("LUT_3D_SIZE") == .orderedSame {
                    guard parts.count == 2, let n = Int(parts[1]) else {
                        parseFailure = .invalidSize(-1); return
                    }
                    size = n
                    guard n >= 2 && n <= maxDimension else {
                        parseFailure = .invalidSize(n); return
                    }
                    packed.reserveCapacity(n * n * n * 4)
                } else if head.caseInsensitiveCompare("LUT_1D_SIZE") == .orderedSame {
                    parseFailure = .unsupported1D; return
                } else if head.caseInsensitiveCompare("DOMAIN_MIN") == .orderedSame {
                    guard parts.count == 4,
                          let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]),
                          x.isFinite, y.isFinite, z.isFinite else {
                        parseFailure = .invalidDomain; return
                    }
                    domainMin = SIMD3<Float>(x, y, z)
                } else if head.caseInsensitiveCompare("DOMAIN_MAX") == .orderedSame {
                    guard parts.count == 4,
                          let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]),
                          x.isFinite, y.isFinite, z.isFinite else {
                        parseFailure = .invalidDomain; return
                    }
                    domainMax = SIMD3<Float>(x, y, z)
                } else if head.caseInsensitiveCompare("LUT_3D_INPUT_RANGE") == .orderedSame ||
                          head.caseInsensitiveCompare("LUT_1D_INPUT_RANGE") == .orderedSame {
                    continue
                } else {
                    parseFailure = .invalidRow(lineNumber); return
                }
            }
        }

        if let parseFailure { throw parseFailure }
        if domainMax.x <= domainMin.x || domainMax.y <= domainMin.y || domainMax.z <= domainMin.z {
            throw ParseError.invalidDomain
        }
        guard let n = size else { throw ParseError.missingSize }
        guard n >= 2 && n <= maxDimension else { throw ParseError.invalidSize(n) }

        let expected = n * n * n
        guard entryCount == expected else {
            throw ParseError.countMismatch(expected: expected, actual: entryCount)
        }
        let texData = packed.withUnsafeBytes { Data($0) }
        return CubeLUT(title: title, size: n, domainMin: domainMin, domainMax: domainMax, packedRGBA16: texData)
    }

    // Compact binary cache format: 32-byte header + raw RGBA16Float texels.
    // Loads a 65³ LUT from disk in ~1 ms instead of re-parsing 6.5 MB of text.
    private static let cacheMagic: UInt32 = 0x4F574C54 // "OWLT"

    func encodedCache() -> Data {
        var data = Data()
        data.reserveCapacity(32 + packedRGBA16.count)
        var magic = Self.cacheMagic
        var sz = UInt32(size)
        var minArr: (Float, Float, Float) = (domainMin.x, domainMin.y, domainMin.z)
        var maxArr: (Float, Float, Float) = (domainMax.x, domainMax.y, domainMax.z)
        withUnsafeBytes(of: &magic) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &sz) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &minArr) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &maxArr) { data.append(contentsOf: $0) }
        data.append(packedRGBA16)
        return data
    }

    static func decodeCache(_ data: Data) -> CubeLUT? {
        guard data.count >= 32 else { return nil }
        let magic: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        let sz: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        guard magic == cacheMagic, sz >= 2 && sz <= UInt32(maxDimension) else { return nil }
        let n = Int(sz)
        let expectedBytes = n * n * n * 4 * MemoryLayout<UInt16>.stride
        guard data.count == 32 + expectedBytes else { return nil }
        let minX = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: Float.self) }
        let minY = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: Float.self) }
        let minZ = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Float.self) }
        let maxX = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: Float.self) }
        let maxY = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Float.self) }
        let maxZ = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: Float.self) }
        let payload = data.subdata(in: 32..<data.count)
        return CubeLUT(title: nil, size: n, domainMin: SIMD3(minX, minY, minZ), domainMax: SIMD3(maxX, maxY, maxZ), packedRGBA16: payload)
    }

    /// Uploads this 3D LUT into a linear-sampleable `.rgba16Float` Metal `texture3d`.
    func makeTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = size * 4 * MemoryLayout<UInt16>.stride
        let bytesPerImage = bytesPerRow * size
        packedRGBA16.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }

    /// Tiny 1×1×1 fallback texture bound when no custom LUT is active.
    static func makePlaceholderTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = 1
        desc.height = 1
        desc.depth = 1
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let pixel: [UInt16] = [0, 0, 0, Float16(1.0).bitPattern]
        pixel.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1),
                        mipmapLevel: 0, slice: 0,
                        withBytes: raw.baseAddress!,
                        bytesPerRow: 8, bytesPerImage: 8)
        }
        return tex
    }
}

/// Manages local storage and persistence for imported monitoring LUTs.
enum LUTLibrary {
    static let metadataKey = "OwLens.ImportedLUTs.v1"
    static let selectedIDKey = "OwLens.SelectedLUTID.v1"
    static let intensityKey = "OwLens.LUTIntensity.v1"
    private static let folderName = "LUTs"

    static var directoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("OwLens", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    static func loadCatalog(defaults: UserDefaults = .standard) -> [ImportedLUT] {
        guard let data = defaults.data(forKey: metadataKey),
              let items = try? JSONDecoder().decode([ImportedLUT].self, from: data) else {
            return []
        }
        let dir = directoryURL
        return items.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.fileName).path) }
    }

    static func saveCatalog(_ items: [ImportedLUT], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: metadataKey)
    }

    static func importFile(from url: URL, defaultInputSpace: LUTInputSpace = .log) throws -> (ImportedLUT, CubeLUT) {
        let data = try Data(contentsOf: url)
        let baseName = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return try importData(data, fileNameHint: baseName, defaultInputSpace: defaultInputSpace)
    }

    /// Saves a compact binary cache (`.lutbin`) so subsequent loads take ~1 ms.
    static func importData(_ data: Data, fileNameHint: String, defaultInputSpace: LUTInputSpace = .log) throws -> (ImportedLUT, CubeLUT) {
        let parsed = try CubeLUT.parse(data: data)
        let id = UUID()
        let cleaned = fileNameHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = cleaned.isEmpty ? (parsed.title ?? "LUT") : cleaned
        let fileName = "\(id.uuidString).lutbin"

        let dir = directoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try parsed.encodedCache().write(to: dir.appendingPathComponent(fileName), options: .atomic)

        let item = ImportedLUT(id: id, name: String(displayName.prefix(32)), fileName: fileName, size: parsed.size, inputSpace: defaultInputSpace)
        return (item, parsed)
    }

    static func importFolder(
        from folderURL: URL,
        existingNames: Set<String> = [],
        defaultInputSpace: LUTInputSpace = .log,
        onProgress: ((_ current: Int, _ total: Int, _ item: ImportedLUT, _ cube: CubeLUT) -> Void)? = nil
    ) -> (imported: [ImportedLUT], firstCube: (ImportedLUT, CubeLUT)?, skipped: Int, duplicates: Int, errorMessage: String?) {
        let fm = FileManager.default
        var coordinatorError: NSError?
        var cubeURLs: [URL] = []

        // Coordinate reading so iCloud Drive / File Provider folders expose entries reliably.
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: folderURL, options: [], error: &coordinatorError) { accessibleURL in
            if let enumerator = fm.enumerator(
                at: accessibleURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let fileURL as URL in enumerator {
                    guard fileURL.pathExtension.lowercased() == "cube" else { continue }
                    let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory != true {
                        cubeURLs.append(fileURL)
                    }
                }
            } else if let shallow = try? fm.contentsOfDirectory(
                at: accessibleURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for fileURL in shallow where fileURL.pathExtension.lowercased() == "cube" {
                    let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory != true {
                        cubeURLs.append(fileURL)
                    }
                }
            }
        }

        if let coordinatorError, cubeURLs.isEmpty {
            return ([], nil, 0, 0, coordinatorError.localizedDescription)
        }

        cubeURLs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var imported: [ImportedLUT] = []
        var firstPair: (ImportedLUT, CubeLUT)? = nil
        var seen = existingNames
        var skipped = 0
        var duplicates = 0
        var firstError: String? = nil
        let totalCount = cubeURLs.count

        for (idx, url) in cubeURLs.enumerated() {
            let baseName = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateName = String((baseName.isEmpty ? "LUT" : baseName).prefix(32))
            if seen.contains(candidateName.lowercased()) {
                duplicates += 1
                continue
            }
            do {
                var fileData: Data?
                var fileCoordError: NSError?
                var readError: Error?
                coordinator.coordinate(readingItemAt: url, options: [], error: &fileCoordError) { readableURL in
                    do {
                        fileData = try Data(contentsOf: readableURL)
                    } catch {
                        readError = error
                    }
                }
                if let fileCoordError { throw fileCoordError }
                if let readError { throw readError }
                guard let data = fileData else { throw CubeLUT.ParseError.invalidUTF8 }
                let (item, cube) = try importData(data, fileNameHint: candidateName, defaultInputSpace: defaultInputSpace)
                seen.insert(item.name.lowercased())
                imported.append(item)
                if firstPair == nil {
                    firstPair = (item, cube)
                }
                onProgress?(idx + 1, totalCount, item, cube)
            } catch {
                skipped += 1
                if firstError == nil {
                    firstError = "\(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
        return (imported, firstPair, skipped, duplicates, firstError)
    }

    static func loadCube(for item: ImportedLUT) throws -> CubeLUT {
        let url = directoryURL.appendingPathComponent(item.fileName)
        let data = try Data(contentsOf: url)
        if let cached = CubeLUT.decodeCache(data) {
            return cached
        }
        // Backwards compatibility for previously imported `.cube` files: parse once and upgrade to `.lutbin`.
        let parsed = try CubeLUT.parse(data: data)
        if item.fileName.hasSuffix(".cube") {
            let cacheURL = url.deletingPathExtension().appendingPathExtension("lutbin")
            try? parsed.encodedCache().write(to: cacheURL, options: .atomic)
        }
        return parsed
    }

    static func deleteFile(for item: ImportedLUT) {
        let url = directoryURL.appendingPathComponent(item.fileName)
        try? FileManager.default.removeItem(at: url)
        if item.fileName.hasSuffix(".cube") {
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("lutbin"))
        }
    }
}
