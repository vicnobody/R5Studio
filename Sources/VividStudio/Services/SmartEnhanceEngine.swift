import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import Foundation
import Metal
import MetalPerformanceShaders
import Vision

/// Cached Stage A analysis results for a photo (horizon, depth map, subject mask, skin mask).
public final class SmartEnhanceAnalysis: @unchecked Sendable {
    public let autoLevelDegrees: Double
    public let depthMap: CIImage?
    public let subjectMask: CIImage?
    public let skinMask: CIImage?
    public let faceCount: Int

    public init(
        autoLevelDegrees: Double = 0.0,
        depthMap: CIImage? = nil,
        subjectMask: CIImage? = nil,
        skinMask: CIImage? = nil,
        faceCount: Int = 0
    ) {
        self.autoLevelDegrees = autoLevelDegrees
        self.depthMap = depthMap
        self.subjectMask = subjectMask
        self.skinMask = skinMask
        self.faceCount = faceCount
    }
}

/// Two-stage non-destructive Smart Enhance engine ported from MLXStudio:
/// - Stage A: Parallel ANE (Vision + DepthAnythingV2Small) & Metal (`MPSImageGuidedFilter`) mask/horizon extraction (<80 ms)
/// - Stage B: 60 fps GPU CoreImage DAG with Anti-Sticker clamping, skin-protected vibrance, and midtone warm glow.
public final class SmartEnhanceEngine: @unchecked Sendable {
    public static let shared = SmartEnhanceEngine()

    private let cache = NSCache<NSString, SmartEnhanceAnalysis>()
    private let metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue: MTLCommandQueue? = metalDevice?.makeCommandQueue()
    private lazy var dedicatedCIContext: CIContext = {
        if let metalDevice {
            return CIContext(mtlDevice: metalDevice, options: [.cacheIntermediates: true])
        }
        return CIContext(options: [.cacheIntermediates: true])
    }()

    public static var isModelAvailable: Bool {
        ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlmodelc") != nil
            || ModelRegistry.resolveModelURL(fileName: "DepthAnythingV2Small.mlpackage") != nil
    }

    private init() {
        cache.countLimit = 48
    }

    public func cachedAnalysis(for url: URL) -> SmartEnhanceAnalysis? {
        cache.object(forKey: url.path as NSString)
    }

    public func invalidate(for url: URL) {
        cache.removeObject(forKey: url.path as NSString)
    }

    // MARK: - Stage A: Parallel ANE / Vision / Metal Analysis

    public func analyze(
        url: URL,
        sourceImage: CIImage,
        context: CIContext,
        force: Bool = false,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> SmartEnhanceAnalysis {
        if !force, let cached = cachedAnalysis(for: url) {
            onProgress?(1.0, "已載入快取遮罩與深度圖")
            return cached
        }

        let extent = sourceImage.extent
        guard !extent.isEmpty, !extent.isInfinite else {
            return SmartEnhanceAnalysis()
        }

        let stageAContext = dedicatedCIContext
        let stageAStart = CFAbsoluteTimeGetCurrent()
        Task { @MainActor in SystemPerformanceMonitor.shared.beginAppNpuWork() }
        defer {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - stageAStart) * 1000.0
            Task { @MainActor in SystemPerformanceMonitor.shared.endAppNpuWork(durationMs: elapsedMs) }
        }

        // Render working CGImage (~1024px max edge) for fast Vision/ANE inference
        let longEdge = max(extent.width, extent.height)
        let scale = longEdge > 1024.0 ? (1024.0 / longEdge) : 1.0
        let workingCI: CIImage = scale < 0.999
            ? sourceImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : sourceImage
        let workingExtent = workingCI.extent.integral
        guard workingExtent.width > 4, workingExtent.height > 4,
              let workingCG = stageAContext.createCGImage(workingCI, from: workingExtent) else {
            return SmartEnhanceAnalysis()
        }

        onProgress?(0.35, "偵測地平線與髮絲級主體遮罩 (ANE)...")
        async let horizonTask = detectHorizonDegrees(cgImage: workingCG)
        async let subjectTask = detectSubjectMask(cgImage: workingCG, targetExtent: extent)
        let autoLevel = await horizonTask
        let subjectMask = await subjectTask
        guard !Task.isCancelled else { return SmartEnhanceAnalysis() }

        onProgress?(0.65, "推論單目空間深度圖 (DepthAnything V2 ANE)...")
        let depthMap = await estimateDepthMap(
            sourceCI: workingCI,
            cacheKey: url.path,
            targetExtent: extent,
            context: stageAContext
        ) ?? subjectMask?.cropped(to: extent)
        guard !Task.isCancelled else { return SmartEnhanceAnalysis() }

        onProgress?(0.85, "偵測人臉五官並執行 Metal Guided Filter 羽化...")
        let (skinMask, faceCount) = await detectAndRefineSkinMask(
            cgImage: workingCG,
            guidanceCI: workingCI,
            targetExtent: extent,
            context: stageAContext
        )

        let result = SmartEnhanceAnalysis(
            autoLevelDegrees: autoLevel,
            depthMap: depthMap?.insertingIntermediate(cache: true),
            subjectMask: subjectMask?.insertingIntermediate(cache: true),
            skinMask: skinMask?.insertingIntermediate(cache: true),
            faceCount: faceCount
        )
        cache.setObject(result, forKey: url.path as NSString)
        onProgress?(1.0, "智慧修圖 Stage A 完成")
        return result
    }

