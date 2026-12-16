import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO

public struct QwenDebugSnapshot: Sendable {
    public let strokeID: UUID
    public let roiInput: CGImage
    public let qwenRawOutput: CGImage
    public let colorMatchedOutput: CGImage
    public let finalComposited: CGImage
    public let roiPixelSize: CGSize
    public let workResolution: Int
    public let outputPixelSize: CGSize
    public let roiScale: Double
    public let steps: Int
    public let seed: UInt32
    public let quantBits: Int
    public let prompt: String
    public let usedESRGAN: Bool
    public let borderMatchSummary: String
    public let hardwareProfileSummary: String
    public let elapsedSeconds: Double
}

public struct QwenAppleSiliconProfile: Sendable, Equatable {
    public let totalMemoryGB: Int
    public let recommendedQuantBits: Int
    public let gpuCacheLimit: String
    public let recommendedWorkSize: Int
    public let clearCacheBetweenStages: Bool
    public let isMemoryConstrained: Bool

    public var summary: String {
        let warn = isMemoryConstrained ? " · 記憶體偏緊(建議關閉其他大型App)" : ""
        return "\(totalMemoryGB)GB 統一記憶體 · \(recommendedQuantBits)-bit · GPU快取上限 \(gpuCacheLimit) · \(recommendedWorkSize)px\(warn)"
    }
}

/// Apple Silicon optimized Qwen-Image-Edit inpainting engine.
/// Uses the official signed Swift + MLX `QwenImageCLI` runtime (`mzbac/qwen.image.swift`) as an
/// isolated subprocess so 100% of Unified Memory (12-20GB) is reclaimed by macOS immediately after
/// each edit, with `--quant-bits`, `--gpu-cache-limit`, `--clear-cache-between-stages`, and
/// Lightning 8-step LoRA enabled for Apple Silicon Macs.
public final class QwenImageInpaintingEngine: @unchecked Sendable {
    public static let shared = QwenImageInpaintingEngine()

    public static let defaultModelID = "Qwen/Qwen-Image-Edit-2511"
    public static let lightningLoRAID = "Osrivers/Qwen-Image-Edit-Lightning-8steps-V1.0.safetensors"
    public static let runtimeDownloadURL = URL(string: "https://github.com/mzbac/qwen.image.swift/releases/download/0.1.0/qwen.image.macos.arm64.zip")!
    public static let defaultPositivePrompt = "完全移除圖中塗抹區域的人物與多餘物件，自然無縫延續周圍原本的背景紋理、結構與光影，嚴格匹配周圍原本的景深、焦外模糊程度與雜訊顆粒（若周圍在焦外失焦，維持相同柔和散景，不要額外銳化）"
    public static let defaultNegativePrompt = "模糊, 低畫質, 偽影, 雜訊, 多餘物體, blurry, artifacts, low quality"

    public static var runtimeFolder: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("R5Studio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("QwenImage", isDirectory: true)
    }

