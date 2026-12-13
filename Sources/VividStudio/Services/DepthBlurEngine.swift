import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import Foundation
import Vision

private final class DepthCacheBox: @unchecked Sendable {
    let cache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 48
        return c
    }()
}

private final class CoreMLDepthModelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var loadedModel: MLModel?
    private var loadedPath: String?

    func model(at modelsDirectory: URL) -> MLModel? {
        let fm = FileManager.default
        let primaryCompiled = modelsDirectory.appendingPathComponent("DepthAnythingV2Small.mlmodelc", isDirectory: true)
        let primaryPackage = modelsDirectory.appendingPathComponent("DepthAnythingV2Small.mlpackage", isDirectory: true)
        let resolvedCompiled = ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlmodelc") ?? primaryCompiled
        let resolvedPackage = ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlpackage") ?? primaryPackage

        let targetURL: URL?
        if fm.fileExists(atPath: resolvedCompiled.path) {
            targetURL = resolvedCompiled
        } else if fm.fileExists(atPath: resolvedPackage.path) {
            targetURL = resolvedPackage
        } else {
            targetURL = nil
        }

        lock.lock()
        defer { lock.unlock() }

        guard let targetURL else {
            loadedModel = nil
            loadedPath = nil
            return nil
        }
        let targetPath = targetURL.path

        if let model = loadedModel, loadedPath == targetPath {
            return model
        }

        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU

        if targetPath.hasSuffix(".mlmodelc"),
           let model = try? MLModel(contentsOf: targetURL, configuration: config) {
            loadedModel = model
            loadedPath = targetPath
            return model
        }

        if targetPath.hasSuffix(".mlpackage"),
           let tempCompiled = try? MLModel.compileModel(at: targetURL) {
            let compiledURL = primaryCompiled
            try? fm.createDirectory(at: compiledURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: compiledURL)
            try? fm.copyItem(at: tempCompiled, to: compiledURL)
            let loadURL = fm.fileExists(atPath: compiledURL.path) ? compiledURL : tempCompiled
            if let model = try? MLModel(contentsOf: loadURL, configuration: config) {
                loadedModel = model
                loadedPath = loadURL.path
                return model
            }
        }

        return nil
    }
}

public enum DepthBlurEngine {
    private static let depthCacheBox = DepthCacheBox()
    private static let coreMLBox = CoreMLDepthModelBox()

    public static func clearCache() {
        depthCacheBox.cache.removeAllObjects()
    }

    /// Estimates a normalized grayscale depth map (`0.0 = near, 1.0 = far`) for the given image.
    /// Uses `DepthAnythingV2Small` on Core ML ANE when installed; otherwise falls back to a fast
    /// zero-download Apple Vision ANE foreground/saliency + perspective depth estimator.
    public static func estimateDepthMap(
        for image: CIImage,
        context: CIContext,
        cacheKey: String
    ) -> CIImage? {
        let key = cacheKey as NSString
        if let cached = depthCacheBox.cache.object(forKey: key) {
            return alignDepthMap(cached, to: image.extent)
        }

        let estimated: CIImage?
        if let mlModel = coreMLBox.model(at: ModelRegistry.modelsDirectory),
           let coreMLDepth = estimateCoreMLDepth(for: image, model: mlModel, context: context) {
            estimated = coreMLDepth
        } else {
            estimated = estimateVisionDepth(for: image, context: context)
        }

        guard let estimated else { return nil }
        let cachedGPU = estimated.insertingIntermediate(cache: true)
        depthCacheBox.cache.setObject(cachedGPU, forKey: key)
        return alignDepthMap(cachedGPU, to: image.extent)
    }

    /// Samples the normalized depth (`0.0...1.0`) at top-left normalized coordinates `(focusX, focusY)`.
    public static func sampleDepth(
        at normalizedPoint: CGPoint,
        in depthMap: CIImage,
        context: CIContext
    ) -> Double {
        let extent = depthMap.extent
        guard extent.width > 1, extent.height > 1 else { return 0.5 }

        let nx = max(0.0, min(1.0, Double(normalizedPoint.x)))
        let ny = max(0.0, min(1.0, Double(normalizedPoint.y)))

        // Convert top-left normalized coordinates to Core Image bottom-left pixel coordinates.
        let sampleX = extent.minX + CGFloat(nx) * (extent.width - 1.0)
        let sampleY = extent.minY + CGFloat(1.0 - ny) * (extent.height - 1.0)
        let sampleRect = CGRect(x: floor(sampleX), y: floor(sampleY), width: 1, height: 1)
            .intersection(extent)

        guard !sampleRect.isEmpty else { return 0.5 }

        var pixel = [UInt8](repeating: 128, count: 4)
        context.render(
            depthMap,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: sampleRect,
            format: .RGBA8,
            colorSpace: nil
        )
        return max(0.0, min(1.0, Double(pixel[0]) / 255.0))
    }

