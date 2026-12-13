import AppKit
import CoreImage
import Foundation
import Vision

public struct SimilarPhotoResult: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let distance: Float
    /// Normalized 0.0 ... 1.0 similarity score (higher = more similar).
    public let similarity: Float

    public init(id: UUID, distance: Float) {
        self.id = id
        self.distance = max(0, distance)
        // VNFeaturePrintObservation distance is typically 0.0 (identical) to ~2.0+ (unrelated)
        self.similarity = max(0, min(1, 1.0 / (1.0 + max(0, distance))))
    }
}

/// Computes and compares Apple Vision ANE `VNFeaturePrintObservation` embeddings
/// (0 MB download, ~2-5ms/image) for fast similar-photo search across the catalog.
public final class SimilarPhotoIndexer: @unchecked Sendable {
    public static let shared = SimilarPhotoIndexer()

    private init() {}

    /// Computes serialized `VNFeaturePrintObservation` data from a photo URL (prefers thumbnail if provided).
    public func computeFeaturePrint(for url: URL) -> Data? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(url: url, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first else { return nil }
            return try NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true)
        } catch {
            return nil
        }
    }

    /// Computes serialized `VNFeaturePrintObservation` data from a `CGImage`.
    public func computeFeaturePrint(for cgImage: CGImage) -> Data? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first else { return nil }
            return try NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true)
        } catch {
            return nil
        }
    }

    /// Deserializes a stored `VNFeaturePrintObservation` from `Data`.
    public func decodeObservation(from data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    /// Computes Vision feature-print distance between two serialized observations.
    public func computeDistance(between lhs: Data, and rhs: Data) -> Float? {
        guard let obsA = decodeObservation(from: lhs),
              let obsB = decodeObservation(from: rhs) else {
            return nil
        }
        var distance: Float = .greatestFiniteMagnitude
        do {
            try obsA.computeDistance(&distance, to: obsB)
            return distance
        } catch {
            return nil
        }
    }

    /// Ranks the top similar photos in `featurePrints` to `targetID` (excluding `targetID` itself).
    public func findSimilarPhotos(
        to targetID: UUID,
        featurePrints: [UUID: Data],
        limit: Int = 20,
        maxDistance: Float? = nil
    ) -> [SimilarPhotoResult] {
        guard let targetData = featurePrints[targetID],
              let targetObs = decodeObservation(from: targetData) else {
            return []
        }

        var results: [SimilarPhotoResult] = []
        results.reserveCapacity(min(limit, featurePrints.count))

        for (candidateID, candidateData) in featurePrints where candidateID != targetID {
            guard let candidateObs = decodeObservation(from: candidateData) else { continue }
            var distance: Float = .greatestFiniteMagnitude
            do {
                try targetObs.computeDistance(&distance, to: candidateObs)
                if let maxDistance, distance > maxDistance { continue }
                results.append(SimilarPhotoResult(id: candidateID, distance: distance))
            } catch {
                continue
            }
        }

        results.sort { $0.distance < $1.distance }
        if results.count > limit {
            return Array(results.prefix(limit))
        }
        return results
    }

    /// Computes and persists missing feature prints for `assets` using `catalog`.
    /// Prefers existing cached JPEG thumbnails for ~2-5ms/image speed, falling back to source files.
    public func indexMissingPhotos(
        assets: [PhotoAsset],
        catalog: CatalogStore,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> [UUID: Data] {
        var existing = (try? await catalog.loadFeaturePrints()) ?? [:]
        let missing = assets.filter { existing[$0.id] == nil }
        guard !missing.isEmpty else {
            progress?(assets.count, assets.count)
            return existing
        }

        let total = missing.count
        for (idx, asset) in missing.enumerated() {
            if Task.isCancelled { break }
            let thumbURL = await catalog.thumbnailURL(for: asset.id)
            let sourceURL = await catalog.fileURL(for: asset)
            let targetURL = FileManager.default.fileExists(atPath: thumbURL.path) ? thumbURL : sourceURL

            let data = await Task.detached(priority: .utility) {
                self.computeFeaturePrint(for: targetURL)
            }.value

            if let data {
                existing[asset.id] = data
                try? await catalog.updateFeaturePrint(id: asset.id, data: data)
            }
            progress?(idx + 1, total)
        }
        return existing
    }
}
