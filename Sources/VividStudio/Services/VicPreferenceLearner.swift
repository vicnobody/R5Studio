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

/// Abstract target visual signature learned from the user's finished photos
/// (represents *what the finished photo should look like*, not fixed slider offsets).
public struct AbstractStyleTarget: Codable, Equatable, Sendable {
    public var targetMedianLuma: Double = 0.44
    public var targetContrastSpread: Double = 0.52
    public var targetShadowP10: Double = 0.12
    public var targetHighlightP95: Double = 0.86
    public var targetWarmthRB: Double = 0.02
    public var targetMeanSaturation: Double = 0.34
    public var isMonochrome: Bool = false
    public var sampleCount: Int = 0

    public init(
        targetMedianLuma: Double = 0.44,
        targetContrastSpread: Double = 0.52,
        targetShadowP10: Double = 0.12,
        targetHighlightP95: Double = 0.86,
        targetWarmthRB: Double = 0.02,
        targetMeanSaturation: Double = 0.34,
        isMonochrome: Bool = false,
        sampleCount: Int = 0
    ) {
        self.targetMedianLuma = targetMedianLuma
        self.targetContrastSpread = targetContrastSpread
        self.targetShadowP10 = targetShadowP10
        self.targetHighlightP95 = targetHighlightP95
        self.targetWarmthRB = targetWarmthRB
        self.targetMeanSaturation = targetMeanSaturation
        self.isMonochrome = isMonochrome
        self.sampleCount = sampleCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AbstractStyleTarget()
        self.targetMedianLuma = try c.decodeIfPresent(Double.self, forKey: .targetMedianLuma) ?? d.targetMedianLuma
        self.targetContrastSpread = try c.decodeIfPresent(Double.self, forKey: .targetContrastSpread) ?? d.targetContrastSpread
        self.targetShadowP10 = try c.decodeIfPresent(Double.self, forKey: .targetShadowP10) ?? d.targetShadowP10
        self.targetHighlightP95 = try c.decodeIfPresent(Double.self, forKey: .targetHighlightP95) ?? d.targetHighlightP95
        self.targetWarmthRB = try c.decodeIfPresent(Double.self, forKey: .targetWarmthRB) ?? d.targetWarmthRB
        self.targetMeanSaturation = try c.decodeIfPresent(Double.self, forKey: .targetMeanSaturation) ?? d.targetMeanSaturation
        self.isMonochrome = try c.decodeIfPresent(Bool.self, forKey: .isMonochrome) ?? false
        self.sampleCount = try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 0
    }

    /// Distinct built-in abstract targets for slots 2..5 (經驗 / 強化 / 現實 / 黑白)
    public static func defaultTarget(forSlot slot: Int, learnedGlobal: AbstractStyleTarget?) -> AbstractStyleTarget {
        switch slot {
        case 2:
            return learnedGlobal ?? AbstractStyleTarget(
                targetMedianLuma: 0.45, targetContrastSpread: 0.52,
                targetShadowP10: 0.13, targetHighlightP95: 0.86,
                targetWarmthRB: 0.02, targetMeanSaturation: 0.34, isMonochrome: false
            )
        case 3: // 強化：高鮮豔、高亮度、較柔和對比
            return AbstractStyleTarget(
                targetMedianLuma: 0.50, targetContrastSpread: 0.44,
                targetShadowP10: 0.18, targetHighlightP95: 0.88,
                targetWarmthRB: 0.03, targetMeanSaturation: 0.44, isMonochrome: false
            )
        case 4: // 現實：高對比、高飽和、紮實暗部
            return AbstractStyleTarget(
                targetMedianLuma: 0.46, targetContrastSpread: 0.62,
                targetShadowP10: 0.09, targetHighlightP95: 0.89,
                targetWarmthRB: 0.01, targetMeanSaturation: 0.42, isMonochrome: false
            )
        case 5: // 黑白：真正零飽和單色 + 高反差
            return AbstractStyleTarget(
                targetMedianLuma: 0.44, targetContrastSpread: 0.68,
                targetShadowP10: 0.07, targetHighlightP95: 0.90,
                targetWarmthRB: 0.00, targetMeanSaturation: 0.00, isMonochrome: true
            )
        default:
            return AbstractStyleTarget()
        }
    }
}