    /// Applies GPU multi-band depth-aware bokeh with optional highlight bloom (`bokehBoost`).
    public static func applyLensBlur(
        to image: CIImage,
        depthMap: CIImage,
        config: LensBlurConfig,
        context: CIContext
    ) -> CIImage {
        guard config.enabled, config.blurAmount > 0.005 else { return image }

        let extent = image.extent
        guard extent.width > 2, extent.height > 2 else { return image }

        let depthAligned = alignDepthMap(depthMap, to: extent)

        // 1. Soft focus matte:
        // inFocus = clamp(1.0 - max(0, abs(depth - focusDepth) - 0.08) * 3.5, 0, 1)
        // Mathematically equivalent to clamp(1.28 - 3.5 * abs(depth - focusDepth), 0, 1).
        let focusDepth = CGFloat(max(0.0, min(1.0, config.focusDepth)))
        let focusPlane = CIImage(color: CIColor(red: focusDepth, green: focusDepth, blue: focusDepth, alpha: 1.0))
            .cropped(to: extent)

        let diffFilter = CIFilter.differenceBlendMode()
        diffFilter.inputImage = depthAligned
        diffFilter.backgroundImage = focusPlane
        let diffImage = (diffFilter.outputImage ?? depthAligned).cropped(to: extent)

        let inFocusMatrix = CIFilter.colorMatrix()
        inFocusMatrix.inputImage = diffImage
        inFocusMatrix.rVector = CIVector(x: -3.5, y: 0, z: 0, w: 0)
        inFocusMatrix.gVector = CIVector(x: 0, y: -3.5, z: 0, w: 0)
        inFocusMatrix.bVector = CIVector(x: 0, y: 0, z: -3.5, w: 0)
        inFocusMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        inFocusMatrix.biasVector = CIVector(x: 1.28, y: 1.28, z: 1.28, w: 0)

        let inFocusClamp = CIFilter.colorClamp()
        inFocusClamp.inputImage = inFocusMatrix.outputImage ?? diffImage
        inFocusClamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        inFocusClamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let inFocusMask = (inFocusClamp.outputImage ?? diffImage).cropped(to: extent)

        // Mid-transition mask: clamp(1.70 - 3.5 * abs(depth - focusDepth), 0, 1)
        let midMatrix = CIFilter.colorMatrix()
        midMatrix.inputImage = diffImage
        midMatrix.rVector = CIVector(x: -3.5, y: 0, z: 0, w: 0)
        midMatrix.gVector = CIVector(x: 0, y: -3.5, z: 0, w: 0)
        midMatrix.bVector = CIVector(x: 0, y: 0, z: -3.5, w: 0)
        midMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        midMatrix.biasVector = CIVector(x: 1.70, y: 1.70, z: 1.70, w: 0)

        let midClamp = CIFilter.colorClamp()
        midClamp.inputImage = midMatrix.outputImage ?? diffImage
        midClamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        midClamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let midMask = (midClamp.outputImage ?? diffImage).cropped(to: extent)

        // 2. Multi-band blurred bokeh tiers (mid-blur + far-blur)
        let longEdge = Double(max(extent.width, extent.height))
        let maxRadius = max(2.0, config.blurAmount * longEdge * 0.022)
        let clampedSource = image.clampedToExtent()

        let midBlur = CIFilter.gaussianBlur()
        midBlur.inputImage = clampedSource
        midBlur.radius = Float(maxRadius * 0.45)
        var midTier = (midBlur.outputImage ?? image).cropped(to: extent)

        let farBlur = CIFilter.gaussianBlur()
        farBlur.inputImage = clampedSource
        farBlur.radius = Float(maxRadius)
        var farTier = (farBlur.outputImage ?? image).cropped(to: extent)

        // 3. Optional bokeh highlight bloom on defocused tiers
        if config.bokehBoost > 0.005 {
            let bloomIntensity = Float(config.bokehBoost * 0.85)
            let midBloom = CIFilter.bloom()
            midBloom.inputImage = midTier.clampedToExtent()
            midBloom.radius = Float(max(2.0, maxRadius * 0.25))
            midBloom.intensity = bloomIntensity * 0.65
            if let out = midBloom.outputImage {
                midTier = out.cropped(to: extent)
            }

            let farBloom = CIFilter.bloom()
            farBloom.inputImage = farTier.clampedToExtent()
            farBloom.radius = Float(max(2.0, maxRadius * 0.4))
            farBloom.intensity = bloomIntensity
            if let out = farBloom.outputImage {
                farTier = out.cropped(to: extent)
            }
        }

        // 4. Composite sharp focus plane -> mid bokeh -> far bokeh
        let midOverFar = CIFilter.blendWithMask()
        midOverFar.inputImage = midTier
        midOverFar.backgroundImage = farTier
        midOverFar.maskImage = midMask
        let bokehField = (midOverFar.outputImage ?? farTier).cropped(to: extent)

        let sharpOverBokeh = CIFilter.blendWithMask()
        sharpOverBokeh.inputImage = image
        sharpOverBokeh.backgroundImage = bokehField
        sharpOverBokeh.maskImage = inFocusMask

        return (sharpOverBokeh.outputImage ?? image).cropped(to: extent)
    }

