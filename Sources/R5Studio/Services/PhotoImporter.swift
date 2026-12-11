import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ImportProgress: Sendable {
    public var totalFiles: Int
    public var processedFiles: Int
    public var importedCount: Int
    public var skippedCount: Int
    public var currentFileName: String
}

public struct ImportCandidate: Identifiable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let fileName: String
    public let fileSize: UInt64
    public let metadata: PhotoImporter.ExtractedMetadata
    public let targetRelativeDir: String
    public let alreadyExists: Bool
    public var isSelected: Bool

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        fileName: String,
        fileSize: UInt64,
        metadata: PhotoImporter.ExtractedMetadata,
        targetRelativeDir: String,
        alreadyExists: Bool
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.fileSize = fileSize
        self.metadata = metadata
        self.targetRelativeDir = targetRelativeDir
        self.alreadyExists = alreadyExists
        self.isSelected = !alreadyExists
    }
}

public enum PhotoImporter {
    public static let supportedExtensions: Set<String> = [
        "cr3", "cr2", "dng", "jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff"
    ]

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

    public static func scanImageFiles(in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if supportedExtensions.contains(ext) {
                files.append(fileURL)
            }
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Scans a source directory and checks against existing files in the library date folders.
    public static func scanImportCandidates(
        from sourceURL: URL,
        libraryRoot: URL
    ) -> [ImportCandidate] {
        let files = scanImageFiles(in: sourceURL)

        let yearFormatter = DateFormatter()
        yearFormatter.dateFormat = "yyyy"
        yearFormatter.locale = Locale(identifier: "en_US_POSIX")

        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")

        return files.map { fileURL in
            let metadata = extractMetadata(from: fileURL)
            let yearFolder = yearFormatter.string(from: metadata.captureDate)
            let dayFolder = dayFormatter.string(from: metadata.captureDate)
            let relativeDir = "\(yearFolder)/\(dayFolder)"
            let candidateDestURL = libraryRoot
                .appendingPathComponent(relativeDir, isDirectory: true)
                .appendingPathComponent(fileURL.lastPathComponent)

            let srcSize = fileSize(of: fileURL) ?? 0
            let existsInFolder: Bool
            if FileManager.default.fileExists(atPath: candidateDestURL.path),
               let dstSize = fileSize(of: candidateDestURL),
               dstSize == srcSize {
                existsInFolder = true
            } else {
                existsInFolder = false
            }

            return ImportCandidate(
                sourceURL: fileURL,
                fileName: fileURL.lastPathComponent,
                fileSize: srcSize,
                metadata: metadata,
                targetRelativeDir: relativeDir,
                alreadyExists: existsInFolder
            )
        }
        .sorted { $0.metadata.captureDate < $1.metadata.captureDate }
    }

    public static func importCandidates(
        _ candidates: [ImportCandidate],
        into catalog: CatalogStore,
        skipExisting: Bool = true,
        autoApplyVicStyle: Bool = true,
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async throws -> [PhotoAsset] {
        let selected = candidates.filter { $0.isSelected }
        let libraryRoot = catalog.libraryRoot
        var importedAssets: [PhotoAsset] = []
        var skipped = 0

        for (index, candidate) in selected.enumerated() {
            onProgress?(ImportProgress(
                totalFiles: selected.count,
                processedFiles: index,
                importedCount: importedAssets.count,
                skippedCount: skipped,
                currentFileName: candidate.fileName
            ))

            if skipExisting && candidate.alreadyExists {
                skipped += 1
                continue
            }

            let targetDir = libraryRoot.appendingPathComponent(candidate.targetRelativeDir, isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

            let candidateDestURL = targetDir.appendingPathComponent(candidate.fileName)
            let finalDestURL = uniqueDestinationURL(for: candidateDestURL)
            let finalRelPath = "\(candidate.targetRelativeDir)/\(finalDestURL.lastPathComponent)"

            if candidate.sourceURL.standardizedFileURL != finalDestURL.standardizedFileURL {
                try FileManager.default.copyItem(at: candidate.sourceURL, to: finalDestURL)
            }

            let initialEdits: EditParameters = autoApplyVicStyle
                ? ImagePipeline.shared.computeVicAutoStyle(
                    from: finalDestURL,
                    metadata: candidate.metadata,
                    baseEdits: EditParameters()
                )
                : EditParameters()

            let asset = PhotoAsset(
                relativePath: finalRelPath,
                fileName: finalDestURL.lastPathComponent,
                captureDate: candidate.metadata.captureDate,
                importDate: Date(),
                rating: 0,
                cameraModel: candidate.metadata.cameraModel,
                lensModel: candidate.metadata.lensModel,
                iso: candidate.metadata.iso,
                shutterSpeed: candidate.metadata.shutterSpeed,
                aperture: candidate.metadata.aperture,
                focalLength: candidate.metadata.focalLength,
                width: candidate.metadata.width,
                height: candidate.metadata.height,
                edits: initialEdits
            )

            let thumbURL = await catalog.thumbnailURL(for: asset.id)
            generateThumbnail(from: finalDestURL, to: thumbURL, maxPixelSize: 512)

            try await catalog.upsertPhoto(asset)
            importedAssets.append(asset)
        }

        onProgress?(ImportProgress(
            totalFiles: selected.count,
            processedFiles: selected.count,
            importedCount: importedAssets.count,
            skippedCount: skipped,
            currentFileName: ""
        ))

        return importedAssets
    }

    public static func loadFastPreviewThumbnail(from url: URL, maxPixelSize: Int = 280) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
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
    }

    public static func extractMetadata(from url: URL) -> ExtractedMetadata {
        let fallbackDate = (try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]))
            .flatMap { $0.creationDate ?? $0.contentModificationDate } ?? Date()

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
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
        if let dateStr = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parser = DateFormatter()
            parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
            parser.locale = Locale(identifier: "en_US_POSIX")
            if let parsed = parser.date(from: dateStr) {
                captureDate = parsed
            }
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
            height: height
        )
    }

    public static func generateThumbnail(from sourceURL: URL, to destURL: URL, maxPixelSize: Int) {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    private static func fileSize(of url: URL) -> UInt64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { UInt64($0) }
    }

    private static func uniqueDestinationURL(for url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 1
        while true {
            let candidate = dir.appendingPathComponent("\(stem)_\(counter).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }
}
