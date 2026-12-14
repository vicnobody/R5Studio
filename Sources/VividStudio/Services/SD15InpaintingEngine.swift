import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
@preconcurrency import CoreML
import CryptoKit
import Foundation
import ImageIO
import Metal

// MARK: - Lightweight CLIP BPE Tokenizer (for CoreML SD 1.5)

private struct CLIPBPETokenizer: Sendable {
    private let encoder: [String: Int]
    private let bpeRanks: [String: Int]
    private let byteToUnicode: [UInt8: Character]

    init?(folder: URL) {
        let vocabURL = folder.appendingPathComponent("vocab.json")
        let mergesURL = folder.appendingPathComponent("merges.txt")
        guard let vocabData = try? Data(contentsOf: vocabURL),
              let vocab = try? JSONSerialization.jsonObject(with: vocabData) as? [String: Int],
              let mergesText = try? String(contentsOf: mergesURL, encoding: .utf8) else {
            return nil
        }
        self.encoder = vocab

        var ranks: [String: Int] = [:]
        let lines = mergesText.split(separator: "\n", omittingEmptySubsequences: false)
        var rank = 0
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            ranks[trimmed] = rank
            rank += 1
        }
        self.bpeRanks = ranks
        self.byteToUnicode = Self.buildByteToUnicode()
    }

    private static func buildByteToUnicode() -> [UInt8: Character] {
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var map: [UInt8: Character] = [:]
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                map[UInt8(b)] = Character(scalar)
            }
        }
        return map
    }

    func encode(_ text: String, padToken: Int, maxLength: Int = 77) -> [Int] {
        let bos = 49406
        let eos = 49407
        var tokens: [Int] = [bos]

        let cleaned = text
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !cleaned.isEmpty {
            let pattern = #"'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = cleaned as NSString
                let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    let word = ns.substring(with: m.range)
                    let encodedWord = String(word.utf8.compactMap { byteToUnicode[$0] })
                    for bpeToken in bpe(encodedWord) {
                        if let id = encoder[bpeToken] {
                            tokens.append(id)
                        }
                    }
                    if tokens.count >= maxLength - 1 { break }
                }
            }
        }

        if tokens.count > maxLength - 1 {
            tokens = Array(tokens.prefix(maxLength - 1))
        }
        tokens.append(eos)
        while tokens.count < maxLength {
            tokens.append(padToken)
        }
        return tokens
    }

    private func bpe(_ token: String) -> [String] {
        guard !token.isEmpty else { return [] }
        var word: [String] = token.map { String($0) }
        if let last = word.last {
            word[word.count - 1] = last + "</w>"
        }
        if word.count <= 1 { return word }

        while true {
            var bestPair: (Int, Int)?
            var bestRank = Int.max
            for i in 0..<(word.count - 1) {
                let key = "\(word[i]) \(word[i + 1])"
                if let r = bpeRanks[key], r < bestRank {
                    bestRank = r
                    bestPair = (i, i + 1)
                }
            }
            guard let (firstIdx, _) = bestPair else { break }
            let a = word[firstIdx]
            let b = word[firstIdx + 1]
            var nextWord: [String] = []
            var i = 0
            while i < word.count {
                if i < word.count - 1 && word[i] == a && word[i + 1] == b {
                    nextWord.append(a + b)
                    i += 2
                } else {
                    nextWord.append(word[i])
                    i += 1
                }
            }
            word = nextWord
            if word.count == 1 { break }
        }
        return word
    }
}

public struct SD15DebugSnapshot: Sendable {
    public let strokeID: UUID
    public let roiInput: CGImage
    public let maskedInput: CGImage
    public let maskImage: CGImage
    public let vaeDecoderOutput: CGImage
    public let colorMatchedOutput: CGImage
    public let finalComposited: CGImage
    public let roiPixelSize: CGSize
    public let outputPixelSize: CGSize
    public let roiScale: Double
    public let steps: Int
    public let seed: UInt32
    public let prompt: String
    public let usedESRGAN: Bool
    public let borderMatchSummary: String
    public let elapsedSeconds: Double
}

/// Pure-Swift CoreML 9-channel SD 1.5 Inpainting Engine ported from MLXStudio.
/// Uses `jc-builds/sd-v1-5-inpainting-coreml` stored in
/// `~/Library/Application Support/R5Studio/Models/SD15Inpaint/`.
public final class SD15InpaintingEngine: @unchecked Sendable {
    public static let shared = SD15InpaintingEngine()

    public static let repoID = "jc-builds/sd-v1-5-inpainting-coreml"
    public static let folderName = "SD15Inpaint"
    public static let targetSize = 512
    public static let scaleFactor: Float = 0.18215
    public static let requiredModelDirs = [
        "Unet.mlmodelc",
        "VAEEncoder.mlmodelc",
        "VAEDecoder.mlmodelc",
        "TextEncoder.mlmodelc"
    ]

    public static var modelFolder: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("R5Studio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    public static var isModelInstalled: Bool {
        let fm = FileManager.default
        let folder = modelFolder
        return requiredModelDirs.allSatisfy { dir in
            fm.fileExists(atPath: folder.appendingPathComponent(dir, isDirectory: true).path)
        }
    }

    public static func downloadModel(
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let destRoot = modelFolder
        let apiURL = URL(string: "https://huggingface.co/api/models/\(repoID)")!
        let (apiData, _) = try await URLSession.shared.data(from: apiURL)
        guard let json = try JSONSerialization.jsonObject(with: apiData) as? [String: Any],
              let siblings = json["siblings"] as? [[String: Any]] else {
            throw NSError(
                domain: "SD15InpaintingEngine",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "無法解析 HuggingFace 模型檔案清單"]
            )
        }