    // MARK: - Core ML Depth Anything V2

    private static func estimateCoreMLDepth(
        for image: CIImage,
        model: MLModel,
        context: CIContext
    ) -> CIImage? {
        guard let inputEntry = model.modelDescription.inputDescriptionsByName.first(where: {
            $0.value.type == .image
        }),
              let imageConstraint = inputEntry.value.imageConstraint else {
            return nil
        }

        let targetW = imageConstraint.pixelsWide
        let targetH = imageConstraint.pixelsHigh
        guard targetW > 0, targetH > 0 else { return nil }

        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            targetW,
            targetH,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard let pb = pixelBuffer else { return nil }

        let scaleX = CGFloat(targetW) / extent.width
        let scaleY = CGFloat(targetH) / extent.height
        let normalizedOrigin = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let resized = normalizedOrigin.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        context.render(resized, to: pb, bounds: CGRect(x: 0, y: 0, width: targetW, height: targetH), colorSpace: srgb)

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputEntry.key: MLFeatureValue(pixelBuffer: pb)]),
              let output = try? model.prediction(from: provider) else {
            return nil
        }

        // Check image output first, then MLMultiArray output.
        for name in output.featureNames {
            guard let feature = output.featureValue(for: name) else { continue }
            if let outPB = feature.imageBufferValue {
                return normalizeDepthImage(CIImage(cvPixelBuffer: outPB), targetExtent: extent, invertDisparity: true)
            }
            if let multiArray = feature.multiArrayValue {
                return ciImage(fromDepthMultiArray: multiArray, targetExtent: extent)
            }
        }
        return nil
    }

    private static func ciImage(fromDepthMultiArray array: MLMultiArray, targetExtent: CGRect) -> CIImage? {
        let shape = array.shape.map { $0.intValue }
        guard shape.count >= 2 else { return nil }
        let height = shape[shape.count - 2]
        let width = shape[shape.count - 1]
        let count = width * height
        guard width > 0, height > 0, array.count >= count else { return nil }

        var values = [Float](repeating: 0, count: count)
        var minVal: Float = .greatestFiniteMagnitude
        var maxVal: Float = -.greatestFiniteMagnitude

        for i in 0..<count {
            let v = array[i].floatValue
            values[i] = v
            if v < minVal { minVal = v }
            if v > maxVal { maxVal = v }
        }

        let span = max(1e-5, maxVal - minVal)
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            // Depth Anything outputs inverse depth (disparity): higher = nearer -> invert to 0=near, 1=far.
            let norm = (values[i] - minVal) / span
            let nearToFar = max(0.0, min(1.0, 1.0 - norm))
            bytes[i] = UInt8(nearToFar * 255.0)
        }

        let data = Data(bytes)
        let grayCS = CGColorSpaceCreateDeviceGray()
        let rawCI = CIImage(
            bitmapData: data,
            bytesPerRow: width,
            size: CGSize(width: width, height: height),
            format: .L8,
            colorSpace: grayCS
        )
        return alignDepthMap(rawCI, to: targetExtent)
    }

    private static func normalizeDepthImage(
        _ depth: CIImage,
        targetExtent: CGRect,
        invertDisparity: Bool
    ) -> CIImage {
        var current = depth
        if invertDisparity {
            let invert = CIFilter.colorInvert()
            invert.inputImage = current
            if let out = invert.outputImage { current = out }
        }
        return alignDepthMap(current, to: targetExtent)
    }

    // MARK: - Zero-Download Apple Vision ANE Depth Estimator

    private static func estimateVisionDepth(for image: CIImage, context: CIContext) -> CIImage? {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }

        // Downsample to 512px long edge for <20ms ANE inference.
        let longEdge = max(extent.width, extent.height)
        let scale = min(1.0, 512.0 / longEdge)
        let normalized = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let working = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let workingExtent = working.extent
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let cgImage = context.createCGImage(working, from: workingExtent, format: .RGBA8, colorSpace: srgb) else {
            return nil
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let fgRequest = VNGenerateForegroundInstanceMaskRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        try? handler.perform([fgRequest, saliencyRequest])

        // 1. Vertical perspective gradient: bottom (0.35 near) -> top (0.85 far)
        let perspectiveGrad = CIFilter.linearGradient()
        perspectiveGrad.point0 = CGPoint(x: workingExtent.midX, y: workingExtent.minY)
        perspectiveGrad.color0 = CIColor(red: 0.35, green: 0.35, blue: 0.35, alpha: 1.0)
        perspectiveGrad.point1 = CGPoint(x: workingExtent.midX, y: workingExtent.maxY)
        perspectiveGrad.color1 = CIColor(red: 0.85, green: 0.85, blue: 0.85, alpha: 1.0)
        let backgroundDepth = (perspectiveGrad.outputImage ?? CIImage(color: CIColor(red: 0.85, green: 0.85, blue: 0.85)))
            .cropped(to: workingExtent)

        // 2. Subject & attention saliency mask (1.0 = subject -> near depth ~0.15)
        var subjectMask = CIImage(color: .black).cropped(to: workingExtent)

        if let fgObs = fgRequest.results?.first,
           !fgObs.allInstances.isEmpty,
           let fgBuffer = try? fgObs.generateScaledMaskForImage(forInstances: fgObs.allInstances, from: handler) {
            let fgCI = alignDepthMap(CIImage(cvPixelBuffer: fgBuffer), to: workingExtent)
            subjectMask = fgCI
        }

        if let salObs = saliencyRequest.results?.first {
            let salCI = alignDepthMap(CIImage(cvPixelBuffer: salObs.pixelBuffer), to: workingExtent)
            // Weight saliency at 0.55 and combine via Screen/Max so saliency reinforces foreground subjects.
            let salScale = CIFilter.colorMatrix()
            salScale.inputImage = salCI
            salScale.rVector = CIVector(x: 0.55, y: 0, z: 0, w: 0)
            salScale.gVector = CIVector(x: 0, y: 0.55, z: 0, w: 0)
            salScale.bVector = CIVector(x: 0, y: 0, z: 0.55, w: 0)
            salScale.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            let weightedSal = (salScale.outputImage ?? salCI).cropped(to: workingExtent)

            let maxBlend = CIFilter.maximumCompositing()
            maxBlend.inputImage = weightedSal
            maxBlend.backgroundImage = subjectMask
            if let combined = maxBlend.outputImage {
                subjectMask = combined.cropped(to: workingExtent)
            }
        }

        // Smooth the subject mask for natural optical depth falloff.
        let maskBlur = CIFilter.gaussianBlur()
        maskBlur.inputImage = subjectMask.clampedToExtent()
        maskBlur.radius = 10.0
        let smoothSubjectMask = (maskBlur.outputImage ?? subjectMask).cropped(to: workingExtent)

        let nearColor = CIImage(color: CIColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0))
            .cropped(to: workingExtent)

        let blend = CIFilter.blendWithMask()
        blend.inputImage = nearColor
        blend.backgroundImage = backgroundDepth
        blend.maskImage = smoothSubjectMask

        let result = (blend.outputImage ?? backgroundDepth).cropped(to: workingExtent)
        return alignDepthMap(result, to: extent)
    }

    // MARK: - Helpers

    private static func alignDepthMap(_ depth: CIImage, to targetExtent: CGRect) -> CIImage {
        let src = depth.extent
        guard src.width > 0, src.height > 0, targetExtent.width > 0, targetExtent.height > 0 else {
            return depth
        }
        if src == targetExtent {
            return depth
        }
        let shifted = depth.transformed(by: CGAffineTransform(translationX: -src.minX, y: -src.minY))
        let scaleX = targetExtent.width / src.width
        let scaleY = targetExtent.height / src.height
        let scaled = shifted.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let positioned = scaled.transformed(by: CGAffineTransform(translationX: targetExtent.minX, y: targetExtent.minY))
        return positioned.cropped(to: targetExtent)
    }
}
