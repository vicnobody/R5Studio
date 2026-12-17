import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import Foundation
import Metal

/// 60fps GPU Healing & Clone Brush Engine.
/// - `.heal`: Uses CoreML `LaMa` (800×800 Crop & Stitch) when available, caching generated patches
///   for 60fps interactive sliders, with Frequency-Separation fallback when LaMa is absent.
/// - `.clone`: Direct shifted source sampling with feathered brush mask.
/// Executes at Stage 0.5 (before exposure, tone, ML/Smart Enhance) so healed regions
/// naturally inherit all downstream non-destructive grading.
public final class HealingBrushEngine: @unchecked Sendable {
    public static let shared = HealingBrushEngine()

    private let modelLock = NSLock()
    private var cachedLaMaModel: MLModel?
    private var didAttemptLaMaLoad = false
    private let lamaPatchCache = NSCache<NSString, CIImage>()
    private lazy var ciContext: CIContext = {
        if let dev = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: dev, options: [.cacheIntermediates: true])
        }
        return CIContext(options: [.cacheIntermediates: true])
    }()

    private init() {
        lamaPatchCache.countLimit = 48
    }

    public static var isLaMaAvailable: Bool {
        ModelRegistry.resolveModelURL(fileName: "LaMa.mlmodelc") != nil
            || ModelRegistry.resolveModelURL(fileName: "LaMa.mlpackage") != nil
    }

    private func loadLaMaModel() -> MLModel? {
        modelLock.lock()
        if let cached = cachedLaMaModel {
            modelLock.unlock()
            return cached
        }
        if didAttemptLaMaLoad {
            modelLock.unlock()
            return nil
        }
        didAttemptLaMaLoad = true
        modelLock.unlock()

        let fm = FileManager.default
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU

        var loaded: MLModel?
        if let compiledURL = ModelRegistry.resolveModelURL(fileName: "LaMa.mlmodelc") {
            loaded = try? MLModel(contentsOf: compiledURL, configuration: config)
        } else if let pkgURL = ModelRegistry.resolveModelURL(fileName: "LaMa.mlpackage") {
            if let tempCompiled = try? MLModel.compileModel(at: pkgURL) {
                let persistentCompiled = pkgURL.deletingPathExtension().appendingPathExtension("mlmodelc")
                if !fm.fileExists(atPath: persistentCompiled.path) {
                    try? fm.copyItem(at: tempCompiled, to: persistentCompiled)
                }
                let loadURL = fm.fileExists(atPath: persistentCompiled.path) ? persistentCompiled : tempCompiled
                loaded = try? MLModel(contentsOf: loadURL, configuration: config)
            }
        }

        modelLock.lock()
        cachedLaMaModel = loaded
        modelLock.unlock()
        return loaded
    }

    /// Picks a clean nearby sample offset in normalized top-left UI coordinates when
    /// the user paints without Option-clicking a custom source point first.
    public static func autoSourceOffset(for points: [HealingPoint], radius: Double) -> HealingPoint {
        guard !points.isEmpty else { return HealingPoint(x: 0.08, y: 0.0) }
        let avgX = points.reduce(0.0) { $0 + $1.x } / Double(points.count)
        let step = max(0.06, radius * 2.8)
        let dx = (avgX + step <= 0.94) ? step : -step
        return HealingPoint(x: dx, y: 0.0)
    }

    public func apply(strokes: [HealingStroke], to image: CIImage, isUnboostedRAW: Bool = false) -> CIImage {
        guard !strokes.isEmpty else { return image }
        let extent = image.extent
        guard extent.width > 4, extent.height > 4, extent.width.isFinite, extent.height.isFinite else {
            return image
        }

        var current = image
        let longEdge = max(extent.width, extent.height)

        for stroke in strokes where stroke.isVisible && !stroke.points.isEmpty {
            guard let mask = buildFeatheredMask(for: stroke, extent: extent) else { continue }

            let patch: CIImage
            switch stroke.mode {
            case .clone:
                patch = makeShiftedSource(stroke: stroke, current: current, extent: extent)

            case .heal:
                if let lamaPatch = runLaMaInpaint(stroke: stroke, on: current, extent: extent) {
                    patch = lamaPatch
                } else {
                    patch = applyFrequencySeparationHeal(
                        stroke: stroke,
                        current: current,
                        extent: extent,
                        longEdge: longEdge
                    )
                }

            case .flux2Generative:
                if let fluxPatch = Flux2InpaintingEngine.shared.cachedPatch(for: stroke, extent: extent) {
                    let placed = fluxPatch.composited(over: current).cropped(to: extent)
                    patch = restoreHDRHeadroomIfNeeded(
                        patch: placed,
                        base: current,
                        stroke: stroke,
                        extent: extent,
                        longEdge: longEdge,
                        isUnboostedRAW: isUnboostedRAW
                    )
                } else {
                    continue
                }

            case .qwenGenerative:
                if let qwenPatch = QwenImageInpaintingEngine.shared.cachedPatch(for: stroke, extent: extent) {
                    let placed = qwenPatch.composited(over: current).cropped(to: extent)
                    patch = restoreHDRHeadroomIfNeeded(
                        patch: placed,
                        base: current,
                        stroke: stroke,
                        extent: extent,
                        longEdge: longEdge,
                        isUnboostedRAW: isUnboostedRAW
                    )
                } else {
                    continue
                }
            }

            let blend = CIFilter.blendWithMask()
            blend.inputImage = patch
            blend.backgroundImage = current
            blend.maskImage = mask
            if let out = blend.outputImage?.cropped(to: extent) {
                current = out
            }
        }
        return current
    }

    private func makeShiftedSource(stroke: HealingStroke, current: CIImage, extent: CGRect) -> CIImage {
        let dx = -stroke.sourceOffset.x * extent.width
        let dy = stroke.sourceOffset.y * extent.height
        return current
            .clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .cropped(to: extent)
    }

    private func applyFrequencySeparationHeal(
        stroke: HealingStroke,
        current: CIImage,
        extent: CGRect,
        longEdge: CGFloat
    ) -> CIImage {
        let shiftedSource = makeShiftedSource(stroke: stroke, current: current, extent: extent)
        let blurSigma = max(3.0, stroke.radius * Double(longEdge) * 0.65)
        let sourceLow = shiftedSource
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)
        let targetLow = current
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)

        if HealingFreqSepKernels.shared.pipeline != nil,
           let freqOut = try? HealingFreqSepProcessorKernel.apply(
               withExtent: extent,
               inputs: [targetLow, shiftedSource, sourceLow],
               arguments: nil
           ) {
            return freqOut.cropped(to: extent)
        }
        return shiftedSource
    }

    /// Restores HDR linear headroom (> 1.0) on 8-bit sRGB generative patches when composited onto
    /// ExtendedLinearDisplayP3 HDR photos (e.g. bright skies or sunlit white surfaces), eliminating
    /// dark/yellow ovals caused by 8-bit sRGB clipping at 1.0. Leaves SDR pixels (<= 0.85 linear) untouched.
    private func restoreHDRHeadroomIfNeeded(
        patch: CIImage,
        base: CIImage,
        stroke: HealingStroke,
        extent: CGRect,
        longEdge: CGFloat,
        isUnboostedRAW: Bool = false
    ) -> CIImage {
        guard HealingFreqSepKernels.shared.hdrHeadroomPipeline != nil else { return patch }
        let blurSigma = max(12.0, min(64.0, stroke.radius * Double(longEdge) * 0.85))
        let baseLow = base
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)
        let patchLow = patch
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)
        if let lifted = try? HealingHDRHeadroomProcessorKernel.apply(
            withExtent: extent,
            inputs: [patch, baseLow, patchLow],
            arguments: ["fullRangeMatch": isUnboostedRAW ? Float(1.0) : Float(0.0)]
        ) {
            return lifted.cropped(to: extent)
        }
        return patch
    }

    // MARK: - CoreML LaMa 800×800 Crop & Stitch Inpainting

    private func runLaMaInpaint(stroke: HealingStroke, on current: CIImage, extent: CGRect) -> CIImage? {
        let cacheKey = "\(stroke.id.uuidString)_\(stroke.points.count)_\(Int((stroke.radius * 10000).rounded()))_\(Int(extent.width))x\(Int(extent.height))" as NSString
        if let cached = lamaPatchCache.object(forKey: cacheKey) {
            return cached.composited(over: current).cropped(to: extent)
        }

        guard let model = loadLaMaModel() else { return nil }

        let longEdge = max(extent.width, extent.height)
        let radiusPx = max(8.0, CGFloat(stroke.radius) * longEdge)

        // Compute stroke bounding box in Core Image bottom-left pixel coordinates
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
        let rawW = max(radiusPx * 2.0, maxX - minX + radiusPx * 2.0)
        let rawH = max(radiusPx * 2.0, maxY - minY + radiusPx * 2.0)
        let cropSide = min(max(extent.width, extent.height), max(256.0, max(rawW, rawH) * 2.4))
        let sideW = min(extent.width, cropSide)
        let sideH = min(extent.height, cropSide)
        let cx = (minX + maxX) * 0.5
        let cy = (minY + maxY) * 0.5
        let cropX = max(extent.minX, min(extent.maxX - sideW, cx - sideW * 0.5))
        let cropY = max(extent.minY, min(extent.maxY - sideH, cy - sideH * 0.5))
        let cropRect = CGRect(x: cropX, y: cropY, width: sideW, height: sideH).integral
        guard cropRect.width > 8, cropRect.height > 8 else { return nil }

        // Convert extended linear working space -> sRGB perceptual space for LaMa
        let srgbCurve = CIFilter.linearToSRGBToneCurve()
        srgbCurve.inputImage = current.cropped(to: cropRect)
        let cropSRGB = (srgbCurve.outputImage ?? current.cropped(to: cropRect))
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .transformed(by: CGAffineTransform(scaleX: 800.0 / cropRect.width, y: 800.0 / cropRect.height))
            .cropped(to: CGRect(x: 0, y: 0, width: 800, height: 800))

        let srgbCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: 800 * 800 * 4)
        ciContext.render(
            cropSRGB,
            toBitmap: &rgba,
            rowBytes: 800 * 4,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 800),
            format: .RGBA8,
            colorSpace: srgbCS
        )

        // Rasterize binary stroke mask inside cropRect at 800×800
        var maskBytes = [UInt8](repeating: 0, count: 800 * 800)
        let maskBuilt: Bool = maskBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let mCtx = CGContext(
                    data: base,
                    width: 800,
                    height: 800,
                    bitsPerComponent: 8,
                    bytesPerRow: 800,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            mCtx.setFillColor(gray: 0.0, alpha: 1.0)
            mCtx.fill(CGRect(x: 0, y: 0, width: 800, height: 800))

            let scaleX = 800.0 / cropRect.width
            let scaleY = 800.0 / cropRect.height
            let strokeDia = max(4.0, radiusPx * 2.0 * max(scaleX, scaleY) * 1.15)
            mCtx.setStrokeColor(gray: 1.0, alpha: 1.0)
            mCtx.setFillColor(gray: 1.0, alpha: 1.0)
            mCtx.setLineWidth(strokeDia)
            mCtx.setLineCap(.round)
            mCtx.setLineJoin(.round)

            let pts = stroke.points.map { pt -> CGPoint in
                let ix = extent.minX + CGFloat(pt.x) * extent.width
                let iy = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
                return CGPoint(x: (ix - cropRect.minX) * scaleX, y: (iy - cropRect.minY) * scaleY)
            }
            if pts.count == 1, let p = pts.first {
                let r = strokeDia * 0.5
                mCtx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeDia, height: strokeDia))
            } else if let first = pts.first {
                mCtx.beginPath()
                mCtx.move(to: first)
                for p in pts.dropFirst() {
                    mCtx.addLine(to: p)
                }
                mCtx.strokePath()
            }
            return true
        }
        guard maskBuilt else { return nil }

        // Build MLFeatureProvider dynamically for image or multiArray inputs
        let inputDescs = model.modelDescription.inputDescriptionsByName
        let imageKey = inputDescs.keys.first(where: { $0.lowercased().contains("image") }) ?? "image"
        let maskKey = inputDescs.keys.first(where: { $0.lowercased().contains("mask") }) ?? "mask"
        var inputs: [String: MLFeatureValue] = [:]

        if inputDescs[imageKey]?.type == .image {
            guard let pb = makeBGRAPixelBuffer(fromRGBA: rgba, width: 800, height: 800) else { return nil }
            inputs[imageKey] = MLFeatureValue(pixelBuffer: pb)
        } else {
            guard let arr = makeImageMultiArray(fromRGBA: rgba, width: 800, height: 800) else { return nil }
            inputs[imageKey] = MLFeatureValue(multiArray: arr)
        }

        if inputDescs[maskKey]?.type == .image {
            guard let pb = makeGrayPixelBuffer(fromBytes: maskBytes, width: 800, height: 800) else { return nil }
            inputs[maskKey] = MLFeatureValue(pixelBuffer: pb)
        } else {
            guard let arr = makeMaskMultiArray(fromBytes: maskBytes, width: 800, height: 800) else { return nil }
            inputs[maskKey] = MLFeatureValue(multiArray: arr)
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: inputs),
              let prediction = try? model.prediction(from: provider) else {
            return nil
        }

        let outKey = prediction.featureNames.first(where: { $0.lowercased().contains("out") })
            ?? prediction.featureNames.first
        guard let outKey, let outVal = prediction.featureValue(for: outKey) else { return nil }

        let patch800SRGB: CIImage?
        if let pb = outVal.imageBufferValue {
            patch800SRGB = CIImage(cvPixelBuffer: pb)
        } else if let arr = outVal.multiArrayValue {
            patch800SRGB = ciImageFromLaMaMultiArray(arr, width: 800, height: 800)
        } else {
            patch800SRGB = nil
        }
        guard let patch800SRGB else { return nil }

        // Convert sRGB patch back to extended linear working space and align with cropRect
        let linCurve = CIFilter.sRGBToneCurveToLinear()
        linCurve.inputImage = patch800SRGB
        let patch800Linear = linCurve.outputImage ?? patch800SRGB

        let placedPatch = patch800Linear
            .transformed(by: CGAffineTransform(scaleX: cropRect.width / 800.0, y: cropRect.height / 800.0))
            .transformed(by: CGAffineTransform(translationX: cropRect.minX, y: cropRect.minY))
            .cropped(to: cropRect)
            .insertingIntermediate(cache: true)

        lamaPatchCache.setObject(placedPatch, forKey: cacheKey)
        return placedPatch.composited(over: current).cropped(to: extent)
    }

    private func makeBGRAPixelBuffer(fromRGBA rgba: [UInt8], width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dst = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let dstRowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let srcRow = y * width * 4
            let dstRow = y * dstRowBytes
            for x in 0..<width {
                let s = srcRow + x * 4
                let d = dstRow + x * 4
                dst[d] = rgba[s + 2]
                dst[d + 1] = rgba[s + 1]
                dst[d + 2] = rgba[s]
                dst[d + 3] = 255
            }
        }
        return buffer
    }

    private func makeGrayPixelBuffer(fromBytes bytes: [UInt8], width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dst = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let dstRowBytes = CVPixelBufferGetBytesPerRow(buffer)
        // CGContext filled bytes with origin at bottom-left; flip vertically for top-left CVPixelBuffer
        for y in 0..<height {
            let srcRow = (height - 1 - y) * width
            let dstRow = y * dstRowBytes
            memcpy(dst + dstRow, Array(bytes[srcRow..<(srcRow + width)]), width)
        }
        return buffer
    }

    private func makeImageMultiArray(fromRGBA rgba: [UInt8], width: Int, height: Int) -> MLMultiArray? {
        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: .float32) else {
            return nil
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float32.self)
        let plane = width * height
        for y in 0..<height {
            for x in 0..<width {
                let s = (y * width + x) * 4
                let idx = y * width + x
                ptr[idx] = Float32(rgba[s])
                ptr[plane + idx] = Float32(rgba[s + 1])
                ptr[plane * 2 + idx] = Float32(rgba[s + 2])
            }
        }
        return arr
    }

    private func makeMaskMultiArray(fromBytes bytes: [UInt8], width: Int, height: Int) -> MLMultiArray? {
        guard let arr = try? MLMultiArray(shape: [1, 1, NSNumber(value: height), NSNumber(value: width)], dataType: .float32) else {
            return nil
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float32.self)
        // Flip CGContext bottom-left -> top-left NCHW
        for y in 0..<height {
            let srcRow = (height - 1 - y) * width
            let dstRow = y * width
            for x in 0..<width {
                ptr[dstRow + x] = bytes[srcRow + x] > 127 ? 1.0 : 0.0
            }
        }
        return arr
    }

    private func ciImageFromLaMaMultiArray(_ arr: MLMultiArray, width: Int, height: Int) -> CIImage? {
        let plane = width * height
        guard arr.count >= plane * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: plane * 4)
        let isFloat16 = arr.dataType == .float16
        let f32Ptr = isFloat16 ? nil : arr.dataPointer.assumingMemoryBound(to: Float32.self)
        let f16Ptr = isFloat16 ? arr.dataPointer.assumingMemoryBound(to: Float16.self) : nil

        // Detect whether output is 0...1 or 0...255
        var sampleMax: Float = 0.0
        for i in stride(from: 0, to: min(plane, 4096), by: 32) {
            let v = isFloat16 ? Float(f16Ptr![i]) : f32Ptr![i]
            if v > sampleMax { sampleMax = v }
        }
        let scale: Float = sampleMax <= 2.0 ? 255.0 : 1.0

        for idx in 0..<plane {
            let rRaw = (isFloat16 ? Float(f16Ptr![idx]) : f32Ptr![idx]) * scale
            let gRaw = (isFloat16 ? Float(f16Ptr![plane + idx]) : f32Ptr![plane + idx]) * scale
            let bRaw = (isFloat16 ? Float(f16Ptr![plane * 2 + idx]) : f32Ptr![plane * 2 + idx]) * scale
            let d = idx * 4
            rgba[d] = UInt8(max(0, min(255, rRaw.rounded())))
            rgba[d + 1] = UInt8(max(0, min(255, gRaw.rounded())))
            rgba[d + 2] = UInt8(max(0, min(255, bRaw.rounded())))
            rgba[d + 3] = 255
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        return CIImage(cgImage: cg)
    }

    private func buildFeatheredMask(for stroke: HealingStroke, extent: CGRect) -> CIImage? {
        let w = extent.width
        let h = extent.height
        let longEdge = max(w, h)
        let maskLongEdge = min(512.0, longEdge)
        let scale = maskLongEdge / longEdge
        let mw = max(8, Int(round(w * scale)))
        let mh = max(8, Int(round(h * scale)))

        guard let ctx = CGContext(
            data: nil,
            width: mw,
            height: mh,
            bitsPerComponent: 8,
            bytesPerRow: mw,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: mw, height: mh))

        let strokeDiameter = max(2.0, CGFloat(stroke.radius) * maskLongEdge * 2.0)
        ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.setLineWidth(strokeDiameter)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let pts = stroke.points.map { pt in
            CGPoint(x: pt.x * Double(mw), y: (1.0 - pt.y) * Double(mh))
        }
        if pts.count == 1, let p = pts.first {
            let r = strokeDiameter * 0.5
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeDiameter, height: strokeDiameter))
        } else if let first = pts.first {
            ctx.beginPath()
            ctx.move(to: first)
            for p in pts.dropFirst() {
                ctx.addLine(to: p)
            }
            ctx.strokePath()
        }

        guard let cgMask = ctx.makeImage() else { return nil }
        var maskCI = CIImage(cgImage: cgMask)
            .transformed(by: CGAffineTransform(scaleX: w / CGFloat(mw), y: h / CGFloat(mh)))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))

        let shortEdge = min(extent.width, extent.height)
        let featherSigma: CGFloat
        if stroke.mode.isGenerative || stroke.mode == .heal {
            // Exact MLXStudio featherMask formula so large brushes never ghost the original subject back through the center
            featherSigma = max(0.5, CGFloat(stroke.feather) * max(4.0, shortEdge * 0.012))
        } else {
            featherSigma = max(0.5, stroke.radius * Double(longEdge) * max(0.05, stroke.feather) * 0.45)
        }
        maskCI = maskCI
            .clampedToExtent()
            .applyingGaussianBlur(sigma: featherSigma)
            .cropped(to: extent)

        let opacity = max(0.0, min(1.0, stroke.opacity))
        if opacity < 0.999 {
            let s = CGFloat(opacity)
            maskCI = maskCI.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ]).cropped(to: extent)
        }
        return maskCI
    }
}

