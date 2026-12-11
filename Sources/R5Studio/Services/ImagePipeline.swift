import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

public struct HistogramData: Sendable, Equatable {
    public var red: [Float]
    public var green: [Float]
    public var blue: [Float]

    public static let empty = HistogramData(red: [], green: [], blue: [])
    public var isEmpty: Bool { red.isEmpty }
}

public final class ImagePipeline: @unchecked Sendable {
    public static let shared = ImagePipeline()

    public let metalDevice: MTLDevice?
    public let context: CIContext
    public let workingColorSpace: CGColorSpace
    public let displayP3ColorSpace: CGColorSpace
    public let srgbColorSpace: CGColorSpace

    private let baseCache = NSCache<NSString, CIImage>()

    private init() {
        let device = MTLCreateSystemDefaultDevice()
        self.metalDevice = device

        let workingCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        self.workingColorSpace = workingCS
        self.displayP3ColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        self.srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

        let options: [CIContextOption: Any] = [
            .workingColorSpace: workingCS,
            .workingFormat: CIFormat.RGBAh,
            .highQualityDownsample: true,
            .cacheIntermediates: true,
            .useSoftwareRenderer: false,
            .priorityRequestLow: false,
            .allowLowPower: false
        ]
        if let device {
            self.context = CIContext(mtlDevice: device, options: options)
        } else {
            self.context = CIContext(options: options)
        }

        baseCache.countLimit = 40
    }

    public func clearCache() {
        baseCache.removeAllObjects()
    }

    public func prefetchBase(
        url: URL,
        maxLongEdge: Int = 1400,
        hdrEnabled: Bool = true,
        lensCorrectionEnabled: Bool = true
    ) {
        _ = loadBaseCIImage(
            from: url,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensCorrectionEnabled: lensCorrectionEnabled
        )
    }

    public func prefetchProxy(
        url: URL,
        maxLongEdge: Int = 2560,
        hdrEnabled: Bool = true,
        lensCorrectionEnabled: Bool = true
    ) {
        _ = loadBaseCIImage(
            from: url,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensCorrectionEnabled: lensCorrectionEnabled
        )
    }

