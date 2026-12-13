import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CryptoKit
import Foundation
import Metal
import MetalPerformanceShaders
import Vision

public enum MLEnhanceStepStatus: Equatable, Sendable {
    case pending
    case running
    case done(ms: Double)
    case skipped(reason: String)

    public var label: String {
        switch self {
        case .pending: return "等待中"
        case .running: return "運算中..."
        case .done(let ms): return String(format: "完成 (%.0f ms)", ms)
        case .skipped(let reason): return "略過：\(reason)"
        }
    }
}

public struct MLEnhanceStepItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public var status: MLEnhanceStepStatus

    public init(id: String, title: String, status: MLEnhanceStepStatus = .pending) {
        self.id = id
        self.title = title
        self.status = status
    }
}

public struct MLEnhanceProgressState: Equatable, Sendable {
    public var progress: Double = 0.0
    public var startTime: Date = Date()
    public var currentPhase: String = "準備模型與影像..."
    public var steps: [MLEnhanceStepItem] = [
        MLEnhanceStepItem(id: "p1", title: "P1 · FaceParsing 人臉皮膚"),
        MLEnhanceStepItem(id: "p2", title: "P2 · BiRefNet 髮絲主體"),
        MLEnhanceStepItem(id: "p4", title: "P4 · DepthAnything 景深"),
        MLEnhanceStepItem(id: "p3", title: "P3 · SegFormer + 31px 羽化"),
        MLEnhanceStepItem(id: "rec", title: "分區光度自適應建議"),
        MLEnhanceStepItem(id: "s1", title: "Stage 1 · NAFNet 降噪")
    ]
}

public final class MLEnhanceAnalysis: @unchecked Sendable {
    public let p1SkinMask: CIImage?
    public let p2SubjectMask: CIImage?
    public let p4DepthMap: CIImage?
    public let p3SkyRaw: CIImage?
    public let p3SkyGuided: CIImage?
    public let p3SkyFinal: CIImage?
    public let p3FoliageRaw: CIImage?
    public let p3FoliageFinal: CIImage?
    public let p3WaterFinal: CIImage?
    public let p3ArchFinal: CIImage?
    public let p4BackgroundMask: CIImage?
    public let segFormerColorMap: CIImage?
    public let nafnetDenoisedBase: CIImage?
    public let recommendation: MLAutoRecommendation
    public let coverageStats: [String: Double]
    public let timingLogs: [String]
    public let landscapeAutoGuarded: Bool

    public init(
        p1SkinMask: CIImage? = nil,
        p2SubjectMask: CIImage? = nil,
        p4DepthMap: CIImage? = nil,
        p3SkyRaw: CIImage? = nil,
        p3SkyGuided: CIImage? = nil,
        p3SkyFinal: CIImage? = nil,
        p3FoliageRaw: CIImage? = nil,
        p3FoliageFinal: CIImage? = nil,
        p3WaterFinal: CIImage? = nil,
        p3ArchFinal: CIImage? = nil,
        p4BackgroundMask: CIImage? = nil,
        segFormerColorMap: CIImage? = nil,
        nafnetDenoisedBase: CIImage? = nil,
        recommendation: MLAutoRecommendation = MLAutoRecommendation(),
        coverageStats: [String: Double] = [:],
        timingLogs: [String] = [],
        landscapeAutoGuarded: Bool = false
    ) {
        self.p1SkinMask = p1SkinMask
        self.p2SubjectMask = p2SubjectMask
        self.p4DepthMap = p4DepthMap
        self.p3SkyRaw = p3SkyRaw
        self.p3SkyGuided = p3SkyGuided
        self.p3SkyFinal = p3SkyFinal
        self.p3FoliageRaw = p3FoliageRaw
        self.p3FoliageFinal = p3FoliageFinal
        self.p3WaterFinal = p3WaterFinal
        self.p3ArchFinal = p3ArchFinal
        self.p4BackgroundMask = p4BackgroundMask
        self.segFormerColorMap = segFormerColorMap
        self.nafnetDenoisedBase = nafnetDenoisedBase
        self.recommendation = recommendation
        self.coverageStats = coverageStats
        self.timingLogs = timingLogs
        self.landscapeAutoGuarded = landscapeAutoGuarded
    }

    private let thumbLock = NSLock()
    private var debugThumbnails: [MLEnhanceDebugOverlay: NSImage] = [:]

    public func cachedThumbnail(for overlay: MLEnhanceDebugOverlay) -> NSImage? {
        thumbLock.lock()
        defer { thumbLock.unlock() }
        return debugThumbnails[overlay]
    }

    public func storeThumbnail(_ image: NSImage, for overlay: MLEnhanceDebugOverlay) {
        thumbLock.lock()
        debugThumbnails[overlay] = image
        thumbLock.unlock()
    }

    public func maskImage(for overlay: MLEnhanceDebugOverlay) -> CIImage? {
        switch overlay {
        case .segFormerMap: return segFormerColorMap
        case .p1Skin: return p1SkinMask
        case .p2Subject: return p2SubjectMask
        case .p3SkyRaw: return p3SkyRaw
        case .p3SkyGuided: return p3SkyGuided
        case .p3SkyFinal: return p3SkyFinal
        case .p3FoliageRaw: return p3FoliageRaw
        case .p3FoliageFinal: return p3FoliageFinal
        case .p3WaterFinal: return p3WaterFinal
        case .p3ArchFinal: return p3ArchFinal
        case .p4Background: return p4BackgroundMask
        case .p4Depth: return p4DepthMap
        case .none, .stage0, .stage1, .stage2, .stage3: return nil
        }
    }
}

/// 4-Layer Priority Multi-Model ML Enhance Engine:
/// P1 FaceParsing (BiSeNet) -> P2 BiRefNet (RMBG-2.0) -> P4 DepthAnythingV2Small -> P3 SegFormerADE20K + 31px GuidedFilter
/// + Stage 1 NAFNet Denoise -> Stage 2 Priority Semantic Grading -> Stage 3 Halo-Free Sharpen.
public final class MLEnhanceEngine: @unchecked Sendable {
    public static let shared = MLEnhanceEngine()

    private let cache = NSCache<NSString, MLEnhanceAnalysis>()
    private let diskIOQueue = DispatchQueue(label: "com.vividstudio.mlcache.io", qos: .utility)
    private let diskLock = NSLock()
    private let modelLock = NSLock()
    private var loadedModels: [String: MLModel] = [:]
    private let lutLock = NSLock()
    private var lutCache: [String: Data] = [:]

    private let metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue: MTLCommandQueue? = metalDevice?.makeCommandQueue()
    private lazy var dedicatedCIContext: CIContext = {
        if let metalDevice {
            return CIContext(mtlDevice: metalDevice, options: [.cacheIntermediates: true])
        }
        return CIContext(options: [.cacheIntermediates: true])
    }()

    private init() {
        cache.countLimit = 32
    }

    public static var isModelAvailable: Bool {
        let hasSegFormer = ModelRegistry.resolveModelURL(fileName: "SegFormerADE20K.mlmodelc") != nil
            || ModelRegistry.resolveModelURL(fileName: "SegFormerADE20K.mlpackage") != nil
        let hasRMBG = ModelRegistry.resolveModelURL(fileName: "RMBG-2-native-int8.mlmodelc") != nil
            || ModelRegistry.resolveModelURL(fileName: "RMBG-2-native-int8.mlpackage") != nil
        let hasDepth = ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlmodelc") != nil
            || ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlpackage") != nil
        return hasSegFormer || hasRMBG || hasDepth
    }

    public var diskCacheLimitBytes: Int64 {
        let mb = UserDefaults.standard.integer(forKey: "VividStudio.MLDiskCacheLimitMB")
        let effectiveMB = mb > 0 ? max(64, mb) : 512
        return Int64(effectiveMB) * 1024 * 1024
    }