private final class HealingFreqSepKernels: @unchecked Sendable {
    static let shared = HealingFreqSepKernels()
    let pipeline: MTLComputePipelineState?
    let hdrHeadroomPipeline: MTLComputePipelineState?

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void healingFreqSepKernel(
        texture2d<float, access::read> targetLow [[texture(0)]],
        texture2d<float, access::read> sourceFull [[texture(1)]],
        texture2d<float, access::read> sourceLow [[texture(2)]],
        texture2d<float, access::write> outTex [[texture(3)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 tLow = targetLow.read(gid);
        float4 sFull = sourceFull.read(gid);
        float4 sLow = sourceLow.read(gid);
        float3 highFreq = sFull.rgb - sLow.rgb;
        float3 healed = max(tLow.rgb + highFreq, float3(0.0));
        outTex.write(float4(healed, sFull.a), gid);
    }

    kernel void healingHDRHeadroomKernel(
        texture2d<float, access::read> patchTex [[texture(0)]],
        texture2d<float, access::read> baseLowTex [[texture(1)]],
        texture2d<float, access::read> patchLowTex [[texture(2)]],
        texture2d<float, access::write> outTex [[texture(3)]],
        constant float &fullRangeMatch [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 p = patchTex.read(gid);
        float4 bLow = baseLowTex.read(gid);
        float4 pLow = patchLowTex.read(gid);
        if (fullRangeMatch > 0.5) {
            float3 ratio = clamp(bLow.rgb / max(pLow.rgb, float3(0.03)), float3(0.20), float3(3.0));
            outTex.write(float4(p.rgb * ratio, p.a), gid);
        } else {
            float3 hdrMask = smoothstep(float3(0.85), float3(1.15), bLow.rgb);
            float3 ratio = clamp(bLow.rgb / max(pLow.rgb, float3(0.25)), float3(1.0), float3(4.0));
            float3 gain = mix(float3(1.0), ratio, hdrMask);
            outTex.write(float4(p.rgb * gain, p.a), gid);
        }
    }
    """

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let lib = try? device.makeLibrary(source: Self.source, options: nil) else {
            self.pipeline = nil
            self.hdrHeadroomPipeline = nil
            return
        }
        self.pipeline = lib.makeFunction(name: "healingFreqSepKernel").flatMap { try? device.makeComputePipelineState(function: $0) }
        self.hdrHeadroomPipeline = lib.makeFunction(name: "healingHDRHeadroomKernel").flatMap { try? device.makeComputePipelineState(function: $0) }
    }
}

private final class HealingHDRHeadroomProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let inputs, inputs.count >= 3,
              let patchTex = inputs[0].metalTexture,
              let baseLowTex = inputs[1].metalTexture,
              let patchLowTex = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let pipeline = HealingFreqSepKernels.shared.hdrHeadroomPipeline,
              let encoder = cmd.makeComputeCommandEncoder() else { return }

        var fullRange: Float = (arguments?["fullRangeMatch"] as? Float) ?? 0.0
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(patchTex, index: 0)
        encoder.setTexture(baseLowTex, index: 1)
        encoder.setTexture(patchLowTex, index: 2)
        encoder.setTexture(outTex, index: 3)
        encoder.setBytes(&fullRange, length: MemoryLayout<Float>.size, index: 0)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgCount = MTLSize(
            width: (outTex.width + tgSize.width - 1) / tgSize.width,
            height: (outTex.height + tgSize.height - 1) / tgSize.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }
}

private final class HealingFreqSepProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let inputs, inputs.count >= 3,
              let tLow = inputs[0].metalTexture,
              let sFull = inputs[1].metalTexture,
              let sLow = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let pipeline = HealingFreqSepKernels.shared.pipeline,
              let encoder = cmd.makeComputeCommandEncoder() else { return }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(tLow, index: 0)
        encoder.setTexture(sFull, index: 1)
        encoder.setTexture(sLow, index: 2)
        encoder.setTexture(outTex, index: 3)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgCount = MTLSize(
            width: (outTex.width + tgSize.width - 1) / tgSize.width,
            height: (outTex.height + tgSize.height - 1) / tgSize.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }
}