    public static var localQwen21RepoRoot: URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/scratch/qwen-image-2.1-ane", isDirectory: true),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).deletingLastPathComponent().appendingPathComponent("qwen-image-2.1-ane", isDirectory: true)
        ]
        for root in candidates {
            let server = root.appendingPathComponent("pipeline/server.py")
            let py = root.appendingPathComponent(".venv/bin/python")
            if fm.fileExists(atPath: server.path) && fm.isExecutableFile(atPath: py.path) {
                return root
            }
        }
        return nil
    }

    public static var hasLocalQwen21Server: Bool {
        localQwen21RepoRoot != nil
    }

    public static var cliBinaryURL: URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            runtimeFolder.appendingPathComponent("QwenImageCLI"),
            URL(fileURLWithPath: "/Applications/QwenImageApp.app/Contents/MacOS/QwenImageCLI"),
            URL(fileURLWithPath: "/usr/local/bin/QwenImageCLI"),
            URL(fileURLWithPath: "/opt/homebrew/bin/QwenImageCLI")
        ]
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    public static var isRuntimeInstalled: Bool {
        hasLocalQwen21Server || cliBinaryURL != nil
    }

    public static var activeBackendDisplayName: String {
        if hasLocalQwen21Server {
            return "Qwen-Image-2.1-Turbo Q8 (本機常駐 MLX · 6 steps)"
        }
        if cliBinaryURL != nil {
            return "QwenImageCLI (Apple Silicon MLX)"
        }
        return "尚未安裝"
    }

    public static func appleSiliconProfile(memoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> QwenAppleSiliconProfile {
        let gb = max(8, Int((Double(memoryBytes) / (1024.0 * 1024.0 * 1024.0)).rounded()))
        if gb <= 24 {
            return QwenAppleSiliconProfile(
                totalMemoryGB: gb,
                recommendedQuantBits: 4,
                gpuCacheLimit: "8gb",
                recommendedWorkSize: 512,
                clearCacheBetweenStages: true,
                isMemoryConstrained: true
            )
        } else if gb <= 48 {
            return QwenAppleSiliconProfile(
                totalMemoryGB: gb,
                recommendedQuantBits: 4,
                gpuCacheLimit: "14gb",
                recommendedWorkSize: 768,
                clearCacheBetweenStages: true,
                isMemoryConstrained: false
            )
        } else {
            return QwenAppleSiliconProfile(
                totalMemoryGB: gb,
                recommendedQuantBits: 8,
                gpuCacheLimit: "24gb",
                recommendedWorkSize: 1024,
                clearCacheBetweenStages: true,
                isMemoryConstrained: false
            )
        }
    }

    public static func downloadRuntime(
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let fm = FileManager.default
        let destDir = runtimeFolder
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        progress(0.08, "連線至 GitHub 下載 QwenImageCLI (Apple Silicon MLX)...")
        let (tmpZip, response) = try await URLSession.shared.download(from: runtimeDownloadURL)
        try Task.checkCancellation()

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(
                domain: "QwenImageInpaintingEngine",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "下載 QwenImageCLI 失敗 (HTTP \(http.statusCode))"]
            )
        }

        progress(0.75, "解壓縮 QwenImageCLI 與 mlx.metallib...")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-o", tmpZip.path, "-d", destDir.path]
        let pipe = Pipe()
        unzip.standardOutput = pipe
        unzip.standardError = pipe
        try unzip.run()
        unzip.waitUntilExit()
        try? fm.removeItem(at: tmpZip)

        guard unzip.terminationStatus == 0 else {
            throw NSError(
                domain: "QwenImageInpaintingEngine",
                code: Int(unzip.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "解壓縮 QwenImageCLI 失敗"]
            )
        }

        // Locate extracted QwenImageCLI (some archives nest inside a subfolder)
        Self.flattenExtractedRuntime(in: destDir)
        let targetBin = destDir.appendingPathComponent("QwenImageCLI")

        guard fm.fileExists(atPath: targetBin.path) else {
            throw NSError(
                domain: "QwenImageInpaintingEngine",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "壓縮檔中找不到 QwenImageCLI 執行檔"]
            )
        }

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetBin.path)
        progress(1.0, "完成")
    }

    private static func flattenExtractedRuntime(in destDir: URL) {
        let fm = FileManager.default
        let targetBin = destDir.appendingPathComponent("QwenImageCLI")
        guard !fm.fileExists(atPath: targetBin.path),
              let enumerator = fm.enumerator(at: destDir, includingPropertiesForKeys: nil) else {
            return
        }
        for case let url as URL in enumerator where url.lastPathComponent == "QwenImageCLI" {
            let parent = url.deletingLastPathComponent()
            if let siblings = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                for item in siblings {
                    let dst = destDir.appendingPathComponent(item.lastPathComponent)
                    if item.path != dst.path {
                        try? fm.removeItem(at: dst)
                        try? fm.moveItem(at: item, to: dst)
                    }
                }
            }
            break
        }
    }

    // MARK: - Persistent Disk & Memory Patch Cache

    private final class CachedQwenPatch: NSObject {
        let cgImage: CGImage
        let normalizedCIROIRect: CGRect

        init(cgImage: CGImage, normalizedCIROIRect: CGRect) {
            self.cgImage = cgImage
            self.normalizedCIROIRect = normalizedCIROIRect
        }
    }

    private struct DiskPatchMeta: Codable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private let lock = NSLock()
    private let patchCache = NSCache<NSString, CachedQwenPatch>()
    private var _latestDebugSnapshot: QwenDebugSnapshot?
    private var activeProcess: Process?
    private var managedServerProcess: Process?
    private var ciContext: CIContext { ImagePipeline.shared.context }
    private static let serverPort: Int = 8765
    private static var serverBaseURL: URL { URL(string: "http://127.0.0.1:\(serverPort)")! }

    public var latestDebugSnapshot: QwenDebugSnapshot? {
        lock.withLock { _latestDebugSnapshot }
    }

    private func setLatestDebugSnapshot(_ snapshot: QwenDebugSnapshot) {
        lock.withLock { _latestDebugSnapshot = snapshot }
    }

    public static var diskPatchCacheFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("QwenPatches", isDirectory: true)
    }

    public func clearMemoryCacheForTesting() {
        patchCache.removeAllObjects()
    }

    public func cancelActiveProcess() {
        let proc: Process? = lock.withLock {
            let p = activeProcess
            activeProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private init() {
        patchCache.countLimit = 32
    }

    private static func deterministicPromptHash(_ prompt: String, _ negativePrompt: String) -> String {
        let digest = SHA256.hash(data: Data("\(prompt)|\(negativePrompt)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func cacheKeyString(for stroke: HealingStroke) -> String {
        let promptHash = deterministicPromptHash(stroke.prompt, stroke.negativePrompt)
        let roiKey = Int((max(1.5, min(4.0, stroke.roiScale)) * 100.0).rounded())
        return "qwen_\(stroke.id.uuidString)_\(stroke.seed)_\(stroke.steps)_\(stroke.points.count)_\(Int((stroke.radius * 10000).rounded()))_r\(roiKey)_\(promptHash)"
    }

    public static func computeCIROIRect(for stroke: HealingStroke, extent: CGRect) -> CGRect? {
        Flux2InpaintingEngine.computeCIROIRect(for: stroke, extent: extent)
    }

    public func storePatchForTesting(stroke: HealingStroke, cgImage: CGImage, normalizedCIROIRect: CGRect) {
        let keyStr = Self.cacheKeyString(for: stroke)
        let entry = CachedQwenPatch(cgImage: cgImage, normalizedCIROIRect: normalizedCIROIRect)
        patchCache.setObject(entry, forKey: keyStr as NSString)
        savePatchToDisk(key: keyStr, cgImage: cgImage, normalizedCIROIRect: normalizedCIROIRect)
    }

    private func savePatchToDisk(key: String, cgImage: CGImage, normalizedCIROIRect: CGRect) {
        let dir = Self.diskPatchCacheFolder
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let pngURL = dir.appendingPathComponent("\(key).png")
        let metaURL = dir.appendingPathComponent("\(key).json")

        if let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, nil)
            CGImageDestinationFinalize(dest)
        }
        let meta = DiskPatchMeta(
            x: Double(normalizedCIROIRect.origin.x),
            y: Double(normalizedCIROIRect.origin.y),
            width: Double(normalizedCIROIRect.size.width),
            height: Double(normalizedCIROIRect.size.height)
        )
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }

        if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
            let pngs = urls.filter { $0.pathExtension.lowercased() == "png" }
            if pngs.count > 200 {
                let sorted = pngs.sorted { a, b in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return da < db
                }
                for stale in sorted.prefix(pngs.count - 200) {
                    let base = stale.deletingPathExtension().lastPathComponent
                    try? fm.removeItem(at: stale)
                    try? fm.removeItem(at: dir.appendingPathComponent("\(base).json"))
                }
            }
        }
    }

    private func loadPatchFromDisk(key: String) -> CachedQwenPatch? {
        let dir = Self.diskPatchCacheFolder
        let pngURL = dir.appendingPathComponent("\(key).png")
        let metaURL = dir.appendingPathComponent("\(key).json")
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(DiskPatchMeta.self, from: metaData),
              let src = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let rect = CGRect(x: meta.x, y: meta.y, width: meta.width, height: meta.height)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let entry = CachedQwenPatch(cgImage: cgImage, normalizedCIROIRect: rect)
        patchCache.setObject(entry, forKey: key as NSString)
        return entry
    }

    private func placePatch(_ entry: CachedQwenPatch, onto extent: CGRect) -> CIImage {
        let norm = entry.normalizedCIROIRect
        let roiRect = CGRect(
            x: extent.minX + norm.minX * extent.width,
            y: extent.minY + norm.minY * extent.height,
            width: norm.width * extent.width,
            height: norm.height * extent.height
        )
        return CIImage(cgImage: entry.cgImage)
            .transformed(by: CGAffineTransform(
                scaleX: roiRect.width / max(1.0, CGFloat(entry.cgImage.width)),
                y: roiRect.height / max(1.0, CGFloat(entry.cgImage.height))
            ))
            .transformed(by: CGAffineTransform(translationX: roiRect.origin.x, y: roiRect.origin.y))
            .cropped(to: roiRect)
    }

    public func cachedPatch(for stroke: HealingStroke, extent: CGRect) -> CIImage? {
        let keyStr = Self.cacheKeyString(for: stroke)
        if let entry = patchCache.object(forKey: keyStr as NSString) {
            return placePatch(entry, onto: extent)
        }
        if let diskEntry = loadPatchFromDisk(key: keyStr) {
            return placePatch(diskEntry, onto: extent)
        }
        return nil
    }

    // MARK: - Local Qwen-Image-2.1-Turbo Server Bridge (127.0.0.1:8765)

    private func checkLocalServerHealth() async -> Bool {
        var req = URLRequest(url: Self.serverBaseURL.appendingPathComponent("health"))
        req.timeoutInterval = 1.5
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return (200..<300).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }

    public func ensureLocalQwen21ServerRunning(onProgress: (@Sendable (Double, String) -> Void)?) async -> Bool {
        if await checkLocalServerHealth() {
            return true
        }
        guard let root = Self.localQwen21RepoRoot else { return false }
        let pyURL = root.appendingPathComponent(".venv/bin/python")
        let serverURL = root.appendingPathComponent("pipeline/server.py")

        onProgress?(0.08, "啟動本機 Qwen-Image-2.1-Turbo 推論服務...")
        let shouldSpawn: Bool = lock.withLock {
            if let existing = managedServerProcess, existing.isRunning {
                return false
            }
            let proc = Process()
            proc.executableURL = pyURL
            proc.currentDirectoryURL = root
            proc.arguments = [serverURL.path, "--host", "127.0.0.1", "--port", "\(Self.serverPort)"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                managedServerProcess = proc
                return true
            } catch {
                return false
            }
        }
        _ = shouldSpawn

        let deadline = Date().addingTimeInterval(12.0)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if await checkLocalServerHealth() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    private func runViaLocalQwen21Server(
        inputPNG: URL,
        maskPNG: URL,
        outputPNG: URL,
        prompt: String,
        steps: Int,
        seed: UInt32,
        tileSize: Int,
        quantBits: Int,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async -> Bool {
        guard await ensureLocalQwen21ServerRunning(onProgress: onProgress) else {
            return false
        }
        let prec = quantBits <= 4 ? "q4" : "hq"
        onProgress?(0.25, "Qwen-Image-2.1-Turbo (\(prec.uppercased()) · \(steps) steps · MLX) 推論中...")

        var req = URLRequest(url: Self.serverBaseURL.appendingPathComponent("inpaint"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 600

        let effectivePrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultPositivePrompt
            : prompt
        let effectiveSteps = max(8, min(20, steps))
        let body: [String: Any] = [
            "image": inputPNG.path,
            "mask": maskPNG.path,
            "out": outputPNG.path,
            "prompt": effectivePrompt,
            "steps": effectiveSteps,
            "context_factor": 1.4,
            "tile_size": tileSize,
            "feather": 12,
            "mask_expand_px": 8,
            "precision": prec,
            "use_step_cache": false,
            "use_esrgan": false,
            "seed": Int(seed)
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            return false
        }
        req.httpBody = httpBody

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "ok" else {
                return false
            }
            return FileManager.default.fileExists(atPath: outputPNG.path)
        } catch {
            return false
        }
    }

    private func writeMaskPNG(
        stroke: HealingStroke,
        roiRect: CGRect,
        extent: CGRect,
        size: Int,
        to url: URL
    ) -> Bool {
        var maskBytes = [UInt8](repeating: 0, count: size * size)
        let ok: Bool = maskBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let scaleX = CGFloat(size) / max(1.0, roiRect.width)
            let scaleY = CGFloat(size) / max(1.0, roiRect.height)
            let longEdge = max(extent.width, extent.height)
            let strokeDia = max(4.0, CGFloat(stroke.radius) * longEdge * 2.0 * max(scaleX, scaleY)) + 4.0
            ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.setLineWidth(strokeDia)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let pts = stroke.points.map { pt -> CGPoint in
                let ix = extent.minX + CGFloat(pt.x) * extent.width
                let iy = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
                return CGPoint(x: (ix - roiRect.minX) * scaleX, y: (iy - roiRect.minY) * scaleY)
            }
            if pts.count == 1, let p = pts.first {
                let r = strokeDia * 0.5
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeDia, height: strokeDia))
            } else if let first = pts.first {
                ctx.beginPath()
                ctx.move(to: first)
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }
            guard let cg = ctx.makeImage(),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
                return false
            }
            CGImageDestinationAddImage(dest, cg, nil)
            return CGImageDestinationFinalize(dest)
        }
        return ok
    }

    // MARK: - Public Inpaint Entry

    public func inpaint(
        stroke: HealingStroke,
        on baseImage: CIImage,
        quantBitsOverride: Int? = nil,
        useSeedVR2: Bool = true,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> CIImage? {
        let useLocalServer = Self.hasLocalQwen21Server
        let cliURL = Self.cliBinaryURL
        guard (useLocalServer || cliURL != nil), !stroke.points.isEmpty else { return nil }
        let extent = baseImage.extent
        guard !extent.isEmpty, !extent.isInfinite else { return nil }

        let keyStr = Self.cacheKeyString(for: stroke)
        let key = keyStr as NSString
        if let cachedEntry = patchCache.object(forKey: key) ?? loadPatchFromDisk(key: keyStr) {
            onProgress?(1.0, "使用 Qwen 快取結果")
            return placePatch(cachedEntry, onto: extent)
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let profile = Self.appleSiliconProfile()
        let quantBits = quantBitsOverride ?? profile.recommendedQuantBits
        let workSize = profile.recommendedWorkSize

        let work = Task.detached(priority: .userInitiated) { () -> CIImage? in
            if Task.isCancelled { return nil }
            onProgress?(0.05, "裁切原解析度 ROI...")
            guard let roiRect = Self.computeCIROIRect(for: stroke, extent: extent) else { return nil }

            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let roiOrigRect = CGRect(origin: .zero, size: roiRect.size)
            let roiOriginalCI = baseImage
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)

            let sx = CGFloat(workSize) / max(1.0, roiRect.width)
            let sy = CGFloat(workSize) / max(1.0, roiRect.height)
            let rectWork = CGRect(x: 0, y: 0, width: workSize, height: workSize)
            let roiWorkCI = roiOriginalCI
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: rectWork)

            guard let origROICG = self.ciContext.createCGImage(roiOriginalCI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb),
                  let workInputCG = self.ciContext.createCGImage(roiWorkCI, from: rectWork, format: .RGBA8, colorSpace: srgb) else {
                return nil
            }
            if Task.isCancelled { return nil }

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("vividstudio_qwen_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputPNG = tempDir.appendingPathComponent("roi_input.png")
            let maskPNG = tempDir.appendingPathComponent("roi_mask.png")
            let outputPNG = tempDir.appendingPathComponent("qwen_output.png")
            guard let dest = CGImageDestinationCreateWithURL(inputPNG as CFURL, "public.png" as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, workInputCG, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }

            let posPrompt = stroke.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let negPrompt = stroke.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? Self.defaultNegativePrompt
                : stroke.negativePrompt
            let stepCount = max(4, min(20, stroke.steps))

            var inferenceOK = false
            if useLocalServer {
                guard self.writeMaskPNG(stroke: stroke, roiRect: roiRect, extent: extent, size: workSize, to: maskPNG) else {
                    return nil
                }
                inferenceOK = await self.runViaLocalQwen21Server(
                    inputPNG: inputPNG,
                    maskPNG: maskPNG,
                    outputPNG: outputPNG,
                    prompt: posPrompt,
                    steps: stepCount,
                    seed: stroke.seed,
                    tileSize: min(512, workSize),
                    quantBits: quantBits,
                    onProgress: onProgress
                )
            }

            if !inferenceOK, let cliURL {
                let effectiveCLPPrompt = posPrompt.isEmpty ? Self.defaultPositivePrompt : posPrompt
                var args: [String] = [
                    "--model", Self.defaultModelID,
                    "--quant-bits", "\(quantBits)",
                    "--gpu-cache-limit", profile.gpuCacheLimit,
                    "--true-cfg-scale", "1.0",
                    "--guidance", "1.0",
                    "--steps", "\(stepCount)",
                    "--lora", Self.lightningLoRAID,
                    "--reference-image", inputPNG.path,
                    "--prompt", effectiveCLPPrompt,
                    "--negative-prompt", negPrompt,
                    "--seed", "\(stroke.seed)",
                    "--width", "\(workSize)",
                    "--height", "\(workSize)",
                    "--output", outputPNG.path
                ]
                if profile.clearCacheBetweenStages {
                    args.append("--clear-cache-between-stages")
                }

                onProgress?(0.12, "啟動 Qwen-Image-Edit (\(quantBits)-bit MLX · \(stepCount) steps)...")
                let proc = Process()
                proc.executableURL = cliURL
                proc.currentDirectoryURL = cliURL.deletingLastPathComponent()
                proc.arguments = args

                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = outPipe

                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { return }
                    let lower = trimmed.lowercased()
                    if lower.contains("download") {
                        onProgress?(0.20, "首次下載 Qwen-Image-Edit 權重中...")
                    } else if lower.contains("encod") || lower.contains("prompt") {
                        onProgress?(0.30, "Qwen2.5-VL 編碼中英文提示詞...")
                    } else if let range = trimmed.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression) {
                        let parts = trimmed[range].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                        if parts.count == 2, let cur = Double(parts[0]), let tot = Double(parts[1]), tot > 0 {
                            let frac = 0.35 + 0.50 * min(1.0, cur / tot)
                            onProgress?(frac, "Qwen-Image DiT 生成中 (Step \(Int(cur)) / \(Int(tot)))...")
                        }
                    } else if lower.contains("decod") || lower.contains("vae") {
                        onProgress?(0.86, "Qwen VAE 解碼高畫質影像...")
                    }
                }

                self.lock.withLock { self.activeProcess = proc }
                defer {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    self.lock.withLock {
                        if self.activeProcess === proc { self.activeProcess = nil }
                    }
                }

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    inferenceOK = (proc.terminationStatus == 0)
                } catch {
                    inferenceOK = false
                }
            }

            guard !Task.isCancelled,
                  inferenceOK,
                  let src = CGImageSourceCreateWithURL(outputPNG as CFURL, nil),
                  let decodedQwenCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            let rawQwenCG = (decodedQwenCG.colorSpace?.name == CGColorSpace.sRGB)
                ? decodedQwenCG
                : (decodedQwenCG.copy(colorSpace: srgb) ?? decodedQwenCG)

            var upscaledCG = rawQwenCG
            var usedESRGAN = false
            let roiW = Int(roiRect.width.rounded())
            let roiH = Int(roiRect.height.rounded())
            let srThreshold = Int((Double(workSize) * 1.15).rounded())
            if useSeedVR2 && !Task.isCancelled && (roiW > srThreshold || roiH > srThreshold) {
                if SeedVR2UpscalerEngine.isAvailable {
                    onProgress?(0.88, "SeedVR2-3B 1-Step DiT 超解析度強化細節...")
                    if let upscaled = SeedVR2UpscalerEngine.shared.upscalePatch(rawQwenCG, targetSize: roiRect.size) {
                        upscaledCG = (upscaled.colorSpace?.name == CGColorSpace.sRGB) ? upscaled : (upscaled.copy(colorSpace: srgb) ?? upscaled)
                        usedESRGAN = true
                    }
                }
                if !usedESRGAN {
                    onProgress?(0.90, "Real-ESRGAN 4× 放大再縮放回原 ROI 尺寸 (\(roiW)×\(roiH))...")
                    if let upscaled = ImagePipeline.shared.upscalePatchWithRealESRGAN(rawQwenCG, targetSize: roiRect.size) {
                        upscaledCG = (upscaled.colorSpace?.name == CGColorSpace.sRGB) ? upscaled : (upscaled.copy(colorSpace: srgb) ?? upscaled)
                        usedESRGAN = true
                    }
                }
            }

            onProgress?(0.93, "對比 + 24px 空間漸變邊界無縫對色...")
            let harmSize = max(workSize, min(1024, max(upscaledCG.width, upscaledCG.height)))
            let (finalCG, matchSummary) = self.alignBorderColor(
                generatedCG: upscaledCG,
                referenceCG: origROICG,
                stroke: stroke,
                roiRect: roiRect,
                extent: extent,
                size: harmSize,
                srgb: srgb
            )

            onProgress?(0.97, "寫入持久化磁碟快取...")
            let normCI = CGRect(
                x: (roiRect.minX - extent.minX) / extent.width,
                y: (roiRect.minY - extent.minY) / extent.height,
                width: roiRect.width / extent.width,
                height: roiRect.height / extent.height
            )
            let entry = CachedQwenPatch(cgImage: finalCG, normalizedCIROIRect: normCI)
            self.patchCache.setObject(entry, forKey: key)
            self.savePatchToDisk(key: keyStr, cgImage: finalCG, normalizedCIROIRect: normCI)
            let placedPatch = self.placePatch(entry, onto: extent)

            let compositedFull = HealingBrushEngine.shared.apply(strokes: [stroke], to: baseImage)
            let compositedROI = compositedFull
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)
            if let finalCompositedCG = self.ciContext.createCGImage(compositedROI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb) {
                let snap = QwenDebugSnapshot(
                    strokeID: stroke.id,
                    roiInput: origROICG,
                    qwenRawOutput: rawQwenCG,
                    colorMatchedOutput: finalCG,
                    finalComposited: finalCompositedCG,
                    roiPixelSize: roiRect.size,
                    workResolution: workSize,
                    outputPixelSize: CGSize(width: finalCG.width, height: finalCG.height),
                    roiScale: stroke.roiScale,
                    steps: stepCount,
                    seed: stroke.seed,
                    quantBits: quantBits,
                    prompt: posPrompt,
                    usedESRGAN: usedESRGAN,
                    borderMatchSummary: matchSummary,
                    hardwareProfileSummary: profile.summary,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
                self.setLatestDebugSnapshot(snap)
            }

            onProgress?(1.0, "完成")
            return placedPatch
        }

        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            self.cancelActiveProcess()
            work.cancel()
        }
    }

    // MARK: - 24px Border Ring Additive Color Alignment

    private func alignBorderColor(
        generatedCG: CGImage,
        referenceCG: CGImage,
        stroke: HealingStroke,
        roiRect: CGRect,
        extent: CGRect,
        size: Int,
        srgb: CGColorSpace
    ) -> (CGImage, String) {
        let taggedGen = (generatedCG.colorSpace?.name == CGColorSpace.sRGB)
            ? generatedCG
            : (generatedCG.copy(colorSpace: srgb) ?? generatedCG)
        let plane = size * size
        var maskBytes = [UInt8](repeating: 0, count: plane)
        let maskOK: Bool = maskBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let scaleX = CGFloat(size) / max(1.0, roiRect.width)
            let scaleY = CGFloat(size) / max(1.0, roiRect.height)
            let longEdge = max(extent.width, extent.height)
            let strokeDia = max(4.0, CGFloat(stroke.radius) * longEdge * 2.0 * max(scaleX, scaleY)) + 4.0
            ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.setLineWidth(strokeDia)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let pts = stroke.points.map { pt -> CGPoint in
                let ix = extent.minX + CGFloat(pt.x) * extent.width
                let iy = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
                return CGPoint(x: (ix - roiRect.minX) * scaleX, y: (iy - roiRect.minY) * scaleY)
            }
            if pts.count == 1, let p = pts.first {
                let r = strokeDia * 0.5
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeDia, height: strokeDia))
            } else if let first = pts.first {
                ctx.beginPath()
                ctx.move(to: first)
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }
            return true
        }
        guard maskOK else { return (taggedGen, "無邊界調整") }
        return Flux2InpaintingEngine.harmonizeBorderColor(
            generatedCG: taggedGen,
            referenceCG: referenceCG,
            maskBytes: maskBytes,
            size: size,
            srgb: srgb
        )
    }
}