    private func detectHorizonDegrees(cgImage: CGImage) async -> Double {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectHorizonRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
            guard let obs = request.results?.first, obs.confidence > 0.45 else { return 0.0 }
            let deg = Double(obs.angle) * 180.0 / .pi
            guard abs(deg) >= 0.2 && abs(deg) <= 8.0 else { return 0.0 }
            return -deg
        }.value
    }

    private func detectSubjectMask(cgImage: CGImage, targetExtent: CGRect) async -> CIImage? {
        await Task.detached(priority: .userInitiated) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                guard let obs = request.results?.first, !obs.allInstances.isEmpty else { return nil }
                let buffer = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
                let maskCI = CIImage(cvPixelBuffer: buffer)
                return Self.fitMask(maskCI, to: targetExtent)
            } catch {
                return nil
            }
        }.value
    }

    private func estimateDepthMap(
        sourceCI: CIImage,
        cacheKey: String,
        targetExtent: CGRect,
        context: CIContext
    ) async -> CIImage? {
        await Task.detached(priority: .userInitiated) {
            if let depth = DepthBlurEngine.estimateDepthMap(for: sourceCI, context: context, cacheKey: cacheKey) {
                return Self.fitMask(depth, to: targetExtent)
            }
            return nil
        }.value
    }

    private func detectAndRefineSkinMask(
        cgImage: CGImage,
        guidanceCI: CIImage,
        targetExtent: CGRect,
        context: CIContext
    ) async -> (CIImage?, Int) {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
            let faces = request.results ?? []
            guard !faces.isEmpty else { return (nil, 0) }

            let w = cgImage.width
            let h = cgImage.height
            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return (nil, faces.count)
            }

            // Fill black background
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            for face in faces {
                let bb = face.boundingBox
                let faceRect = CGRect(
                    x: bb.origin.x * CGFloat(w),
                    y: bb.origin.y * CGFloat(h),
                    width: bb.width * CGFloat(w),
                    height: bb.height * CGFloat(h)
                )

                // Draw face oval in white
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                if let contour = face.landmarks?.faceContour, contour.pointCount >= 3 {
                    ctx.beginPath()
                    for (idx, pt) in contour.normalizedPoints.enumerated() {
                        let px = faceRect.origin.x + pt.x * faceRect.width
                        let py = faceRect.origin.y + pt.y * faceRect.height
                        if idx == 0 { ctx.move(to: CGPoint(x: px, y: py)) }
                        else { ctx.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    ctx.closePath()
                    ctx.fillPath()
                } else {
                    ctx.fillEllipse(in: faceRect.insetBy(dx: faceRect.width * 0.08, dy: faceRect.height * 0.04))
                }

                // Punch out eyes and lips in black so highlights/catchlights & lip colors stay crisp
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                let punchRegions: [VNFaceLandmarkRegion2D?] = [
                    face.landmarks?.leftEye,
                    face.landmarks?.rightEye,
                    face.landmarks?.outerLips,
                    face.landmarks?.innerLips
                ]
                for regionOpt in punchRegions {
                    guard let region = regionOpt, region.pointCount >= 3 else { continue }
                    ctx.beginPath()
                    for (idx, pt) in region.normalizedPoints.enumerated() {
                        let px = faceRect.origin.x + pt.x * faceRect.width
                        let py = faceRect.origin.y + pt.y * faceRect.height
                        if idx == 0 { ctx.move(to: CGPoint(x: px, y: py)) }
                        else { ctx.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    ctx.closePath()
                    ctx.fillPath()
                }
            }

            guard let coarseCG = ctx.makeImage() else { return (nil, faces.count) }
            let coarseCI = CIImage(cgImage: coarseCG)
            let refinedCI = Self.refineSkinMaskWithGuidedFilter(
                coarseMask: coarseCI,
                guidanceImage: guidanceCI,
                context: context
            )
            return (Self.fitMask(refinedCI, to: targetExtent), faces.count)
        }.value
    }

    /// Refines a coarse grayscale skin mask on Metal GPU using `MPSImageGuidedFilter`
    /// (`kernelDiameter: 11`, `epsilon: 0.0005`). Falls back to soft Gaussian feather if Metal is unavailable.
    public static func refineSkinMaskWithGuidedFilter(
        coarseMask: CIImage,
        guidanceImage: CIImage,
        context: CIContext
    ) -> CIImage {
        let extent = guidanceImage.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        guard w > 4, h > 4,
              let device = shared.metalDevice,
              let queue = shared.commandQueue,
              let cmdBuffer = queue.makeCommandBuffer() else {
            return coarseMask.applyingGaussianBlur(sigma: 3.0).cropped(to: guidanceImage.extent)
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead, .shaderWrite]
        srcDesc.storageMode = .private

        let guideDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        guideDesc.usage = [.shaderRead, .shaderWrite]
        guideDesc.storageMode = .private

        let coeffDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        coeffDesc.usage = [.shaderRead, .shaderWrite]
        coeffDesc.storageMode = .private

        guard let srcTex = device.makeTexture(descriptor: srcDesc),
              let guideTex = device.makeTexture(descriptor: guideDesc),
              let coeffTex = device.makeTexture(descriptor: coeffDesc),
              let dstTex = device.makeTexture(descriptor: srcDesc) else {
            return coarseMask.applyingGaussianBlur(sigma: 3.0).cropped(to: guidanceImage.extent)
        }

        let fittedMask = fitMask(coarseMask, to: extent)
        let cs = CGColorSpace(name: CGColorSpace.linearSRGB)
        context.render(fittedMask, to: srcTex, commandBuffer: cmdBuffer, bounds: extent, colorSpace: cs ?? CGColorSpaceCreateDeviceGray())
        context.render(guidanceImage, to: guideTex, commandBuffer: cmdBuffer, bounds: extent, colorSpace: cs ?? CGColorSpaceCreateDeviceRGB())

        let guidedFilter = MPSImageGuidedFilter(device: device, kernelDiameter: 11)
        guidedFilter.epsilon = 0.0005
        guidedFilter.encodeRegression(
            to: cmdBuffer,
            sourceTexture: srcTex,
            guidanceTexture: guideTex,
            weightsTexture: nil,
            destinationCoefficientsTexture: coeffTex
        )
        guidedFilter.encodeReconstruction(
            to: cmdBuffer,
            guidanceTexture: guideTex,
            coefficientsTexture: coeffTex,
            destinationTexture: dstTex
        )
        cmdBuffer.commit()
        cmdBuffer.waitUntilCompleted()

        if let outCI = CIImage(mtlTexture: dstTex, options: [.colorSpace: NSNull()]) {
            // Convert R16Float single-channel output into grayscale RGB + clamp [0, 1]
            let oriented = outCI.transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            let gray = oriented.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ])
            return gray.clampedToExtent().cropped(to: extent)
        }

        return coarseMask.applyingGaussianBlur(sigma: 3.0).cropped(to: guidanceImage.extent)
    }

    // MARK: - Stage B: 60fps CoreImage GPU DAG

    public func apply(
        to image: CIImage,
        settings: SmartEnhanceSettings,
        analysis: SmartEnhanceAnalysis?,
        overlayMode: SmartEnhanceOverlayMode = .none
    ) -> CIImage {
        guard settings.enabled else { return image }
        let extent = image.extent

        if overlayMode != .none {
            let maskOpt: CIImage? = {
                switch overlayMode {
                case .none: return nil
                case .depth: return analysis?.depthMap ?? analysis?.subjectMask
                case .subjectMask: return analysis?.subjectMask
                case .skinMask: return analysis?.skinMask
                }
            }()
            if let mask = maskOpt {
                return Self.fitMask(mask, to: extent)
            }
            return CIImage(color: .black).cropped(to: extent)
        }

        var current = image

        // 1. Preset contrast / monochrome delta (global exposure, highlights, shadows, warmth are handled by VividStudio's main sliders)
        // Convert extended linear -> perceptual sRGB for MLXStudio-matched midtone curves, then back to linear.
        let srgbCurve = CIFilter.linearToSRGBToneCurve()
        srgbCurve.inputImage = current
        current = srgbCurve.outputImage ?? current

        if abs(settings.contrast - 1.0) > 0.001 || settings.isMonochrome {
            let cc = CIFilter.colorControls()
            cc.inputImage = current
            cc.contrast = Float(settings.contrast)
            cc.saturation = settings.isMonochrome ? 0.0 : 1.0
            if let out = cc.outputImage { current = out }
        }

        // 2. Auto Horizon Level (rotate around center + zoom 1.0 + abs(sin(rad)) * 1.15)
        if settings.autoLevelEnabled && abs(settings.autoLevelDegrees) > 0.05 {
            let rad = settings.autoLevelDegrees * .pi / 180.0
            let scale = 1.0 + abs(sin(rad)) * 1.15
            let cx = extent.midX
            let cy = extent.midY
            let t = CGAffineTransform(translationX: cx, y: cy)
                .rotated(by: CGFloat(rad))
                .scaledBy(x: CGFloat(scale), y: CGFloat(scale))
                .translatedBy(x: -cx, y: -cy)
            current = current.transformed(by: t).cropped(to: extent)
        }

        // 3. Landscape Clarity (highlight recovery + shadow lift + air micro-contrast)
        if settings.landscapeClarity > 0.001 {
            let c = min(max(settings.landscapeClarity, 0.0), 1.5)
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = current
            hs.highlightAmount = Float(max(0.2, 1.0 - c * 0.35))
            hs.shadowAmount = Float(c * 0.22)
            if let out = hs.outputImage { current = out }

            let cc = CIFilter.colorControls()
            cc.inputImage = current
            cc.contrast = Float(1.0 + c * 0.14)
            if let out = cc.outputImage { current = out }
        }

        // 4. Subject Pop (Anti-Sticker Clamped: subject max +0.20 EV, bg max -0.30 EV)
        if settings.subjectPop > 0.001,
           let rawSubjMask = analysis?.subjectMask ?? analysis?.depthMap {
            let t = min(max(settings.subjectPop, 0.0), 1.5)
            let softMask = Self.fitMask(rawSubjMask, to: extent)

            var subj = current
            let sExp = CIFilter.exposureAdjust()
            sExp.inputImage = subj
            sExp.ev = Float(0.20 * t)
            if let out = sExp.outputImage { subj = out }

            let sHS = CIFilter.highlightShadowAdjust()
            sHS.inputImage = subj
            sHS.highlightAmount = 1.0
            sHS.shadowAmount = Float(0.10 * t)
            if let out = sHS.outputImage { subj = out }

            let sCC = CIFilter.colorControls()
            sCC.inputImage = subj
            sCC.contrast = Float(1.0 + 0.08 * t)
            if let out = sCC.outputImage { subj = out }

            var bg = current
            let bExp = CIFilter.exposureAdjust()
            bExp.inputImage = bg
            bExp.ev = Float(-0.30 * t)
            if let out = bExp.outputImage { bg = out }

            let bVib = CIFilter.vibrance()
            bVib.inputImage = bg
            bVib.amount = Float(-0.15 * t)
            if let out = bVib.outputImage { bg = out }

            let bHS = CIFilter.highlightShadowAdjust()
            bHS.inputImage = bg
            bHS.highlightAmount = Float(max(0.2, 1.0 - 0.15 * t))
            bHS.shadowAmount = 0.0
            if let out = bHS.outputImage { bg = out }

            let blend = CIFilter.blendWithMask()
            blend.inputImage = subj
            blend.backgroundImage = bg
            blend.maskImage = softMask
            if let out = blend.outputImage { current = out.cropped(to: extent) }
        }

        // 5. True-to-Life Skin (NO blur or sharpen — preserve real skin pores)
        if settings.trueToLifeSkin > 0.001, let rawSkin = analysis?.skinMask {
            let t = min(max(settings.trueToLifeSkin, 0.0), 1.5)
            let skinMask = Self.fitMask(rawSkin, to: extent)

            var skin = current
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = skin
            hs.highlightAmount = Float(max(0.2, 1.0 - 0.10 * t))
            hs.shadowAmount = Float(0.04 * t)
            if let out = hs.outputImage { skin = out }

            if !settings.isMonochrome {
                let cc = CIFilter.colorControls()
                cc.inputImage = skin
                cc.saturation = Float(max(0.5, 1.0 - 0.08 * t))
                if let out = cc.outputImage { skin = out }
            }

            let blend = CIFilter.blendWithMask()
            blend.inputImage = skin
            blend.backgroundImage = current
            blend.maskImage = skinMask
            if let out = blend.outputImage { current = out.cropped(to: extent) }
        }

        // 6. Warm Glow Skin (Midtone Parabolic Curve: P(x) = (1+c)x - cx^2, endpoints 0 and 1 locked)
        if settings.warmGlow > 0.001 && !settings.isMonochrome, let rawSkin = analysis?.skinMask {
            let t = min(max(settings.warmGlow, 0.0), 1.5)
            let skinMask = Self.fitMask(rawSkin, to: extent)
            let cR = 0.12 * t
            let cG = 0.04 * t
            let cB = -0.12 * t

            if let poly = CIFilter(name: "CIColorPolynomial", parameters: [
                kCIInputImageKey: current,
                "inputRedCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cR), z: CGFloat(-cR), w: 0),
                "inputGreenCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cG), z: CGFloat(-cG), w: 0),
                "inputBlueCoefficients": CIVector(x: 0, y: CGFloat(1.0 + cB), z: CGFloat(-cB), w: 0),
                "inputAlphaCoefficients": CIVector(x: 0, y: 1, z: 0, w: 0)
            ])?.outputImage {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = poly
                blend.backgroundImage = current
                blend.maskImage = skinMask
                if let out = blend.outputImage { current = out.cropped(to: extent) }
            }
        }

        // 7. Vibrance / Desaturation with 70% Skin Protection
        if !settings.isMonochrome && abs(settings.vibrance) > 0.001 {
            let a = settings.vibrance
            let beforeVibrance = current

            let vib = CIFilter.vibrance()
            vib.inputImage = current
            vib.amount = Float(a > 0 ? a * 0.40 : a * 0.50)
            if let out = vib.outputImage { current = out }

            if a < 0 {
                let cc = CIFilter.colorControls()
                cc.inputImage = current
                cc.contrast = Float(1.0 + abs(a) * 0.05)
                if let out = cc.outputImage { current = out }
            }

            if let rawSkin = analysis?.skinMask {
                let skinMask = Self.fitMask(rawSkin, to: extent)
                let protectMask = skinMask.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.70, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.70, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.70, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                ])
                let blend = CIFilter.blendWithMask()
                blend.inputImage = beforeVibrance
                blend.backgroundImage = current
                blend.maskImage = protectMask
                if let out = blend.outputImage { current = out.cropped(to: extent) }
            }
        }

        let linCurve = CIFilter.sRGBToneCurveToLinear()
        linCurve.inputImage = current
        current = (linCurve.outputImage ?? current).cropped(to: extent)

        return current
    }

    private static func fitMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let src = mask.extent
        guard src.width > 0, src.height > 0, extent.width > 0, extent.height > 0 else {
            return mask.cropped(to: extent)
        }
        let sx = extent.width / src.width
        let sy = extent.height / src.height
        let transformed = mask
            .transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        return transformed.cropped(to: extent)
    }
}
