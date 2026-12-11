import Foundation

public struct LibraryCleanupReport: Sendable, Equatable {
    public let removedFiles: Int
    public let reclaimedBytes: UInt64
    public let totalCacheBytes: UInt64

    public init(removedFiles: Int, reclaimedBytes: UInt64, totalCacheBytes: UInt64) {
        self.removedFiles = removedFiles
        self.reclaimedBytes = reclaimedBytes
        self.totalCacheBytes = totalCacheBytes
    }
}

public enum LibraryMaintenance {
    /// Removes orphaned thumbnail/proxy/metadata files whose UUID is no longer in `catalog`,
    /// clears stale files in `.r5studio/temp`, and returns the reclaimed + remaining cache bytes.
    public static func cleanupOrphanedArtifacts(in catalog: CatalogStore) async -> LibraryCleanupReport {
        let validIDs = (try? await catalog.allPhotoIDs()) ?? []
        let thumbsDir = catalog.thumbnailsDirectory
        let proxiesDir = catalog.proxiesDirectory
        let metadataDir = catalog.metadataDirectory
        let tempDir = catalog.tempDirectory

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var removedFiles = 0
            var reclaimedBytes: UInt64 = 0

            for dir in [thumbsDir, proxiesDir, metadataDir] {
                guard let items = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for fileURL in items {
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    if let uuid = extractLeadingUUID(from: stem), !validIDs.contains(uuid) {
                        let size = fileSize(at: fileURL)
                        if (try? fm.removeItem(at: fileURL)) != nil {
                            removedFiles += 1
                            reclaimedBytes += size
                        }
                    }
                }
            }

            if let tempItems = try? fm.contentsOfDirectory(
                at: tempDir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: []
            ) {
                for itemURL in tempItems {
                    let size = directoryOrFileSize(at: itemURL, fm: fm)
                    if (try? fm.removeItem(at: itemURL)) != nil {
                        removedFiles += 1
                        reclaimedBytes += size
                    }
                }
            }

            let totalCacheBytes = [thumbsDir, proxiesDir, metadataDir, tempDir]
                .reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }

            return LibraryCleanupReport(
                removedFiles: removedFiles,
                reclaimedBytes: reclaimedBytes,
                totalCacheBytes: totalCacheBytes
            )
        }.value
    }

    public static func totalCacheSize(in catalog: CatalogStore) async -> UInt64 {
        let dirs = [
            catalog.thumbnailsDirectory,
            catalog.proxiesDirectory,
            catalog.metadataDirectory,
            catalog.tempDirectory
        ]
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            return dirs.reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }
        }.value
    }

    private static func extractLeadingUUID(from stem: String) -> UUID? {
        if let exact = UUID(uuidString: stem) {
            return exact
        }
        if stem.count > 36 {
            let prefix = String(stem.prefix(36))
            if let uuid = UUID(uuidString: prefix) {
                return uuid
            }
        }
        if let firstPart = stem.split(separator: "_").first,
           let uuid = UUID(uuidString: String(firstPart)) {
            return uuid
        }
        return nil
    }

    private static func fileSize(at url: URL) -> UInt64 {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard vals?.isRegularFile == true else { return 0 }
        return UInt64(max(0, vals?.fileSize ?? 0))
    }

    private static func directoryOrFileSize(at url: URL, fm: FileManager) -> UInt64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return fileSize(at: url)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            total += fileSize(at: fileURL)
        }
        return total
    }
}
