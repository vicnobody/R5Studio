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
    /// Bin index (0..<64) where SDR [0...1.0] ends and HDR headroom (> 1.0 linear) begins.
    public var sdrCutoffBin: Int
    /// Fraction of histogram width representing SDR [0...1.0] (e.g. 0.75 for 48/64).
    public var sdrFraction: Float
    /// Maximum HDR headroom in EV stops mapped to the right edge of the histogram (e.g. 2.0 for +2 EV).
    public var hdrRangeStops: Float
    /// True when rendered pixels exceed SDR white (1.0 linear) meaningfully.
    public var hasHDRContent: Bool
    /// Peak HDR headroom in EV stops above SDR white (0.0 for pure SDR).
    public var peakHeadroomStops: Float
    /// Fraction of pixels (0...1) exceeding SDR white.
    public var hdrPixelFraction: Float

    public init(
        red: [Float],
        green: [Float],
        blue: [Float],
        sdrCutoffBin: Int = 48,
        sdrFraction: Float = 0.75,
        hdrRangeStops: Float = 2.0,
        hasHDRContent: Bool = false,
        peakHeadroomStops: Float = 0.0,
        hdrPixelFraction: Float = 0.0
    ) {
        self.red = red
        self.green = green
        self.blue = blue
        self.sdrCutoffBin = sdrCutoffBin
        self.sdrFraction = sdrFraction
        self.hdrRangeStops = hdrRangeStops
        self.hasHDRContent = hasHDRContent
        self.peakHeadroomStops = peakHeadroomStops
        self.hdrPixelFraction = hdrPixelFraction
    }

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
    private let colorMatchStatsLock = NSLock()
    private var colorMatchSourceStatsCache: [String: ColorMatchStats] = [:]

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

        baseCache.countLimit = 64
    }

    public func clearCache() {
        baseCache.removeAllObjects()
        colorMatchStatsLock.lock()
        colorMatchSourceStatsCache.removeAll()
        colorMatchStatsLock.unlock()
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
        hdrEnabled: Bool = true,
        lensModel: String? = nil,
        focalLength: Double? = nil
    ) -> CIImage? {
        renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensModel: lensModel,
            focalLength: focalLength
        )
    }

    private static func isRawURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["cr3", "cr2", "dng", "nef", "arw", "raf"].contains(ext)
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

        // Fast path: if a higher-resolution GPU intermediate is already cached for this photo,
        // downsample it on GPU (<1ms) instead of re-decoding a 45MP RAW file from disk.
        if let requestedEdge = maxLongEdge {
            let candidateEdges = [2560, 4096, 0].filter { $0 == 0 || $0 > requestedEdge }
            for largerEdge in candidateEdges {
                let largerKey = "\(url.path)|\(largerEdge)|\(hdrEnabled)|\(lensCorrectionEnabled)" as NSString
                if let largerCached = baseCache.object(forKey: largerKey) {
                    let downsampled = scaleImage(largerCached, maxLongEdge: requestedEdge)
                        .insertingIntermediate(cache: true)
                    baseCache.setObject(downsampled, forKey: cacheKey)
                    return downsampled
                }
            }
        }

        let isRaw = Self.isRawURL(url)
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
        hdrEnabled: Bool = true,
        lensModel: String? = nil,
        focalLength: Double? = nil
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

        // 1-2. Exposure + White Balance (Temperature & Tint) in extended linear working space
        current = applyExposureAndWhiteBalance(to: current, edits: edits)

        // 2b. Snapshot pre-tone extended linear image when HDR is enabled so specular headroom (> 1.0)
        // can be restored after perceptual filters (CIToneCurve, CIColorCube, VicLUTEngine, CIHighlightShadowAdjust).
        let linearPreTone: CIImage? = hdrEnabled ? current : nil

        // 3. Convert linear working space -> perceptual tone curve space for Tone/Curve/Color filters
        if let perceptual = current.applyingFilter("CILinearToSRGBToneCurve") as CIImage? {
            current = perceptual
        }

        // 3-. Reference Color Match (MKL transfer, single CIColorMatrix pass, HDR-safe)
        if let match = edits.aiColorMatch, match.strength > 0.001,
           let source = colorMatchSourceStats(for: url, edits: edits) {
            let transform = ColorMatchEngine.transform(
                source: source,
                target: match.target,
                strength: match.strength,
                preserveLuminance: match.preserveLuminance
            )
            current = ColorMatchEngine.apply(transform, to: current)
        }

        // 3a. Personalized Vic AI 3D LUT (Core ML ANE/GPU, zero Python)
        if edits.selectedLook == .vicNeuralLUT {
            current = VicLUTEngine.shared.apply(to: current, cacheKey: url.path)
        }

        // 3b. Highlights & Shadows
        // Convention:
        //   Highlights (< 0 = LEFT = brighter highlights, > 0 = RIGHT = darker/recovered highlights)
        //   Shadows    (< 0 = LEFT = brighter/lifted shadows, > 0 = RIGHT = darker/deeper shadows)
        if abs(edits.highlights) > 0.001 || abs(edits.shadows) > 0.001 {
            // Core Image highlightShadowAdjust:
            //   highlightAmount in [0..1] (lower = darker/recovered highlights)
            //   shadowAmount in [0..1]    (positive = lifted/brighter shadows)
            // Note: negative shadowAmount in CIHighlightShadowAdjust lifts midtones/highlights on macOS,
            // so shadow deepening (edits.shadows > 0) is handled purely by the smooth tone curve below.
            let needHSAdjust = edits.highlights > 0.001 || edits.shadows < -0.001
            if needHSAdjust {
                let hs = CIFilter.highlightShadowAdjust()
                hs.inputImage = current
                hs.highlightAmount = edits.highlights > 0.001
                    ? Float(max(0.0, min(1.0, 1.0 - edits.highlights * 0.85)))
                    : 1.0
                hs.shadowAmount = edits.shadows < -0.001
                    ? Float(min(1.0, -edits.shadows))
                    : 0.0
                if let out = hs.outputImage { current = out }
            }

            // Smooth tone-curve shaping for:
            //   1) Negative highlights (brightening upper tones smoothly without harsh clipping)
            //   2) Positive shadows (strictly darkening shadows/lower-mids with zero midtone lift)
            if edits.highlights < -0.001 || edits.shadows > 0.001 {
                let boostH = edits.highlights < -0.001 ? min(1.0, -edits.highlights) : 0.0
                let deepenS = edits.shadows > 0.001 ? min(1.0, edits.shadows) : 0.0
                let curve = CIFilter.toneCurve()
                curve.inputImage = current
                curve.point0 = CGPoint(x: 0.0, y: 0.0)
                curve.point1 = CGPoint(x: 0.25, y: max(0.04, 0.25 - deepenS * 0.16))
                curve.point2 = CGPoint(x: 0.50, y: max(0.36, min(0.62, 0.50 + boostH * 0.06 - deepenS * 0.06)))
                curve.point3 = CGPoint(x: 0.75, y: min(0.96, 0.75 + boostH * 0.16 - deepenS * 0.01))
                curve.point4 = CGPoint(x: 1.0, y: 1.0)
                if let out = curve.outputImage { current = out }
            }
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

        // 6. Master Tone Curve + Per-Channel RGB Curves (single 33³ PCHIP GPU LUT pass)
        let hasMasterCurve = edits.curvePoints.count >= 2 && edits.curvePoints != CurvePoint.defaultPoints
        let hasRGBCurve = (edits.curveRed.count >= 2 && edits.curveRed != CurvePoint.defaultPoints) ||
                          (edits.curveGreen.count >= 2 && edits.curveGreen != CurvePoint.defaultPoints) ||
                          (edits.curveBlue.count >= 2 && edits.curveBlue != CurvePoint.defaultPoints)

        if hasMasterCurve || hasRGBCurve {
            let cubeDimension = 33
            if let cubeData = buildRGBCurveCubeData(
                master: edits.curvePoints,
                red: edits.curveRed,
                green: edits.curveGreen,
                blue: edits.curveBlue,
                dimension: cubeDimension
            ) {
                let cube = CIFilter.colorCube()
                cube.inputImage = current
                cube.cubeDimension = Float(cubeDimension)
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

        // 8b. Hue Rotation
        if abs(edits.hueRotation) > 0.1 {
            let hue = CIFilter.hueAdjust()
            hue.inputImage = current
            hue.angle = Float(edits.hueRotation * .pi / 180.0)
            if let out = hue.outputImage { current = out }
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

        // 9b. Recombine preserved HDR specular headroom (> 1.0) when HDR is enabled.
        // SDR pixels (<= 1.0) have zero hdrExcess and experience zero shift.
        if hdrEnabled, let preTone = linearPreTone {
            current = recombineLinearHDRExcess(preTone: preTone, into: current, edits: edits)
        }

        // 10. Lens Vignette & Automatic Profile Compensation (for non-RAW images when enabled)
        let autoProfile: MatchedLensProfile? = (!Self.isRawURL(url) && edits.lensCorrectionEnabled)
            ? LensProfileEngine.matchProfile(lensModel: lensModel, focalLength: focalLength)
            : nil
        let totalVignette = max(-1.0, min(1.0, edits.lensVignette + (autoProfile?.vignetteCorrection ?? 0.0)))
        if abs(totalVignette) > 0.001 {
            let vig = CIFilter.vignette()
            vig.inputImage = current
            vig.intensity = Float(-totalVignette * 2.0)
            vig.radius = 1.5
            if let out = vig.outputImage { current = out }
        }

        // 11. Geometry: Radial Lens Distortion, Quarter Turns, Free Rotation, Perspective, Crop
        current = applyGeometry(
            to: current,
            edits: edits,
            autoDistortion: autoProfile?.distortionCorrection ?? 0.0
        )

        return current
    }

    private func applyExposureAndWhiteBalance(to image: CIImage, edits: EditParameters) -> CIImage {
        var current = image
        if abs(edits.exposure) > 0.001 {
            let expFilter = CIFilter.exposureAdjust()
            expFilter.inputImage = current
            expFilter.ev = Float(edits.exposure)
            if let out = expFilter.outputImage { current = out }
        }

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
        return current
    }

    private func extractLinearHDRExcess(from linearImage: CIImage) -> CIImage {
        let extent = linearImage.extent
        let sub = CIFilter.colorMatrix()
        sub.inputImage = linearImage
        sub.rVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        sub.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        sub.bVector = CIVector(x: 0, y: 0, z: 1, w: 0)
        sub.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        sub.biasVector = CIVector(x: -1.0, y: -1.0, z: -1.0, w: 1.0)

        let shifted = (sub.outputImage ?? linearImage).cropped(to: extent)
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = shifted
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        clamp.maxComponents = CIVector(x: 100, y: 100, z: 100, w: 1)
        return (clamp.outputImage ?? shifted).cropped(to: extent)
    }

    /// Adds two opaque (`alpha == 1.0`) linear images channel-wise without Core Image premultiplication halving.
    /// `CIAdditionCompositing` outputs `(a.rgb + b.rgb, 2.0)`; scaling RGB by 2.0 in `CIColorMatrix` cancels the
    /// implicit unpremultiply by `alpha == 2.0` and restores exact `(a.rgb + b.rgb, 1.0)`.
    private func addOpaque(_ a: CIImage, _ b: CIImage, extent: CGRect) -> CIImage {
        let sum = a.applyingFilter("CIAdditionCompositing", parameters: [
            kCIInputBackgroundImageKey: b
        ]).cropped(to: extent)
        let fix = CIFilter.colorMatrix()
        fix.inputImage = sum
        fix.rVector = CIVector(x: 2, y: 0, z: 0, w: 0)
        fix.gVector = CIVector(x: 0, y: 2, z: 0, w: 0)
        fix.bVector = CIVector(x: 0, y: 0, z: 2, w: 0)
        fix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        fix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return (fix.outputImage ?? sum).cropped(to: extent)
    }

    private func recombineLinearHDRExcess(
        preTone: CIImage,
        into gradedLinear: CIImage,
        edits: EditParameters
    ) -> CIImage {
        let extent = gradedLinear.extent

        let highlightScale: Double
        if edits.highlights >= 0 {
            highlightScale = max(0.25, 1.0 - edits.highlights * 0.65)
        } else {
            highlightScale = 1.0 + min(0.5, -edits.highlights * 0.35)
        }
        let clampedHeadroom = max(1.0, min(4.0, edits.hdrHeadroom))
        let headroomGain = max(0.35, min(1.6, clampedHeadroom / 2.5))
        let excessScale = CGFloat(highlightScale * headroomGain)
        let maxExcess = CGFloat(max(0.25, pow(2.0, clampedHeadroom) - 1.0))

        // Note: CIColorMatrix unpremultiplies input and re-premultiplies output by out.a,
        // so every intermediate keeps alpha == 1.0 to avoid zeroing or scaling RGB.
        var hdrExcess = extractLinearHDRExcess(from: preTone)

        // When fully desaturated (e.g. Black & White), convert HDR specular excess to luminance
        // grayscale before recombining so HDR highlights (> 1.0) remain pure monochrome (R ≈ G ≈ B).
        if edits.saturation <= -0.99 {
            let grayMatrix = CIFilter.colorMatrix()
            grayMatrix.inputImage = hdrExcess
            let lumaVec = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
            grayMatrix.rVector = lumaVec
            grayMatrix.gVector = lumaVec
            grayMatrix.bVector = lumaVec
            grayMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            grayMatrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            hdrExcess = (grayMatrix.outputImage ?? hdrExcess).cropped(to: extent)
        }

        // Smoothly lift HDR speculars (hdrExcess > 0) back up toward 1.0 before adding scaledExcess,
        // so perceptual highlight recovery pulling clamped 1.0 below 1.0 does not swallow HDR headroom.
        // For SDR pixels (hdrExcess == 0), blend == 0 so baseLift == 0 (exact zero shift).
        let deficitMatrix = CIFilter.colorMatrix()
        deficitMatrix.inputImage = gradedLinear
        deficitMatrix.rVector = CIVector(x: -1, y: 0, z: 0, w: 0)
        deficitMatrix.gVector = CIVector(x: 0, y: -1, z: 0, w: 0)
        deficitMatrix.bVector = CIVector(x: 0, y: 0, z: -1, w: 0)
        deficitMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        deficitMatrix.biasVector = CIVector(x: 1, y: 1, z: 1, w: 1)
        let deficitClamp = CIFilter.colorClamp()
        deficitClamp.inputImage = (deficitMatrix.outputImage ?? gradedLinear).cropped(to: extent)
        deficitClamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        deficitClamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let deficit = (deficitClamp.outputImage ?? gradedLinear).cropped(to: extent)

        let blendMatrix = CIFilter.colorMatrix()
        blendMatrix.inputImage = hdrExcess
        blendMatrix.rVector = CIVector(x: 8, y: 0, z: 0, w: 0)
        blendMatrix.gVector = CIVector(x: 0, y: 8, z: 0, w: 0)
        blendMatrix.bVector = CIVector(x: 0, y: 0, z: 8, w: 0)
        blendMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        blendMatrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let blendClamp = CIFilter.colorClamp()
        blendClamp.inputImage = (blendMatrix.outputImage ?? hdrExcess).cropped(to: extent)
        blendClamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        blendClamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let blend = (blendClamp.outputImage ?? hdrExcess).cropped(to: extent)

        // Both deficit and blend have alpha = 1, so CIMultiplyCompositing computes exact rgb = deficit * blend.
        let baseLift = deficit.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: blend
        ]).cropped(to: extent)

        let liftedLinear = addOpaque(baseLift, gradedLinear, extent: extent)

        let scaleFilter = CIFilter.colorMatrix()
        scaleFilter.inputImage = hdrExcess
        scaleFilter.rVector = CIVector(x: excessScale, y: 0, z: 0, w: 0)
        scaleFilter.gVector = CIVector(x: 0, y: excessScale, z: 0, w: 0)
        scaleFilter.bVector = CIVector(x: 0, y: 0, z: excessScale, w: 0)
        scaleFilter.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        scaleFilter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let scaledExcess = (scaleFilter.outputImage ?? hdrExcess).cropped(to: extent)

        // Subtract any HDR headroom that already survived the perceptual pass to avoid double-counting.
        let existingExcess = extractLinearHDRExcess(from: liftedLinear)
        let negFilter = CIFilter.colorMatrix()
        negFilter.inputImage = existingExcess
        negFilter.rVector = CIVector(x: -1, y: 0, z: 0, w: 0)
        negFilter.gVector = CIVector(x: 0, y: -1, z: 0, w: 0)
        negFilter.bVector = CIVector(x: 0, y: 0, z: -1, w: 0)
        negFilter.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        negFilter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let negExisting = (negFilter.outputImage ?? existingExcess).cropped(to: extent)

        let diff = addOpaque(negExisting, scaledExcess, extent: extent)

        let clampMissing = CIFilter.colorClamp()
        clampMissing.inputImage = diff
        clampMissing.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        clampMissing.maxComponents = CIVector(x: maxExcess, y: maxExcess, z: maxExcess, w: 1)
        let missingExcess = (clampMissing.outputImage ?? diff).cropped(to: extent)

        return addOpaque(missingExcess, liftedLinear, extent: extent)
    }

    // MARK: - Reference Color Match

    /// Statistics of the photo at the color-match insertion point (after exposure / WB,
    /// perceptual encoding), measured once from a 512px SDR proxy so preview, zoom and
    /// full-resolution export all derive the exact same transform.
    private func colorMatchSourceStats(for url: URL, edits: EditParameters) -> ColorMatchStats? {
        let key = "\(url.path)|\(edits.exposure)|\(edits.temperatureShift)|\(edits.tintShift)|\(edits.lensCorrectionEnabled)"
        colorMatchStatsLock.lock()
        if let cached = colorMatchSourceStatsCache[key] {
            colorMatchStatsLock.unlock()
            return cached
        }
        colorMatchStatsLock.unlock()

        guard let base = loadBaseCIImage(
            from: url,
            maxLongEdge: 512,
            hdrEnabled: false,
            lensCorrectionEnabled: edits.lensCorrectionEnabled
        ) else { return nil }

        let perceptual = applyExposureAndWhiteBalance(to: base, edits: edits)
            .applyingFilter("CILinearToSRGBToneCurve")
        guard let stats = ColorMatchEngine.measure(perceptual, context: context) else { return nil }

        colorMatchStatsLock.lock()
        if colorMatchSourceStatsCache.count > 256 { colorMatchSourceStatsCache.removeAll() }
        colorMatchSourceStatsCache[key] = stats
        colorMatchStatsLock.unlock()
        return stats
    }

    /// Measures the fully-graded look of a reference photo (perceptual RGB statistics).
    /// Python AI sidecar edits are stripped so measuring never launches `r5_ai_runner.py`.
    public func measureColorMatchTarget(from url: URL, edits: EditParameters) -> ColorMatchStats? {
        var measureEdits = edits
        measureEdits.aiDenoiseStrength = 0
        measureEdits.aiInpaintRegions = []
        measureEdits.aiInpaintStrokes = []
        measureEdits.aiOutpaintPadding = 0
        guard let rendered = renderCIImage(from: url, edits: measureEdits, maxLongEdge: 512, hdrEnabled: false) else {
            return nil
        }
        return ColorMatchEngine.measure(rendered.applyingFilter("CILinearToSRGBToneCurve"), context: context)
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
        ToneCurveSpline.evaluate(pts, at: x)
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
            case .vicStyle, .vicNeuralLUT, .natural, .blackAndWhite:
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

    private func applyGeometry(
        to image: CIImage,
        edits: EditParameters,
        autoDistortion: Double = 0.0
    ) -> CIImage {
        var current = image

        let totalDistortion = max(-0.5, min(0.5, edits.lensDistortion + autoDistortion))
        if abs(totalDistortion) > 0.002 {
            current = LensProfileEngine.applyRadialDistortion(to: current, amount: totalDistortion)
        }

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
                // Zoom inward to the largest centered original-aspect-ratio rectangle inscribed inside
                // the transformed quadrilateral so perspective correction leaves zero black borders.
                let safeW = max(1, ext.width - 2 * abs(v))
                let safeH = max(1, ext.height - 2 * abs(h))
                let frac = min(safeW / ext.width, safeH / ext.height) * 0.996
                if frac > 0.1, frac < 1.0 {
                    let scale = 1.0 / frac
                    let center = CGPoint(x: ext.midX, y: ext.midY)
                    let zoom = CGAffineTransform(translationX: center.x, y: center.y)
                        .scaledBy(x: scale, y: scale)
                        .translatedBy(x: -center.x, y: -center.y)
                    current = out.transformed(by: zoom).cropped(to: ext)
                } else {
                    current = out.cropped(to: ext)
                }
            }
        }

        if abs(edits.rotationDegrees) > 0.01 {
            let ext = current.extent
            let w = max(1, ext.width)
            let h = max(1, ext.height)
            let center = CGPoint(x: ext.midX, y: ext.midY)
            let radians = CGFloat(-edits.rotationDegrees) * .pi / 180.0
            let a = abs(radians)
            // Exact minimum uniform scale so original `ext` lies 100% inside the rotated frame
            // with original aspect ratio preserved and zero black triangular corners (+0.2% margin).
            let s = (cos(a) + sin(a) * max(w / h, h / w)) * 1.002
            let t = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: radians)
                .scaledBy(x: s, y: s)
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
        hdrPreview: Bool = true,
        lensModel: String? = nil,
        focalLength: Double? = nil
    ) -> NSImage? {
        guard let ciImage = renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrPreview,
            lensModel: lensModel,
            focalLength: focalLength
        ) else {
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
        guard let linearCI = renderCIImage(from: url, edits: edits, maxLongEdge: 256, hdrEnabled: true) else {
            return .empty
        }
        let extent = linearCI.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        guard w > 0, h > 0 else { return .empty }

        let totalBins = 64
        let sdrCutoffBin = 48           // Bins 0..<48 map SDR perceptual [0.0 ... 1.0] (75% of width)
        let hdrBins = totalBins - sdrCutoffBin // Bins 48..<64 map HDR +0 ... +2.0 EV (25% of width)
        let hdrRangeStops: Float = 2.0

        let pixelCount = w * h
        var buffer = [Float](repeating: 0, count: pixelCount * 4)
        // Render extended linear RGBA float without clamping so HDR headroom (> 1.0) is preserved
        context.render(
            linearCI,
            toBitmap: &buffer,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil
        )

        var rBins = [Float](repeating: 0, count: totalBins)
        var gBins = [Float](repeating: 0, count: totalBins)
        var bBins = [Float](repeating: 0, count: totalBins)
        var hdrPixelCount = 0
        var peakLinear: Float = 1.0

        @inline(__always)
        func binIndex(forLinear value: Float) -> Int {
            if value <= 0.0 { return 0 }
            if value <= 1.0 {
                let srgb: Float = value <= 0.0031308
                    ? value * 12.92
                    : 1.055 * powf(value, 1.0 / 2.4) - 0.055
                return min(sdrCutoffBin - 1, max(0, Int(srgb * Float(sdrCutoffBin - 1) + 0.5)))
            } else {
                let stops = log2f(value)
                let norm = min(1.0, max(0.0, stops / hdrRangeStops))
                return min(totalBins - 1, sdrCutoffBin + Int(norm * Float(hdrBins - 1) + 0.5))
            }
        }

        for i in 0..<pixelCount {
            let base = i * 4
            let r = max(0.0, buffer[base])
            let g = max(0.0, buffer[base + 1])
            let b = max(0.0, buffer[base + 2])

            let maxC = max(r, max(g, b))
            if maxC > peakLinear { peakLinear = maxC }
            if maxC > 1.02 { hdrPixelCount += 1 }

            rBins[binIndex(forLinear: r)] += 1
            gBins[binIndex(forLinear: g)] += 1
            bBins[binIndex(forLinear: b)] += 1
        }

        var maxVal: Float = 0.00001
        for i in 0..<totalBins {
            maxVal = max(maxVal, max(rBins[i], max(gBins[i], bBins[i])))
        }

        let hdrFraction = Float(hdrPixelCount) / Float(max(1, pixelCount))
        let peakStops = peakLinear > 1.0 ? log2f(peakLinear) : 0.0
        let hasHDR = peakStops > 0.06 && hdrFraction > 0.0005

        return HistogramData(
            red: rBins.map { $0 / maxVal },
            green: gBins.map { $0 / maxVal },
            blue: bBins.map { $0 / maxVal },
            sdrCutoffBin: sdrCutoffBin,
            sdrFraction: Float(sdrCutoffBin) / Float(totalBins),
            hdrRangeStops: hdrRangeStops,
            hasHDRContent: hasHDR,
            peakHeadroomStops: peakStops,
            hdrPixelFraction: hdrFraction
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
        e.hueRotation = 0.0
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

        // Note: New Highlights/Shadows convention:
        //   highlights > 0 = darker/recovered, highlights < 0 = brighter
        //   shadows < 0    = brighter/lifted,  shadows > 0    = darker/deeper
        switch look {
        case .vicStyle:
            // Vic Signature (fallback preset when URL isn't supplied; prefer applyAdaptiveMasterLook)
            e.exposure = 0.35
            e.contrast = 0.06
            e.highlights = 0.32
            e.shadows = -0.32
            e.whites = 0.12
            e.blacks = -0.12
            e.temperatureShift = -160
            e.tintShift = 10
            e.vibrance = 0.14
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
            e.highlights = 0.24
            e.shadows = -0.24
            e.whites = -0.04
            e.blacks = 0.04
            e.vibrance = 0.10
            e.saturation = -0.02
            e.clarity = 0.08

        case .leicaClassic:
            e.exposure = 0.10
            e.contrast = 0.12
            e.highlights = 0.22
            e.shadows = -0.16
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
            e.exposure = 0.14
            e.contrast = 0.08
            e.highlights = 0.22
            e.shadows = -0.24
            e.temperatureShift = -100
            e.vibrance = 0.16
            e.saturation = 0.02
            e.clarity = 0.10

        case .fujiChrome:
            e.exposure = 0.10
            e.contrast = 0.10
            e.highlights = 0.24
            e.shadows = -0.18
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
            e.exposure = 0.10
            e.contrast = 0.06
            e.highlights = 0.42
            e.shadows = -0.38
            e.whites = 0.06
            e.blacks = 0.0
            e.vibrance = 0.14
            e.clarity = 0.18
            e.hdrHeadroom = 3.5

        case .blackAndWhite:
            // Classic high-micro-contrast monochrome with subtle S-curve
            e.exposure = 0.06
            e.contrast = 0.16
            e.highlights = 0.20
            e.shadows = -0.14
            e.whites = 0.08
            e.blacks = -0.08
            e.vibrance = 0.0
            e.saturation = -1.0
            e.clarity = 0.22
            e.sharpness = 0.45
            e.curvePoints = [
                CurvePoint(x: 0.0, y: 0.0),
                CurvePoint(x: 0.25, y: 0.215),
                CurvePoint(x: 0.50, y: 0.51),
                CurvePoint(x: 0.75, y: 0.785),
                CurvePoint(x: 1.0, y: 1.0)
            ]
        }

        return e
    }

    /// Computes MLXStudio-style image-adaptive AI recommended parameters ("AI 建議") driven by
    /// this photo's actual RGB/luma histogram & levels (p02/p10/p50/p90/p98), color cast,
    /// contrast spread, saturation, HDR headroom, and Vision NPU scene/face cues.
    /// Preserves geometry, lens correction, HDR headroom, and AI tools from `currentEdits`,
    /// and leaves `selectedLook = nil`.
    public func computeAIRecommendedEdits(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        currentEdits: EditParameters
    ) -> (edits: EditParameters, summary: String) {
        let recommendation = recommendAIStyleBaseline(
            from: url,
            metadata: metadata,
            lensCorrectionEnabled: currentEdits.lensCorrectionEnabled
        )
        return AdaptiveStyleEngine.buildRecommendedEdits(
            recommendation: recommendation,
            currentEdits: currentEdits
        )
    }

    /// Computes an MLXStudio-style AI baseline from the photo's actual pixel statistics, file type (RAW vs JPG/SDR),
    /// EXIF metadata, and Vision NPU scene/face cues, then refines the requested MasterLook dynamically on top.
    public func applyAdaptiveMasterLook(
        _ look: MasterLook,
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        currentEdits: EditParameters
    ) -> (edits: EditParameters, summary: String) {
        let recommendation = recommendAIStyleBaseline(
            from: url,
            metadata: metadata,
            lensCorrectionEnabled: currentEdits.lensCorrectionEnabled
        )
        return AdaptiveStyleEngine.applyLook(
            look,
            recommendation: recommendation,
            currentEdits: currentEdits
        )
    }

    /// Runs the native Apple Silicon AI analysis (256px Core Image stats + Vision NPU scene/face cues)
    /// to produce an MLXStudio-style parameter recommendation baseline for a photo.
    public func recommendAIStyleBaseline(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        lensCorrectionEnabled: Bool = true
    ) -> AIStyleRecommendation {
        let meta = metadata ?? PhotoImporter.extractMetadata(from: url)
        let sourceKind = ImageSourceKind.detect(from: url)
        guard let base = loadBaseCIImage(
            from: url,
            maxLongEdge: 256,
            hdrEnabled: true,
            lensCorrectionEnabled: lensCorrectionEnabled
        ) else {
            return AdaptiveStyleEngine.recommendBaseline(
                stats: .fallback(sourceKind: sourceKind),
                metadata: meta
            )
        }
        let stats = AdaptiveStyleEngine.analyze(
            linearImage: base,
            url: url,
            metadata: meta,
            context: context
        )
        return AdaptiveStyleEngine.recommendBaseline(stats: stats, metadata: meta)
    }

    private static let vicCurvePoints: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.22, y: 0.18),
        CurvePoint(x: 0.50, y: 0.47),
        CurvePoint(x: 0.77, y: 0.74),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    public func computeVicAutoStyle(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        baseEdits: EditParameters
    ) -> EditParameters {
        applyAdaptiveMasterLook(.vicStyle, from: url, metadata: metadata, currentEdits: baseEdits).edits
    }

    public func computeAutoTone(from url: URL, baseEdits: EditParameters) -> EditParameters {
        computeVicAutoStyle(from: url, metadata: nil, baseEdits: baseEdits)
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

        let sdrDenom = Double(max(1, hist.sdrCutoffBin - 1))
        func percentileBin(_ p: Float) -> Double {
            let target = total * p
            var acc: Float = 0
            for i in 0..<64 {
                acc += luma[i]
                if acc >= target { return min(1.0, Double(i) / sdrDenom) }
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

    public func computeAutoGeometry(
        from url: URL,
        lensCorrectionEnabled: Bool = true
    ) -> AutoGeometryResult {
        guard let base = loadBaseCIImage(
            from: url,
            maxLongEdge: 512,
            hdrEnabled: false,
            lensCorrectionEnabled: lensCorrectionEnabled
        ) else {
            return AutoGeometryResult()
        }
        return AutoGeometryEngine.analyze(image: base, context: context)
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

        guard var hdrCI = renderCIImage(
            from: sourceURL,
            edits: asset.edits,
            maxLongEdge: maxEdge,
            hdrEnabled: useHDR,
            lensModel: asset.lensModel,
            focalLength: asset.focalLength
        ) else {
            throw NSError(domain: "R5Studio.Export", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render \(asset.fileName)"])
        }

        let trimmedCaption = asset.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaption.isEmpty {
            hdrCI = attachingCaptionMetadata(trimmedCaption, to: hdrCI)
        }

        switch options.format {
        case .hdrJPEG:
            var sdrBase = toneMapToSDR(hdrCI)
            if !trimmedCaption.isEmpty {
                sdrBase = attachingCaptionMetadata(trimmedCaption, to: sdrBase)
            }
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
            var sdrBase = toneMapToSDR(hdrCI)
            if !trimmedCaption.isEmpty {
                sdrBase = attachingCaptionMetadata(trimmedCaption, to: sdrBase)
            }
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

        if !trimmedCaption.isEmpty {
            ensureCaptionMetadataWritten(trimmedCaption, to: destURL, format: options.format)
        }

        return destURL
    }

    private func captionMetadataProperties(_ caption: String) -> [CFString: Any] {
        [
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCCaptionAbstract: caption
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFImageDescription: caption
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: caption
            ]
        ]
    }

    private func attachingCaptionMetadata(_ caption: String, to image: CIImage) -> CIImage {
        var props = image.properties
        var iptc = (props[kCGImagePropertyIPTCDictionary as String] as? [AnyHashable: Any]) ?? [:]
        iptc[kCGImagePropertyIPTCCaptionAbstract as String] = caption
        props[kCGImagePropertyIPTCDictionary as String] = iptc

        var tiff = (props[kCGImagePropertyTIFFDictionary as String] as? [AnyHashable: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = caption
        props[kCGImagePropertyTIFFDictionary as String] = tiff

        var exif = (props[kCGImagePropertyExifDictionary as String] as? [AnyHashable: Any]) ?? [:]
        exif[kCGImagePropertyExifUserComment as String] = caption
        props[kCGImagePropertyExifDictionary as String] = exif

        return image.settingProperties(props)
    }

    /// Ensures IPTC CaptionAbstract, TIFF ImageDescription, and EXIF UserComment are persisted
    /// into the exported file across all formats (including HDR Gain Map JPEG, SDR JPEG, PNG, TIFF).
    private func ensureCaptionMetadataWritten(_ caption: String, to fileURL: URL, format: ExportFormat) {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let uti = CGImageSourceGetType(source) else { return }

        if let existing = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let hasIPTC = (existing[kCGImagePropertyIPTCDictionary] as? [CFString: Any])?[kCGImagePropertyIPTCCaptionAbstract] as? String == caption
            let hasTIFF = (existing[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFImageDescription] as? String == caption
            let hasEXIF = (existing[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] as? String == caption
            if hasIPTC && hasTIFF && hasEXIF {
                return
            }
        }

        let tempURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, uti, 1, nil) else { return }

        var options = captionMetadataProperties(caption)
        options[kCGImageDestinationMergeMetadata] = true

        // Fast lossless path for JPEG (preserves HDR Gain Map auxiliary data intact)
        if (format == .hdrJPEG || format == .sdrJPEG) {
            var err: Unmanaged<CFError>?
            if CGImageDestinationCopyImageSource(dest, source, options as CFDictionary, &err) {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.moveItem(at: tempURL, to: fileURL)
                return
            }
        }

        // Re-encode container with explicit metadata properties for PNG / TIFF (or JPEG fallback)
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        var mergedProps = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        var iptc = (mergedProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any]) ?? [:]
        iptc[kCGImagePropertyIPTCCaptionAbstract] = caption
        mergedProps[kCGImagePropertyIPTCDictionary] = iptc

        var tiff = (mergedProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription] = caption
        mergedProps[kCGImagePropertyTIFFDictionary] = tiff

        var exif = (mergedProps[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        exif[kCGImagePropertyExifUserComment] = caption
        mergedProps[kCGImagePropertyExifDictionary] = exif

        CGImageDestinationAddImage(dest, cgImage, mergedProps as CFDictionary)
        if CGImageDestinationFinalize(dest) {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.moveItem(at: tempURL, to: fileURL)
        }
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