/// User-defined abstract style that can occupy editable slots (2...5) in the 6-button style grid.
public struct CustomAbstractStyle: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var slotIndex: Int   // 2, 3, 4, or 5 (slots 0 = 無風格, 1 = Apple are immutable)
    public var target: AbstractStyleTarget

    public init(id: UUID = UUID(), name: String, slotIndex: Int, target: AbstractStyleTarget) {
        self.id = id
        self.name = name
        self.slotIndex = max(2, min(5, slotIndex))
        self.target = target
    }
}

/// Thread-safe online preference learner that adapts AI/Vic style baselines over time
/// using Exponential Moving Average (EMA) offsets per scene bucket (`bright`, `indoor`, `lowlight`).
public final class VicPreferenceLearner: @unchecked Sendable {
    public static let shared = VicPreferenceLearner()

    public static let emaAlpha: Double = 0.22
    public static let minTotalDeltaThreshold: Double = 0.02

    private struct ProfilePayload: Codable {
        var buckets: [String: LearnedToneBias] = [:]
        var abstractTargets: [String: AbstractStyleTarget]? = nil
        var customStyles: [CustomAbstractStyle]? = nil
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var buckets: [String: LearnedToneBias]
    private var abstractTargets: [String: AbstractStyleTarget]
    private var customStyles: [CustomAbstractStyle]

    public static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("vic_learned_profile.json")
    }

    public init(storageURL: URL? = nil) {
        let url = storageURL ?? Self.defaultStorageURL
        self.storageURL = url
        let loaded = Self.loadProfile(from: url)
        self.buckets = loaded.buckets
        self.abstractTargets = loaded.abstractTargets ?? [:]
        self.customStyles = loaded.customStyles ?? []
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

    public var totalAbstractSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return abstractTargets["global"]?.sampleCount ?? 0
    }

    public func allCustomStyles() -> [CustomAbstractStyle] {
        lock.lock()
        defer { lock.unlock() }
        return customStyles.sorted { $0.slotIndex < $1.slotIndex }
    }

    public func customStyle(atSlot slotIndex: Int) -> CustomAbstractStyle? {
        lock.lock()
        defer { lock.unlock() }
        return customStyles.first { $0.slotIndex == slotIndex }
    }

    public func upsertCustomStyle(_ style: CustomAbstractStyle) {
        lock.lock()
        customStyles.removeAll { $0.slotIndex == style.slotIndex || $0.id == style.id }
        customStyles.append(style)
        let bSnap = buckets
        let aSnap = abstractTargets
        let cSnap = customStyles
        lock.unlock()
        saveProfile(buckets: bSnap, abstractTargets: aSnap, customStyles: cSnap)
    }

    public func removeCustomStyle(atSlot slotIndex: Int) {
        lock.lock()
        customStyles.removeAll { $0.slotIndex == slotIndex }
        let bSnap = buckets
        let aSnap = abstractTargets
        let cSnap = customStyles
        lock.unlock()
        saveProfile(buckets: bSnap, abstractTargets: aSnap, customStyles: cSnap)
    }