    /// Renders a GPU-ready CIImage over the cached 2560px RGBA16F RAW proxy for zero-copy MTKView display.
    public func renderProxyCIImage(
        from url: URL,
        edits: EditParameters,
        maxLongEdge: Int = 2560,
        hdrEnabled: Bool = true
    ) -> CIImage? {
        renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled
        )
    }

    // MARK: - Cached Base Decode

    private func loadBaseCIImage(
        from url: URL,
        maxLongEdge: Int?,
        hdrEnabled: Bool,
        lensCorrectionEnabled: Bool
    ) -> CIImage? {
        let cacheKey = "\(url.path)|\(maxLongEdge ?? 0)|\(hdrEnabled)|\(lensCorrectionEnabled)" as NSString
        if let cached = baseCache.object(forKey: cacheKey) {
            return cached
        }

        let ext = url.pathExtension.lowercased()
        let isRaw = ["cr3", "cr2", "dng", "nef", "arw", "raf"].contains(ext)
        var decoded: CIImage?

        if isRaw, let rawFilter = CIRAWFilter(imageURL: url) {
            if rawFilter.isLensCorrectionSupported {
                rawFilter.isLensCorrectionEnabled = lensCorrectionEnabled
            }
            rawFilter.extendedDynamicRangeAmount = hdrEnabled ? 1.5 : 0.0
            rawFilter.exposure = 0.0

            if let maxEdge = maxLongEdge {
                let nativeSize = rawFilter.nativeSize
                let nativeLong = max(nativeSize.width, nativeSize.height)
                if nativeLong > CGFloat(maxEdge), nativeLong > 0 {
                    rawFilter.scaleFactor = Float(CGFloat(maxEdge) / nativeLong)
                }
            }
            decoded = rawFilter.outputImage
        } else {
            let loadOptions: [CIImageOption: Any] = [
                .applyOrientationProperty: true,
                .expandToHDR: hdrEnabled
            ]
            if var loaded = CIImage(contentsOf: url, options: loadOptions) {
                if let maxEdge = maxLongEdge {
                    loaded = scaleImage(loaded, maxLongEdge: maxEdge)
                }
                decoded = loaded
            }
        }

        if let decoded {
            let cachedGPU = decoded.insertingIntermediate(cache: true)
            baseCache.setObject(cachedGPU, forKey: cacheKey)
            return cachedGPU
        }
        return nil
    }

    // MARK: - Core Rendering Pipeline

    public func renderCIImage(
        from url: URL,
        edits: EditParameters,
        maxLongEdge: Int? = nil,
        hdrEnabled: Bool = true
    ) -> CIImage? {
        guard var current = loadBaseCIImage(
            from: url,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensCorrectionEnabled: edits.lensCorrectionEnabled
        ) else {
            return nil
        }

        let aiCachePrefix = "\(url.path)|\(maxLongEdge ?? 0)"

        // 0. AI Outpainting (if enabled)
        if edits.aiOutpaintPadding > 0.005 {
            current = applyOutpainting(
                to: current,
                paddingFraction: edits.aiOutpaintPadding,
                cacheKeyPrefix: aiCachePrefix
            )
        }

        // 0b. AI Inpainting / Object Removal (if masked)
        if !edits.aiInpaintRegions.isEmpty || !edits.aiInpaintStrokes.isEmpty {
            current = applyInpainting(to: current, edits: edits, cacheKeyPrefix: aiCachePrefix)
        }

        // 0c. AI Denoise (if enabled via explicit AI Denoise tool)
        if edits.aiDenoiseStrength > 0.005 {
            current = applyAIDenoise(
                to: current,
                strength: edits.aiDenoiseStrength,
                cacheKeyPrefix: aiCachePrefix
            )
        }

        // 1. Exposure
        if abs(edits.exposure) > 0.001 {
            let expFilter = CIFilter.exposureAdjust()
            expFilter.inputImage = current
            expFilter.ev = Float(edits.exposure)
            if let out = expFilter.outputImage { current = out }
        }

        // 2. White Balance (Temperature & Tint)
        if abs(edits.temperatureShift) > 1.0 || abs(edits.tintShift) > 0.5 {
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = current
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(
                x: max(2000, min(12000, 6500 - edits.temperatureShift)),
                y: max(-150, min(150, -edits.tintShift))
            )
            if let out = wb.outputImage { current = out }
        }

        // 3. Convert linear working space -> perceptual tone curve space for Tone/Curve/Color filters
        if let perceptual = current.applyingFilter("CILinearToSRGBToneCurve") as CIImage? {
            current = perceptual
        }

        // 3a. Personalized Vic AI 3D LUT (Core ML ANE/GPU, zero Python)
        if edits.selectedLook == .vicNeuralLUT {
            current = VicLUTEngine.shared.apply(to: current, cacheKey: url.path)
        }

        // 3b. Highlights & Shadows
        if abs(edits.highlights) > 0.001 || abs(edits.shadows) > 0.001 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = current
            hs.highlightAmount = Float(max(0.0, min(1.0, 1.0 - edits.highlights * 0.85)))
            hs.shadowAmount = Float(edits.shadows)
            if let out = hs.outputImage { current = out }
        }

        // 4. Whites & Blacks
        if abs(edits.whites) > 0.001 || abs(edits.blacks) > 0.001 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = current
            let blackY = max(0.0, min(0.15, edits.blacks * 0.12))
            let blackX = max(0.0, min(0.15, -edits.blacks * 0.10))
            let whiteY = min(1.0, max(0.85, 1.0 + edits.whites * 0.12))
            let whiteX = min(1.0, max(0.85, 1.0 - edits.whites * 0.10))
            curve.point0 = CGPoint(x: blackX, y: blackY)
            curve.point1 = CGPoint(x: 0.25, y: 0.25 + edits.blacks * 0.04)
            curve.point2 = CGPoint(x: 0.5, y: 0.5)
            curve.point3 = CGPoint(x: 0.75, y: 0.75 + edits.whites * 0.04)
            curve.point4 = CGPoint(x: whiteX, y: whiteY)
            if let out = curve.outputImage { current = out }
        }

        // 5. Levels (色階: Black, Gamma, White)
        if abs(edits.levelsBlack) > 0.001 || abs(edits.levelsWhite - 1.0) > 0.001 {
            let span = max(0.05, edits.levelsWhite - edits.levelsBlack)
            let scale = CGFloat(1.0 / span)
            let bias = CGFloat(-edits.levelsBlack / span)
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = current
            matrix.rVector = CIVector(x: scale, y: 0, z: 0, w: 0)
            matrix.gVector = CIVector(x: 0, y: scale, z: 0, w: 0)
            matrix.bVector = CIVector(x: 0, y: 0, z: scale, w: 0)
            matrix.biasVector = CIVector(x: bias, y: bias, z: bias, w: 0)
            if let out = matrix.outputImage { current = out }
        }
        if abs(edits.levelsGamma - 1.0) > 0.005 {
            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = current
            gamma.power = Float(1.0 / max(0.2, edits.levelsGamma))
            if let out = gamma.outputImage { current = out }
        }

        // 6. Master Tone Curve + Per-Channel RGB Curves (single GPU LUT pass)
        let hasMasterCurve = edits.curvePoints.count == 5 && edits.curvePoints != CurvePoint.defaultPoints
        let hasRGBCurve = (edits.curveRed != CurvePoint.defaultPoints) ||
                          (edits.curveGreen != CurvePoint.defaultPoints) ||
                          (edits.curveBlue != CurvePoint.defaultPoints)

        if hasMasterCurve && !hasRGBCurve {
            let curve = CIFilter.toneCurve()
            curve.inputImage = current
            curve.point0 = CGPoint(x: edits.curvePoints[0].x, y: edits.curvePoints[0].y)
            curve.point1 = CGPoint(x: edits.curvePoints[1].x, y: edits.curvePoints[1].y)
            curve.point2 = CGPoint(x: edits.curvePoints[2].x, y: edits.curvePoints[2].y)
            curve.point3 = CGPoint(x: edits.curvePoints[3].x, y: edits.curvePoints[3].y)
            curve.point4 = CGPoint(x: edits.curvePoints[4].x, y: edits.curvePoints[4].y)
            if let out = curve.outputImage { current = out }
        } else if hasMasterCurve || hasRGBCurve {
            if let cubeData = buildRGBCurveCubeData(
                master: edits.curvePoints,
                red: edits.curveRed,
                green: edits.curveGreen,
                blue: edits.curveBlue,
                dimension: 17
            ) {
                let cube = CIFilter.colorCube()
                cube.inputImage = current
                cube.cubeDimension = 17
                cube.cubeData = cubeData
                if let out = cube.outputImage { current = out }
            }
        }

        // 7. Contrast & Saturation
        if abs(edits.contrast) > 0.001 || abs(edits.saturation) > 0.001 {
            let cc = CIFilter.colorControls()
            cc.inputImage = current
            cc.contrast = Float(1.0 + edits.contrast * 0.45)
            cc.saturation = Float(max(0.0, 1.0 + edits.saturation))
            if let out = cc.outputImage { current = out }
        }

        // 8. Vibrance
        if abs(edits.vibrance) > 0.001 {
            let vib = CIFilter.vibrance()
            vib.inputImage = current
            vib.amount = Float(edits.vibrance)
            if let out = vib.outputImage { current = out }
        }

        // 9. Clarity & Sharpness
        if abs(edits.clarity) > 0.005 {
            let clarityFilter = CIFilter.unsharpMask()
            clarityFilter.inputImage = current
            clarityFilter.radius = 24.0
            clarityFilter.intensity = Float(edits.clarity * 0.45)
            if let out = clarityFilter.outputImage { current = out }
        }

        if edits.sharpness > 0.005 {
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = current
            sharp.sharpness = Float(edits.sharpness * 1.2)
            if let out = sharp.outputImage { current = out }
        }

        // Convert back from perceptual tone curve -> extended linear working space
        if let linear = current.applyingFilter("CISRGBToneCurveToLinear") as CIImage? {
            current = linear
        }

        // 10. Lens Vignette
        if abs(edits.lensVignette) > 0.001 {
            let vig = CIFilter.vignette()
            vig.inputImage = current
            vig.intensity = Float(-edits.lensVignette * 2.0)
            vig.radius = 1.5
            if let out = vig.outputImage { current = out }
        }

        // 11. Geometry: Quarter Turns, Free Rotation, Perspective, Crop
        current = applyGeometry(to: current, edits: edits)

        return current
    }

    private func buildRGBCurveCubeData(
        master: [CurvePoint],
        red: [CurvePoint],
        green: [CurvePoint],
        blue: [CurvePoint],
        dimension: Int
    ) -> Data? {
        var data = [Float](repeating: 0, count: dimension * dimension * dimension * 4)
        let denom = Double(dimension - 1)

        var rLUT = [Float](repeating: 0, count: dimension)
        var gLUT = [Float](repeating: 0, count: dimension)
        var bLUT = [Float](repeating: 0, count: dimension)

        for i in 0..<dimension {
            let t = Double(i) / denom
            rLUT[i] = Float(sampleCurve(master, at: sampleCurve(red, at: t)))
            gLUT[i] = Float(sampleCurve(master, at: sampleCurve(green, at: t)))
            bLUT[i] = Float(sampleCurve(master, at: sampleCurve(blue, at: t)))
        }

        var offset = 0
        for b in 0..<dimension {
            for g in 0..<dimension {
                for r in 0..<dimension {
                    data[offset] = rLUT[r]
                    data[offset + 1] = gLUT[g]
                    data[offset + 2] = bLUT[b]
                    data[offset + 3] = 1.0
                    offset += 4
                }
            }
        }
        return data.withUnsafeBytes { Data($0) }
    }

    private func sampleCurve(_ pts: [CurvePoint], at x: Double) -> Double {
        guard pts.count >= 2 else { return x }
        let cx = max(0, min(1, x))
        for i in 0..<(pts.count - 1) {
            let p0 = pts[i]
            let p1 = pts[i + 1]
            if cx >= p0.x && cx <= p1.x {
                let span = max(0.0001, p1.x - p0.x)
                let t = (cx - p0.x) / span
                // Smoothstep interpolation
                let smoothT = t * t * (3 - 2 * t)
                return max(0, min(1, p0.y + (p1.y - p0.y) * smoothT))
            }
        }
        return cx
    }

    private func applyInpainting(
        to image: CIImage,
        edits: EditParameters,
        cacheKeyPrefix: String
    ) -> CIImage {
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return image }

        // Render mask in image pixel coordinates (white = remove, black = keep)
        let w = Int(ext.width)
        let h = Int(ext.height)
        guard let maskCtx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return image }

        maskCtx.setFillColor(gray: 0.0, alpha: 1.0)
        maskCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        maskCtx.setFillColor(gray: 1.0, alpha: 1.0)
        maskCtx.setStrokeColor(gray: 1.0, alpha: 1.0)
        maskCtx.setLineCap(.round)
        maskCtx.setLineJoin(.round)

        var samMasks: [CIImage] = []

        // Note: CGContext has origin at bottom-left, SwiftUI normalized coords have origin at top-left
        for (idx, box) in edits.aiInpaintRegions.enumerated() {
            let normBox = CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
            if let samMask = AppleSiliconAIEngine.shared.segmentSubjectMask(
                in: image,
                box: normBox,
                cacheKey: "\(cacheKeyPrefix)|box\(idx)"
            ) {
                samMasks.append(samMask)
            } else {
                let rect = CGRect(
                    x: box.x * Double(w),
                    y: (1.0 - (box.y + box.height)) * Double(h),
                    width: box.width * Double(w),
                    height: box.height * Double(h)
                )
                maskCtx.fill(rect)
            }
        }

        let brushPx = max(6.0, edits.aiInpaintBrushNormalized * Double(max(w, h)))
        maskCtx.setLineWidth(brushPx)
        for stroke in edits.aiInpaintStrokes where !stroke.isEmpty {
            maskCtx.beginPath()
            for (idx, pt) in stroke.enumerated() where pt.count == 2 {
                let p = CGPoint(x: pt[0] * Double(w), y: (1.0 - pt[1]) * Double(h))
                if idx == 0 { maskCtx.move(to: p) } else { maskCtx.addLine(to: p) }
            }
            maskCtx.strokePath()
        }

        guard let maskCG = maskCtx.makeImage() else { return image }
        var maskCI = CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))

        for samMask in samMasks {
            maskCI = maskCI.applyingFilter("CILightenBlendMode", parameters: [
                kCIInputBackgroundImageKey: samMask
            ]).cropped(to: ext)
        }

        let inpaintKey = "\(cacheKeyPrefix)|r\(edits.aiInpaintRegions.count)|s\(edits.aiInpaintStrokes.count)"
        if let lamaResult = AppleSiliconAIEngine.shared.inpaint(
            image: image,
            mask: maskCI,
            cacheKey: inpaintKey
        ) {
            return lamaResult
        }

        // Fallback: multi-scale coarse-to-fine pyramid fill using surrounding pixels
        let invMask = maskCI.applyingFilter("CIColorInvert")
        var filled = image

        let zeroed = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.black.cropped(to: ext),
            kCIInputMaskImageKey: invMask
        ])

        for radius in [48.0, 24.0, 12.0, 5.0] {
            let blurred = zeroed
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: ext)
            filled = blurred.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: filled,
                kCIInputMaskImageKey: maskCI.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2.0]).cropped(to: ext)
            ])
        }

        return filled.cropped(to: ext)
    }

    private func applyOutpainting(
        to image: CIImage,
        paddingFraction: Double,
        cacheKeyPrefix: String
    ) -> CIImage {
        if let aiOutpainted = AppleSiliconAIEngine.shared.outpaint(
            image: image,
            paddingFraction: paddingFraction,
            cacheKey: cacheKeyPrefix
        ) {
            return aiOutpainted
        }

        // Fallback: edge-extended blur synthesis
        let ext = image.extent
        let padX = ext.width * paddingFraction
        let padY = ext.height * paddingFraction
        let expanded = CGRect(
            x: ext.minX - padX,
            y: ext.minY - padY,
            width: ext.width + padX * 2,
            height: ext.height + padY * 2
        )
        let bg = image
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 22.0])
            .cropped(to: expanded)
        let result = image.composited(over: bg)
        return result.transformed(by: CGAffineTransform(
            translationX: -result.extent.origin.x,
            y: -result.extent.origin.y
        ))
    }

    private func applyAIDenoise(
        to image: CIImage,
        strength: Double,
        cacheKeyPrefix: String
    ) -> CIImage {
        if let denoised = AppleSiliconAIEngine.shared.denoise(
            image: image,
            strength: strength,
            cacheKey: cacheKeyPrefix
        ) {
            return denoised
        }

        let nr = CIFilter.noiseReduction()
        nr.inputImage = image
        nr.noiseLevel = Float(strength * 0.06)
        nr.sharpness = 0.45
        return nr.outputImage?.cropped(to: image.extent) ?? image
    }

    public func applyAIStyleTransfer(
        for look: MasterLook,
        to image: CIImage,
        cacheKeyPrefix: String? = nil
    ) -> CIImage {
        guard let config: (preset: AIStylePreset, alpha: Double, preserveColor: Bool) = {
            switch look {
            case .vicStyle, .vicNeuralLUT, .natural:
                return nil
            case .leicaClassic:
                return (.kodakPortra, 0.25, true)
            case .sonyCrisp:
                return (.kodakPortra, 0.20, true)
            case .fujiChrome:
                return (.fujiVelvia, 0.30, true)
            case .dramaticHDR:
                return (.cinematicTealOrange, 0.25, true)
            }
        }() else { return image }

        return AppleSiliconAIEngine.shared.applyStyleTransfer(
            image: image,
            preset: config.preset,
            alpha: config.alpha,
            preserveColor: config.preserveColor,
            cacheKey: cacheKeyPrefix
        ) ?? image
    }

    public func applyAIStyleTransfer(
        _ preset: AIStylePreset,
        to image: CIImage,
        alpha: Double = 0.45,
        preserveColor: Bool = false,
        cacheKeyPrefix: String? = nil
    ) -> CIImage {
        AppleSiliconAIEngine.shared.applyStyleTransfer(
            image: image,
            preset: preset,
            alpha: alpha,
            preserveColor: preserveColor,
            cacheKey: cacheKeyPrefix
        ) ?? image
    }

    private func scaleImage(_ image: CIImage, maxLongEdge: Int) -> CIImage {
        let extent = image.extent
        let longEdge = max(extent.width, extent.height)
        guard longEdge > CGFloat(maxLongEdge), longEdge > 0 else { return image }

        let scale = CGFloat(maxLongEdge) / longEdge
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image
        filter.scale = Float(scale)
        filter.aspectRatio = 1.0
        return filter.outputImage ?? image
    }

    private func applyGeometry(to image: CIImage, edits: EditParameters) -> CIImage {
        var current = image

        let turns = ((edits.quarterTurns % 4) + 4) % 4
        if turns != 0 {
            let angle = CGFloat(turns) * (.pi / 2.0)
            let transform = CGAffineTransform(rotationAngle: -angle)
            current = current.transformed(by: transform)
            current = current.transformed(by: CGAffineTransform(
                translationX: -current.extent.origin.x,
                y: -current.extent.origin.y
            ))
        }

        if abs(edits.perspectiveVertical) > 0.001 || abs(edits.perspectiveHorizontal) > 0.001 {
            let ext = current.extent
            let maxShiftX = ext.width * 0.18
            let maxShiftY = ext.height * 0.18
            let v = CGFloat(edits.perspectiveVertical) * maxShiftX
            let h = CGFloat(edits.perspectiveHorizontal) * maxShiftY

            let persp = CIFilter.perspectiveTransform()
            persp.inputImage = current
            persp.topLeft = CGPoint(x: ext.minX + max(0, v), y: ext.maxY - max(0, h))
            persp.topRight = CGPoint(x: ext.maxX - max(0, v), y: ext.maxY - max(0, -h))
            persp.bottomLeft = CGPoint(x: ext.minX + max(0, -v), y: ext.minY + max(0, h))
            persp.bottomRight = CGPoint(x: ext.maxX - max(0, -v), y: ext.minY + max(0, -h))
            if let out = persp.outputImage {
                current = out.cropped(to: ext)
            }
        }

        if abs(edits.rotationDegrees) > 0.01 {
            let ext = current.extent
            let center = CGPoint(x: ext.midX, y: ext.midY)
            let radians = CGFloat(-edits.rotationDegrees) * .pi / 180.0
            let t = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: radians)
                .translatedBy(x: -center.x, y: -center.y)
            current = current.transformed(by: t).cropped(to: ext)
        }

        if let crop = edits.cropRect {
            let ext = current.extent
            let cropRect = CGRect(
                x: ext.minX + CGFloat(crop.x) * ext.width,
                y: ext.minY + CGFloat(crop.y) * ext.height,
                width: CGFloat(crop.width) * ext.width,
                height: CGFloat(crop.height) * ext.height
            ).integral
            current = current.cropped(to: cropRect)
            current = current.transformed(by: CGAffineTransform(
                translationX: -current.extent.origin.x,
                y: -current.extent.origin.y
            ))
        }

        return current
    }

    // MARK: - Preview Rendering & RGB Histogram

    public func renderPreviewNSImage(
        from url: URL,
        edits: EditParameters,
        maxLongEdge: Int? = 1400,
        hdrPreview: Bool = true
    ) -> NSImage? {
        guard let ciImage = renderCIImage(from: url, edits: edits, maxLongEdge: maxLongEdge, hdrEnabled: hdrPreview) else {
            return nil
        }
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let format: CIFormat = hdrPreview ? .RGBAh : .RGBA8
        let cs = hdrPreview ? workingColorSpace : displayP3ColorSpace
        guard let cgImage = context.createCGImage(ciImage, from: extent, format: format, colorSpace: cs) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: extent.width, height: extent.height))
    }

    public func computeHistogram(from url: URL, edits: EditParameters) -> HistogramData {
        guard let linearCI = renderCIImage(from: url, edits: edits, maxLongEdge: 256, hdrEnabled: false) else {
            return .empty
        }
        // Convert linear -> perceptual sRGB and clamp [0, 1] before binning
        let perceptual = linearCI
            .applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
            ])

        let histFilter = CIFilter.areaHistogram()
        histFilter.inputImage = perceptual
        histFilter.extent = perceptual.extent
        histFilter.count = 64
        histFilter.scale = 1.0

        guard let output = histFilter.outputImage else { return .empty }
        var buffer = [Float](repeating: 0, count: 64 * 4)
        // Render with colorSpace: nil so bin counts are NOT gamma-distorted!
        context.render(
            output,
            toBitmap: &buffer,
            rowBytes: 64 * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: 64, height: 1),
            format: .RGBAf,
            colorSpace: nil
        )

        var rBins = [Float](repeating: 0, count: 64)
        var gBins = [Float](repeating: 0, count: 64)
        var bBins = [Float](repeating: 0, count: 64)
        var maxVal: Float = 0.00001

        for i in 0..<64 {
            let r = max(0, buffer[i * 4])
            let g = max(0, buffer[i * 4 + 1])
            let b = max(0, buffer[i * 4 + 2])
            rBins[i] = r
            gBins[i] = g
            bBins[i] = b
            maxVal = max(maxVal, max(r, max(g, b)))
        }

        return HistogramData(
            red: rBins.map { $0 / maxVal },
            green: gBins.map { $0 / maxVal },
            blue: bBins.map { $0 / maxVal }
        )
    }

    // MARK: - Master Color Looks & Lightroom-Style Auto Tone

    public func resetToneAndColor(preservingGeometryFrom baseEdits: EditParameters) -> EditParameters {
        var e = baseEdits
        e.exposure = 0
        e.contrast = 0
        e.highlights = 0
        e.shadows = 0
        e.whites = 0
        e.blacks = 0
        e.temperatureShift = 0
        e.tintShift = 0
        e.vibrance = 0
        e.saturation = 0
        e.clarity = 0
        e.sharpness = 0.35
        e.selectedLook = nil
        e.levelsBlack = 0
        e.levelsGamma = 1.0
        e.levelsWhite = 1.0
        e.curvePoints = CurvePoint.defaultPoints
        e.curveRed = CurvePoint.defaultPoints
        e.curveGreen = CurvePoint.defaultPoints
        e.curveBlue = CurvePoint.defaultPoints
        return e
    }

    public func applyMasterLook(_ look: MasterLook, to baseEdits: EditParameters) -> EditParameters {
        var e = resetToneAndColor(preservingGeometryFrom: baseEdits)
        e.selectedLook = look
        e.sharpness = 0.40

        switch look {
        case .vicStyle:
            // Vic Signature (Overall across 48 Lightroom-edited 2026 CR3->JPG pairs)
            e.exposure = 1.15
            e.contrast = 0.06
            e.highlights = 0.52
            e.shadows = 0.48
            e.whites = 0.15
            e.blacks = -0.18
            e.temperatureShift = -250
            e.tintShift = 18
            e.vibrance = 0.15
            e.saturation = 0.0
            e.clarity = 0.0
            e.sharpness = 0.40
            e.curvePoints = Self.vicCurvePoints

        case .vicNeuralLUT:
            // Personalized Vic IA-3DLUT (Core ML ANE/GPU) handles tone & color adaptively
            e.sharpness = 0.40

        case .natural:
            // Calibrated to user's R5 documentary reference: open shadows, smooth highlight roll-off, faithful restrained color
            e.contrast = 0.06
            e.highlights = 0.28
            e.shadows = 0.28
            e.whites = -0.04
            e.blacks = 0.04
            e.vibrance = 0.10
            e.saturation = -0.02
            e.clarity = 0.08

        case .leicaClassic:
            e.exposure = 0.12
            e.contrast = 0.12
            e.highlights = 0.24
            e.shadows = 0.18
            e.blacks = -0.02
            e.temperatureShift = 120
            e.vibrance = 0.08
            e.saturation = -0.06
            e.clarity = 0.14
            e.curvePoints = [
                CurvePoint(x: 0.0, y: 0.0),
                CurvePoint(x: 0.25, y: 0.24),
                CurvePoint(x: 0.5, y: 0.52),
                CurvePoint(x: 0.75, y: 0.77),
                CurvePoint(x: 1.0, y: 1.0)
            ]

        case .sonyCrisp:
            e.exposure = 0.18
            e.contrast = 0.08
            e.highlights = 0.24
            e.shadows = 0.28
            e.temperatureShift = -100
            e.vibrance = 0.16
            e.saturation = 0.02
            e.clarity = 0.10

        case .fujiChrome:
            e.exposure = 0.14
            e.contrast = 0.10
            e.highlights = 0.26
            e.shadows = 0.20
            e.temperatureShift = 90
            e.tintShift = -4
            e.vibrance = -0.04
            e.saturation = -0.10
            e.clarity = 0.10
            e.curvePoints = [
                CurvePoint(x: 0.0, y: 0.02),
                CurvePoint(x: 0.25, y: 0.25),
                CurvePoint(x: 0.5, y: 0.52),
                CurvePoint(x: 0.75, y: 0.77),
                CurvePoint(x: 1.0, y: 0.98)
            ]

        case .dramaticHDR:
            e.exposure = 0.12
            e.contrast = 0.06
            e.highlights = 0.45
            e.shadows = 0.42
            e.whites = 0.06
            e.blacks = 0.0
            e.vibrance = 0.14
            e.clarity = 0.18
            e.hdrHeadroom = 3.5
        }

        return e
    }

    private static let vicCurvePoints: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.22, y: 0.17),
        CurvePoint(x: 0.50, y: 0.45),
        CurvePoint(x: 0.77, y: 0.72),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    public func computeVicAutoStyle(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        baseEdits: EditParameters
    ) -> EditParameters {
        var result = resetToneAndColor(preservingGeometryFrom: baseEdits)
        result.selectedLook = .vicStyle
        result.vibrance = 0.15
        result.saturation = 0.0
        result.clarity = 0.0
        result.sharpness = 0.40
        result.curvePoints = Self.vicCurvePoints

        let meta = metadata ?? PhotoImporter.extractMetadata(from: url)
        let ev100 = computeEV100(from: meta)
        let iso = meta.iso ?? 0

        let scene: VicSceneCategory
        if iso >= 3200 || (ev100 != nil && ev100! < 6.0) {
            scene = .lowLightNight
        } else if let ev100 {
            scene = ev100 >= 10.5 ? .outdoorDaylight : .indoorEvent
        } else {
            let p50 = computeMedianLuminance(from: url, edits: result) ?? 0.25
            if p50 < 0.20 {
                scene = .lowLightNight
            } else if p50 >= 0.30 {
                scene = .outdoorDaylight
            } else {
                scene = .indoorEvent
            }
        }

        switch scene {
        case .outdoorDaylight:
            result.exposure = 1.05
            result.contrast = 0.07
            result.highlights = 0.35
            result.shadows = 0.47
            result.whites = 0.29
            result.blacks = -0.19
            result.temperatureShift = -150
            result.tintShift = 13

        case .indoorEvent:
            result.exposure = 1.15
            result.contrast = 0.06
            result.highlights = 0.63
            result.shadows = 0.51
            result.whites = 0.07
            result.blacks = -0.17
            result.temperatureShift = -450
            result.tintShift = 24
            result.saturation = -0.01

        case .lowLightNight:
            result.exposure = 1.45
            result.contrast = 0.06
            result.highlights = 0.38
            result.shadows = 0.47
            result.whites = 0.12
            result.blacks = -0.14
            result.temperatureShift = -650
            result.tintShift = 21
        }

        return result
    }

    public func computeAutoTone(from url: URL, baseEdits: EditParameters) -> EditParameters {
        computeVicAutoStyle(from: url, metadata: nil, baseEdits: baseEdits)
    }

    private enum VicSceneCategory {
        case outdoorDaylight
        case indoorEvent
        case lowLightNight
    }

    private func computeEV100(from meta: PhotoImporter.ExtractedMetadata) -> Double? {
        guard let aperture = meta.aperture, aperture > 0,
              let shutterStr = meta.shutterSpeed,
              let shutterSeconds = parseShutterSeconds(shutterStr), shutterSeconds > 0,
              let iso = meta.iso, iso > 0 else {
            return nil
        }
        return log2((aperture * aperture) / shutterSeconds) - log2(Double(iso) / 100.0)
    }

    private func parseShutterSeconds(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "")
        if trimmed.contains("/") {
            let parts = trimmed.split(separator: "/")
            if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den > 0 {
                return num / den
            }
            return nil
        }
        return Double(trimmed)
    }

    private func computeMedianLuminance(from url: URL, edits: EditParameters) -> Double? {
        let hist = computeHistogram(from: url, edits: edits)
        guard !hist.isEmpty else { return nil }
        var luma = [Float](repeating: 0, count: 64)
        var total: Float = 0
        for i in 0..<64 {
            let l = 0.2126 * hist.red[i] + 0.7152 * hist.green[i] + 0.0722 * hist.blue[i]
            luma[i] = l
            total += l
        }
        guard total > 0 else { return nil }
        var acc: Float = 0
        for i in 0..<64 {
            acc += luma[i]
            if acc >= total * 0.5 {
                return Double(i) / 63.0
            }
        }
        return 0.5
    }

    public func computeAutoLevels(from url: URL, baseEdits: EditParameters) -> EditParameters {
        var result = baseEdits
        let hist = computeHistogram(from: url, edits: result)
        guard !hist.isEmpty else { return result }

        var luma = [Float](repeating: 0, count: 64)
        var total: Float = 0
        for i in 0..<64 {
            let l = 0.2126 * hist.red[i] + 0.7152 * hist.green[i] + 0.0722 * hist.blue[i]
            luma[i] = l
            total += l
        }
        guard total > 0 else { return result }

        func percentileBin(_ p: Float) -> Double {
            let target = total * p
            var acc: Float = 0
            for i in 0..<64 {
                acc += luma[i]
                if acc >= target { return Double(i) / 63.0 }
            }
            return 1.0
        }

        let p01 = percentileBin(0.01)
        let p99 = percentileBin(0.99)
        result.levelsBlack = max(0.0, min(0.25, p01 * 0.8))
        result.levelsWhite = max(0.75, min(1.0, p99 + 0.02))
        result.levelsGamma = 1.0
        return result
    }

    // MARK: - Export (HDR Gain Map JPEG, SDR JPEG, PNG, 16-bit TIFF/PNG)

    public func export(
        asset: PhotoAsset,
        sourceURL: URL,
        options: ExportOptions
    ) throws -> URL {
        let stem = (asset.fileName as NSString).deletingPathExtension
        let destURL = uniqueExportURL(
            directory: options.destinationDirectory,
            stem: stem,
            ext: options.format.fileExtension
        )

        let maxEdge = options.sizePreset.maxLongEdge
        let useHDR = (options.format == .hdrJPEG || options.format == .tiff16 || options.format == .png16)

        guard let hdrCI = renderCIImage(from: sourceURL, edits: asset.edits, maxLongEdge: maxEdge, hdrEnabled: useHDR) else {
            throw NSError(domain: "R5Studio.Export", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render \(asset.fileName)"])
        }

        switch options.format {
        case .hdrJPEG:
            let sdrBase = toneMapToSDR(hdrCI)
            let repOptions: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption.hdrImage: hdrCI,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: options.jpegQuality
            ]
            try context.writeJPEGRepresentation(
                of: sdrBase,
                to: destURL,
                colorSpace: displayP3ColorSpace,
                options: repOptions
            )

        case .sdrJPEG:
            let sdrBase = toneMapToSDR(hdrCI)
            let repOptions: [CIImageRepresentationOption: Any] = [
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: options.jpegQuality
            ]
            try context.writeJPEGRepresentation(
                of: sdrBase,
                to: destURL,
                colorSpace: displayP3ColorSpace,
                options: repOptions
            )

        case .png8:
            try context.writePNGRepresentation(
                of: hdrCI,
                to: destURL,
                format: .RGBA8,
                colorSpace: displayP3ColorSpace,
                options: [:]
            )

        case .png16:
            try context.writePNGRepresentation(
                of: hdrCI,
                to: destURL,
                format: .RGBA16,
                colorSpace: displayP3ColorSpace,
                options: [:]
            )

        case .tiff16:
            try context.writeTIFFRepresentation(
                of: hdrCI,
                to: destURL,
                format: .RGBA16,
                colorSpace: displayP3ColorSpace,
                options: [:]
            )
        }

        return destURL
    }

    private func toneMapToSDR(_ image: CIImage) -> CIImage {
        let filter = CIFilter.toneMapHeadroom()
        filter.inputImage = image
        filter.sourceHeadroom = 4.0
        filter.targetHeadroom = 1.0
        return filter.outputImage ?? image
    }

    private func uniqueExportURL(directory: URL, stem: String, ext: String) -> URL {
        let first = directory.appendingPathComponent("\(stem).\(ext)")
        if !FileManager.default.fileExists(atPath: first.path) { return first }
        var counter = 1
        while true {
            let candidate = directory.appendingPathComponent("\(stem)_\(counter).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }
}