        let files: [String] = siblings.compactMap { item in
            guard let name = item["rfilename"] as? String else { return nil }
            if name.hasSuffix(".zip") || name == ".gitattributes" || name == "README.md" {
                return nil
            }
            return name
        }
        guard !files.isEmpty else {
            throw NSError(
                domain: "SD15InpaintingEngine",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "找不到可下載的 SD 1.5 模型檔案"]
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)

        for (idx, relPath) in files.enumerated() {
            try Task.checkCancellation()
            let frac = Double(idx) / Double(files.count)
            progress(frac, (relPath as NSString).lastPathComponent)

            let encoded = relPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relPath
            let fileURL = URL(string: "https://huggingface.co/\(repoID)/resolve/main/\(encoded)")!
            let destFile = destRoot.appendingPathComponent(relPath)
            if fm.fileExists(atPath: destFile.path) {
                continue
            }
            try fm.createDirectory(at: destFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (tmpURL, response) = try await URLSession.shared.download(from: fileURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(
                    domain: "SD15InpaintingEngine",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "下載 \(relPath) 失敗 (HTTP \(http.statusCode))"]
                )
            }
            try? fm.removeItem(at: destFile)
            try fm.moveItem(at: tmpURL, to: destFile)
        }
        progress(1.0, "完成")
    }

    // MARK: - Cached Models & Patch Cache

    private struct LoadedSD15 {
        let vaeEncoder: MLModel
        let vaeDecoder: MLModel
        let textEncoder: MLModel
        let unet: MLModel
        let tokenizer: CLIPBPETokenizer?
        let vaeEncoderInputType: MLMultiArrayDataType
    }

    private struct PreparedInpaintInputs {
        let origImage: MLMultiArray
        let maskedImage: MLMultiArray
        let latentMask: MLMultiArray
        let maskBytes: [UInt8]
        let origRGBA: [UInt8]
    }

    private final class CachedSD15Patch: NSObject {
        let cgImage: CGImage
        /// Normalized ROI rect in CoreImage bottom-left 0...1 coordinates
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

    private struct SD15LoopOutput {
        let rawDecoderCG: CGImage
        let matchedCG: CGImage
        let matchSummary: String
    }

    private static let defaultPositivePrompt = "photorealistic, natural seamless background texture, sharp focus, high detail"
    private static let defaultNegativePrompt = "blurry, fog, white haze, washed out, smudged, low quality, artifacts"

    private let lock = NSLock()
    private var sd15Cache: LoadedSD15?
    private var sd15EmbedsCache: [String: MLMultiArray] = [:]
    private let patchCache = NSCache<NSString, CachedSD15Patch>()
    private var _latestDebugSnapshot: SD15DebugSnapshot?
    private let alphasCumprod: [Float]

    public var latestDebugSnapshot: SD15DebugSnapshot? {
        lock.withLock { _latestDebugSnapshot }
    }

    private func setLatestDebugSnapshot(_ snapshot: SD15DebugSnapshot) {
        lock.withLock { _latestDebugSnapshot = snapshot }
    }

    public static var diskPatchCacheFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("SD15Patches", isDirectory: true)
    }

    public func clearMemoryCacheForTesting() {
        patchCache.removeAllObjects()
    }
    // CRITICAL: Must share ImagePipeline.shared.context (.extendedLinearDisplayP3) so that
    // CIImage graphs produced by ImagePipeline.renderCIImage evaluate their linear <-> sRGB
    // tone/color stages identically to what is displayed on screen (zero gamma/brightness corruption).
    private var ciContext: CIContext { ImagePipeline.shared.context }

    private init() {
        patchCache.countLimit = 32
        let numTrain = 1000
        let betaStart = sqrtf(0.00085)
        let betaEnd = sqrtf(0.012)
        var alphas = [Float](repeating: 1.0, count: numTrain)
        var prod: Float = 1.0
        for i in 0..<numTrain {
            let t = Float(i) / Float(numTrain - 1)
            let sqrtBeta = betaStart + t * (betaEnd - betaStart)
            let beta = sqrtBeta * sqrtBeta
            prod *= (1.0 - beta)
            alphas[i] = prod
        }
        self.alphasCumprod = alphas
    }

    private static func deterministicPromptHash(_ prompt: String, _ negativePrompt: String) -> String {
        let digest = SHA256.hash(data: Data("\(prompt)|\(negativePrompt)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func cacheKeyString(for stroke: HealingStroke) -> String {
        let promptHash = deterministicPromptHash(stroke.prompt, stroke.negativePrompt)
        let roiKey = Int((max(1.5, min(4.0, stroke.roiScale)) * 100.0).rounded())
        return "\(stroke.id.uuidString)_\(stroke.seed)_\(stroke.steps)_\(stroke.points.count)_\(Int((stroke.radius * 10000).rounded()))_r\(roiKey)_\(promptHash)"
    }

    private static func cacheKey(for stroke: HealingStroke) -> NSString {
        cacheKeyString(for: stroke) as NSString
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

        // Keep disk cache bounded (max 200 patches)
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

    private func loadPatchFromDisk(key: String) -> CachedSD15Patch? {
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
        let entry = CachedSD15Patch(cgImage: cgImage, normalizedCIROIRect: rect)
        patchCache.setObject(entry, forKey: key as NSString)
        return entry
    }

    public static func computeCIROIRect(for stroke: HealingStroke, extent: CGRect) -> CGRect? {
        guard !stroke.points.isEmpty, extent.width >= 16, extent.height >= 16 else { return nil }
        let shortEdge = min(extent.width, extent.height)
        let longEdge = max(extent.width, extent.height)
        let radiusPx = max(6.0, CGFloat(stroke.radius) * longEdge)
        let contextScale = CGFloat(max(1.5, min(4.0, stroke.roiScale)))

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for pt in stroke.points {
            let x = extent.minX + CGFloat(pt.x) * extent.width
            let y = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        let strokeBox = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
            .insetBy(dx: -radiusPx, dy: -radiusPx)
            .intersection(extent)
        let strokeSpan = max(strokeBox.width, strokeBox.height)
        let sidePx = min(shortEdge, max(CGFloat(Self.targetSize), strokeSpan * contextScale))
        let originX = max(extent.minX, min(extent.maxX - sidePx, strokeBox.midX - sidePx * 0.5))
        let originY = max(extent.minY, min(extent.maxY - sidePx, strokeBox.midY - sidePx * 0.5))
        let roiRect = CGRect(x: originX, y: originY, width: sidePx, height: sidePx)
            .intersection(extent)
            .integral
        return (roiRect.width >= 16 && roiRect.height >= 16) ? roiRect : nil
    }

    /// Returns the square SD 1.5 context ROI rectangle in top-down normalized 0...1 display coordinates,
    /// computed proportionally at a virtual 4096px reference so it accurately reflects `stroke.roiScale` (1.5x...4.0x).
    public static func normalizedDisplayROIRect(for stroke: HealingStroke, imageSize: CGSize) -> CGRect? {
        guard imageSize.width > 1, imageSize.height > 1 else { return nil }
        let aspect = imageSize.width / imageSize.height
        let refLong: CGFloat = 4096.0
        let w: CGFloat = aspect >= 1.0 ? refLong : refLong * aspect
        let h: CGFloat = aspect >= 1.0 ? refLong / aspect : refLong
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        guard let ciRect = computeCIROIRect(for: stroke, extent: extent) else { return nil }
        let nx = ciRect.minX / w
        let nyTop = 1.0 - (ciRect.maxY / h)
        return CGRect(x: nx, y: nyTop, width: ciRect.width / w, height: ciRect.height / h)
    }

    private func placePatch(_ entry: CachedSD15Patch, onto extent: CGRect) -> CIImage {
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

    // MARK: - Public Inpaint Entry

    public func inpaint(
        stroke: HealingStroke,
        on baseImage: CIImage,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> CIImage? {
        guard Self.isModelInstalled, !stroke.points.isEmpty else { return nil }
        let extent = baseImage.extent
        guard !extent.isEmpty, !extent.isInfinite else { return nil }

        let keyStr = Self.cacheKeyString(for: stroke)
        let key = keyStr as NSString
        if let cachedEntry = patchCache.object(forKey: key) ?? loadPatchFromDisk(key: keyStr) {
            onProgress?(1.0, "使用快取結果")
            return placePatch(cachedEntry, onto: extent)
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let work = Task.detached(priority: .userInitiated) { () -> CIImage? in
            if Task.isCancelled { return nil }
            onProgress?(0.05, "裁切 1:1 ROI 與筆刷遮罩...")
            guard let roiRect = Self.computeCIROIRect(for: stroke, extent: extent) else { return nil }

            // Stage 1: Crop original ROI at native pixel resolution first (before resizing to 512x512 for SD 1.5)
            let roiOrigRect = CGRect(origin: .zero, size: roiRect.size)
            let roiOriginalCI = baseImage
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)

            let sx = CGFloat(Self.targetSize) / max(1.0, roiRect.width)
            let sy = CGFloat(Self.targetSize) / max(1.0, roiRect.height)
            let rectTarget = CGRect(x: 0, y: 0, width: Self.targetSize, height: Self.targetSize)

            // Stage 2: Resize original ROI -> 512x512 specifically for SD 1.5 VAEEncoder / UNet / VAEDecoder
            // Core Image automatically converts working space -> sRGB inside createCGImage(_, format: .RGBA8, colorSpace: srgb)
            let roiTarget = roiOriginalCI
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: rectTarget)

            onProgress?(0.12, "載入 SD 1.5 CoreML 模型...")
            guard let bundle = self.loadSD15(from: Self.modelFolder) else {
                return nil
            }
            if Task.isCancelled { return nil }

            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let origROICG = self.ciContext.createCGImage(roiOriginalCI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb)
            guard let imgCG = self.ciContext.createCGImage(roiTarget, from: rectTarget, format: .RGBA8, colorSpace: srgb),
                  let maskBytes = self.rasterizeMaskBytes(stroke: stroke, roiRect: roiRect, extent: extent, size: Self.targetSize),
                  let prep = self.prepareInputs(imgCG: imgCG, maskBytes: maskBytes, size: Self.targetSize, vaeDataType: bundle.vaeEncoderInputType) else {
                return nil
            }
            if Task.isCancelled { return nil }

            let isAutoExtend = stroke.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let posPrompt = isAutoExtend
                ? Self.defaultPositivePrompt
                : stroke.prompt
            let negPrompt = stroke.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? Self.defaultNegativePrompt
                : stroke.negativePrompt
            guard let embeds = self.getOrEncodeSD15Embeds(bundle: bundle, positivePrompt: posPrompt, negativePrompt: negPrompt) else {
                return nil
            }
            if Task.isCancelled { return nil }

            // Use stronger CFG (8.5) when user supplies a custom prompt so SD 1.5 follows it closely;
            // keep MLXStudio's 7.5 for auto-extend (empty prompt).
            let effectiveGuidance: Float = isAutoExtend ? 7.5 : 8.5
            guard let loopOut = self.runSD15Loop(
                bundle: bundle,
                embeds: embeds,
                prep: prep,
                targetSize: Self.targetSize,
                scaleFactor: Self.scaleFactor,
                steps: stroke.steps,
                seed: stroke.seed,
                guidanceScale: effectiveGuidance,
                srgb: srgb,
                onProgress: onProgress
            ) else {
                return nil
            }

            var finalCG = loopOut.matchedCG
            var usedESRGAN = false
            let roiW = Int(roiRect.width.rounded())
            let roiH = Int(roiRect.height.rounded())
            if !Task.isCancelled && (roiW > Self.targetSize || roiH > Self.targetSize) {
                onProgress?(0.92, "Real-ESRGAN 4× 放大再縮放回原 ROI 尺寸 (\(roiW)×\(roiH))...")
                if let upscaled = ImagePipeline.shared.upscalePatchWithRealESRGAN(loopOut.matchedCG, targetSize: roiRect.size) {
                    finalCG = upscaled
                    usedESRGAN = true
                }
            }

            onProgress?(0.96, "快取生成補丁...")
            let normCI = CGRect(
                x: (roiRect.minX - extent.minX) / extent.width,
                y: (roiRect.minY - extent.minY) / extent.height,
                width: roiRect.width / extent.width,
                height: roiRect.height / extent.height
            )
            let entry = CachedSD15Patch(cgImage: finalCG, normalizedCIROIRect: normCI)
            self.patchCache.setObject(entry, forKey: key)
            self.savePatchToDisk(key: keyStr, cgImage: finalCG, normalizedCIROIRect: normCI)
            let placedPatch = self.placePatch(entry, onto: extent)

            // Capture full 6-stage debug snapshot at native ROI resolution (original ROI & final composited)
            let compositedFull = HealingBrushEngine.shared.apply(strokes: [stroke], to: baseImage)
            let compositedROI = compositedFull
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)
            if let maskedCG = self.makeMaskedInputCGImage(origRGBA: prep.origRGBA, maskBytes: prep.maskBytes, size: Self.targetSize, srgb: srgb),
               let maskCG = self.makeMaskCGImage(maskBytes: prep.maskBytes, size: Self.targetSize),
               let finalCompositedCG = self.ciContext.createCGImage(compositedROI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb) {
                let snap = SD15DebugSnapshot(
                    strokeID: stroke.id,
                    roiInput: origROICG ?? imgCG,
                    maskedInput: maskedCG,
                    maskImage: maskCG,
                    vaeDecoderOutput: loopOut.rawDecoderCG,
                    colorMatchedOutput: finalCG,
                    finalComposited: finalCompositedCG,
                    roiPixelSize: roiRect.size,
                    outputPixelSize: CGSize(width: finalCG.width, height: finalCG.height),
                    roiScale: stroke.roiScale,
                    steps: stroke.steps,
                    seed: stroke.seed,
                    prompt: posPrompt,
                    usedESRGAN: usedESRGAN,
                    borderMatchSummary: loopOut.matchSummary,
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
            work.cancel()
        }
    }

    // MARK: - Model Loading & Input Prep

    private func loadSD15(from folder: URL) -> LoadedSD15? {
        lock.lock()
        if let existing = sd15Cache {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU

        guard let vaeEnc = try? MLModel(contentsOf: folder.appendingPathComponent("VAEEncoder.mlmodelc"), configuration: cfg),
              let vaeDec = try? MLModel(contentsOf: folder.appendingPathComponent("VAEDecoder.mlmodelc"), configuration: cfg),
              let txtEnc = try? MLModel(contentsOf: folder.appendingPathComponent("TextEncoder.mlmodelc"), configuration: cfg),
              let unet = try? MLModel(contentsOf: folder.appendingPathComponent("Unet.mlmodelc"), configuration: cfg) else {
            return nil
        }

        let encType = vaeEnc.modelDescription.inputDescriptionsByName.values.first?.multiArrayConstraint?.dataType ?? .float16
        let loaded = LoadedSD15(
            vaeEncoder: vaeEnc,
            vaeDecoder: vaeDec,
            textEncoder: txtEnc,
            unet: unet,
            tokenizer: CLIPBPETokenizer(folder: folder),
            vaeEncoderInputType: encType
        )
        lock.lock()
        sd15Cache = loaded
        lock.unlock()
        return loaded
    }

    private func makeTokenArray(tokens: [Int]) -> MLMultiArray? {
        guard let arr = try? MLMultiArray(shape: [1, 77], dataType: .float32) else { return nil }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float32.self)
        for i in 0..<77 {
            ptr[i] = Float32(i < tokens.count ? tokens[i] : 49407)
        }
        return arr
    }

    private func tokenize(_ text: String, tokenizer: CLIPBPETokenizer?, padToken: Int) -> [Int] {
        if let tokenizer {
            return tokenizer.encode(text, padToken: padToken, maxLength: 77)
        }
        var out = [Int](repeating: padToken, count: 77)
        out[0] = 49406
        out[1] = 49407
        return out
    }

    private func runTextEncoder(_ model: MLModel, tokens: [Int]) -> MLMultiArray? {
        guard let inputIDs = makeTokenArray(tokens: tokens),
              let inName = model.modelDescription.inputDescriptionsByName.keys.first,
              let provider = try? MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(multiArray: inputIDs)]),
              let out = try? model.prediction(from: provider),
              let hidden = out.featureValue(for: "last_hidden_state")?.multiArrayValue
                ?? out.featureValue(for: "hidden_embeds")?.multiArrayValue
                ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first(where: { $0.shape.count == 3 }) else {
            return nil
        }
        return hidden
    }

    private func getOrEncodeSD15Embeds(bundle: LoadedSD15, positivePrompt: String, negativePrompt: String) -> MLMultiArray? {
        let key = "\(positivePrompt)\n---\n\(negativePrompt)"
        lock.lock()
        if let cached = sd15EmbedsCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let negTokens = tokenize(negativePrompt, tokenizer: bundle.tokenizer, padToken: 49407)
        let posTokens = tokenize(positivePrompt, tokenizer: bundle.tokenizer, padToken: 49407)

        guard let negHidden = runTextEncoder(bundle.textEncoder, tokens: negTokens),
              let posHidden = runTextEncoder(bundle.textEncoder, tokens: posTokens),
              let dst = try? MLMultiArray(shape: [2, 768, 1, 77], dataType: .float16) else {
            return nil
        }

        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float16.self)
        let dS0 = dst.strides[0].intValue
        let dS1 = dst.strides[1].intValue
        let dS3 = dst.strides[3].intValue
        let batchList = [negHidden, posHidden]
        for (b, h) in batchList.enumerated() {
            let hS1 = h.strides.count >= 3 ? h.strides[1].intValue : 768
            let hS2 = h.strides.count >= 3 ? h.strides[2].intValue : 1
            for c in 0..<768 {
                for t in 0..<77 {
                    let v = readFloat(from: h, index: t * hS1 + c * hS2)
                    dstPtr[b * dS0 + c * dS1 + t * dS3] = Float16(v)
                }
            }
        }
        lock.lock()
        sd15EmbedsCache[key] = dst
        lock.unlock()
        return dst
    }

    private func rasterizeMaskBytes(stroke: HealingStroke, roiRect: CGRect, extent: CGRect, size: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size * size)
        let ok: Bool = bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bytesPerRow: size,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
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
                for p in pts.dropFirst() {
                    ctx.addLine(to: p)
                }
                ctx.strokePath()
            }
            return true
        }
        return ok ? bytes : nil
    }

    private func prepareInputs(
        imgCG: CGImage,
        maskBytes: [UInt8],
        size: Int,
        vaeDataType: MLMultiArrayDataType
    ) -> PreparedInpaintInputs? {
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let imgCtx = CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        imgCtx.draw(imgCG, in: CGRect(x: 0, y: 0, width: size, height: size))

        // Both CGContext rasterizeMaskBytes and imgCtx.draw(imgCG, ...) store row 0 at the top of the image.
        let topLeftMask = maskBytes

        let lh = size / 8
        let lw = size / 8
        let resolvedType: MLMultiArrayDataType = (vaeDataType == .float32) ? .float32 : .float16
        guard let origImgArr = try? MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: resolvedType),
              let maskedImgArr = try? MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: resolvedType),
              let latentMaskArr = try? MLMultiArray(shape: [1, 1, NSNumber(value: lh), NSNumber(value: lw)], dataType: .float16) else {
            return nil
        }

        let planeStride = size * size
        if resolvedType == .float32 {
            let origPtr = origImgArr.dataPointer.assumingMemoryBound(to: Float32.self)
            let imgPtr = maskedImgArr.dataPointer.assumingMemoryBound(to: Float32.self)
            for i in 0..<planeStride {
                let keep: Float = topLeftMask[i] > 127 ? 0.0 : 1.0
                let r = Float(rgba[i * 4]) / 127.5 - 1.0
                let g = Float(rgba[i * 4 + 1]) / 127.5 - 1.0
                let b = Float(rgba[i * 4 + 2]) / 127.5 - 1.0
                origPtr[i] = r
                origPtr[planeStride + i] = g
                origPtr[planeStride * 2 + i] = b
                imgPtr[i] = r * keep
                imgPtr[planeStride + i] = g * keep
                imgPtr[planeStride * 2 + i] = b * keep
            }
        } else {
            let origPtr = origImgArr.dataPointer.assumingMemoryBound(to: Float16.self)
            let imgPtr = maskedImgArr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<planeStride {
                let keep: Float = topLeftMask[i] > 127 ? 0.0 : 1.0
                let r = Float(rgba[i * 4]) / 127.5 - 1.0
                let g = Float(rgba[i * 4 + 1]) / 127.5 - 1.0
                let b = Float(rgba[i * 4 + 2]) / 127.5 - 1.0
                origPtr[i] = Float16(r)
                origPtr[planeStride + i] = Float16(g)
                origPtr[planeStride * 2 + i] = Float16(b)
                imgPtr[i] = Float16(r * keep)
                imgPtr[planeStride + i] = Float16(g * keep)
                imgPtr[planeStride * 2 + i] = Float16(b * keep)
            }
        }

        let lMskPtr = latentMaskArr.dataPointer.assumingMemoryBound(to: Float16.self)
        for ly in 0..<lh {
            for lx in 0..<lw {
                var isMasked = false
                for dy in 0..<8 {
                    let y = ly * 8 + dy
                    for dx in 0..<8 {
                        if topLeftMask[y * size + (lx * 8 + dx)] > 127 {
                            isMasked = true
                            break
                        }
                    }
                    if isMasked { break }
                }
                lMskPtr[ly * lw + lx] = isMasked ? Float16(1.0) : Float16(0.0)
            }
        }

        return PreparedInpaintInputs(
            origImage: origImgArr,
            maskedImage: maskedImgArr,
            latentMask: latentMaskArr,
            maskBytes: topLeftMask,
            origRGBA: rgba
        )
    }

    // MARK: - DPM-Solver++ 2M Denoising Loop

    private func makeMaskedInputCGImage(origRGBA: [UInt8], maskBytes: [UInt8], size: Int, srgb: CGColorSpace) -> CGImage? {
        let plane = size * size
        var masked = origRGBA
        for i in 0..<plane where maskBytes[i] > 127 {
            masked[i * 4] = 0
            masked[i * 4 + 1] = 0
            masked[i * 4 + 2] = 0
            masked[i * 4 + 3] = 255
        }
        guard let ctx = CGContext(
            data: &masked,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }

    private func makeMaskCGImage(maskBytes: [UInt8], size: Int) -> CGImage? {
        var bytes = maskBytes
        guard let ctx = CGContext(
            data: &bytes,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }

    private func runSD15Loop(
        bundle: LoadedSD15,
        embeds: MLMultiArray,
        prep: PreparedInpaintInputs,
        targetSize: Int,
        scaleFactor: Float,
        steps: Int,
        seed: UInt32,
        guidanceScale: Float,
        srgb: CGColorSpace,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) -> SD15LoopOutput? {
        let lh = targetSize / 8
        let lw = targetSize / 8
        onProgress?(0.22, "VAE Encoder 編碼遮罩影像...")
        guard let origLatent = encodeVAE(vaeEncoder: bundle.vaeEncoder, maskedImage: prep.origImage, lh: lh, lw: lw, scaleFactor: scaleFactor),
              let maskedLatent = encodeVAE(vaeEncoder: bundle.vaeEncoder, maskedImage: prep.maskedImage, lh: lh, lw: lw, scaleFactor: scaleFactor) else {
            return nil
        }

        let stepCount = max(4, min(25, steps))
        let initNoise = makeSeededNoise(count: 4 * lh * lw, seed: seed)
        var latents = initNoise
        let timesteps = makeDDIMTimesteps(steps: stepCount)
        var prevPredX0: [Float]?
        var prevH: Float?

        for i in 0..<stepCount {
            if Task.isCancelled { return nil }
            onProgress?(0.25 + 0.65 * Double(i + 1) / Double(stepCount), "SD 1.5 UNet 生成中 (Step \(i + 1) / \(stepCount))...")
            let t = timesteps[i]
            let tPrev = (i + 1 < stepCount) ? timesteps[i + 1] : -1

            guard let sampleArr = build9ChannelSample(latents: latents, latentMask: prep.latentMask, maskedLatent: maskedLatent, lh: lh, lw: lw),
                  let tArr = makeTimestepArray(timestep: t) else {
                return nil
            }

            let dict: [String: MLFeatureValue] = [
                "sample": MLFeatureValue(multiArray: sampleArr),
                "timestep": MLFeatureValue(multiArray: tArr),
                "encoder_hidden_states": MLFeatureValue(multiArray: embeds)
            ]
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: dict),
                  let out = try? bundle.unet.prediction(from: provider),
                  let noisePred = out.featureValue(for: "noise_pred")?.multiArrayValue
                    ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
                return nil
            }

            dpmSolver2MStep(
                latents: &latents,
                noisePred: noisePred,
                t: t,
                tPrev: tPrev,
                guidanceScale: guidanceScale,
                isFinalOrPenultimate: i >= stepCount - 2,
                prevPredX0: &prevPredX0,
                prevH: &prevH
            )
            anchorUnmaskedLatents(
                latents: &latents,
                origLatent: origLatent,
                initNoise: initNoise,
                latentMask: prep.latentMask,
                lh: lh,
                lw: lw,
                tPrev: tPrev
            )
        }

        if Task.isCancelled { return nil }
        return decodeVAE(
            vaeDecoder: bundle.vaeDecoder,
            latents: latents,
            lh: lh,
            lw: lw,
            targetSize: targetSize,
            scaleFactor: scaleFactor,
            origRGBA: prep.origRGBA,
            maskBytes: prep.maskBytes,
            srgb: srgb
        )
    }

    private func anchorUnmaskedLatents(
        latents: inout [Float],
        origLatent: [Float],
        initNoise: [Float],
        latentMask: MLMultiArray,
        lh: Int,
        lw: Int,
        tPrev: Int
    ) {
        let plane = lh * lw
        let mPtr = latentMask.dataPointer.assumingMemoryBound(to: Float16.self)
        let alphaPrev: Float = (tPrev >= 0) ? alphasCumprod[max(0, min(999, tPrev))] : 1.0
        let mu = sqrtf(alphaPrev)
        let sigma = sqrtf(max(0.0, 1.0 - alphaPrev))

        for c in 0..<4 {
            let off = c * plane
            for p in 0..<plane {
                if Float(mPtr[p]) < 0.5 {
                    let targetVal = (tPrev >= 0) ? (mu * origLatent[off + p] + sigma * initNoise[off + p]) : origLatent[off + p]
                    latents[off + p] = targetVal
                }
            }
        }
    }

    private func encodeVAE(
        vaeEncoder: MLModel,
        maskedImage: MLMultiArray,
        lh: Int,
        lw: Int,
        scaleFactor: Float
    ) -> [Float]? {
        guard let inName = vaeEncoder.modelDescription.inputDescriptionsByName.keys.first,
              let provider = try? MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(multiArray: maskedImage)]),
              let out = try? vaeEncoder.prediction(from: provider),
              let latentOut = out.featureValue(for: "latent")?.multiArrayValue
                ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
            return nil
        }

        let count = 4 * lh * lw
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            result[i] = readFloat(from: latentOut, index: i) * scaleFactor
        }
        return result
    }

    private func decodeVAE(
        vaeDecoder: MLModel,
        latents: [Float],
        lh: Int,
        lw: Int,
        targetSize: Int,
        scaleFactor: Float,
        origRGBA: [UInt8],
        maskBytes: [UInt8],
        srgb: CGColorSpace
    ) -> SD15LoopOutput? {
        let decType = vaeDecoder.modelDescription.inputDescriptionsByName.values.first?.multiArrayConstraint?.dataType ?? .float32
        let resolvedType: MLMultiArrayDataType = (decType == .float32) ? .float32 : .float16
        guard let zArr = try? MLMultiArray(shape: [1, 4, NSNumber(value: lh), NSNumber(value: lw)], dataType: resolvedType) else {
            return nil
        }

        if resolvedType == .float32 {
            let zPtr = zArr.dataPointer.assumingMemoryBound(to: Float32.self)
            for i in 0..<latents.count {
                zPtr[i] = latents[i] / scaleFactor
            }
        } else {
            let zPtr = zArr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<latents.count {
                zPtr[i] = Float16(latents[i] / scaleFactor)
            }
        }

        guard let inName = vaeDecoder.modelDescription.inputDescriptionsByName.keys.first,
              let provider = try? MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(multiArray: zArr)]),
              let out = try? vaeDecoder.prediction(from: provider),
              let imgArr = out.featureValue(for: "image")?.multiArrayValue
                ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
            return nil
        }

        let plane = targetSize * targetSize
        var rgba = [UInt8](repeating: 255, count: plane * 4)

        // Build a fast 24px local border ring around the mask via 2-pass separable sliding-window dilation
        // so faraway blown-out sky/doorway highlights never skew the color/brightness alignment.
        let ringRadius = 24
        var hDilated = [UInt8](repeating: 0, count: plane)
        for y in 0..<targetSize {
            let rowOff = y * targetSize
            var count = 0
            for x in 0..<min(ringRadius + 1, targetSize) {
                if maskBytes[rowOff + x] > 127 { count += 1 }
            }
            for x in 0..<targetSize {
                if count > 0 { hDilated[rowOff + x] = 1 }
                let outX = x - ringRadius
                if outX >= 0 && maskBytes[rowOff + outX] > 127 { count -= 1 }
                let inX = x + ringRadius + 1
                if inX < targetSize && maskBytes[rowOff + inX] > 127 { count += 1 }
            }
        }
        var dilated24 = [UInt8](repeating: 0, count: plane)
        for x in 0..<targetSize {
            var count = 0
            for y in 0..<min(ringRadius + 1, targetSize) {
                if hDilated[y * targetSize + x] != 0 { count += 1 }
            }
            for y in 0..<targetSize {
                if count > 0 { dilated24[y * targetSize + x] = 1 }
                let outY = y - ringRadius
                if outY >= 0 && hDilated[outY * targetSize + x] != 0 { count -= 1 }
                let inY = y + ringRadius + 1
                if inY < targetSize && hDilated[inY * targetSize + x] != 0 { count += 1 }
            }
        }

        var ringOrigR: Double = 0, ringOrigG: Double = 0, ringOrigB: Double = 0
        var ringDecR: Double = 0, ringDecG: Double = 0, ringDecB: Double = 0
        var ringCount: Double = 0
        var fallbackOrigR: Double = 0, fallbackOrigG: Double = 0, fallbackOrigB: Double = 0
        var fallbackDecR: Double = 0, fallbackDecG: Double = 0, fallbackDecB: Double = 0
        var fallbackCount: Double = 0

        for i in 0..<plane {
            let r = max(0.0, min(1.0, (readFloat(from: imgArr, index: i) + 1.0) * 0.5))
            let g = max(0.0, min(1.0, (readFloat(from: imgArr, index: plane + i) + 1.0) * 0.5))
            let b = max(0.0, min(1.0, (readFloat(from: imgArr, index: plane * 2 + i) + 1.0) * 0.5))
            let rU8 = UInt8((r * 255.0).rounded())
            let gU8 = UInt8((g * 255.0).rounded())
            let bU8 = UInt8((b * 255.0).rounded())
            rgba[i * 4] = rU8
            rgba[i * 4 + 1] = gU8
            rgba[i * 4 + 2] = bU8
            rgba[i * 4 + 3] = 255

            if maskBytes[i] <= 127 {
                let oR = origRGBA[i * 4]
                let oG = origRGBA[i * 4 + 1]
                let oB = origRGBA[i * 4 + 2]
                let isClipped = (oR > 250 && oG > 250 && oB > 250) || (oR < 5 && oG < 5 && oB < 5)
                if dilated24[i] != 0 && !isClipped {
                    ringOrigR += Double(oR); ringOrigG += Double(oG); ringOrigB += Double(oB)
                    ringDecR += Double(rU8); ringDecG += Double(gU8); ringDecB += Double(bU8)
                    ringCount += 1.0
                }
                fallbackOrigR += Double(oR)
                fallbackOrigG += Double(oG)
                fallbackOrigB += Double(oB)
                fallbackDecR += Double(rU8)
                fallbackDecG += Double(gU8)
                fallbackDecB += Double(bU8)
                fallbackCount += 1.0
            }
        }

        // Capture raw VAE Decoder output BEFORE 24px border ring color alignment
        var rawCopy = rgba
        let rawDecoderCG: CGImage? = {
            guard let rawCtx = CGContext(
                data: &rawCopy,
                width: targetSize,
                height: targetSize,
                bitsPerComponent: 8,
                bytesPerRow: targetSize * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return rawCtx.makeImage()
        }()

        // Clean additive mean alignment on the 24px local border ring (matches MLXStudio's additive
        // color offset without contrast gain distortion, while ignoring faraway clipped sky/doorway highlights)
        var matchSummary = "無邊界調整"
        if ringCount >= 32.0 {
            let dR = max(-48.0, min(48.0, (ringOrigR - ringDecR) / ringCount))
            let dG = max(-48.0, min(48.0, (ringOrigG - ringDecG) / ringCount))
            let dB = max(-48.0, min(48.0, (ringOrigB - ringDecB) / ringCount))
            matchSummary = String(
                format: "24px環 (n=%d) ΔRGB(%+.1f, %+.1f, %+.1f)",
                Int(ringCount), dR, dG, dB
            )

            for i in 0..<plane {
                if maskBytes[i] > 127 {
                    rgba[i * 4] = UInt8(max(0.0, min(255.0, (Double(rgba[i * 4]) + dR).rounded())))
                    rgba[i * 4 + 1] = UInt8(max(0.0, min(255.0, (Double(rgba[i * 4 + 1]) + dG).rounded())))
                    rgba[i * 4 + 2] = UInt8(max(0.0, min(255.0, (Double(rgba[i * 4 + 2]) + dB).rounded())))
                }
            }
        } else if fallbackCount >= 32.0 {
            let dR = max(-48.0, min(48.0, (fallbackOrigR - fallbackDecR) / fallbackCount))
            let dG = max(-48.0, min(48.0, (fallbackOrigG - fallbackDecG) / fallbackCount))
            let dB = max(-48.0, min(48.0, (fallbackOrigB - fallbackDecB) / fallbackCount))
            matchSummary = String(format: "全域偏移 ΔRGB(%+.1f, %+.1f, %+.1f)", dR, dG, dB)
            for i in 0..<plane {
                if maskBytes[i] > 127 {
                    rgba[i * 4] = UInt8(max(0.0, min(255.0, Double(rgba[i * 4]) + dR)))
                    rgba[i * 4 + 1] = UInt8(max(0.0, min(255.0, Double(rgba[i * 4 + 1]) + dG)))
                    rgba[i * 4 + 2] = UInt8(max(0.0, min(255.0, Double(rgba[i * 4 + 2]) + dB)))
                }
            }
        }

        guard let ctx = CGContext(
            data: &rgba,
            width: targetSize,
            height: targetSize,
            bitsPerComponent: 8,
            bytesPerRow: targetSize * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let matchedCG = ctx.makeImage() else { return nil }
        return SD15LoopOutput(
            rawDecoderCG: rawDecoderCG ?? matchedCG,
            matchedCG: matchedCG,
            matchSummary: matchSummary
        )
    }

    private func build9ChannelSample(
        latents: [Float],
        latentMask: MLMultiArray,
        maskedLatent: [Float],
        lh: Int,
        lw: Int
    ) -> MLMultiArray? {
        guard let sample = try? MLMultiArray(shape: [2, 9, NSNumber(value: lh), NSNumber(value: lw)], dataType: .float16) else {
            return nil
        }
        let sPtr = sample.dataPointer.assumingMemoryBound(to: Float16.self)
        let plane = lh * lw
        let batchStride = 9 * plane
        let mPtr = latentMask.dataPointer.assumingMemoryBound(to: Float16.self)

        for b in 0..<2 {
            let bOff = b * batchStride
            for c in 0..<4 {
                let srcOff = c * plane
                let dstOff = bOff + srcOff
                for i in 0..<plane {
                    sPtr[dstOff + i] = Float16(latents[srcOff + i])
                }
            }
            let mOff = bOff + 4 * plane
            for i in 0..<plane {
                sPtr[mOff + i] = mPtr[i]
            }
            for c in 0..<4 {
                let srcOff = c * plane
                let dstOff = bOff + (5 + c) * plane
                for i in 0..<plane {
                    sPtr[dstOff + i] = Float16(maskedLatent[srcOff + i])
                }
            }
        }
        return sample
    }

    private func makeTimestepArray(timestep: Int) -> MLMultiArray? {
        guard let arr = try? MLMultiArray(shape: [2], dataType: .float16) else { return nil }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
        ptr[0] = Float16(timestep)
        ptr[1] = Float16(timestep)
        return arr
    }

    public static func ddimTimesteps(for steps: Int) -> [Int] {
        let clamped = max(4, min(25, steps))
        let stride = 1000.0 / Float(max(1, clamped))
        return (0..<clamped).map { i in
            max(1, min(999, Int((999.0 - Float(i) * stride).rounded())))
        }
    }

    private func makeDDIMTimesteps(steps: Int) -> [Int] {
        Self.ddimTimesteps(for: steps)
    }

    private func dpmSolver2MStep(
        latents: inout [Float],
        noisePred: MLMultiArray,
        t: Int,
        tPrev: Int,
        guidanceScale: Float,
        isFinalOrPenultimate: Bool,
        prevPredX0: inout [Float]?,
        prevH: inout Float?
    ) {
        let count = latents.count
        let alphaT = alphasCumprod[max(0, min(999, t))]
        let muT = sqrtf(alphaT)
        let sigmaT = sqrtf(max(1e-6, 1.0 - alphaT))
        let lambdaT = logf(max(1e-6, muT) / sigmaT)

        var currentPredX0 = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let uncond = readFloat(from: noisePred, index: i)
            let cond = readFloat(from: noisePred, index: count + i)
            let noise = uncond + guidanceScale * (cond - uncond)
            currentPredX0[i] = (latents[i] - sigmaT * noise) / max(1e-5, muT)
        }

        if tPrev < 0 {
            latents = currentPredX0
            prevPredX0 = nil
            prevH = nil
            return
        }

        let alphaPrev = alphasCumprod[max(0, min(999, tPrev))]
        let muPrev = sqrtf(alphaPrev)
        let sigmaPrev = sqrtf(max(1e-6, 1.0 - alphaPrev))
        let lambdaPrev = logf(max(1e-6, muPrev) / sigmaPrev)
        let h = lambdaPrev - lambdaT
        let coeff1 = sigmaPrev / sigmaT
        let coeff2 = muPrev * (-expm1f(-h))

        if !isFinalOrPenultimate, let prevX0 = prevPredX0, let lastH = prevH, abs(h) > 1e-6 {
            let r = max(0.5, min(2.0, lastH / h))
            let k1 = 1.0 + 0.5 / r
            let k2 = 0.5 / r
            for i in 0..<count {
                let d = k1 * currentPredX0[i] - k2 * prevX0[i]
                latents[i] = coeff1 * latents[i] + coeff2 * d
            }
        } else {
            for i in 0..<count {
                latents[i] = coeff1 * latents[i] + coeff2 * currentPredX0[i]
            }
        }

        prevPredX0 = currentPredX0
        prevH = h
    }

    private func makeSeededNoise(count: Int, seed: UInt32) -> [Float] {
        var state: UInt64 = UInt64(seed) &+ 0x9E3779B97F4A7C15
        @inline(__always)
        func nextUniform() -> Float {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            let u = Float(z >> 40) / Float(1 << 24)
            return max(1e-6, min(0.999999, u))
        }

        var out = [Float](repeating: 0, count: count)
        var i = 0
        while i < count {
            let u1 = nextUniform()
            let u2 = nextUniform()
            let mag = sqrtf(-2.0 * logf(u1))
            let theta = 2.0 * Float.pi * u2
            out[i] = mag * cosf(theta)
            if i + 1 < count {
                out[i + 1] = mag * sinf(theta)
            }
            i += 2
        }
        return out
    }

    private func readFloat(from array: MLMultiArray, index: Int) -> Float {
        switch array.dataType {
        case .float16:
            return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[index])
        case .float32:
            return array.dataPointer.assumingMemoryBound(to: Float32.self)[index]
        default:
            return array[index].floatValue
        }
    }
}
