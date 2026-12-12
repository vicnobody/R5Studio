import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ImportProgress: Sendable {
    public var totalFiles: Int
    public var processedFiles: Int
    public var importedCount: Int
    public var skippedCount: Int
    public var currentFileName: String
    public var estimatedRemainingSeconds: Double?

    public init(
        totalFiles: Int,
        processedFiles: Int,
        importedCount: Int,
        skippedCount: Int,
        currentFileName: String,
        estimatedRemainingSeconds: Double? = nil
    ) {
        self.totalFiles = totalFiles
        self.processedFiles = processedFiles
        self.importedCount = importedCount
        self.skippedCount = skippedCount
        self.currentFileName = currentFileName
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
    }
}

public enum DuplicateMatchKind: String, Sendable, Equatable {
    case none
    case exactMetadata
    case exifMetadata
    case thumbnailPerceptual
    case intraBatchDuplicate
}

public struct ImportCandidate: Identifiable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let fileName: String
    public let fileSize: UInt64
    public let metadata: PhotoImporter.ExtractedMetadata
    public let targetRelativeDir: String
    public let alreadyExists: Bool
    public let duplicateMatch: DuplicateMatchKind
    public let duplicateReason: String?
    public let thumbDHash: UInt64?
    public var isSelected: Bool

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        fileName: String,
        fileSize: UInt64,
        metadata: PhotoImporter.ExtractedMetadata,
        targetRelativeDir: String,
        alreadyExists: Bool,
        duplicateMatch: DuplicateMatchKind = .none,
        duplicateReason: String? = nil,
        thumbDHash: UInt64? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.fileSize = fileSize
        self.metadata = metadata
        self.targetRelativeDir = targetRelativeDir
        let resolvedExists = alreadyExists || duplicateMatch != .none
        self.alreadyExists = resolvedExists
        self.duplicateMatch = duplicateMatch != .none ? duplicateMatch : (alreadyExists ? .exactMetadata : .none)
        self.duplicateReason = duplicateReason
        self.thumbDHash = thumbDHash
        self.isSelected = !resolvedExists
    }
}

public enum ImportExtensionFilter: String, CaseIterable, Identifiable, Sendable {
    case cr3Only = "僅 .CR3 (預設)"
    case rawOnly = "所有 RAW"
    case allSupported = "全部支援格式"

    public var id: String { rawValue }

    public var extensions: Set<String> {
        switch self {
        case .cr3Only: return ["cr3"]
        case .rawOnly: return ["cr3", "cr2", "dng", "nef", "arw", "raf"]
        case .allSupported: return PhotoImporter.supportedExtensions
        }
    }
}

public enum PhotoImporter {
    public static let supportedExtensions: Set<String> = [
        "cr3", "cr2", "dng", "jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff"
    ]

    /// Maximum 64-bit dHash Hamming distance considered a perceptual duplicate (out of 64 bits).
    public static let maxDHashHammingDistance: Int = 6