    public func synthesizeEdits(
        for rawStats: ImageAnalysisStats,
        target: AbstractStyleTarget,
        styleName: String,
        hdrEnabled: Bool
    ) -> (edits: EditParameters, summary: String) {
        var edits = EditParameters()
        let rawLuma = max(0.06, rawStats.medianLuma)
        let desiredLuma = clamp(target.targetMedianLuma, min: 0.20, max: hdrEnabled ? 0.65 : 0.56)
        let evNeeded = log2(desiredLuma / rawLuma) * 0.72
        let maxEV = hdrEnabled ? 1.6 : 0.85
        edits.exposure = clamp(evNeeded, min: -1.5, max: maxEV)

        let contrastDelta = (target.targetContrastSpread - rawStats.contrastSpread) * 1.15
        edits.contrast = clamp(contrastDelta, min: -0.35, max: 0.45)

        let hiDelta = (rawStats.p95Luma - target.targetHighlightP95) * 1.4
        edits.highlights = clamp(hiDelta, min: -0.45, max: 0.65)

        let shDelta = (rawStats.p10Luma - target.targetShadowP10) * 1.5
        edits.shadows = clamp(shDelta, min: -0.55, max: 0.45)

        let rawWarmthRB = rawStats.meanR - rawStats.meanB
        let warmthDelta = (target.targetWarmthRB - rawWarmthRB) * 2600.0
        edits.temperatureShift = clamp(warmthDelta, min: -900, max: 900)

        if target.isMonochrome || target.targetMeanSaturation <= 0.01 {
            edits.saturation = -1.0
            edits.vibrance = 0.0
            edits.selectedLook = .blackAndWhite
        } else {
            let satDelta = (target.targetMeanSaturation - rawStats.meanSaturation)
            edits.vibrance = clamp(satDelta * 1.4, min: -0.60, max: 0.65)
            edits.saturation = clamp(satDelta * 1.2, min: -0.85, max: 0.60)
        }

        let modeTag = hdrEnabled ? "HDR" : "SDR"
        let summary = String(
            format: "自訂風格「%@」(%@)：目標亮度 %.2f → 曝光 %+.2f EV、對比 %+.2f、色溫 %+.0fK",
            styleName, modeTag, desiredLuma, edits.exposure, edits.contrast, edits.temperatureShift
        )
        return (edits, summary)
    }

    public func updateGlobalAbstractTarget(_ target: AbstractStyleTarget) {
        lock.lock()
        var updated = target
        if updated.sampleCount == 0 { updated.sampleCount = 1 }
        abstractTargets["global"] = updated
        abstractTargets["bright"] = updated
        abstractTargets["indoor"] = updated
        abstractTargets["lowlight"] = updated
        let bSnap = buckets
        let aSnap = abstractTargets
        let cSnap = customStyles
        lock.unlock()
        saveProfile(buckets: bSnap, abstractTargets: aSnap, customStyles: cSnap)
    }

    public func abstractTarget(for sceneBucket: String) -> AbstractStyleTarget? {
        let key = Self.canonicalBucket(sceneBucket)
        lock.lock()
        defer { lock.unlock() }
        if let specific = abstractTargets[key], specific.sampleCount > 0 {
            return specific
        }
        if let global = abstractTargets["global"], global.sampleCount > 0 {
            return global
        }
        return nil
    }

    public func recordAbstractStyleExample(afterStats: ImageAnalysisStats, sceneBucket: String) {
        let key = Self.canonicalBucket(sceneBucket)
        let warmthRB = afterStats.meanR - afterStats.meanB

        func updateTarget(_ current: AbstractStyleTarget?) -> AbstractStyleTarget {
            guard var t = current, t.sampleCount > 0 else {
                return AbstractStyleTarget(
                    targetMedianLuma: afterStats.medianLuma,
                    targetContrastSpread: afterStats.contrastSpread,
                    targetShadowP10: afterStats.p10Luma,
                    targetHighlightP95: afterStats.p95Luma,
                    targetWarmthRB: warmthRB,
                    targetMeanSaturation: afterStats.meanSaturation,
                    sampleCount: 1
                )
            }
            let a = max(0.15, 1.0 / Double(t.sampleCount + 1))
            t.targetMedianLuma = t.targetMedianLuma * (1 - a) + afterStats.medianLuma * a
            t.targetContrastSpread = t.targetContrastSpread * (1 - a) + afterStats.contrastSpread * a
            t.targetShadowP10 = t.targetShadowP10 * (1 - a) + afterStats.p10Luma * a
            t.targetHighlightP95 = t.targetHighlightP95 * (1 - a) + afterStats.p95Luma * a
            t.targetWarmthRB = t.targetWarmthRB * (1 - a) + warmthRB * a
            t.targetMeanSaturation = t.targetMeanSaturation * (1 - a) + afterStats.meanSaturation * a
            t.sampleCount += 1
            return t
        }

        lock.lock()
        abstractTargets[key] = updateTarget(abstractTargets[key])
        abstractTargets["global"] = updateTarget(abstractTargets["global"])
        let bSnap = buckets
        let aSnap = abstractTargets
        let cSnap = customStyles
        lock.unlock()

        saveProfile(buckets: bSnap, abstractTargets: aSnap, customStyles: cSnap)
    }

