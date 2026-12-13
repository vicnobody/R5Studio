import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
@preconcurrency import CoreML
import Foundation
import Metal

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
        let encoderHiddenStates: MLMultiArray // [2, 768, 1, 77] Float16
    }

    private let lock = NSLock()
    private var sd15Cache: LoadedSD15?
    private let patchCache = NSCache<NSString, CIImage>()
    private let alphasCumprod: [Float]
    private lazy var ciContext: CIContext = {
        if let dev = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: dev, options: [.cacheIntermediates: false])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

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

    private static func cacheKey(for stroke: HealingStroke, extent: CGRect) -> NSString {
        "\(stroke.id.uuidString)_\(stroke.seed)_\(stroke.steps)_\(stroke.points.count)_\(Int((stroke.radius * 10000).rounded()))_\(Int(extent.width))x\(Int(extent.height))" as NSString
    }

    public func cachedPatch(for stroke: HealingStroke, extent: CGRect) -> CIImage? {
        patchCache.object(forKey: Self.cacheKey(for: stroke, extent: extent))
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

        let key = Self.cacheKey(for: stroke, extent: extent)
        if let cached = patchCache.object(forKey: key) {
            onProgress?(1.0, "使用快取結果")
            return cached
        }

        let work = Task.detached(priority: .userInitiated) { () -> CIImage? in
            if Task.isCancelled { return nil }
            onProgress?(0.05, "裁切 1:1 ROI 與筆刷遮罩...")
            let shortEdge = min(extent.width, extent.height)
            let longEdge = max(extent.width, extent.height)
            let radiusPx = max(6.0, CGFloat(stroke.radius) * longEdge)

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
            let sidePx = min(shortEdge, max(CGFloat(Self.targetSize), strokeSpan * 2.4))
            let originX = max(extent.minX, min(extent.maxX - sidePx, strokeBox.midX - sidePx * 0.5))
            let originY = max(extent.minY, min(extent.maxY - sidePx, strokeBox.midY - sidePx * 0.5))
            let roiRect = CGRect(x: originX, y: originY, width: sidePx, height: sidePx)
                .intersection(extent)
                .integral
            guard roiRect.width >= 16, roiRect.height >= 16 else { return nil }

            let sx = CGFloat(Self.targetSize) / max(1.0, roiRect.width)
            let sy = CGFloat(Self.targetSize) / max(1.0, roiRect.height)
            let rectTarget = CGRect(x: 0, y: 0, width: Self.targetSize, height: Self.targetSize)

            // Convert extended linear working space -> sRGB perceptual space before encoding
            let linToSRGB = CIFilter.linearToSRGBToneCurve()
            linToSRGB.inputImage = baseImage.cropped(to: roiRect)
            let roiSRGB = (linToSRGB.outputImage ?? baseImage.cropped(to: roiRect))
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: rectTarget)

            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let imgCG = self.ciContext.createCGImage(roiSRGB, from: rectTarget, format: .RGBA8, colorSpace: srgb),
                  let maskBytes = self.rasterizeMaskBytes(stroke: stroke, roiRect: roiRect, extent: extent, size: Self.targetSize),
                  let (maskedImgArr, latentMaskArr) = self.prepareInputs(imgCG: imgCG, maskBytes: maskBytes, size: Self.targetSize) else {
                return nil
            }

            if Task.isCancelled { return nil }
            onProgress?(0.12, "載入 SD 1.5 CoreML 模型...")
            guard let bundle = self.loadSD15(from: Self.modelFolder) else {
                return nil
            }
            if Task.isCancelled { return nil }

            guard let outCG = self.runSD15Loop(
                bundle: bundle,
                maskedImage: maskedImgArr,
                latentMask: latentMaskArr,
                targetSize: Self.targetSize,
                scaleFactor: Self.scaleFactor,
                steps: stroke.steps,
                seed: stroke.seed,
                guidanceScale: 7.5,
                srgb: srgb,
                onProgress: onProgress
            ) else {
                return nil
            }

            onProgress?(0.94, "轉換線性色彩空間並快取補丁...")
            let srgbToLin = CIFilter.sRGBToneCurveToLinear()
            srgbToLin.inputImage = CIImage(cgImage: outCG)
            let linearPatch = srgbToLin.outputImage ?? CIImage(cgImage: outCG)

            let placedPatch = linearPatch
                .transformed(by: CGAffineTransform(scaleX: roiRect.width / CGFloat(Self.targetSize), y: roiRect.height / CGFloat(Self.targetSize)))
                .transformed(by: CGAffineTransform(translationX: roiRect.origin.x, y: roiRect.origin.y))
                .cropped(to: roiRect)
                .insertingIntermediate(cache: true)

            self.patchCache.setObject(placedPatch, forKey: key)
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
              let unet = try? MLModel(contentsOf: folder.appendingPathComponent("Unet.mlmodelc"), configuration: cfg),
              let hidden = encodeEmptyTextSD15(textEncoder: txtEnc) else {
            return nil
        }

        let loaded = LoadedSD15(
            vaeEncoder: vaeEnc,
            vaeDecoder: vaeDec,
            textEncoder: txtEnc,
            unet: unet,
            encoderHiddenStates: hidden
        )
        lock.lock()
        sd15Cache = loaded
        lock.unlock()
        return loaded
    }

    private func encodeEmptyTextSD15(textEncoder: MLModel) -> MLMultiArray? {
        guard let inputIDs = try? MLMultiArray(shape: [1, 77], dataType: .float32) else { return nil }
        let ptr = inputIDs.dataPointer.assumingMemoryBound(to: Float32.self)
        ptr[0] = 49406.0
        for i in 1..<77 { ptr[i] = 49407.0 }

        guard let inName = textEncoder.modelDescription.inputDescriptionsByName.keys.first,
              let provider = try? MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(multiArray: inputIDs)]),
              let out = try? textEncoder.prediction(from: provider),
              let hidden = out.featureValue(for: "last_hidden_state")?.multiArrayValue
                ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first(where: { $0.shape.count == 3 }) else {
            return nil
        }

        guard let dst = try? MLMultiArray(shape: [2, 768, 1, 77], dataType: .float16) else { return nil }
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float16.self)
        for b in 0..<2 {
            for c in 0..<768 {
                for t in 0..<77 {
                    let v = readFloat(from: hidden, index: t * 768 + c)
                    dstPtr[b * (768 * 77) + c * 77 + t] = Float16(v)
                }
            }
        }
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
            let strokeDia = max(6.0, CGFloat(stroke.radius) * longEdge * 2.0 * max(scaleX, scaleY) * 1.15)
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
        size: Int
    ) -> (maskedImage: MLMultiArray, latentMask: MLMultiArray)? {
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

        // Flip CGContext bottom-left maskBytes -> top-left to match CGContext RGBA8 draw
        var topLeftMask = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            let srcRow = (size - 1 - y) * size
            let dstRow = y * size
            for x in 0..<size {
                topLeftMask[dstRow + x] = maskBytes[srcRow + x]
            }
        }

        let lh = size / 8
        let lw = size / 8
        guard let maskedImgArr = try? MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float16),
              let latentMaskArr = try? MLMultiArray(shape: [1, 1, NSNumber(value: lh), NSNumber(value: lw)], dataType: .float16) else {
            return nil
        }

        let imgPtr = maskedImgArr.dataPointer.assumingMemoryBound(to: Float16.self)
        let planeStride = size * size
        for y in 0..<size {
            for x in 0..<size {
                let idx = y * size + x
                let keep: Float = topLeftMask[idx] > 127 ? 0.0 : 1.0
                let r = (Float(rgba[idx * 4]) / 127.5 - 1.0) * keep
                let g = (Float(rgba[idx * 4 + 1]) / 127.5 - 1.0) * keep
                let b = (Float(rgba[idx * 4 + 2]) / 127.5 - 1.0) * keep
                imgPtr[idx] = Float16(r)
                imgPtr[planeStride + idx] = Float16(g)
                imgPtr[planeStride * 2 + idx] = Float16(b)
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

        return (maskedImgArr, latentMaskArr)
    }

    // MARK: - DDIM Denoising Loop

    private func runSD15Loop(
        bundle: LoadedSD15,
        maskedImage: MLMultiArray,
        latentMask: MLMultiArray,
        targetSize: Int,
        scaleFactor: Float,
        steps: Int,
        seed: UInt32,
        guidanceScale: Float,
        srgb: CGColorSpace,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) -> CGImage? {
        let lh = targetSize / 8
        let lw = targetSize / 8
        onProgress?(0.22, "VAE Encoder 編碼遮罩影像...")
        guard let maskedLatent = encodeVAE(vaeEncoder: bundle.vaeEncoder, maskedImage: maskedImage, lh: lh, lw: lw, scaleFactor: scaleFactor) else {
            return nil
        }

        let stepCount = max(4, min(25, steps))
        var latents = makeSeededNoise(count: 4 * lh * lw, seed: seed)
        let timesteps = makeDDIMTimesteps(steps: stepCount)

        for i in 0..<stepCount {
            if Task.isCancelled { return nil }
            onProgress?(0.25 + 0.65 * Double(i + 1) / Double(stepCount), "SD 1.5 UNet 生成中 (Step \(i + 1) / \(stepCount))...")
            let t = timesteps[i]
            let tPrev = (i + 1 < stepCount) ? timesteps[i + 1] : -1

            guard let sampleArr = build9ChannelSample(latents: latents, latentMask: latentMask, maskedLatent: maskedLatent, lh: lh, lw: lw),
                  let tArr = makeTimestepArray(timestep: t) else {
                return nil
            }

            let dict: [String: MLFeatureValue] = [
                "sample": MLFeatureValue(multiArray: sampleArr),
                "timestep": MLFeatureValue(multiArray: tArr),
                "encoder_hidden_states": MLFeatureValue(multiArray: bundle.encoderHiddenStates)
            ]
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: dict),
                  let out = try? bundle.unet.prediction(from: provider),
                  let noisePred = out.featureValue(for: "noise_pred")?.multiArrayValue
                    ?? out.featureNames.compactMap({ out.featureValue(for: $0)?.multiArrayValue }).first else {
                return nil
            }

            ddimStep(latents: &latents, noisePred: noisePred, t: t, tPrev: tPrev, guidanceScale: guidanceScale)
        }

        if Task.isCancelled { return nil }
        return decodeVAE(vaeDecoder: bundle.vaeDecoder, latents: latents, lh: lh, lw: lw, targetSize: targetSize, scaleFactor: scaleFactor, srgb: srgb)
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
        srgb: CGColorSpace
    ) -> CGImage? {
        guard let zArr = try? MLMultiArray(shape: [1, 4, NSNumber(value: lh), NSNumber(value: lw)], dataType: .float16) else {
            return nil
        }
        let zPtr = zArr.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<latents.count {
            zPtr[i] = Float16(latents[i] / scaleFactor)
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
        for i in 0..<plane {
            let r = max(0.0, min(1.0, (readFloat(from: imgArr, index: i) + 1.0) * 0.5))
            let g = max(0.0, min(1.0, (readFloat(from: imgArr, index: plane + i) + 1.0) * 0.5))
            let b = max(0.0, min(1.0, (readFloat(from: imgArr, index: plane * 2 + i) + 1.0) * 0.5))
            rgba[i * 4] = UInt8((r * 255.0).rounded())
            rgba[i * 4 + 1] = UInt8((g * 255.0).rounded())
            rgba[i * 4 + 2] = UInt8((b * 255.0).rounded())
            rgba[i * 4 + 3] = 255
        }

        guard let ctx = CGContext(
            data: &rgba,
            width: targetSize,
            height: targetSize,
            bitsPerComponent: 8,
            bytesPerRow: targetSize * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return ctx.makeImage()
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

    private func makeDDIMTimesteps(steps: Int) -> [Int] {
        (0..<steps).map { i in
            let ratio = Float(steps - 1 - i) / Float(max(1, steps - 1))
            return Int((ratio * 999.0).rounded())
        }
    }

    private func ddimStep(
        latents: inout [Float],
        noisePred: MLMultiArray,
        t: Int,
        tPrev: Int,
        guidanceScale: Float
    ) {
        let count = latents.count
        let alphaT = alphasCumprod[max(0, min(999, t))]
        let alphaPrev: Float = (tPrev >= 0) ? alphasCumprod[max(0, min(999, tPrev))] : 1.0
        let sqrtAlphaT = sqrtf(alphaT)
        let sqrtOneMinusAlphaT = sqrtf(max(0.0, 1.0 - alphaT))
        let sqrtAlphaPrev = sqrtf(alphaPrev)
        let sqrtOneMinusAlphaPrev = sqrtf(max(0.0, 1.0 - alphaPrev))

        for i in 0..<count {
            let uncond = readFloat(from: noisePred, index: i)
            let cond = readFloat(from: noisePred, index: count + i)
            let noise = uncond + guidanceScale * (cond - uncond)
            let predX0 = (latents[i] - sqrtOneMinusAlphaT * noise) / max(1e-5, sqrtAlphaT)
            latents[i] = sqrtAlphaPrev * predX0 + sqrtOneMinusAlphaPrev * noise
        }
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