    /// Detects mounted memory cards / volumes that contain a DCIM folder.
    public static func detectMountedCards() -> [URL] {
        let volumesURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: volumesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries.filter { volume in
            let dcim = volume.appendingPathComponent("DCIM", isDirectory: true)
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: dcim.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    public static func scanImageFiles(in directory: URL, allowedExtensions: Set<String>? = nil) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        let allowed = allowedExtensions ?? supportedExtensions
        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if allowed.contains(ext) {
                files.append(fileURL)
            }
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Scans a source directory concurrently using O(1) hash-map metadata indexing first
    /// and lazy embedded-thumbnail 64-bit perceptual dHash only on potential collision buckets.
    /// Never reads or hashes full RAW/image files.
    public static func scanImportCandidates(
        from sourceURL: URL,
        libraryRoot: URL,
        extensionFilter: ImportExtensionFilter,
        skipCatalogCheck: Bool = false
    ) -> [ImportCandidate] {
        scanImportCandidates(
            from: sourceURL,
            libraryRoot: libraryRoot,
            allowedExtensions: extensionFilter.extensions,
            skipCatalogCheck: skipCatalogCheck
        )
    }

    /// Scans a source directory concurrently using O(1) hash-map metadata indexing first
    /// and lazy embedded-thumbnail 64-bit perceptual dHash only on potential collision buckets.
    /// Never reads or hashes full RAW/image files.
    public static func scanImportCandidates(
        from sourceURL: URL,
        libraryRoot: URL,
        allowedExtensions: Set<String>? = nil,
        skipCatalogCheck: Bool = false
    ) -> [ImportCandidate] {
        let files = scanImageFiles(in: sourceURL, allowedExtensions: allowedExtensions)
        guard !files.isEmpty else { return [] }

        let libraryIndex: LibraryFingerprintIndex? = skipCatalogCheck ? nil : buildLibraryIndex(libraryRoot: libraryRoot)
        let workerCount = min(files.count, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let buckets = ConcurrentWorkerBuckets<ImportCandidate>(count: workerCount)

        DispatchQueue.concurrentPerform(iterations: workerCount) { workerIdx in
            let yearFormatter = makeFormatter("yyyy")
            let dayFormatter = makeFormatter("yyyy-MM-dd")
            let exifFormatter = makeFormatter("yyyy:MM:dd HH:mm:ss")

            var localResults: [ImportCandidate] = []
            localResults.reserveCapacity((files.count + workerCount - 1) / workerCount)

            var idx = workerIdx
            while idx < files.count {
                let fileURL = files[idx]
                let candidate = scanSingleCandidate(
                    fileURL: fileURL,
                    libraryRoot: libraryRoot,
                    libraryIndex: libraryIndex,
                    yearFormatter: yearFormatter,
                    dayFormatter: dayFormatter,
                    exifFormatter: exifFormatter
                )
                localResults.append(candidate)
                idx += workerCount
            }
            buckets.set(localResults, at: workerIdx)
        }

        var allCandidates: [ImportCandidate] = []
        allCandidates.reserveCapacity(files.count)
        for workerIdx in 0..<workerCount {
            allCandidates.append(contentsOf: buckets.get(at: workerIdx))
        }

        // O(N) hash-map intra-batch deduplication with lazy dHash on colliding buckets only,
        // keeping the largest file selected and marking smaller copies as duplicates.
        deduplicateIntraBatch(&allCandidates)

        return allCandidates.sorted {
            if $0.metadata.captureDate != $1.metadata.captureDate {
                return $0.metadata.captureDate < $1.metadata.captureDate
            }
            if $0.fileName != $1.fileName {
                return $0.fileName < $1.fileName
            }
            return $0.fileSize > $1.fileSize
        }
    }

    private struct PreparedImportItem: Sendable {
        let orderIndex: Int
        let candidate: ImportCandidate
        let resolvedDHash: UInt64?
        let finalDestURL: URL
        let finalRelPath: String
        let assetID: UUID
        let thumbURL: URL
        let needsFullMetadataExtraction: Bool
    }

    private struct ProcessedImportItem: Sendable {
        let orderIndex: Int
        let asset: PhotoAsset
        let fileSize: UInt64?
        let thumbDHash: UInt64?
        let fileName: String
    }

    public static func importCandidates(
        _ candidates: [ImportCandidate],
        into catalog: CatalogStore,
        skipExisting: Bool = true,
        autoApplyVicStyle: Bool = false,
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async throws -> [PhotoAsset] {
        var selected = candidates.filter { $0.isSelected }
        let totalFiles = selected.count
        guard totalFiles > 0 else {
            onProgress?(ImportProgress(
                totalFiles: 0,
                processedFiles: 0,
                importedCount: 0,
                skippedCount: 0,
                currentFileName: ""
            ))
            return []
        }

        if skipExisting && selected.count > 1 {
            // Ensure largest file wins even if caller bypassed scanImportCandidates deduplication.
            deduplicateIntraBatch(&selected)
        }

        let libraryRoot = catalog.libraryRoot
        var skipped = 0
        var inFlightIndex = InFlightBatchIndex()
        var reservedDestPaths: Set<String> = []
        var createdDirs: Set<String> = []
        var preparedItems: [PreparedImportItem] = []
        preparedItems.reserveCapacity(selected.count)

        // Phase 1: Deterministic up-front deduplication + destination path reservation
        // before launching parallel file copy / thumbnail / dHash workers.
        for candidate in selected {
            if skipExisting && candidate.alreadyExists {
                skipped += 1
                continue
            }

            var resolvedDHash = candidate.thumbDHash
            if skipExisting {
                let (matched, computedHash) = inFlightIndex.matches(candidate: candidate) {
                    if let existing = resolvedDHash {
                        return existing
                    }
                    let computed = computeThumbnailDHash(from: candidate.sourceURL)
                    resolvedDHash = computed
                    return computed
                }
                if let computedHash {
                    resolvedDHash = computedHash
                }
                if matched {
                    skipped += 1
                    continue
                }
            }

            let targetDir = libraryRoot.appendingPathComponent(candidate.targetRelativeDir, isDirectory: true)
            if createdDirs.insert(targetDir.path).inserted {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            }

            let candidateDestURL = targetDir.appendingPathComponent(candidate.fileName)
            let finalDestURL = uniqueDestinationURL(for: candidateDestURL, reservedPaths: &reservedDestPaths)
            let finalRelPath = "\(candidate.targetRelativeDir)/\(finalDestURL.lastPathComponent)"
            let assetID = UUID()
            let thumbURL = await catalog.thumbnailURL(for: assetID)

            // If this candidate came from the fast-path exactMetadata index (force re-imported with skipExisting=false)
            // or lacks dimensions, re-extract full EXIF metadata during the parallel copy phase.
            let needsFullMeta = candidate.metadata.width == 0 ||
                candidate.metadata.height == 0 ||
                (candidate.duplicateMatch == .exactMetadata && !candidate.metadata.hasExifCaptureDate)

            inFlightIndex.insert(candidate: candidate, dHash: resolvedDHash)
            preparedItems.append(PreparedImportItem(
                orderIndex: preparedItems.count,
                candidate: candidate,
                resolvedDHash: resolvedDHash,
                finalDestURL: finalDestURL,
                finalRelPath: finalRelPath,
                assetID: assetID,
                thumbURL: thumbURL,
                needsFullMetadataExtraction: needsFullMeta
            ))
        }

        onProgress?(ImportProgress(
            totalFiles: totalFiles,
            processedFiles: skipped,
            importedCount: 0,
            skippedCount: skipped,
            currentFileName: preparedItems.first?.candidate.fileName ?? ""
        ))

        guard !preparedItems.isEmpty else {
            onProgress?(ImportProgress(
                totalFiles: totalFiles,
                processedFiles: totalFiles,
                importedCount: 0,
                skippedCount: skipped,
                currentFileName: ""
            ))
            return []
        }

        // Phase 2: Bounded concurrent copy + EXIF + thumbnail + dHash pipeline
        let maxConcurrency = min(preparedItems.count, min(6, max(1, ProcessInfo.processInfo.activeProcessorCount)))
        var completedResults: [ProcessedImportItem] = []
        completedResults.reserveCapacity(preparedItems.count)
        let importStartTime = CFAbsoluteTimeGetCurrent()

        try await withThrowingTaskGroup(of: ProcessedImportItem.self) { group in
            var nextIndex = 0

            func enqueue(_ item: PreparedImportItem) {
                group.addTask {
                    try Task.checkCancellation()
                    if item.candidate.sourceURL.standardizedFileURL != item.finalDestURL.standardizedFileURL {
                        try FileManager.default.copyItem(at: item.candidate.sourceURL, to: item.finalDestURL)
                    }
                    try Task.checkCancellation()

                    let resolvedMetadata: ExtractedMetadata = item.needsFullMetadataExtraction
                        ? extractMetadata(from: item.finalDestURL)
                        : item.candidate.metadata

                    let initialEdits: EditParameters = autoApplyVicStyle
                        ? ImagePipeline.shared.computeVicAutoStyle(
                            from: item.finalDestURL,
                            metadata: resolvedMetadata,
                            baseEdits: EditParameters()
                        )
                        : EditParameters()

                    let generatedDHash = generateThumbnailAndDHash(
                        from: item.finalDestURL,
                        to: item.thumbURL,
                        maxPixelSize: 512
                    )
                    let finalDHash = item.resolvedDHash ?? generatedDHash
                    let finalFileSize = item.candidate.fileSize > 0
                        ? item.candidate.fileSize
                        : (fileSize(of: item.finalDestURL) ?? 0)

                    let asset = PhotoAsset(
                        id: item.assetID,
                        relativePath: item.finalRelPath,
                        fileName: item.finalDestURL.lastPathComponent,
                        captureDate: resolvedMetadata.captureDate,
                        importDate: Date(),
                        rating: 0,
                        cameraModel: resolvedMetadata.cameraModel,
                        lensModel: resolvedMetadata.lensModel,
                        iso: resolvedMetadata.iso,
                        shutterSpeed: resolvedMetadata.shutterSpeed,
                        aperture: resolvedMetadata.aperture,
                        focalLength: resolvedMetadata.focalLength,
                        width: resolvedMetadata.width,
                        height: resolvedMetadata.height,
                        edits: initialEdits
                    )

                    return ProcessedImportItem(
                        orderIndex: item.orderIndex,
                        asset: asset,
                        fileSize: finalFileSize > 0 ? finalFileSize : nil,
                        thumbDHash: finalDHash,
                        fileName: item.candidate.fileName
                    )
                }
            }

            while nextIndex < maxConcurrency {
                enqueue(preparedItems[nextIndex])
                nextIndex += 1
            }

            for try await result in group {
                try Task.checkCancellation()
                try await catalog.upsertPhoto(
                    result.asset,
                    fileSize: result.fileSize,
                    thumbDHash: result.thumbDHash
                )
                completedResults.append(result)

                let doneCount = completedResults.count
                let remainingCount = preparedItems.count - doneCount
                let etaSeconds: Double?
                if doneCount > 0 && remainingCount > 0 {
                    let elapsed = CFAbsoluteTimeGetCurrent() - importStartTime
                    etaSeconds = (elapsed / Double(doneCount)) * Double(remainingCount)
                } else {
                    etaSeconds = nil
                }

                onProgress?(ImportProgress(
                    totalFiles: totalFiles,
                    processedFiles: skipped + doneCount,
                    importedCount: doneCount,
                    skippedCount: skipped,
                    currentFileName: result.fileName,
                    estimatedRemainingSeconds: etaSeconds
                ))

                if nextIndex < preparedItems.count && !Task.isCancelled {
                    enqueue(preparedItems[nextIndex])
                    nextIndex += 1
                }
            }
        }

        let importedAssets = completedResults
            .sorted { $0.orderIndex < $1.orderIndex }
            .map(\.asset)

        onProgress?(ImportProgress(
            totalFiles: totalFiles,
            processedFiles: totalFiles,
            importedCount: importedAssets.count,
            skippedCount: skipped,
            currentFileName: ""
        ))

        return importedAssets
    }

    public static func loadFastPreviewThumbnail(from url: URL, maxPixelSize: Int = 280) -> NSImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - Fast Perceptual Thumbnail dHash (64-bit, 9x8 Grayscale)

    /// Computes a fast 64-bit perceptual difference hash (dHash) from a file's embedded EXIF thumbnail
    /// (falling back to a tiny 64px decode only when no embedded thumbnail exists).
    /// Returns `nil` for unreadable files or completely flat single-color images.
    public static func computeThumbnailDHash(from url: URL) -> UInt64? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return computeThumbnailDHash(from: source)
    }

    private static func computeThumbnailDHash(from source: CGImageSource) -> UInt64? {
        // Fast path: extract embedded EXIF thumbnail without decoding full 45MP RAW sensor data.
        let embeddedOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        if let embedded = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOptions as CFDictionary) {
            return computeDHash(from: embedded)
        }

        // Fallback for formats without embedded EXIF thumbnails (e.g. PNG, stripped JPEG): tiny 64px decode.
        let fallbackOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, fallbackOptions as CFDictionary) else {
            return nil
        }
        return computeDHash(from: small)
    }

    /// Computes a 64-bit horizontal difference hash (9x8 grayscale) from a CGImage.
    public static func computeDHash(from cgImage: CGImage) -> UInt64? {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)

        let colorSpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        let ok: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }

        // Guard against flat single-color images whose all-zero gradient would collide across colors.
        var minLuma: UInt8 = 255
        var maxLuma: UInt8 = 0
        for p in pixels {
            if p < minLuma { minLuma = p }
            if p > maxLuma { maxLuma = p }
        }
        guard Int(maxLuma) - Int(minLuma) >= 4 else { return nil }

        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<(width - 1) {
                if pixels[rowStart + x] > pixels[rowStart + x + 1] {
                    hash |= bit
                }
                bit &<<= 1
            }
        }
        return hash
    }

    @inline(__always)
    public static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    // MARK: - Metadata & Thumbnail

    public struct ExtractedMetadata: Sendable {
        public var captureDate: Date
        public var cameraModel: String?
        public var lensModel: String?
        public var iso: Int?
        public var shutterSpeed: String?
        public var aperture: Double?
        public var focalLength: Double?
        public var width: Int
        public var height: Int
        public var hasExifCaptureDate: Bool

        public init(
            captureDate: Date,
            cameraModel: String?,
            lensModel: String?,
            iso: Int?,
            shutterSpeed: String?,
            aperture: Double?,
            focalLength: Double?,
            width: Int,
            height: Int,
            hasExifCaptureDate: Bool = false
        ) {
            self.captureDate = captureDate
            self.cameraModel = cameraModel
            self.lensModel = lensModel
            self.iso = iso
            self.shutterSpeed = shutterSpeed
            self.aperture = aperture
            self.focalLength = focalLength
            self.width = width
            self.height = height
            self.hasExifCaptureDate = hasExifCaptureDate
        }
    }

    public static func extractMetadata(from url: URL) -> ExtractedMetadata {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)
        let exifFormatter = makeFormatter("yyyy:MM:dd HH:mm:ss")
        return extractMetadata(from: url, source: source, exifFormatter: exifFormatter)
    }

    private static func extractMetadata(
        from url: URL,
        source: CGImageSource?,
        exifFormatter: DateFormatter
    ) -> ExtractedMetadata {
        let fallbackDate = (try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]))
            .flatMap { $0.creationDate ?? $0.contentModificationDate } ?? Date()

        guard let source,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return ExtractedMetadata(
                captureDate: fallbackDate,
                cameraModel: nil, lensModel: nil, iso: nil,
                shutterSpeed: nil, aperture: nil, focalLength: nil,
                width: 0, height: 0
            )
        }

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]

        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0

        let cameraModel = tiff?[kCGImagePropertyTIFFModel] as? String
        let lensModel = exif?[kCGImagePropertyExifLensModel] as? String
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        let aperture = exif?[kCGImagePropertyExifFNumber] as? Double
        let focalLength = exif?[kCGImagePropertyExifFocalLength] as? Double

        var shutterString: String?
        if let exposureTime = exif?[kCGImagePropertyExifExposureTime] as? Double, exposureTime > 0 {
            if exposureTime >= 1.0 {
                shutterString = String(format: "%.1fs", exposureTime)
            } else {
                let denom = Int(round(1.0 / exposureTime))
                shutterString = "1/\(denom)s"
            }
        }

        var captureDate = fallbackDate
        var hasExifCaptureDate = false
        if let dateStr = exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
           let parsed = exifFormatter.date(from: dateStr) {
            captureDate = parsed
            hasExifCaptureDate = true
        }

        return ExtractedMetadata(
            captureDate: captureDate,
            cameraModel: cameraModel,
            lensModel: lensModel,
            iso: iso,
            shutterSpeed: shutterString,
            aperture: aperture,
            focalLength: focalLength,
            width: width,
            height: height,
            hasExifCaptureDate: hasExifCaptureDate
        )
    }

    public static func generateThumbnail(from sourceURL: URL, to destURL: URL, maxPixelSize: Int) {
        _ = generateThumbnailAndDHash(from: sourceURL, to: destURL, maxPixelSize: maxPixelSize)
    }

    private static func generateThumbnailAndDHash(from sourceURL: URL, to destURL: URL, maxPixelSize: Int) -> UInt64? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let dhash = computeDHash(from: cgImage)
        if let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        return dhash
    }

    // MARK: - O(1) Hash-Map Metadata Index & Lazy Thumbnail dHash Scanner

    private struct NameSizeKey: Hashable, Sendable {
        let lowercasedName: String
        let fileSize: UInt64
    }

    private struct DimKey: Hashable, Sendable {
        let width: Int
        let height: Int
    }

    private struct IndexedFingerprint: Sendable {
        let id: UUID
        let lowercasedName: String
        let captureDate: Date
        let captureSecond: Int64
        let width: Int
        let height: Int
        let cameraModel: String?
        let fileSize: UInt64
        let persistedDHash: UInt64?
    }

    private struct LibraryFingerprintIndex: Sendable {
        let byNameAndSize: [NameSizeKey: IndexedFingerprint]
        let byDateSecond: [Int64: [IndexedFingerprint]]
        let byLowerName: [String: [IndexedFingerprint]]
        let byDimensions: [DimKey: [IndexedFingerprint]]
        let thumbsDir: URL

        var isEmpty: Bool {
            byNameAndSize.isEmpty && byDateSecond.isEmpty && byLowerName.isEmpty && byDimensions.isEmpty
        }

        /// O(1) exact match using only filename + fileSize (checked BEFORE opening ImageIO).
        func matchByNameAndSize(fileName: String, fileSize: UInt64) -> IndexedFingerprint? {
            guard fileSize > 0 else { return nil }
            return byNameAndSize[NameSizeKey(lowercasedName: fileName.lowercased(), fileSize: fileSize)]
        }

        /// O(1) EXIF metadata match via `byDateSecond[sec - 1 ... sec + 1]` for renamed exact-size copies.
        func matchesTier1Exif(captureDate: Date, fileSize: UInt64, width: Int, height: Int) -> Bool {
            guard fileSize > 0, width > 0, height > 0 else { return false }
            let sec = Int64(captureDate.timeIntervalSince1970.rounded())
            for delta: Int64 in -1...1 {
                guard let bucket = byDateSecond[sec + delta] else { continue }
                for fp in bucket {
                    if fp.fileSize == fileSize &&
                        fp.width == width &&
                        fp.height == height &&
                        abs(captureDate.timeIntervalSince(fp.captureDate)) <= 1.0 {
                        return true
                    }
                }
            }
            return false
        }

        /// Lazily resolves a library entry's dHash (persisted value first, legacy `.r5studio/thumbnails/*.jpg`
        /// only when this bucket is actually queried).
        private func resolveDHash(for entry: IndexedFingerprint) -> UInt64? {
            if let persisted = entry.persistedDHash {
                return persisted
            }
            let thumbURL = thumbsDir.appendingPathComponent("\(entry.id.uuidString).jpg")
            guard FileManager.default.fileExists(atPath: thumbURL.path) else {
                return nil
            }
            return LegacyThumbnailDHashCache.shared.dHash(for: thumbURL)
        }

        /// Lazy Tier 2 perceptual dHash check: ONLY computes `computeCandidateDHash()` when the candidate's
        /// metadata hits a potential collision bucket (`byLowerName`, `byDateSecond ±1s`, or `byDimensions`
        /// when EXIF capture date is absent).
        func matchesTier2LazyDHash(
            fileName: String,
            captureDate: Date,
            hasExifCaptureDate: Bool,
            width: Int,
            height: Int,
            computeCandidateDHash: () -> UInt64?
        ) -> (matched: Bool, candidateDHash: UInt64?) {
            guard !isEmpty else { return (false, nil) }

            let lowerName = fileName.lowercased()
            let sec = Int64(captureDate.timeIntervalSince1970.rounded())

            let nameBucket = byLowerName[lowerName]
            let datePrev = byDateSecond[sec - 1]
            let dateSame = byDateSecond[sec]
            let dateNext = byDateSecond[sec + 1]
            let dimBucket: [IndexedFingerprint]? = (!hasExifCaptureDate && width > 0 && height > 0)
                ? byDimensions[DimKey(width: width, height: height)]
                : nil

            // Fast exit: no metadata collision bucket hit -> skip thumbnail decode & dHash completely!
            if nameBucket == nil && datePrev == nil && dateSame == nil && dateNext == nil && dimBucket == nil {
                return (false, nil)
            }

            guard let candidateHash = computeCandidateDHash() else {
                return (false, nil)
            }

            let threshold = PhotoImporter.maxDHashHammingDistance
            var seenIDs: Set<UUID> = []

            func checkBucket(_ bucket: [IndexedFingerprint]?) -> Bool {
                guard let bucket else { return false }
                for entry in bucket {
                    guard seenIDs.insert(entry.id).inserted else { continue }
                    if let existingHash = resolveDHash(for: entry),
                       PhotoImporter.hammingDistance(candidateHash, existingHash) <= threshold {
                        return true
                    }
                }
                return false
            }

            if checkBucket(nameBucket) ||
                checkBucket(dateSame) ||
                checkBucket(datePrev) ||
                checkBucket(dateNext) ||
                checkBucket(dimBucket) {
                return (true, candidateHash)
            }

            return (false, candidateHash)
        }
    }

    /// Thread-safe in-memory cache for dHashes derived from legacy `.r5studio/thumbnails/*.jpg` files.
    private final class LegacyThumbnailDHashCache: @unchecked Sendable {
        static let shared = LegacyThumbnailDHashCache()
        private let lock = NSLock()
        private var cache: [String: (mtime: TimeInterval, hash: UInt64)] = [:]

        func dHash(for thumbnailURL: URL) -> UInt64? {
            guard let values = try? thumbnailURL.resourceValues(forKeys: [.contentModificationDateKey]),
                  let mtime = values.contentModificationDate?.timeIntervalSince1970 else {
                return nil
            }
            let key = thumbnailURL.path

            lock.lock()
            if let entry = cache[key], entry.mtime == mtime {
                lock.unlock()
                return entry.hash
            }
            lock.unlock()

            guard let computed = PhotoImporter.computeThumbnailDHash(from: thumbnailURL) else {
                return nil
            }

            lock.lock()
            cache[key] = (mtime, computed)
            lock.unlock()
            return computed
        }
    }

    private final class ConcurrentWorkerBuckets<Element>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [[Element]]

        init(count: Int) {
            self.storage = Array(repeating: [], count: count)
        }

        func set(_ items: [Element], at index: Int) {
            lock.lock()
            storage[index] = items
            lock.unlock()
        }

        func get(at index: Int) -> [Element] {
            lock.lock()
            let items = storage[index]
            lock.unlock()
            return items
        }
    }

    private static func buildLibraryIndex(libraryRoot: URL) -> LibraryFingerprintIndex {
        let thumbsDir = libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("thumbnails", isDirectory: true)

        let fingerprints = CatalogStore.loadFingerprintsReadOnly(libraryRoot: libraryRoot)
        guard !fingerprints.isEmpty else {
            return LibraryFingerprintIndex(
                byNameAndSize: [:],
                byDateSecond: [:],
                byLowerName: [:],
                byDimensions: [:],
                thumbsDir: thumbsDir
            )
        }

        var byNameAndSize: [NameSizeKey: IndexedFingerprint] = [:]
        byNameAndSize.reserveCapacity(fingerprints.count)
        var byDateSecond: [Int64: [IndexedFingerprint]] = [:]
        byDateSecond.reserveCapacity(fingerprints.count)
        var byLowerName: [String: [IndexedFingerprint]] = [:]
        byLowerName.reserveCapacity(fingerprints.count)
        var byDimensions: [DimKey: [IndexedFingerprint]] = [:]

        // Build O(1) hash maps without eagerly decoding legacy thumbnails.
        for fp in fingerprints {
            let resolvedSize: UInt64
            if let persistedSize = fp.fileSize, persistedSize > 0 {
                resolvedSize = persistedSize
            } else {
                let fileURL = libraryRoot.appendingPathComponent(fp.relativePath)
                resolvedSize = fileSize(of: fileURL) ?? 0
            }

            let lowerName = fp.fileName.lowercased()
            let sec = Int64(fp.captureDate.timeIntervalSince1970.rounded())
            let entry = IndexedFingerprint(
                id: fp.id,
                lowercasedName: lowerName,
                captureDate: fp.captureDate,
                captureSecond: sec,
                width: fp.width,
                height: fp.height,
                cameraModel: fp.cameraModel,
                fileSize: resolvedSize,
                persistedDHash: fp.thumbDHash
            )

            if resolvedSize > 0 {
                byNameAndSize[NameSizeKey(lowercasedName: lowerName, fileSize: resolvedSize)] = entry
            }
            byDateSecond[sec, default: []].append(entry)
            byLowerName[lowerName, default: []].append(entry)
            if fp.width > 0 && fp.height > 0 {
                byDimensions[DimKey(width: fp.width, height: fp.height), default: []].append(entry)
            }
        }

        return LibraryFingerprintIndex(
            byNameAndSize: byNameAndSize,
            byDateSecond: byDateSecond,
            byLowerName: byLowerName,
            byDimensions: byDimensions,
            thumbsDir: thumbsDir
        )
    }

    private static func scanSingleCandidate(
        fileURL: URL,
        libraryRoot: URL,
        libraryIndex: LibraryFingerprintIndex?,
        yearFormatter: DateFormatter,
        dayFormatter: DateFormatter,
        exifFormatter: DateFormatter
    ) -> ImportCandidate {
        let fileName = fileURL.lastPathComponent
        let srcSize = fileSize(of: fileURL) ?? 0

        // Tier 1a (Fast Path): O(1) hash-map lookup on (lowercasedFileName, fileSize)
        // BEFORE calling CGImageSourceCreateWithURL! Skips ImageIO completely on re-scans.
        if let libraryIndex,
           let matchedFP = libraryIndex.matchByNameAndSize(fileName: fileName, fileSize: srcSize) {
            let yearFolder = yearFormatter.string(from: matchedFP.captureDate)
            let dayFolder = dayFormatter.string(from: matchedFP.captureDate)
            let relativeDir = "\(yearFolder)/\(dayFolder)"
            let metadata = ExtractedMetadata(
                captureDate: matchedFP.captureDate,
                cameraModel: matchedFP.cameraModel,
                lensModel: nil,
                iso: nil,
                shutterSpeed: nil,
                aperture: nil,
                focalLength: nil,
                width: matchedFP.width,
                height: matchedFP.height,
                hasExifCaptureDate: false
            )
            return ImportCandidate(
                sourceURL: fileURL,
                fileName: fileName,
                fileSize: srcSize,
                metadata: metadata,
                targetRelativeDir: relativeDir,
                alreadyExists: true,
                duplicateMatch: .exactMetadata,
                thumbDHash: matchedFP.persistedDHash
            )
        }

        // Fast stat-only path when skipCatalogCheck == true (libraryIndex == nil):
        // Reads only filesystem metadata (no 45MB CGImageSource open) so 1,000+ CR3 files scan in <50ms.
        if libraryIndex == nil {
            let values = try? fileURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let fileDate = values?.creationDate ?? values?.contentModificationDate ?? Date()
            let yearFolder = yearFormatter.string(from: fileDate)
            let dayFolder = dayFormatter.string(from: fileDate)
            let relativeDir = "\(yearFolder)/\(dayFolder)"
            let metadata = ExtractedMetadata(
                captureDate: fileDate,
                cameraModel: nil,
                lensModel: nil,
                iso: nil,
                shutterSpeed: nil,
                aperture: nil,
                focalLength: nil,
                width: 0,
                height: 0,
                hasExifCaptureDate: false
            )
            return ImportCandidate(
                sourceURL: fileURL,
                fileName: fileName,
                fileSize: srcSize,
                metadata: metadata,
                targetRelativeDir: relativeDir,
                alreadyExists: false,
                duplicateMatch: .none,
                thumbDHash: nil
            )
        }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let imageSource = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary)
        let metadata = extractMetadata(from: fileURL, source: imageSource, exifFormatter: exifFormatter)

        let yearFolder = yearFormatter.string(from: metadata.captureDate)
        let dayFolder = dayFormatter.string(from: metadata.captureDate)
        let relativeDir = "\(yearFolder)/\(dayFolder)"

        // Tier 1a (Disk fallback): existing date-folder file with same filename & size
        var matchKind: DuplicateMatchKind = .none
        var candidateDHash: UInt64?

        if let libraryIndex {
            let candidateDestURL = libraryRoot
                .appendingPathComponent(relativeDir, isDirectory: true)
                .appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidateDestURL.path),
               let dstSize = fileSize(of: candidateDestURL),
               dstSize == srcSize {
                matchKind = .exactMetadata
            }

            // Tier 1b: O(1) EXIF metadata match via byDateSecond (±1s) for renamed exact-size copies
            if matchKind == .none,
               libraryIndex.matchesTier1Exif(
                   captureDate: metadata.captureDate,
                   fileSize: srcSize,
                   width: metadata.width,
                   height: metadata.height
               ) {
                matchKind = .exifMetadata
            }

            // Tier 2: Lazy embedded-thumbnail 64-bit perceptual dHash — ONLY computed if metadata
            // hits a potential collision bucket (byLowerName, byDateSecond ±1s, or byDimensions without EXIF).
            if matchKind == .none, let imageSource {
                let (matched, computedHash) = libraryIndex.matchesTier2LazyDHash(
                    fileName: fileName,
                    captureDate: metadata.captureDate,
                    hasExifCaptureDate: metadata.hasExifCaptureDate,
                    width: metadata.width,
                    height: metadata.height
                ) {
                    computeThumbnailDHash(from: imageSource)
                }
                candidateDHash = computedHash
                if matched {
                    matchKind = .thumbnailPerceptual
                }
            }
        }

        return ImportCandidate(
            sourceURL: fileURL,
            fileName: fileName,
            fileSize: srcSize,
            metadata: metadata,
            targetRelativeDir: relativeDir,
            alreadyExists: matchKind != .none,
            duplicateMatch: matchKind,
            thumbDHash: candidateDHash
        )
    }

    // MARK: - O(N) Hash-Map Intra-Batch Deduplication & In-Flight Index

    private struct InFlightBatchIndex {
        private struct Entry {
            let sourceURL: URL
            let captureDate: Date
            let hasExifDate: Bool
            let width: Int
            let height: Int
            let fileSize: UInt64
            var dHash: UInt64?
            var dHashResolved: Bool
        }

        private var entries: [Entry] = []
        private var byLowerName: [String: [Int]] = [:]
        private var byDateSecond: [Int64: [Int]] = [:]
        private var byDimensions: [DimKey: [Int]] = [:]

        var isEmpty: Bool {
            entries.isEmpty
        }

        mutating func insert(candidate: ImportCandidate, dHash: UInt64?) {
            let idx = entries.count
            entries.append(Entry(
                sourceURL: candidate.sourceURL,
                captureDate: candidate.metadata.captureDate,
                hasExifDate: candidate.metadata.hasExifCaptureDate,
                width: candidate.metadata.width,
                height: candidate.metadata.height,
                fileSize: candidate.fileSize,
                dHash: dHash,
                dHashResolved: dHash != nil
            ))

            let lower = candidate.fileName.lowercased()
            byLowerName[lower, default: []].append(idx)

            let sec = Int64(candidate.metadata.captureDate.timeIntervalSince1970.rounded())
            byDateSecond[sec, default: []].append(idx)

            if !candidate.metadata.hasExifCaptureDate &&
                candidate.metadata.width > 0 &&
                candidate.metadata.height > 0 {
                let dimKey = DimKey(width: candidate.metadata.width, height: candidate.metadata.height)
                byDimensions[dimKey, default: []].append(idx)
            }
        }

        private mutating func resolveEntryDHash(at idx: Int) -> UInt64? {
            if !entries[idx].dHashResolved {
                entries[idx].dHashResolved = true
                entries[idx].dHash = PhotoImporter.computeThumbnailDHash(from: entries[idx].sourceURL)
            }
            return entries[idx].dHash
        }

        mutating func matches(
            candidate: ImportCandidate,
            computeCandidateDHash: () -> UInt64?
        ) -> (matched: Bool, candidateDHash: UInt64?) {
            guard !entries.isEmpty else { return (false, nil) }

            // (a) Same normalized fileName + captureDate within ±1s (or EXIF date missing)
            let lower = candidate.fileName.lowercased()
            if let existingIndices = byLowerName[lower] {
                for idx in existingIndices {
                    let existing = entries[idx]
                    let closeInTime = abs(candidate.metadata.captureDate.timeIntervalSince(existing.captureDate)) <= 1.0
                    if closeInTime || !candidate.metadata.hasExifCaptureDate || !existing.hasExifDate {
                        return (true, nil)
                    }
                }
            }

            let threshold = PhotoImporter.maxDHashHammingDistance
            var cachedCandidateHash: UInt64?
            var candidateHashComputed = false

            func getCandidateHash() -> UInt64? {
                if !candidateHashComputed {
                    candidateHashComputed = true
                    cachedCandidateHash = computeCandidateDHash()
                }
                return cachedCandidateHash
            }

            // (b) Same captureDate (±1s) bucket -> burst-safe lazy dHash (or exact size+dims fallback)
            let sec = Int64(candidate.metadata.captureDate.timeIntervalSince1970.rounded())
            for delta: Int64 in -1...1 {
                guard let existingIndices = byDateSecond[sec + delta] else { continue }
                for idx in existingIndices {
                    let existing = entries[idx]
                    guard abs(candidate.metadata.captureDate.timeIntervalSince(existing.captureDate)) <= 1.0 else {
                        continue
                    }
                    if let ha = getCandidateHash(), let hb = resolveEntryDHash(at: idx) {
                        if PhotoImporter.hammingDistance(ha, hb) <= threshold {
                            return (true, cachedCandidateHash)
                        }
                    } else if candidate.fileSize > 0 &&
                                candidate.fileSize == existing.fileSize &&
                                candidate.metadata.width > 0 &&
                                candidate.metadata.width == existing.width &&
                                candidate.metadata.height == existing.height {
                        return (true, cachedCandidateHash)
                    }
                }
            }

            // (c) Fallback when EXIF date is absent: same (width, height) bucket -> lazy dHash
            if !candidate.metadata.hasExifCaptureDate &&
                candidate.metadata.width > 0 &&
                candidate.metadata.height > 0 {
                let dimKey = DimKey(width: candidate.metadata.width, height: candidate.metadata.height)
                if let existingIndices = byDimensions[dimKey] {
                    for idx in existingIndices {
                        if let ha = getCandidateHash(), let hb = resolveEntryDHash(at: idx),
                           PhotoImporter.hammingDistance(ha, hb) <= threshold {
                            return (true, cachedCandidateHash)
                        }
                    }
                }
            }

            return (false, cachedCandidateHash)
        }
    }

    private static func deduplicateIntraBatch(_ candidates: inout [ImportCandidate]) {
        let count = candidates.count
        guard count > 1 else { return }

        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var cur = x
            while parent[cur] != cur {
                parent[cur] = parent[parent[cur]]
                cur = parent[cur]
            }
            return cur
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb {
                parent[rb] = ra
            }
        }

        // (a) O(N) hash-map bucket: same normalized fileName + captureDate within ±1s (or EXIF date missing)
        var byLowerName: [String: [Int]] = [:]
        byLowerName.reserveCapacity(count)
        for idx in 0..<count {
            byLowerName[candidates[idx].fileName.lowercased(), default: []].append(idx)
        }
        for indices in byLowerName.values where indices.count >= 2 {
            for iPos in 0..<indices.count {
                let i = indices[iPos]
                for jPos in (iPos + 1)..<indices.count {
                    let j = indices[jPos]
                    if find(i) == find(j) { continue }
                    let a = candidates[i].metadata
                    let b = candidates[j].metadata
                    let closeInTime = abs(a.captureDate.timeIntervalSince(b.captureDate)) <= 2.0
                    if closeInTime {
                        union(i, j)
                    }
                }
            }
        }

        // Build O(N) hash-map buckets for dateSecond (±1s) and dimensions (when EXIF date is absent)
        var byDateSecond: [Int64: [Int]] = [:]
        byDateSecond.reserveCapacity(count)
        var byDimensionsNoExif: [DimKey: [Int]] = [:]

        for idx in 0..<count {
            let m = candidates[idx].metadata
            let sec = Int64(m.captureDate.timeIntervalSince1970.rounded())
            byDateSecond[sec, default: []].append(idx)

            if !m.hasExifCaptureDate && m.width > 0 && m.height > 0 {
                byDimensionsNoExif[DimKey(width: m.width, height: m.height), default: []].append(idx)
            }
        }

        // Collect ONLY candidate indices that actually sit in a colliding bucket of size >= 2
        // so we can compute their dHashes lazily (and concurrently if many).
        var resolvedDHash = candidates.map(\.thumbDHash)
        var dHashAttempted = candidates.map { $0.thumbDHash != nil }

        var collisionPairs: [(Int, Int)] = []
        var indicesNeedingDHash: Set<Int> = []

        // (b) Date-second ±1s collision buckets (only when EXIF capture dates exist)
        for idx in 0..<count {
            let m = candidates[idx].metadata
            guard m.hasExifCaptureDate else { continue }
            let sec = Int64(m.captureDate.timeIntervalSince1970.rounded())
            for delta: Int64 in -1...1 {
                guard let bucket = byDateSecond[sec + delta] else { continue }
                for other in bucket where other > idx {
                    if find(idx) == find(other) { continue }
                    guard candidates[other].metadata.hasExifCaptureDate else { continue }
                    guard abs(m.captureDate.timeIntervalSince(candidates[other].metadata.captureDate)) <= 1.0 else {
                        continue
                    }
                    collisionPairs.append((idx, other))
                    if !dHashAttempted[idx] { indicesNeedingDHash.insert(idx) }
                    if !dHashAttempted[other] { indicesNeedingDHash.insert(other) }
                }
            }
        }

        // (c) Dimensions collision buckets (fallback ONLY when EXIF capture date is absent)
        for indices in byDimensionsNoExif.values where indices.count >= 2 {
            for iPos in 0..<indices.count {
                let i = indices[iPos]
                for jPos in (iPos + 1)..<indices.count {
                    let j = indices[jPos]
                    if find(i) == find(j) { continue }
                    collisionPairs.append((i, j))
                    if !dHashAttempted[i] { indicesNeedingDHash.insert(i) }
                    if !dHashAttempted[j] { indicesNeedingDHash.insert(j) }
                }
            }
        }

        // Lazily compute dHashes ONLY for candidates inside colliding buckets
        if !indicesNeedingDHash.isEmpty {
            let targets = Array(indicesNeedingDHash)
            if targets.count >= 4 {
                let targetURLs = targets.map { candidates[$0].sourceURL }
                let workerCount = min(targets.count, max(1, ProcessInfo.processInfo.activeProcessorCount))
                let buckets = ConcurrentWorkerBuckets<(Int, UInt64?)>(count: workerCount)
                DispatchQueue.concurrentPerform(iterations: workerCount) { workerIdx in
                    var local: [(Int, UInt64?)] = []
                    var pos = workerIdx
                    while pos < targets.count {
                        let hash = computeThumbnailDHash(from: targetURLs[pos])
                        local.append((targets[pos], hash))
                        pos += workerCount
                    }
                    buckets.set(local, at: workerIdx)
                }
                for workerIdx in 0..<workerCount {
                    for (idx, hash) in buckets.get(at: workerIdx) {
                        resolvedDHash[idx] = hash
                        dHashAttempted[idx] = true
                    }
                }
            } else {
                for idx in targets {
                    resolvedDHash[idx] = computeThumbnailDHash(from: candidates[idx].sourceURL)
                    dHashAttempted[idx] = true
                }
            }
        }

        // Verify colliding pairs with burst-safe perceptual dHash (or exact size+dims fallback)
        let threshold = maxDHashHammingDistance
        for (i, j) in collisionPairs {
            if find(i) == find(j) { continue }
            if let ha = resolvedDHash[i], let hb = resolvedDHash[j] {
                if hammingDistance(ha, hb) <= threshold {
                    union(i, j)
                }
            } else if candidates[i].fileSize > 0 &&
                        candidates[i].fileSize == candidates[j].fileSize &&
                        candidates[i].metadata.width > 0 &&
                        candidates[i].metadata.width == candidates[j].metadata.width &&
                        candidates[i].metadata.height == candidates[j].metadata.height &&
                        abs(candidates[i].metadata.captureDate.timeIntervalSince(candidates[j].metadata.captureDate)) <= 1.0 {
                union(i, j)
            }
        }

        // Group indices by union-find root
        var groups: [Int: [Int]] = [:]
        for idx in 0..<count {
            groups[find(idx), default: []].append(idx)
        }

        for group in groups.values where group.count > 1 {
            // Pick the largest fileSize as the keeper; tie-break by:
            // 1) alreadyExists in catalog (avoids re-importing an equal-size copy already in library)
            // 2) shallower folder depth (parent folder preferred over subfolder)
            // 3) lexicographical path
            let bestIdx = group.max { lhs, rhs in
                let a = candidates[lhs]
                let b = candidates[rhs]
                if a.fileSize != b.fileSize {
                    return a.fileSize < b.fileSize
                }
                if a.alreadyExists != b.alreadyExists {
                    return !a.alreadyExists && b.alreadyExists
                }
                let depthA = a.sourceURL.pathComponents.count
                let depthB = b.sourceURL.pathComponents.count
                if depthA != depthB {
                    return depthA > depthB
                }
                return a.sourceURL.path > b.sourceURL.path
            }!

            for idx in group where idx != bestIdx {
                let c = candidates[idx]
                if !c.alreadyExists {
                    candidates[idx] = ImportCandidate(
                        id: c.id,
                        sourceURL: c.sourceURL,
                        fileName: c.fileName,
                        fileSize: c.fileSize,
                        metadata: c.metadata,
                        targetRelativeDir: c.targetRelativeDir,
                        alreadyExists: true,
                        duplicateMatch: .intraBatchDuplicate,
                        duplicateReason: "資料夾內重複（保留較大檔）",
                        thumbDHash: resolvedDHash[idx] ?? c.thumbDHash
                    )
                }
            }
        }
    }

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }

    private static func fileSize(of url: URL) -> UInt64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { UInt64($0) }
    }

    private static func uniqueDestinationURL(for url: URL, reservedPaths: inout Set<String>) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) && !reservedPaths.contains(url.path) {
            reservedPaths.insert(url.path)
            return url
        }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 1
        while true {
            let candidate = dir.appendingPathComponent("\(stem)_\(counter).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) && !reservedPaths.contains(candidate.path) {
                reservedPaths.insert(candidate.path)
                return candidate
            }
            counter += 1
        }
    }
}