    /// Dynamically solves per-photo EditParameters so the input photo reaches
    /// the user's learned abstract visual target (same look across varying lighting).
    public func synthesizeExperienceEdits(
        for rawStats: ImageAnalysisStats,
        hdrEnabled: Bool
    ) -> (edits: EditParameters, summary: String) {
        let bucket = Self.sceneBucket(for: rawStats)
        let target = abstractTarget(for: bucket) ?? AbstractStyleTarget()
        let samples = target.sampleCount

        var edits = EditParameters()
        // 1. Solve exposure EV from log-luminance ratio to reach target median luma
        let rawLuma = max(0.06, rawStats.medianLuma)
        let desiredLuma = clamp(target.targetMedianLuma, min: 0.20, max: hdrEnabled ? 0.65 : 0.56)
        let evNeeded = log2(desiredLuma / rawLuma) * 0.72
        let maxEV = hdrEnabled ? 1.6 : 0.85
        edits.exposure = clamp(evNeeded, min: -1.5, max: maxEV)

        // 2. Solve contrast from contrastSpread delta
        let contrastDelta = (target.targetContrastSpread - rawStats.contrastSpread) * 1.15
        edits.contrast = clamp(contrastDelta, min: -0.35, max: 0.45)

        // 3. Solve highlights (positive = recover/darken highlights, negative = brighten)
        let hiDelta = (rawStats.p95Luma - target.targetHighlightP95) * 1.4
        edits.highlights = clamp(hiDelta, min: -0.45, max: 0.65)

        // 4. Solve shadows (negative = lift shadows, positive = deepen shadows)
        let shDelta = (rawStats.p10Luma - target.targetShadowP10) * 1.5
        edits.shadows = clamp(shDelta, min: -0.55, max: 0.45)

        // 5. Solve color temperature from R-B warmth delta
        let rawWarmthRB = rawStats.meanR - rawStats.meanB
        let warmthDelta = (target.targetWarmthRB - rawWarmthRB) * 2600.0
        edits.temperatureShift = clamp(warmthDelta, min: -900, max: 900)

        // 6. Solve vibrance & saturation from saturation delta
        if target.isMonochrome || target.targetMeanSaturation <= 0.01 {
            edits.saturation = -1.0
            edits.vibrance = 0.0
            edits.selectedLook = .blackAndWhite
        } else {
            let satDelta = (target.targetMeanSaturation - rawStats.meanSaturation)
            edits.vibrance = clamp(satDelta * 1.4, min: -0.60, max: 0.65)
            edits.saturation = clamp(satDelta * 1.2, min: -0.85, max: 0.60)
        }

        let modeTag = hdrEnabled ? "HDR" : "SDR"
        let summary = samples > 0
            ? String(format: "經驗風格 (%@, 已學習 %d 張)：目標亮度 %.2f → 曝光 %+.2f EV、對比 %+.2f、色溫 %+.0fK",
                     modeTag, samples, desiredLuma, edits.exposure, edits.contrast, edits.temperatureShift)
            : String(format: "經驗風格 (%@, 預設基準，尚無學習樣本)：請細調後點「學習」建立個人風格庫", modeTag)
        return (edits, summary)
    }

    public func reset() {
        lock.lock()
        buckets.removeAll()
        abstractTargets.removeAll()
        customStyles.removeAll()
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

    private static func loadProfile(from url: URL) -> ProfilePayload {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(ProfilePayload.self, from: data) else {
            return ProfilePayload()
        }
        return payload
    }

    private func saveBuckets(_ snapshot: [String: LearnedToneBias]) {
        lock.lock()
        let aSnap = abstractTargets
        let cSnap = customStyles
        lock.unlock()
        saveProfile(buckets: snapshot, abstractTargets: aSnap, customStyles: cSnap)
    }

    private func saveProfile(
        buckets: [String: LearnedToneBias],
        abstractTargets: [String: AbstractStyleTarget],
        customStyles: [CustomAbstractStyle] = []
    ) {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = ProfilePayload(buckets: buckets, abstractTargets: abstractTargets, customStyles: customStyles)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: storageURL, options: [.atomic])
        }
    }
}