    public var diskCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("MLEnhanceCache", isDirectory: true)
    }

    private static func cacheKey(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private struct DiskCacheMeta: Codable {
        var sourcePath: String
        var recommendation: MLAutoRecommendation
        var coverageStats: [String: Double]
        var timingLogs: [String]
        var landscapeAutoGuarded: Bool
        var cachedAt: Date
    }

    public func cachedAnalysis(for url: URL) -> MLEnhanceAnalysis? {
        if let mem = cache.object(forKey: url.path as NSString) {
            return mem
        }
        return loadAnalysisFromDisk(for: url)
    }

    public func invalidate(for url: URL) {
        cache.removeObject(forKey: url.path as NSString)
    }

    public func deleteDiskCache(for url: URL) {
        cache.removeObject(forKey: url.path as NSString)
        let dir = diskCacheDirectory.appendingPathComponent(Self.cacheKey(for: url), isDirectory: true)
        diskLock.lock()
        try? FileManager.default.removeItem(at: dir)
        diskLock.unlock()
    }

    public func clearAllDiskCache() {
        cache.removeAllObjects()
        let root = diskCacheDirectory
        diskLock.lock()
        try? FileManager.default.removeItem(at: root)
        diskLock.unlock()
    }

    public func currentDiskCacheBytes() -> Int64 {
        let root = diskCacheDirectory
        let fm = FileManager.default
        diskLock.lock()
        defer { diskLock.unlock() }
        guard let subdirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for dir in subdirs {
            total += directorySizeBytes(dir)
        }
        return total
    }

    private func directorySizeBytes(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: []) else {
            return 0
        }
        var sum: Int64 = 0
        for file in files {
            if let sz = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                sum += Int64(sz)
            }
        }
        return sum
    }

    public func persistAnalysisToDisk(_ analysis: MLEnhanceAnalysis, for url: URL) {
        let fm = FileManager.default
        let root = diskCacheDirectory
        let dir = root.appendingPathComponent(Self.cacheKey(for: url), isDirectory: true)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        diskLock.lock()
        defer { diskLock.unlock() }

        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let meta = DiskCacheMeta(
                sourcePath: url.standardizedFileURL.path,
                recommendation: analysis.recommendation,
                coverageStats: analysis.coverageStats,
                timingLogs: analysis.timingLogs,
                landscapeAutoGuarded: analysis.landscapeAutoGuarded,
                cachedAt: Date()
            )
            let metaData = try JSONEncoder().encode(meta)
            try metaData.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)

            let masks: [(String, CIImage?)] = [
                ("p1Skin.png", analysis.p1SkinMask),
                ("p2Subject.png", analysis.p2SubjectMask),
                ("p4Depth.png", analysis.p4DepthMap),
                ("p3SkyRaw.png", analysis.p3SkyRaw),
                ("p3SkyGuided.png", analysis.p3SkyGuided),
                ("p3SkyFinal.png", analysis.p3SkyFinal),
                ("p3FoliageRaw.png", analysis.p3FoliageRaw),
                ("p3FoliageFinal.png", analysis.p3FoliageFinal),
                ("p3WaterFinal.png", analysis.p3WaterFinal),
                ("p3ArchFinal.png", analysis.p3ArchFinal),
                ("p4Background.png", analysis.p4BackgroundMask),
                ("segFormerMap.png", analysis.segFormerColorMap),
                ("nafnetBase.png", analysis.nafnetDenoisedBase)
            ]
            for (name, imgOpt) in masks {
                let fileURL = dir.appendingPathComponent(name)
                if let img = imgOpt, !img.extent.isEmpty, !img.extent.isInfinite {
                    try? dedicatedCIContext.writePNGRepresentation(
                        of: img,
                        to: fileURL,
                        format: .RGBA8,
                        colorSpace: srgb,
                        options: [:]
                    )
                } else {
                    try? fm.removeItem(at: fileURL)
                }
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
            evictDiskCacheIfNeededLocked()
        } catch {
            // Non-fatal disk cache write failure
        }
    }

    private func loadAnalysisFromDisk(for url: URL) -> MLEnhanceAnalysis? {
        let fm = FileManager.default
        let dir = diskCacheDirectory.appendingPathComponent(Self.cacheKey(for: url), isDirectory: true)
        let metaURL = dir.appendingPathComponent("meta.json")

        diskLock.lock()
        defer { diskLock.unlock() }

        guard fm.fileExists(atPath: metaURL.path),
              let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(DiskCacheMeta.self, from: data) else {
            return nil
        }

        func loadPNG(_ name: String) -> CIImage? {
            let fileURL = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: fileURL.path) else { return nil }
            return CIImage(contentsOf: fileURL)?.insertingIntermediate(cache: true)
        }

        let loaded = MLEnhanceAnalysis(
            p1SkinMask: loadPNG("p1Skin.png"),
            p2SubjectMask: loadPNG("p2Subject.png"),
            p4DepthMap: loadPNG("p4Depth.png"),
            p3SkyRaw: loadPNG("p3SkyRaw.png"),
            p3SkyGuided: loadPNG("p3SkyGuided.png"),
            p3SkyFinal: loadPNG("p3SkyFinal.png"),
            p3FoliageRaw: loadPNG("p3FoliageRaw.png"),
            p3FoliageFinal: loadPNG("p3FoliageFinal.png"),
            p3WaterFinal: loadPNG("p3WaterFinal.png"),
            p3ArchFinal: loadPNG("p3ArchFinal.png"),
            p4BackgroundMask: loadPNG("p4Background.png"),
            segFormerColorMap: loadPNG("segFormerMap.png"),
            nafnetDenoisedBase: loadPNG("nafnetBase.png"),
            recommendation: meta.recommendation,
            coverageStats: meta.coverageStats,
            timingLogs: meta.timingLogs,
            landscapeAutoGuarded: meta.landscapeAutoGuarded
        )
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        cache.setObject(loaded, forKey: url.path as NSString)
        return loaded
    }

    private func evictDiskCacheIfNeededLocked() {
        let fm = FileManager.default
        let root = diskCacheDirectory
        let limit = diskCacheLimitBytes
        guard let subdirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        for dir in subdirs {
            let vals = try? dir.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { continue }
            let size = directorySizeBytes(dir)
            let date = vals?.contentModificationDate ?? .distantPast
            entries.append((dir, date, size))
            total += size
        }

        guard total > limit else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard total > limit else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    // MARK: - Cached .mlmodelc Loader (.cpuAndGPU to avoid ANE hangs on M1 Max)

    private func loadCachedCoreMLModel(baseName: String) -> MLModel? {
        modelLock.lock()
        if let cached = loadedModels[baseName] {
            modelLock.unlock()
            return cached
        }
        modelLock.unlock()

        let fm = FileManager.default
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU

        var loaded: MLModel?
        if let compiledURL = ModelRegistry.resolveModelURL(fileName: "\(baseName).mlmodelc") {
            loaded = try? MLModel(contentsOf: compiledURL, configuration: config)
        } else if let packageURL = ModelRegistry.resolveModelURL(fileName: "\(baseName).mlpackage"),
                  let tempCompiled = try? MLModel.compileModel(at: packageURL) {
            let destURL = packageURL.deletingPathExtension().appendingPathExtension("mlmodelc")
            try? fm.removeItem(at: destURL)
            try? fm.copyItem(at: tempCompiled, to: destURL)
            let loadURL = fm.fileExists(atPath: destURL.path) ? destURL : tempCompiled
            loaded = try? MLModel(contentsOf: loadURL, configuration: config)
        }

        if let loaded {
            modelLock.lock()
            loadedModels[baseName] = loaded
            modelLock.unlock()
        }
        return loaded
    }

    // MARK: - Stage A: 4-Layer Priority Analysis

    public func analyze(
        url: URL,
        sourceImage: CIImage,
        settings: MLEnhanceSettings,
        mode: MLEnhanceRerunMode = .full,
        onProgress: (@Sendable (MLEnhanceProgressState) -> Void)? = nil
    ) async -> MLEnhanceAnalysis {
        if mode == .gradingOnly, let existing = cachedAnalysis(for: url) {
            let rec = existing.recommendation
            let logs = existing.timingLogs + ["調色重跑：沿用現有 4 層遮罩"]
            let updated = MLEnhanceAnalysis(
                p1SkinMask: existing.p1SkinMask,
                p2SubjectMask: existing.p2SubjectMask,
                p4DepthMap: existing.p4DepthMap,
                p3SkyRaw: existing.p3SkyRaw,
                p3SkyGuided: existing.p3SkyGuided,
                p3SkyFinal: existing.p3SkyFinal,
                p3FoliageRaw: existing.p3FoliageRaw,
                p3FoliageFinal: existing.p3FoliageFinal,
                p3WaterFinal: existing.p3WaterFinal,
                p3ArchFinal: existing.p3ArchFinal,
                p4BackgroundMask: existing.p4BackgroundMask,
                segFormerColorMap: existing.segFormerColorMap,
                nafnetDenoisedBase: existing.nafnetDenoisedBase,
                recommendation: rec,
                coverageStats: existing.coverageStats,
                timingLogs: logs,
                landscapeAutoGuarded: existing.landscapeAutoGuarded
            )
            cache.setObject(updated, forKey: url.path as NSString)
            diskIOQueue.async { self.persistAnalysisToDisk(updated, for: url) }
            return updated
        }

        let extent = sourceImage.extent
        guard !extent.isEmpty, !extent.isInfinite else {
            return MLEnhanceAnalysis()
        }

        var state = MLEnhanceProgressState(progress: 0.05, startTime: Date(), currentPhase: "初始化 ML 修圖管線...")
        onProgress?(state)

        let ctx = dedicatedCIContext
        let totalStart = CFAbsoluteTimeGetCurrent()
        Task { @MainActor in SystemPerformanceMonitor.shared.beginAppNpuWork() }
        defer {
            let elapsed = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000.0
            Task { @MainActor in SystemPerformanceMonitor.shared.endAppNpuWork(durationMs: elapsed) }
        }

        if mode == .postOnly, let existing = cachedAnalysis(for: url) {
            updateStep(&state, id: "p1", status: .skipped(reason: "僅重跑後製"))
            updateStep(&state, id: "p2", status: .skipped(reason: "僅重跑後製"))
            updateStep(&state, id: "p4", status: .skipped(reason: "僅重跑後製"))
            updateStep(&state, id: "p3", status: .skipped(reason: "僅重跑後製"))
            updateStep(&state, id: "rec", status: .skipped(reason: "僅重跑後製"))
            updateStep(&state, id: "s1", status: .running)
            state.progress = 0.6
            state.currentPhase = "執行 Stage 1 NAFNet 降噪..."
            onProgress?(state)

            let tS1 = CFAbsoluteTimeGetCurrent()
            let nafnetOut = await runNAFNetIfNeeded(sourceImage: sourceImage, strength: settings.denoiseStrength, context: ctx)
            let msS1 = (CFAbsoluteTimeGetCurrent() - tS1) * 1000.0
            updateStep(&state, id: "s1", status: nafnetOut != nil ? .done(ms: msS1) : .skipped(reason: "CoreML 降噪備援"))
            state.progress = 1.0
            onProgress?(state)

            let updated = MLEnhanceAnalysis(
                p1SkinMask: existing.p1SkinMask,
                p2SubjectMask: existing.p2SubjectMask,
                p4DepthMap: existing.p4DepthMap,
                p3SkyRaw: existing.p3SkyRaw,
                p3SkyGuided: existing.p3SkyGuided,
                p3SkyFinal: existing.p3SkyFinal,
                p3FoliageRaw: existing.p3FoliageRaw,
                p3FoliageFinal: existing.p3FoliageFinal,
                p3WaterFinal: existing.p3WaterFinal,
                p3ArchFinal: existing.p3ArchFinal,
                p4BackgroundMask: existing.p4BackgroundMask,
                segFormerColorMap: existing.segFormerColorMap,
                nafnetDenoisedBase: nafnetOut ?? existing.nafnetDenoisedBase,
                recommendation: existing.recommendation,
                coverageStats: existing.coverageStats,
                timingLogs: existing.timingLogs + [String(format: "Stage 1 後製重跑: %.0f ms", msS1)],
                landscapeAutoGuarded: existing.landscapeAutoGuarded
            )
            cache.setObject(updated, forKey: url.path as NSString)
            diskIOQueue.async { self.persistAnalysisToDisk(updated, for: url) }
            return updated
        }

        // Prepare working CGImage (~1024px) for CoreML & Vision
        let longEdge = max(extent.width, extent.height)
        let scale = longEdge > 1024.0 ? (1024.0 / longEdge) : 1.0
        let workingCI = scale < 0.999 ? sourceImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : sourceImage
        let workingExtent = workingCI.extent.integral
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard workingExtent.width > 4, workingExtent.height > 4,
              let workingCG = ctx.createCGImage(workingCI, from: workingExtent, format: .RGBA8, colorSpace: srgb) else {
            return MLEnhanceAnalysis()
        }

        var logs: [String] = []
        var coverage: [String: Double] = [:]

        // --- P1: FaceParsing (8ms fast pre-check via VNDetectFaceRectanglesRequest) ---
        updateStep(&state, id: "p1", status: .running)
        state.progress = 0.12
        state.currentPhase = "P1 · 偵測人臉與皮膚語意 (FaceParsing)..."
        onProgress?(state)

        let tP1 = CFAbsoluteTimeGetCurrent()
        let hasFace = await detectHasFacesFast(cgImage: workingCG)
        var p1SkinMask: CIImage? = nil
        if hasFace {
            p1SkinMask = await runP1FaceParsing(cgImage: workingCG, guidanceCI: workingCI, targetExtent: extent, context: ctx)
            let ms = (CFAbsoluteTimeGetCurrent() - tP1) * 1000.0
            updateStep(&state, id: "p1", status: p1SkinMask != nil ? .done(ms: ms) : .skipped(reason: "未檢出皮膚"))
            logs.append(String(format: "P1 FaceParsing: %.0f ms", ms))
        } else {
            updateStep(&state, id: "p1", status: .skipped(reason: "無人臉"))
            logs.append("P1 FaceParsing: 略過（無人臉）")
        }
        guard !Task.isCancelled else { return MLEnhanceAnalysis() }

        // --- P2: BiRefNet (RMBG-2-native-int8) ---
        updateStep(&state, id: "p2", status: .running)
        state.progress = 0.30
        state.currentPhase = "P2 · BiRefNet 髮絲級主體分割..."
        onProgress?(state)

        let tP2 = CFAbsoluteTimeGetCurrent()
        var p2SubjectMask = await runP2BiRefNet(cgImage: workingCG, targetExtent: extent)
        let msP2 = (CFAbsoluteTimeGetCurrent() - tP2) * 1000.0
        updateStep(&state, id: "p2", status: p2SubjectMask != nil ? .done(ms: msP2) : .skipped(reason: "無顯著主體"))
        logs.append(String(format: "P2 BiRefNet: %.0f ms", msP2))
        guard !Task.isCancelled else { return MLEnhanceAnalysis() }

        // --- P4: DepthAnythingV2Small (run BEFORE P3 so Depth can guide Sky gap fill) ---
        updateStep(&state, id: "p4", status: .running)
        state.progress = 0.50
        state.currentPhase = "P4 · DepthAnything 空間景深推論..."
        onProgress?(state)

        let tP4 = CFAbsoluteTimeGetCurrent()
        let p4DepthMap = await Task.detached(priority: .userInitiated) {
            DepthBlurEngine.estimateDepthMap(for: workingCI, context: ctx, cacheKey: url.path)
                .map { Self.fitMask($0, to: extent) }
        }.value
        let msP4 = (CFAbsoluteTimeGetCurrent() - tP4) * 1000.0
        updateStep(&state, id: "p4", status: p4DepthMap != nil ? .done(ms: msP4) : .skipped(reason: "無深度模型"))
        logs.append(String(format: "P4 DepthAnything: %.0f ms", msP4))
        guard !Task.isCancelled else { return MLEnhanceAnalysis() }

        // --- P3: SegFormerADE20K + Depth-guided 31px GuidedFilter ---
        updateStep(&state, id: "p3", status: .running)
        state.progress = 0.70
        state.currentPhase = "P3 · SegFormer 150 類場景與 31px 深度羽化..."
        onProgress?(state)

        let tP3 = CFAbsoluteTimeGetCurrent()
        let segResult = await runP3SegFormer(cgImage: workingCG, targetExtent: extent)

        // Fuse Sky with Depth (gap fill) + 31px MPSImageGuidedFilter
        let farDepthMask: CIImage? = p4DepthMap.map { Self.makeFarDepthMask(from: $0, extent: extent) }
        let p3SkyRaw = segResult.skyRaw
        var p3SkyGuided: CIImage? = nil
        if let skyRaw = p3SkyRaw {
            let fusedSky = Self.fuseSkyWithDepth(rawSky: skyRaw, farDepthMask: farDepthMask, sourceCI: workingCI, targetExtent: extent)
            p3SkyGuided = Self.refineWithGuidedFilter(
                coarseMask: fusedSky,
                guidanceImage: workingCI,
                kernelDiameter: 31,
                epsilon: 0.0002,
                context: ctx,
                device: metalDevice,
                queue: commandQueue
            ).map { Self.fitMask($0, to: extent) } ?? fusedSky
        }

        let p3FoliageRaw = segResult.foliageRaw
        let p3FoliageGuided: CIImage? = p3FoliageRaw.map { raw in
            Self.refineWithGuidedFilter(
                coarseMask: raw,
                guidanceImage: workingCI,
                kernelDiameter: 31,
                epsilon: 0.0002,
                context: ctx,
                device: metalDevice,
                queue: commandQueue
            ).map { Self.fitMask($0, to: extent) } ?? raw
        }
        let p3WaterGuided: CIImage? = segResult.waterRaw.map { raw in
            Self.refineWithGuidedFilter(
                coarseMask: raw,
                guidanceImage: workingCI,
                kernelDiameter: 31,
                epsilon: 0.0002,
                context: ctx,
                device: metalDevice,
                queue: commandQueue
            ).map { Self.fitMask($0, to: extent) } ?? raw
        }
        let p3ArchGuided: CIImage? = segResult.archRaw.map { raw in
            Self.refineWithGuidedFilter(
                coarseMask: raw,
                guidanceImage: workingCI,
                kernelDiameter: 31,
                epsilon: 0.0002,
                context: ctx,
                device: metalDevice,
                queue: commandQueue
            ).map { Self.fitMask($0, to: extent) } ?? raw
        }

        // Anti-Overcut Guard 1: Depth + Sky Semantic Gate on P2 Subject
        if let subj = p2SubjectMask, let sky = p3SkyRaw, let far = farDepthMask {
            p2SubjectMask = Self.subtractProduct(from: subj, maskA: sky, maskB: far, extent: extent)
        }

        // Anti-Overcut Guard 2: Landscape Auto-Guard (no face + P2 coverage > 55% -> clear subject)
        var landscapeAutoGuarded = false
        if p1SkinMask == nil, let subj = p2SubjectMask {
            let p2Cov = Self.measureMaskCoverage(subj, context: ctx)
            if p2Cov > 0.55 {
                p2SubjectMask = nil
                landscapeAutoGuarded = true
                logs.append(String(format: "P2 風景自動保護觸發 (覆蓋 %.0f%% > 55%%)", p2Cov * 100.0))
            }
        }

        // Anti-Overcut Guard 3: Soft 6px feather subtraction of P2 from P3 landscape masks
        let softSubj6px: CIImage? = (settings.subtractSubjectFromLandscape ? p2SubjectMask : nil).map {
            Self.fitMask($0, to: workingExtent)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 6.0)
                .cropped(to: workingExtent)
        }.map { Self.fitMask($0, to: extent) }

        let p3SkyFinal = p3SkyGuided.map { s in
            softSubj6px.map { Self.subtractMask(s, subtract: $0, extent: extent) } ?? s
        }
        let p3FoliageFinal = p3FoliageGuided.map { f in
            softSubj6px.map { Self.subtractMask(f, subtract: $0, extent: extent) } ?? f
        }
        let p3WaterFinal = p3WaterGuided.map { w in
            softSubj6px.map { Self.subtractMask(w, subtract: $0, extent: extent) } ?? w
        }
        let p3ArchFinal = p3ArchGuided.map { a in
            softSubj6px.map { Self.subtractMask(a, subtract: $0, extent: extent) } ?? a
        }

        // P4 Background Mask: invert P2 subject (or far depth fallback)
        let p4BackgroundMask: CIImage? = {
            if let subj = p2SubjectMask {
                return Self.invertMask(subj, extent: extent)
            }
            return farDepthMask
        }()

        let msP3 = (CFAbsoluteTimeGetCurrent() - tP3) * 1000.0
        updateStep(&state, id: "p3", status: .done(ms: msP3))
        logs.append(String(format: "P3 SegFormer + 31px GuidedFilter: %.0f ms", msP3))
        guard !Task.isCancelled else { return MLEnhanceAnalysis() }

        // Measure coverage percentages
        if let m = p1SkinMask { coverage["P1 皮膚"] = Self.measureMaskCoverage(m, context: ctx) * 100.0 }
        if let m = p2SubjectMask { coverage["P2 主體"] = Self.measureMaskCoverage(m, context: ctx) * 100.0 }
        if let m = p3SkyFinal { coverage["P3 天空"] = Self.measureMaskCoverage(m, context: ctx) * 100.0 }
        if let m = p3FoliageFinal { coverage["P3 草地"] = Self.measureMaskCoverage(m, context: ctx) * 100.0 }
        if let m = p4BackgroundMask { coverage["P4 背景"] = Self.measureMaskCoverage(m, context: ctx) * 100.0 }

        // --- Photometric Auto-Recommendation (<15 ms) ---
        updateStep(&state, id: "rec", status: .running)
        state.progress = 0.85
        state.currentPhase = "計算分區光度自適應建議..."
        onProgress?(state)

        let tRec = CFAbsoluteTimeGetCurrent()
        let recommendation = Self.computeAutoRecommendation(
            sourceCI: workingCI,
            skinMask: p1SkinMask,
            subjectMask: p2SubjectMask,
            backgroundMask: p4BackgroundMask,
            skyMask: p3SkyFinal,
            foliageMask: p3FoliageFinal,
            context: ctx
        )
        let msRec = (CFAbsoluteTimeGetCurrent() - tRec) * 1000.0
        updateStep(&state, id: "rec", status: .done(ms: msRec))
        logs.append(String(format: "光度自適應建議: %.1f ms", msRec))

        // --- Stage 1: NAFNet Denoise (if strength > 0 or recommended > 0) ---
        updateStep(&state, id: "s1", status: .running)
        state.progress = 0.92
        state.currentPhase = "Stage 1 · 評估與執行 NAFNet 降噪..."
        onProgress?(state)

        let tS1 = CFAbsoluteTimeGetCurrent()
        let targetDenoise = max(settings.denoiseStrength, recommendation.denoiseStrength)
        let nafnetBase = await runNAFNetIfNeeded(sourceImage: sourceImage, strength: targetDenoise, context: ctx)
        let msS1 = (CFAbsoluteTimeGetCurrent() - tS1) * 1000.0
        updateStep(&state, id: "s1", status: nafnetBase != nil ? .done(ms: msS1) : .skipped(reason: targetDenoise <= 0.01 ? "ISO 乾淨無需降噪" : "使用 CoreImage 降噪"))

        state.progress = 1.0
        state.currentPhase = "ML 修圖分析完成"
        onProgress?(state)

        let analysis = MLEnhanceAnalysis(
            p1SkinMask: p1SkinMask?.insertingIntermediate(cache: true),
            p2SubjectMask: p2SubjectMask?.insertingIntermediate(cache: true),
            p4DepthMap: p4DepthMap?.insertingIntermediate(cache: true),
            p3SkyRaw: p3SkyRaw?.insertingIntermediate(cache: true),
            p3SkyGuided: p3SkyGuided?.insertingIntermediate(cache: true),
            p3SkyFinal: p3SkyFinal?.insertingIntermediate(cache: true),
            p3FoliageRaw: p3FoliageRaw?.insertingIntermediate(cache: true),
            p3FoliageFinal: p3FoliageFinal?.insertingIntermediate(cache: true),
            p3WaterFinal: p3WaterFinal?.insertingIntermediate(cache: true),
            p3ArchFinal: p3ArchFinal?.insertingIntermediate(cache: true),
            p4BackgroundMask: p4BackgroundMask?.insertingIntermediate(cache: true),
            segFormerColorMap: segResult.colorMap?.insertingIntermediate(cache: true),
            nafnetDenoisedBase: nafnetBase?.insertingIntermediate(cache: true),
            recommendation: recommendation,
            coverageStats: coverage,
            timingLogs: logs,
            landscapeAutoGuarded: landscapeAutoGuarded
        )
        cache.setObject(analysis, forKey: url.path as NSString)
        diskIOQueue.async { self.persistAnalysisToDisk(analysis, for: url) }
        return analysis
    }

    private func updateStep(_ state: inout MLEnhanceProgressState, id: String, status: MLEnhanceStepStatus) {
        if let idx = state.steps.firstIndex(where: { $0.id == id }) {
            state.steps[idx].status = status
        }
    }

    // MARK: - Stage A Individual Model Runners

    private func detectHasFacesFast(cgImage: CGImage) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let req = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([req])
            return !(req.results ?? []).isEmpty
        }.value
    }

    private func runP1FaceParsing(
        cgImage: CGImage,
        guidanceCI: CIImage,
        targetExtent: CGRect,
        context: CIContext
    ) async -> CIImage? {
        await Task.detached(priority: .userInitiated) {
            if let model = self.loadCachedCoreMLModel(baseName: "FaceParsing"),
               let inputName = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key,
               let pb = Self.makeBGRAPixelBuffer(from: cgImage, width: 512, height: 512),
               let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)]),
               let out = try? model.prediction(from: provider),
               let arr = out.featureValue(for: "argmax_out")?.multiArrayValue
                    ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first {
                // CelebAMask-HQ skin classes {1 (skin), 10 (nose), 14 (neck)}
                if let maskCI = Self.skinMaskFromArgmax(arr) {
                    let refined = Self.refineWithGuidedFilter(
                        coarseMask: maskCI,
                        guidanceImage: guidanceCI,
                        kernelDiameter: 11,
                        epsilon: 0.0005,
                        context: context,
                        device: self.metalDevice,
                        queue: self.commandQueue
                    ) ?? maskCI
                    return Self.fitMask(refined, to: targetExtent)
                }
            }
            // Fallback: Vision Face Landmarks excluding eyes & lips
            let req = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([req])
            guard let faces = req.results, !faces.isEmpty else { return nil }
            let w = cgImage.width, h = cgImage.height
            guard let gCtx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            gCtx.setFillColor(gray: 0, alpha: 1)
            gCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for face in faces {
                let bb = face.boundingBox
                let fr = CGRect(x: bb.minX * CGFloat(w), y: bb.minY * CGFloat(h), width: bb.width * CGFloat(w), height: bb.height * CGFloat(h))
                gCtx.setFillColor(gray: 1, alpha: 1)
                gCtx.fillEllipse(in: fr.insetBy(dx: fr.width * 0.08, dy: fr.height * 0.04))
                gCtx.setFillColor(gray: 0, alpha: 1)
                for reg in [face.landmarks?.leftEye, face.landmarks?.rightEye, face.landmarks?.outerLips, face.landmarks?.innerLips] {
                    guard let reg, reg.pointCount >= 3 else { continue }
                    gCtx.beginPath()
                    for (i, pt) in reg.normalizedPoints.enumerated() {
                        let p = CGPoint(x: fr.minX + pt.x * fr.width, y: fr.minY + pt.y * fr.height)
                        if i == 0 { gCtx.move(to: p) } else { gCtx.addLine(to: p) }
                    }
                    gCtx.closePath()
                    gCtx.fillPath()
                }
            }
            guard let cg = gCtx.makeImage() else { return nil }
            let coarse = CIImage(cgImage: cg)
            let refined = Self.refineWithGuidedFilter(
                coarseMask: coarse,
                guidanceImage: guidanceCI,
                kernelDiameter: 11,
                epsilon: 0.0005,
                context: context,
                device: self.metalDevice,
                queue: self.commandQueue
            ) ?? coarse
            return Self.fitMask(refined, to: targetExtent)
        }.value
    }

    private func runP2BiRefNet(cgImage: CGImage, targetExtent: CGRect) async -> CIImage? {
        await Task.detached(priority: .userInitiated) {
            if let model = self.loadCachedCoreMLModel(baseName: "RMBG-2-native-int8"),
               let inputName = model.modelDescription.inputDescriptionsByName.first?.key,
               let arr = Self.makeImageNetFloat16NCHW(from: cgImage, width: 1024, height: 1024),
               let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)]),
               let out = try? model.prediction(from: provider),
               let outArr = out.featureValue(for: "output_3")?.multiArrayValue
                    ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first,
               let maskCI = Self.alphaMaskFromFloat16Array(outArr) {
                return Self.fitMask(maskCI, to: targetExtent)
            }
            // Fallback: Vision foreground mask
            let req = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            if let _ = try? handler.perform([req]),
               let obs = req.results?.first, !obs.allInstances.isEmpty,
               let buf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
                return Self.fitMask(CIImage(cvPixelBuffer: buf), to: targetExtent)
            }
            return nil
        }.value
    }

    private struct SegFormerOutputs {
        var skyRaw: CIImage?
        var foliageRaw: CIImage?
        var waterRaw: CIImage?
        var archRaw: CIImage?
        var colorMap: CIImage?
    }

    private func runP3SegFormer(cgImage: CGImage, targetExtent: CGRect) async -> SegFormerOutputs {
        await Task.detached(priority: .userInitiated) {
            guard let model = self.loadCachedCoreMLModel(baseName: "SegFormerADE20K"),
                  let inputName = model.modelDescription.inputDescriptionsByName.first?.key,
                  let arr = Self.makeImageNetFloat16NCHW(from: cgImage, width: 512, height: 512),
                  let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)]),
                  let out = try? model.prediction(from: provider),
                  let classArr = out.featureValue(for: "class_ids")?.multiArrayValue
                    ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
                return SegFormerOutputs()
            }
            return Self.decodeADE20KClasses(classArr, targetExtent: targetExtent)
        }.value
    }

    private func runNAFNetIfNeeded(sourceImage: CIImage, strength: Double, context: CIContext) async -> CIImage? {
        guard strength > 0.01 else { return nil }
        return await Task.detached(priority: .utility) {
            guard let model = self.loadCachedCoreMLModel(baseName: "NAFNet"),
                  let inputEntry = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image }),
                  let constraint = inputEntry.value.imageConstraint else {
                return nil
            }
            let w = constraint.pixelsWide, h = constraint.pixelsHigh
            guard w > 0, h > 0 else { return nil }
            let extent = sourceImage.extent
            let sx = CGFloat(w) / max(1, extent.width)
            let sy = CGFloat(h) / max(1, extent.height)
            let resized = sourceImage.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pb else { return nil }
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            context.render(resized, to: pb, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: cs)
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputEntry.key: MLFeatureValue(pixelBuffer: pb)]),
                  let out = try? model.prediction(from: provider),
                  let outPB = out.featureNames.compactMap({ out.featureValue(for: $0)?.imageBufferValue }).first else {
                return nil
            }
            return Self.fitMask(CIImage(cvPixelBuffer: outPB), to: extent)
        }.value
    }

    // MARK: - Photometric Auto-Recommendation (< 15 ms)

    public static func computeAutoRecommendation(
        sourceCI: CIImage,
        skinMask: CIImage?,
        subjectMask: CIImage?,
        backgroundMask: CIImage?,
        skyMask: CIImage?,
        foliageMask: CIImage?,
        context: CIContext
    ) -> MLAutoRecommendation {
        let size = 256
        let extent = sourceCI.extent
        let sx = CGFloat(size) / max(1, extent.width)
        let sy = CGFloat(size) / max(1, extent.height)
        let normOrigin = CGAffineTransform(translationX: -extent.minX, y: -extent.minY).scaledBy(x: sx, y: sy)
        let smallImg = sourceCI.transformed(by: normOrigin)
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        context.render(smallImg, toBitmap: &rgba, rowBytes: size * 4, bounds: bounds, format: .RGBA8, colorSpace: cs)

        func renderMaskBytes(_ m: CIImage?) -> [UInt8]? {
            guard let m else { return nil }
            let fitted = fitMask(m, to: extent).transformed(by: normOrigin)
            var rgbaMask = [UInt8](repeating: 0, count: size * size * 4)
            context.render(fitted, toBitmap: &rgbaMask, rowBytes: size * 4, bounds: bounds, format: .RGBA8, colorSpace: cs)
            var out = [UInt8](repeating: 0, count: size * size)
            for i in 0..<(size * size) {
                out[i] = rgbaMask[i * 4]
            }
            return out
        }

        let skinBuf = renderMaskBytes(skinMask)
        let subjBuf = renderMaskBytes(subjectMask)
        let bgBuf = renderMaskBytes(backgroundMask)
        let skyBuf = renderMaskBytes(skyMask)
        let folBuf = renderMaskBytes(foliageMask)

        let n = size * size
        var skinCount = 0, skinOil = 0, skinRedSum = 0.0, skinLumaSum = 0.0
        var subjCount = 0, subjLumaSum = 0.0
        var bgCount = 0, bgLumaSum = 0.0
        var skyCount = 0, skyWhite = 0, skySatSum = 0.0
        var folCount = 0, folYellow = 0, folSatSum = 0.0
        var nonSkinCount = 0, nonSkinSatSum = 0.0
        var residuals: [Double] = []
        residuals.reserveCapacity(4096)

        for i in 0..<n {
            let p = i * 4
            let r = Double(rgba[p]) / 255.0
            let g = Double(rgba[p + 1]) / 255.0
            let b = Double(rgba[p + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let sat = maxC > 0.001 ? (maxC - minC) / maxC : 0.0

            let isSkin = (skinBuf?[i] ?? 0) > 100
            if isSkin {
                skinCount += 1
                skinLumaSum += luma
                skinRedSum += max(0.0, r - g)
                if luma > 0.82 { skinOil += 1 }
            } else {
                nonSkinCount += 1
                nonSkinSatSum += sat
            }
            if (subjBuf?[i] ?? 0) > 100 {
                subjCount += 1
                subjLumaSum += luma
            }
            if (bgBuf?[i] ?? 0) > 100 {
                bgCount += 1
                bgLumaSum += luma
            }
            if (skyBuf?[i] ?? 0) > 100 {
                skyCount += 1
                skySatSum += sat
                if luma > 0.90 { skyWhite += 1 }
            }
            if (folBuf?[i] ?? 0) > 100 {
                folCount += 1
                folSatSum += sat
                if r > 0.95 * g && g > b { folYellow += 1 }
            }

            // Flat-pixel Laplacian noise MAD (every 2nd interior pixel)
            let x = i % size, y = i / size
            if (x & 1) == 0 && (y & 1) == 0 && x > 0 && x < size - 1 && y > 0 && y < size - 1 {
                let lR = Double(rgba[(i + 1) * 4 + 1]) / 255.0
                let lL = Double(rgba[(i - 1) * 4 + 1]) / 255.0
                let lD = Double(rgba[(i + size) * 4 + 1]) / 255.0
                let lU = Double(rgba[(i - size) * 4 + 1]) / 255.0
                if abs(lR - lL) < 0.04 && abs(lD - lU) < 0.04 {
                    residuals.append(abs(g - 0.25 * (lR + lL + lD + lU)))
                }
            }
        }

        var parts: [String] = []

        // 1. P1 Skin Refine
        var skinRefine = 0.0
        if skinCount > 20 {
            let oilRatio = Double(skinOil) / Double(skinCount)
            let redness = skinRedSum / Double(skinCount)
            let dullness = max(0.0, 0.45 - skinLumaSum / Double(skinCount))
            skinRefine = min(0.75, max(0.18, oilRatio * 1.4 + redness * 2.2 + dullness * 1.2))
            parts.append(String(format: "人臉膚色精修 %.0f%%", skinRefine * 100))
        }

        // 2. P2 Subject EV & P4 Background Dim
        var subjectEV = 0.0
        var bgDim = 0.0
        if subjCount > 40 && bgCount > 40 {
            let meanSubj = subjLumaSum / Double(subjCount)
            let meanBg = bgLumaSum / Double(bgCount)
            let deltaEV = log2(max(0.05, meanSubj) / max(0.05, meanBg))
            if deltaEV < -0.25 {
                subjectEV = min(0.70, max(0.15, -deltaEV * 0.45))
                parts.append(String(format: "逆光主體提亮 %+.2f EV", subjectEV))
            } else {
                subjectEV = min(0.15, max(0.05, 0.12 - deltaEV * 0.05))
            }
            if meanBg > 0.45 {
                bgDim = min(0.55, max(0.20, (meanBg - 0.35) * 1.2))
            } else if meanBg < 0.25 {
                bgDim = 0.05
            } else {
                bgDim = 0.18
            }
        }

        // 3. P3 Sky Boost
        var skyBoost = 0.0
        if skyCount > 40 {
            let whiteFrac = Double(skyWhite) / Double(skyCount)
            let meanSat = skySatSum / Double(skyCount)
            if whiteFrac > 0.55 {
                skyBoost = 0.08
                parts.append("逆光天空保護 8%")
            } else if meanSat > 0.42 {
                skyBoost = 0.25
                parts.append("晴天藍天微調 25%")
            } else {
                skyBoost = min(0.85, max(0.45, 0.72 - meanSat * 0.6))
                parts.append(String(format: "天空增強 %.0f%%", skyBoost * 100))
            }
        }

        // 4. P3 Foliage Boost
        var foliageBoost = 0.0
        if folCount > 40 {
            let yellowFrac = Double(folYellow) / Double(folCount)
            let meanSat = folSatSum / Double(folCount)
            foliageBoost = min(0.80, max(0.28, 0.42 + yellowFrac * 0.45 - meanSat * 0.25))
            parts.append(String(format: "植栽鮮綠 %.0f%%", foliageBoost * 100))
        }

        // 5. Landscape Vibrance
        let nonSkinSat = nonSkinCount > 0 ? nonSkinSatSum / Double(nonSkinCount) : 0.3
        let landscapeVibrance: Double = nonSkinSat < 0.22
            ? min(0.38, max(0.12, (0.28 - nonSkinSat) * 2.2))
            : (nonSkinSat > 0.45 ? 0.0 : 0.10)

        // 6. NAFNet Denoise Strength (Laplacian MAD)
        var denoise = 0.0
        if residuals.count > 20 {
            residuals.sort()
            let mad = residuals[residuals.count / 2]
            if mad > 0.008 {
                denoise = min(0.40, max(0.12, (mad - 0.008) * 18.0))
                parts.append(String(format: "降噪 %.0f%%", denoise * 100))
            }
        }

        let summary = parts.isEmpty ? "光比均衡，已套用輕量語意最佳化" : parts.joined(separator: " · ")
        return MLAutoRecommendation(
            skinRefine: skinRefine,
            subjectRelativeEV: subjectEV,
            skyBoost: skyBoost,
            foliageBoost: foliageBoost,
            backgroundDim: bgDim,
            landscapeVibrance: landscapeVibrance,
            denoiseStrength: denoise,
            diagnosisSummary: summary
        )
    }

    // MARK: - Stage B: 60fps 3-Stage ISP Pipeline

    public func apply(
        to image: CIImage,
        settings: MLEnhanceSettings,
        analysis: MLEnhanceAnalysis?,
        debugOverlay: MLEnhanceDebugOverlay = .none
    ) -> CIImage {
        guard settings.enabled else { return image }
        let extent = image.extent

        if debugOverlay == .stage0 { return image }

        // Stage 1: NAFNet-W32 Denoise (capped at 45%) or CoreImage CINoiseReduction fallback
        var stage1 = image
        let effDenoise = min(0.45, max(0.0, settings.denoiseStrength))
        if effDenoise > 0.005 {
            if let nafnet = analysis?.nafnetDenoisedBase {
                let fitted = Self.fitMask(nafnet, to: extent)
                let dissolve = CIFilter.dissolveTransition()
                dissolve.inputImage = image
                dissolve.targetImage = fitted
                dissolve.time = Float(effDenoise)
                if let out = dissolve.outputImage?.cropped(to: extent) { stage1 = out }
            } else if let nr = CIFilter(name: "CINoiseReduction", parameters: [
                kCIInputImageKey: image,
                "inputNoiseLevel": 0.004 + effDenoise * 0.032,
                "inputSharpness": 0.55 + (1.0 - effDenoise) * 0.35
            ])?.outputImage?.cropped(to: extent) {
                stage1 = nr
            }
        }
        if debugOverlay == .stage1 { return stage1 }

        // Stage 2: Priority Semantic Grading (P4 -> P3 Partition of Unity -> Vibrance -> P2 -> P1)
        var stage2 = stage1

        // P4 Background Relative Dim (exclude luma > 0.88 highlights so sun stays bright)
        if settings.backgroundDim > 0.005, let bgRaw = analysis?.p4BackgroundMask {
            let bgMask = Self.excludeHighlightsMask(Self.fitMask(bgRaw, to: extent), image: stage2, threshold: 0.88, extent: extent)
            var dimmed = stage2
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = dimmed
            exp.ev = Float(-0.65 * settings.backgroundDim)
            if let out = exp.outputImage { dimmed = out }
            let vib = CIFilter.vibrance()
            vib.inputImage = dimmed
            vib.amount = Float(-0.10 * settings.backgroundDim)
            if let out = vib.outputImage { dimmed = out }

            let blend = CIFilter.blendWithMask()
            blend.inputImage = dimmed
            blend.backgroundImage = stage2
            blend.maskImage = bgMask
            if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
        }

        // P3 Partition-of-Unity 17³ Semantic 3D LUTs
        let lutStrength = min(1.2, max(0.0, settings.lutStrength))
        if lutStrength > 0.005 {
            let lutBase = stage2
            var accWeight = CIImage(color: .black).cropped(to: extent)

            if settings.skyBoost > 0.005, let skyMask = analysis?.p3SkyFinal {
                let skyFitted = Self.fitMask(skyMask, to: extent)
                let effMask = Self.partitionMask(skyFitted, accWeight: accWeight, extent: extent)
                let skyGraded = applySemantic3DLUT(
                    kind: .sky,
                    strength: settings.skyBoost * lutStrength,
                    to: lutBase
                )
                let blend = CIFilter.blendWithMask()
                blend.inputImage = skyGraded
                blend.backgroundImage = stage2
                blend.maskImage = effMask
                if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
                accWeight = Self.accumulateWeight(accWeight, add: effMask, extent: extent)
            }

            if settings.foliageBoost > 0.005, let folMask = analysis?.p3FoliageFinal {
                let folFitted = Self.fitMask(folMask, to: extent)
                let effMask = Self.partitionMask(folFitted, accWeight: accWeight, extent: extent)
                let folGraded = applySemantic3DLUT(
                    kind: .foliage,
                    strength: settings.foliageBoost * lutStrength,
                    to: lutBase
                )
                let blend = CIFilter.blendWithMask()
                blend.inputImage = folGraded
                blend.backgroundImage = stage2
                blend.maskImage = effMask
                if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
                accWeight = Self.accumulateWeight(accWeight, add: effMask, extent: extent)
            }
            _ = accWeight
        }

        // Landscape Vibrance (70% P1 Skin Protection)
        if abs(settings.landscapeVibrance) > 0.005 {
            let beforeVib = stage2
            let vib = CIFilter.vibrance()
            vib.inputImage = stage2
            vib.amount = Float(settings.landscapeVibrance * 0.65)
            if let out = vib.outputImage { stage2 = out }

            if let skinRaw = analysis?.p1SkinMask {
                let skin = Self.fitMask(skinRaw, to: extent)
                let protect = skin.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.70, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.70, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.70, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                ])
                let blend = CIFilter.blendWithMask()
                blend.inputImage = beforeVib
                blend.backgroundImage = stage2
                blend.maskImage = protect
                if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
            }
        }

        // P2 Subject Relative EV
        if abs(settings.subjectRelativeEV) > 0.005, let subjRaw = analysis?.p2SubjectMask {
            let subjMask = Self.fitMask(subjRaw, to: extent)
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = stage2
            exp.ev = Float(max(-1.0, min(1.0, settings.subjectRelativeEV)))
            if let lifted = exp.outputImage {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = lifted
                blend.backgroundImage = stage2
                blend.maskImage = subjMask
                if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
            }
        }

        // P1 Skin Refine (oil highlight control + subtle redness balance + warm midtone glow)
        if settings.skinRefine > 0.005, let skinRaw = analysis?.p1SkinMask {
            let t = min(1.0, max(0.0, settings.skinRefine))
            let skinMask = Self.fitMask(skinRaw, to: extent)
            var skinGraded = stage2

            let srgbIn = CIFilter.linearToSRGBToneCurve()
            srgbIn.inputImage = skinGraded
            skinGraded = srgbIn.outputImage ?? skinGraded

            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = skinGraded
            hs.highlightAmount = Float(max(0.25, 1.0 - 0.14 * t))
            hs.shadowAmount = Float(0.05 * t)
            if let out = hs.outputImage { skinGraded = out }

            let cR = 0.08 * t, cG = 0.02 * t, cB = -0.07 * t
            if let poly = CIFilter(name: "CIColorPolynomial", parameters: [
                kCIInputImageKey: skinGraded,
                "inputRedCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cR), z: CGFloat(-cR), w: 0),
                "inputGreenCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cG), z: CGFloat(-cG), w: 0),
                "inputBlueCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cB), z: CGFloat(-cB), w: 0),
                "inputAlphaCoefficients": CIVector(x: 0, y: 1, z: 0, w: 0)
            ])?.outputImage {
                skinGraded = poly
            }

            let srgbOut = CIFilter.sRGBToneCurveToLinear()
            srgbOut.inputImage = skinGraded
            skinGraded = (srgbOut.outputImage ?? skinGraded).cropped(to: extent)

            let blend = CIFilter.blendWithMask()
            blend.inputImage = skinGraded
            blend.backgroundImage = stage2
            blend.maskImage = skinMask
            if let out = blend.outputImage?.cropped(to: extent) { stage2 = out }
        }

        if debugOverlay == .stage2 { return stage2 }

        // Stage 3: Halo-Free Sharpen (CISharpenLuminance + micro CIUnsharpMask)
        var stage3 = stage2
        let sharp = min(1.0, max(0.0, settings.sharpenStrength))
        if sharp > 0.005 {
            let lumSharp = CIFilter.sharpenLuminance()
            lumSharp.inputImage = stage3
            lumSharp.sharpness = Float(sharp * 0.75)
            lumSharp.radius = 1.15
            if let out = lumSharp.outputImage?.cropped(to: extent) { stage3 = out }

            let unsharp = CIFilter.unsharpMask()
            unsharp.inputImage = stage3
            unsharp.intensity = Float(sharp * 0.28)
            unsharp.radius = 2.2
            if let out = unsharp.outputImage?.cropped(to: extent) { stage3 = out }
        }
        if debugOverlay == .stage3 || debugOverlay == .none { return stage3 }

        // Debug Overlay Visualization
        return renderDebugOverlay(debugOverlay, baseImage: stage3, analysis: analysis, overlayOnOriginal: settings.overlayOnOriginal, extent: extent)
    }

    // MARK: - 17³ Semantic 3D LUTs (Sky with White Protect & Defringe, Foliage)

    private enum SemanticLUTKind: String {
        case sky, foliage
    }

    private func applySemantic3DLUT(kind: SemanticLUTKind, strength: Double, to image: CIImage) -> CIImage {
        let s = min(1.2, max(0.0, strength))
        let bucket = Int((s * 20).rounded())
        let key = "\(kind.rawValue)_\(bucket)"
        let dim = 17

        lutLock.lock()
        var cubeData = lutCache[key]
        lutLock.unlock()

        if cubeData == nil {
            let q = Double(bucket) / 20.0
            var floats = [Float]()
            floats.reserveCapacity(dim * dim * dim * 4)
            let denom = Float(dim - 1)
            for bi in 0..<dim {
                let b = Float(bi) / denom
                for gi in 0..<dim {
                    let g = Float(gi) / denom
                    for ri in 0..<dim {
                        let r = Float(ri) / denom
                        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        var sr = r, sg = g, sb = b
                        switch kind {
                        case .sky:
                            let whiteProtect = max(0.0, min(1.0, (0.96 - luma) / 0.18))
                            let chroma = max(r, max(g, b)) - min(r, min(g, b))
                            let chromaWeight = max(0.25, min(1.0, chroma * 2.5 + 0.25))
                            let w = Float(q) * whiteProtect * chromaWeight
                            sb = min(1.0, b + 0.11 * w)
                            sg = max(0.0, g + 0.01 * w)
                            sr = max(0.0, r - 0.09 * w)
                            // Suppress purple fringe where R and B exceed G
                            if sr > sg && sb > sg {
                                sr = min(sr, sg + (sb - sg) * 0.35)
                            }
                        case .foliage:
                            let w = Float(q)
                            sg = min(1.0, g + 0.09 * w * (1.0 - g * 0.4))
                            sr = max(0.0, r - 0.05 * w)
                            sb = max(0.0, b - 0.03 * w)
                        }
                        floats.append(sr)
                        floats.append(sg)
                        floats.append(sb)
                        floats.append(1.0)
                    }
                }
            }
            let built = floats.withUnsafeBufferPointer { Data(buffer: $0) }
            lutLock.lock()
            lutCache[key] = built
            lutLock.unlock()
            cubeData = built
        }

        guard let data = cubeData,
              let filter = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                kCIInputImageKey: image,
                "inputCubeDimension": dim,
                "inputCubeData": data,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
              ])?.outputImage else {
            return image
        }
        return filter.cropped(to: image.extent)
    }

    // MARK: - Debug Overlay Renderer

    private static func overlayColor(for mode: MLEnhanceDebugOverlay) -> CIColor {
        switch mode {
        case .p1Skin: return CIColor(red: 1.0, green: 0.35, blue: 0.55, alpha: 1)
        case .p2Subject: return CIColor(red: 1.0, green: 0.55, blue: 0.15, alpha: 1)
        case .p3SkyRaw: return CIColor(red: 0.2, green: 0.7, blue: 1.0, alpha: 1)
        case .p3SkyGuided: return CIColor(red: 0.1, green: 0.85, blue: 1.0, alpha: 1)
        case .p3SkyFinal: return CIColor(red: 0.15, green: 0.5, blue: 1.0, alpha: 1)
        case .p3FoliageRaw: return CIColor(red: 0.35, green: 0.9, blue: 0.35, alpha: 1)
        case .p3FoliageFinal: return CIColor(red: 0.15, green: 0.85, blue: 0.3, alpha: 1)
        case .p3WaterFinal: return CIColor(red: 0.1, green: 0.85, blue: 0.85, alpha: 1)
        case .p3ArchFinal: return CIColor(red: 0.95, green: 0.6, blue: 0.2, alpha: 1)
        case .p4Background: return CIColor(red: 0.65, green: 0.35, blue: 1.0, alpha: 1)
        case .p4Depth: return CIColor(red: 0.95, green: 0.85, blue: 0.25, alpha: 1)
        default: return .white
        }
    }

    public func renderDebugThumbnail(
        for overlay: MLEnhanceDebugOverlay,
        analysis: MLEnhanceAnalysis,
        maxEdge: CGFloat = 140
    ) -> NSImage? {
        if let cached = analysis.cachedThumbnail(for: overlay) {
            return cached
        }
        guard let raw = analysis.maskImage(for: overlay),
              raw.extent.width > 0, raw.extent.height > 0 else {
            return nil
        }
        let scale = min(1.0, maxEdge / max(raw.extent.width, raw.extent.height))
        let norm = CGAffineTransform(translationX: -raw.extent.minX, y: -raw.extent.minY)
            .scaledBy(x: scale, y: scale)
        let scaled = raw.transformed(by: norm)
        let targetRect = CGRect(
            x: 0,
            y: 0,
            width: max(1, floor(scaled.extent.width)),
            height: max(1, floor(scaled.extent.height))
        )
        let output: CIImage
        if overlay == .segFormerMap || overlay == .p4Depth {
            output = scaled.cropped(to: targetRect)
        } else {
            let bg = CIImage(color: CIColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1.0)).cropped(to: targetRect)
            let tinted = CIImage(color: Self.overlayColor(for: overlay)).cropped(to: targetRect)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = tinted
            blend.backgroundImage = bg
            blend.maskImage = scaled.cropped(to: targetRect)
            output = blend.outputImage?.cropped(to: targetRect) ?? bg
        }
        guard let cg = dedicatedCIContext.createCGImage(output, from: targetRect) else { return nil }
        let img = NSImage(cgImage: cg, size: targetRect.size)
        analysis.storeThumbnail(img, for: overlay)
        return img
    }

    private func renderDebugOverlay(
        _ mode: MLEnhanceDebugOverlay,
        baseImage: CIImage,
        analysis: MLEnhanceAnalysis?,
        overlayOnOriginal: Bool,
        extent: CGRect
    ) -> CIImage {
        if mode == .segFormerMap, let map = analysis?.segFormerColorMap {
            let fitted = Self.fitMask(map, to: extent)
            if overlayOnOriginal {
                let alphaMap = fitted.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.55)
                ])
                return alphaMap.composited(over: baseImage).cropped(to: extent)
            }
            return fitted
        }

        let maskOpt = analysis?.maskImage(for: mode)
        let tint = Self.overlayColor(for: mode)

        guard let mask = maskOpt else {
            return overlayOnOriginal ? baseImage : CIImage(color: .black).cropped(to: extent)
        }
        let fitted = Self.fitMask(mask, to: extent)
        if !overlayOnOriginal {
            return fitted
        }
        let tinted = CIImage(color: tint).cropped(to: extent)
        let scaledMask = fitted.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.55, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0.55, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.55, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
        let blend = CIFilter.blendWithMask()
        blend.inputImage = tinted
        blend.backgroundImage = baseImage
        blend.maskImage = scaledMask
        return blend.outputImage?.cropped(to: extent) ?? baseImage
    }

    // MARK: - Mask Math & Guided Filter Helpers

    private static func makeFarDepthMask(from depthMap: CIImage, extent: CGRect) -> CIImage {
        // Stretch far range: clamp((depth - 0.55) / 0.30, 0, 1)
        let fitted = fitMask(depthMap, to: extent)
        let mat = fitted.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 3.333, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 3.333, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 3.333, w: 0),
            "inputBiasVector": CIVector(x: -1.833, y: -1.833, z: -1.833, w: 0)
        ])
        return mat.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]).cropped(to: extent)
    }

    private static func fuseSkyWithDepth(
        rawSky: CIImage,
        farDepthMask: CIImage?,
        sourceCI: CIImage,
        targetExtent: CGRect
    ) -> CIImage {
        guard let farDepthMask else { return rawSky }
        let workExt = sourceCI.extent
        let skySmall = fitMask(rawSky, to: workExt)
        let farSmall = fitMask(farDepthMask, to: workExt)
        let skyBlur = skySmall.clampedToExtent().applyingGaussianBlur(sigma: 28.0).cropped(to: workExt)

        // brightSky = clamp((luma - 0.72) * 8.0, 0, 1)
        let bright = sourceCI.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1.70, y: 5.72, z: 0.58, w: 0),
            "inputGVector": CIVector(x: 1.70, y: 5.72, z: 0.58, w: 0),
            "inputBVector": CIVector(x: 1.70, y: 5.72, z: 0.58, w: 0),
            "inputBiasVector": CIVector(x: -5.76, y: -5.76, z: -5.76, w: 0)
        ]).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]).cropped(to: workExt)

        let gap1 = skyBlur.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: farSmall])
        let gapFill = gap1.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: bright])
        let fused = skySmall.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: gapFill]).cropped(to: workExt)
        return fitMask(fused, to: targetExtent)
    }

    private static func subtractProduct(from base: CIImage, maskA: CIImage, maskB: CIImage, extent: CGRect) -> CIImage {
        let a = fitMask(maskA, to: extent)
        let b = fitMask(maskB, to: extent)
        let prod = a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: b])
        return subtractMask(base, subtract: prod, extent: extent)
    }

    private static func subtractMask(_ base: CIImage, subtract: CIImage, extent: CGRect) -> CIImage {
        let inv = invertMask(fitMask(subtract, to: extent), extent: extent)
        return fitMask(base, to: extent)
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: inv])
            .cropped(to: extent)
    }

    private static func invertMask(_ mask: CIImage, extent: CGRect) -> CIImage {
        fitMask(mask, to: extent).applyingFilter("CIColorInvert").cropped(to: extent)
    }

    private static func excludeHighlightsMask(_ mask: CIImage, image: CIImage, threshold: Double, extent: CGRect) -> CIImage {
        // keep = clamp((threshold - luma) * 10 + 1, 0, 1)
        let scale = -10.0
        let bias = threshold * 10.0
        let keep = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126 * scale, y: 0.7152 * scale, z: 0.0722 * scale, w: 0),
            "inputGVector": CIVector(x: 0.2126 * scale, y: 0.7152 * scale, z: 0.0722 * scale, w: 0),
            "inputBVector": CIVector(x: 0.2126 * scale, y: 0.7152 * scale, z: 0.0722 * scale, w: 0),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
        ]).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]).cropped(to: extent)
        return fitMask(mask, to: extent).applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: keep]).cropped(to: extent)
    }

    private static func partitionMask(_ mask: CIImage, accWeight: CIImage, extent: CGRect) -> CIImage {
        let remaining = invertMask(accWeight, extent: extent)
        return fitMask(mask, to: extent)
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: remaining])
            .cropped(to: extent)
    }

    private static func accumulateWeight(_ accWeight: CIImage, add: CIImage, extent: CGRect) -> CIImage {
        accWeight.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: add])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
            ])
            .cropped(to: extent)
    }

    private static func refineWithGuidedFilter(
        coarseMask: CIImage,
        guidanceImage: CIImage,
        kernelDiameter: Int,
        epsilon: Float,
        context: CIContext,
        device: MTLDevice?,
        queue: MTLCommandQueue?
    ) -> CIImage? {
        let extent = guidanceImage.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 4, h > 4, let device, let queue, let cmd = queue.makeCommandBuffer() else {
            return coarseMask.applyingGaussianBlur(sigma: 4.0).cropped(to: guidanceImage.extent)
        }

        let rDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
        rDesc.usage = [.shaderRead, .shaderWrite]
        rDesc.storageMode = .private

        let rgbaDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        rgbaDesc.usage = [.shaderRead, .shaderWrite]
        rgbaDesc.storageMode = .private

        guard let srcTex = device.makeTexture(descriptor: rDesc),
              let guideTex = device.makeTexture(descriptor: rgbaDesc),
              let coeffTex = device.makeTexture(descriptor: rgbaDesc),
              let dstTex = device.makeTexture(descriptor: rDesc) else {
            return nil
        }

        let cs = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        context.render(fitMask(coarseMask, to: extent), to: srcTex, commandBuffer: cmd, bounds: extent, colorSpace: cs)
        context.render(guidanceImage, to: guideTex, commandBuffer: cmd, bounds: extent, colorSpace: cs)

        let gf = MPSImageGuidedFilter(device: device, kernelDiameter: kernelDiameter)
        gf.epsilon = epsilon
        gf.encodeRegression(to: cmd, sourceTexture: srcTex, guidanceTexture: guideTex, weightsTexture: nil, destinationCoefficientsTexture: coeffTex)
        gf.encodeReconstruction(to: cmd, guidanceTexture: guideTex, coefficientsTexture: coeffTex, destinationTexture: dstTex)
        cmd.commit()
        cmd.waitUntilCompleted()

        guard let outCI = CIImage(mtlTexture: dstTex, options: [.colorSpace: NSNull()]) else { return nil }
        let gray = outCI.transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ])
        return gray.clampedToExtent().cropped(to: extent)
    }

    private static func measureMaskCoverage(_ mask: CIImage, context: CIContext) -> Double {
        let s = 32
        let ext = mask.extent
        let sx = CGFloat(s) / max(1, ext.width), sy = CGFloat(s) / max(1, ext.height)
        let small = mask.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY).scaledBy(x: sx, y: sy))
        var buf = [UInt8](repeating: 0, count: s * s)
        context.render(small, toBitmap: &buf, rowBytes: s, bounds: CGRect(x: 0, y: 0, width: s, height: s), format: .R8, colorSpace: CGColorSpaceCreateDeviceGray())
        let sum = buf.reduce(0) { $0 + Int($1) }
        return Double(sum) / (Double(s * s) * 255.0)
    }

    // MARK: - Tensor Conversion Helpers

    private static func makeBGRAPixelBuffer(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(
                data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    private static func makeImageNetFloat16NCHW(from cgImage: CGImage, width: Int, height: Int) -> MLMultiArray? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: .float16) else {
            return nil
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
        let plane = width * height
        let mean: (Float, Float, Float) = (0.485, 0.456, 0.406)
        let std: (Float, Float, Float) = (0.229, 0.224, 0.225)
        for i in 0..<plane {
            let p = i * 4
            ptr[i] = Float16((Float(rgba[p]) / 255.0 - mean.0) / std.0)
            ptr[plane + i] = Float16((Float(rgba[p + 1]) / 255.0 - mean.1) / std.1)
            ptr[plane * 2 + i] = Float16((Float(rgba[p + 2]) / 255.0 - mean.2) / std.2)
        }
        return arr
    }

    private static func skinMaskFromArgmax(_ arr: MLMultiArray) -> CIImage? {
        let shape = arr.shape.map { $0.intValue }
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        guard h > 0, w > 0 else { return nil }
        let count = h * w
        var gray = [UInt8](repeating: 0, count: count)
        let skinClasses: Set<Int> = [1, 10, 14]
        if arr.dataType == .float32 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                if skinClasses.contains(Int(ptr[i].rounded())) { gray[i] = 255 }
            }
        } else if arr.dataType == .int32 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<count {
                if skinClasses.contains(Int(ptr[i])) { gray[i] = 255 }
            }
        }
        return ciImageFromGrayBytes(gray, width: w, height: h)
    }

    private static func alphaMaskFromFloat16Array(_ arr: MLMultiArray) -> CIImage? {
        let shape = arr.shape.map { $0.intValue }
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        guard h > 0, w > 0 else { return nil }
        let count = h * w
        var vals = [Float](repeating: 0, count: count)
        var minV: Float = .greatestFiniteMagnitude
        var maxV: Float = -.greatestFiniteMagnitude
        if arr.dataType == .float16 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count {
                let v = Float(ptr[i])
                vals[i] = v
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
        } else {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                let v = ptr[i]
                vals[i] = v
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
        }
        let applySigmoid = (minV < -0.05 || maxV > 1.05)
        var gray = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let p = applySigmoid ? (1.0 / (1.0 + exp(-vals[i]))) : vals[i]
            gray[i] = UInt8(max(0.0, min(1.0, p)) * 255.0)
        }
        return ciImageFromGrayBytes(gray, width: w, height: h)
    }

    private static func decodeADE20KClasses(_ arr: MLMultiArray, targetExtent: CGRect) -> SegFormerOutputs {
        let shape = arr.shape.map { $0.intValue }
        guard shape.count >= 2 else { return SegFormerOutputs() }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        guard h > 0, w > 0 else { return SegFormerOutputs() }
        let count = h * w
        let ptr = arr.dataPointer.assumingMemoryBound(to: Int32.self)

        let skyIDs: Set<Int32> = [2]
        let foliageIDs: Set<Int32> = [4, 9, 17, 29, 66, 72]
        let waterIDs: Set<Int32> = [21, 26, 60, 128]
        let archIDs: Set<Int32> = [0, 1, 6, 11, 25]

        var skyBytes = [UInt8](repeating: 0, count: count)
        var folBytes = [UInt8](repeating: 0, count: count)
        var watBytes = [UInt8](repeating: 0, count: count)
        var archBytes = [UInt8](repeating: 0, count: count)
        var colorRGBA = [UInt8](repeating: 0, count: count * 4)

        var skyCnt = 0, folCnt = 0, watCnt = 0, archCnt = 0
        for i in 0..<count {
            let c = ptr[i]
            let p = i * 4
            if skyIDs.contains(c) {
                skyBytes[i] = 255; skyCnt += 1
                colorRGBA[p] = 80; colorRGBA[p + 1] = 180; colorRGBA[p + 2] = 255; colorRGBA[p + 3] = 255
            } else if foliageIDs.contains(c) {
                folBytes[i] = 255; folCnt += 1
                colorRGBA[p] = 70; colorRGBA[p + 1] = 210; colorRGBA[p + 2] = 90; colorRGBA[p + 3] = 255
            } else if waterIDs.contains(c) {
                watBytes[i] = 255; watCnt += 1
                colorRGBA[p] = 40; colorRGBA[p + 1] = 130; colorRGBA[p + 2] = 220; colorRGBA[p + 3] = 255
            } else if archIDs.contains(c) {
                archBytes[i] = 255; archCnt += 1
                colorRGBA[p] = 210; colorRGBA[p + 1] = 150; colorRGBA[p + 2] = 90; colorRGBA[p + 3] = 255
            } else {
                colorRGBA[p] = 110; colorRGBA[p + 1] = 110; colorRGBA[p + 2] = 120; colorRGBA[p + 3] = 255
            }
        }

        let minThreshold = Int(Double(count) * 0.005) // 0.5% area threshold
        var out = SegFormerOutputs()
        if skyCnt >= minThreshold, let ci = ciImageFromGrayBytes(skyBytes, width: w, height: h) { out.skyRaw = fitMask(ci, to: targetExtent) }
        if folCnt >= minThreshold, let ci = ciImageFromGrayBytes(folBytes, width: w, height: h) { out.foliageRaw = fitMask(ci, to: targetExtent) }
        if watCnt >= minThreshold, let ci = ciImageFromGrayBytes(watBytes, width: w, height: h) { out.waterRaw = fitMask(ci, to: targetExtent) }
        if archCnt >= minThreshold, let ci = ciImageFromGrayBytes(archBytes, width: w, height: h) { out.archRaw = fitMask(ci, to: targetExtent) }

        let data = Data(colorRGBA)
        if let provider = CGDataProvider(data: data as CFData),
           let cg = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
           ) {
            out.colorMap = fitMask(CIImage(cgImage: cg), to: targetExtent)
        }
        return out
    }

    private static func ciImageFromGrayBytes(_ bytes: [UInt8], width: Int, height: Int) -> CIImage? {
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return CIImage(cgImage: cg)
    }

    private static func fitMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let src = mask.extent
        guard src.width > 0, src.height > 0, extent.width > 0, extent.height > 0 else {
            return mask.cropped(to: extent)
        }
        let sx = extent.width / src.width
        let sy = extent.height / src.height
        return mask
            .transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)
    }
}
