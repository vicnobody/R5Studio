import Foundation

/// Per-scene-bucket learned tone/color bias offsets (Exponential Moving Average of user tweaks).
public struct LearnedToneBias: Codable, Equatable, Sendable {
    public var exposure: Double = 0.0
    public var contrast: Double = 0.0
    public var highlights: Double = 0.0
    public var shadows: Double = 0.0
    public var whites: Double = 0.0
    public var blacks: Double = 0.0
    public var temperatureShift: Double = 0.0
    public var tintShift: Double = 0.0
    public var vibrance: Double = 0.0
    public var saturation: Double = 0.0
    public var clarity: Double = 0.0
    public var sampleCount: Int = 0

    public init(
        exposure: Double = 0.0,
        contrast: Double = 0.0,
        highlights: Double = 0.0,
        shadows: Double = 0.0,
        whites: Double = 0.0,
        blacks: Double = 0.0,
        temperatureShift: Double = 0.0,
        tintShift: Double = 0.0,
        vibrance: Double = 0.0,
        saturation: Double = 0.0,
        clarity: Double = 0.0,
        sampleCount: Int = 0
    ) {
        self.exposure = exposure
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
        self.temperatureShift = temperatureShift
        self.tintShift = tintShift
        self.vibrance = vibrance
        self.saturation = saturation
        self.clarity = clarity
        self.sampleCount = sampleCount
    }

    public static let zero = LearnedToneBias()
}

/// Thread-safe online preference learner that adapts AI/Vic style baselines over time
/// using Exponential Moving Average (EMA) offsets per scene bucket (`bright`, `indoor`, `lowlight`).
public final class VicPreferenceLearner: @unchecked Sendable {
    public static let shared = VicPreferenceLearner()

    public static let emaAlpha: Double = 0.22
    public static let minTotalDeltaThreshold: Double = 0.02

    private struct ProfilePayload: Codable {
        var buckets: [String: LearnedToneBias] = [:]
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var buckets: [String: LearnedToneBias]

    public static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("PhotoStudio", isDirectory: true)
            .appendingPathComponent("vic_learned_profile.json")
    }

    public init(storageURL: URL? = nil) {
        let url = storageURL ?? Self.defaultStorageURL
        self.storageURL = url
        self.buckets = Self.loadBuckets(from: url)
    }

    public static func sceneBucket(for stats: ImageAnalysisStats) -> String {
        if stats.scene == .night || stats.medianLuma < 0.22 {
            return "lowlight"
        }
        if stats.scene == .indoor {
            return "indoor"
        }
        if stats.scene == .landscape || stats.medianLuma >= 0.45 {
            return "bright"
        }
        return "indoor"
    }

    public static func sceneBucket(for metadata: PhotoImporter.ExtractedMetadata?) -> String {
        guard let meta = metadata else { return "indoor" }
        if let iso = meta.iso, iso >= 3200 {
            return "lowlight"
        }
        if let iso = meta.iso, iso <= 400 {
            return "bright"
        }
        return "indoor"
    }

    public var totalSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return buckets.values.reduce(0) { $0 + $1.sampleCount }
    }

    public func learnedBias(for sceneBucket: String) -> LearnedToneBias {
        let key = Self.canonicalBucket(sceneBucket)
        lock.lock()
        defer { lock.unlock() }
        return buckets[key] ?? .zero
    }

    public func recordUserAdjustment(
        from baseline: EditParameters,
        to finalEdits: EditParameters,
        sceneBucket: String
    ) {
        let dExposure = clamp(finalEdits.exposure - baseline.exposure, min: -1.5, max: 1.5)
        let dContrast = clamp(finalEdits.contrast - baseline.contrast, min: -0.6, max: 0.6)
        let dHighlights = clamp(finalEdits.highlights - baseline.highlights, min: -0.8, max: 0.8)
        let dShadows = clamp(finalEdits.shadows - baseline.shadows, min: -0.8, max: 0.8)
        let dWhites = clamp(finalEdits.whites - baseline.whites, min: -0.5, max: 0.5)
        let dBlacks = clamp(finalEdits.blacks - baseline.blacks, min: -0.5, max: 0.5)
        let dTemp = clamp(finalEdits.temperatureShift - baseline.temperatureShift, min: -800.0, max: 800.0)
        let dTint = clamp(finalEdits.tintShift - baseline.tintShift, min: -40.0, max: 40.0)
        let dVibrance = clamp(finalEdits.vibrance - baseline.vibrance, min: -0.6, max: 0.6)
        let dSaturation = clamp(finalEdits.saturation - baseline.saturation, min: -0.6, max: 0.6)
        let dClarity = clamp(finalEdits.clarity - baseline.clarity, min: -0.5, max: 0.5)

        let toneMagnitude = abs(dExposure) + abs(dContrast) + abs(dHighlights) + abs(dShadows)
        let edgeMagnitude = abs(dWhites) + abs(dBlacks) + abs(dTemp) / 1000.0 + abs(dTint) / 40.0
        let colorMagnitude = abs(dVibrance) + abs(dSaturation) + abs(dClarity)
        let totalMagnitude = toneMagnitude + edgeMagnitude + colorMagnitude

        guard totalMagnitude >= Self.minTotalDeltaThreshold else { return }

        let key = Self.canonicalBucket(sceneBucket)
        let a = Self.emaAlpha
        let keep = 1.0 - a

        lock.lock()
        var current = buckets[key] ?? .zero
        current.exposure = clamp(current.exposure * keep + dExposure * a, min: -0.65, max: 0.65)
        current.contrast = clamp(current.contrast * keep + dContrast * a, min: -0.30, max: 0.30)
        current.highlights = clamp(current.highlights * keep + dHighlights * a, min: -0.40, max: 0.40)
        current.shadows = clamp(current.shadows * keep + dShadows * a, min: -0.40, max: 0.40)
        current.whites = clamp(current.whites * keep + dWhites * a, min: -0.25, max: 0.25)
        current.blacks = clamp(current.blacks * keep + dBlacks * a, min: -0.25, max: 0.25)
        current.temperatureShift = clamp(current.temperatureShift * keep + dTemp * a, min: -450.0, max: 450.0)
        current.tintShift = clamp(current.tintShift * keep + dTint * a, min: -20.0, max: 20.0)
        current.vibrance = clamp(current.vibrance * keep + dVibrance * a, min: -0.30, max: 0.30)
        current.saturation = clamp(current.saturation * keep + dSaturation * a, min: -0.30, max: 0.30)
        current.clarity = clamp(current.clarity * keep + dClarity * a, min: -0.25, max: 0.25)
        current.sampleCount += 1
        buckets[key] = current
        let snapshot = buckets
        lock.unlock()

        saveBuckets(snapshot)
    }

    public func reset() {
        lock.lock()
        buckets.removeAll()
        lock.unlock()

        try? FileManager.default.removeItem(at: storageURL)
    }

    // MARK: - Helpers

    private static func canonicalBucket(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bright": return "bright"
        case "lowlight": return "lowlight"
        default: return "indoor"
        }
    }

    private func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, v))
    }

    private static func loadBuckets(from url: URL) -> [String: LearnedToneBias] {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(ProfilePayload.self, from: data) else {
            return [:]
        }
        return payload.buckets
    }

    private func saveBuckets(_ snapshot: [String: LearnedToneBias]) {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = ProfilePayload(buckets: snapshot)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: storageURL, options: [.atomic])
        }
    }
}
