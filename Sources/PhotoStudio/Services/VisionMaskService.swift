import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

public enum VisionMaskError: Error, LocalizedError, Sendable {
    case noMaskGenerated(MaskKind)
    case pixelBufferConversionFailed
    case writeFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .noMaskGenerated(let kind):
            return "無法為「\(kind.rawValue)」產生遮罩"
        case .pixelBufferConversionFailed:
            return "無法轉換 Vision 遮罩緩衝區"
        case .writeFailed(let url):
            return "無法儲存遮罩檔案：\(url.lastPathComponent)"
        }
    }
}

private final class MaskImageCacheBox: @unchecked Sendable {
    let cache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 128
        return c
    }()
}

public enum VisionMaskService {
    private static let maskCacheBox = MaskImageCacheBox()

    private static let maskCIContext: CIContext = {
        let srgbCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: srgbCS,
            .useSoftwareRenderer: false
        ])
    }()

    public static func masksDirectory(for libraryRoot: URL) -> URL {
        libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("masks", isDirectory: true)
    }

    // MARK: - ANE Mask Generation

    public static func generateMask(kind: MaskKind, from cgImage: CGImage) async throws -> CIImage? {
        switch kind {
        case .subject:
            return try await generateSubjectMask(from: cgImage)
        case .person:
            return try await generatePersonMask(from: cgImage)
        case .sky:
            return try await generateSkyMask(from: cgImage)
        case .brush, .samObject:
            return nil
        }
    }

    /// One-click Subject Mask using `VNGenerateForegroundInstanceMaskRequest` (Apple Neural Engine).
    public static func generateSubjectMask(from cgImage: CGImage) async throws -> CIImage? {
        try await Task.detached(priority: .userInitiated) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else {
                return nil
            }

            let pixelBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )
            let maskCI = CIImage(cvPixelBuffer: pixelBuffer)
            return normalizeGrayscaleMask(maskCI, maxLongEdge: 1024)
        }.value
    }

    /// One-click Person Mask using `VNGeneratePersonInstanceMaskRequest` (Apple Neural Engine).
    public static func generatePersonMask(from cgImage: CGImage) async throws -> CIImage? {
        try await Task.detached(priority: .userInitiated) {
            let request = VNGeneratePersonInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else {
                return nil
            }

            let pixelBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )
            let maskCI = CIImage(cvPixelBuffer: pixelBuffer)
            return normalizeGrayscaleMask(maskCI, maxLongEdge: 1024)
        }.value
    }

    /// One-click Sky Mask combining ANE saliency/foreground exclusion with upper-frame
    /// luminance & texture smoothness cues.
    public static func generateSkyMask(from cgImage: CGImage) async throws -> CIImage? {
        await Task.detached(priority: .userInitiated) {
            let workingBase = downsampleToMaxLongEdge(CIImage(cgImage: cgImage), maxLongEdge: 1024)
            let extent = workingBase.extent
            guard extent.width > 1, extent.height > 1 else { return nil }

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
            let foregroundRequest = VNGenerateForegroundInstanceMaskRequest()
            try? handler.perform([saliencyRequest, foregroundRequest])

            // 1. Inverted foreground / saliency prior (suppresses foreground subjects)
            var backgroundPrior = CIImage(color: .white).cropped(to: extent)

            if let fgObs = foregroundRequest.results?.first,
               !fgObs.allInstances.isEmpty,
               let fgBuffer = try? fgObs.generateScaledMaskForImage(forInstances: fgObs.allInstances, from: handler) {
                let fgScaled = scaleMask(CIImage(cvPixelBuffer: fgBuffer), to: extent)
                let invertedFG = fgScaled.applyingFilter("CIColorInvert").cropped(to: extent)
                backgroundPrior = multiplyMasks(backgroundPrior, invertedFG, extent: extent)
            }

            if let salObs = saliencyRequest.results?.first {
                let salScaled = scaleMask(CIImage(cvPixelBuffer: salObs.pixelBuffer), to: extent)
                // Soften saliency exclusion so distant clouds aren't overly suppressed
                let soften = CIFilter.colorMatrix()
                soften.inputImage = salScaled
                soften.rVector = CIVector(x: -0.75, y: 0, z: 0, w: 0)
                soften.gVector = CIVector(x: 0, y: -0.75, z: 0, w: 0)
                soften.bVector = CIVector(x: 0, y: 0, z: -0.75, w: 0)
                soften.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                soften.biasVector = CIVector(x: 1, y: 1, z: 1, w: 1)
                let softInvSal = clampMask((soften.outputImage ?? salScaled).cropped(to: extent), extent: extent)
                backgroundPrior = multiplyMasks(backgroundPrior, softInvSal, extent: extent)
            }

            // 2. Upper-frame vertical prior (CIImage origin is bottom-left: maxY is top of photo)
            let grad = CIFilter.linearGradient()
            grad.point0 = CGPoint(x: extent.midX, y: extent.minY + extent.height * 0.72)
            grad.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            grad.point1 = CGPoint(x: extent.midX, y: extent.minY + extent.height * 0.25)
            grad.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            let upperPrior = (grad.outputImage ?? CIImage(color: .white)).cropped(to: extent)

            // 3. Texture smoothness mask: |image - blur(image)| -> low detail = smooth sky
            let blurred = workingBase
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 4.5)
                .cropped(to: extent)
            let diff = workingBase.applyingFilter("CIDifferenceBlendMode", parameters: [
                kCIInputBackgroundImageKey: blurred
            ]).cropped(to: extent)
            let smoothMatrix = CIFilter.colorMatrix()
            smoothMatrix.inputImage = diff
            smoothMatrix.rVector = CIVector(x: -4.5, y: -4.5, z: -4.5, w: 0)
            smoothMatrix.gVector = CIVector(x: -4.5, y: -4.5, z: -4.5, w: 0)
            smoothMatrix.bVector = CIVector(x: -4.5, y: -4.5, z: -4.5, w: 0)
            smoothMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            smoothMatrix.biasVector = CIVector(x: 1, y: 1, z: 1, w: 1)
            let smoothnessMask = clampMask(
                (smoothMatrix.outputImage ?? diff)
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: 3.0)
                    .cropped(to: extent),
                extent: extent
            )

            // 4. Luminance gate: sky is rarely deep shadow (< 0.14 luma)
            let lumaMatrix = CIFilter.colorMatrix()
            lumaMatrix.inputImage = workingBase
            let lumaScale: CGFloat = 3.2
            lumaMatrix.rVector = CIVector(x: 0.2126 * lumaScale, y: 0.7152 * lumaScale, z: 0.0722 * lumaScale, w: 0)
            lumaMatrix.gVector = CIVector(x: 0.2126 * lumaScale, y: 0.7152 * lumaScale, z: 0.0722 * lumaScale, w: 0)
            lumaMatrix.bVector = CIVector(x: 0.2126 * lumaScale, y: 0.7152 * lumaScale, z: 0.0722 * lumaScale, w: 0)
            lumaMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            lumaMatrix.biasVector = CIVector(x: -0.35, y: -0.35, z: -0.35, w: 1)
            let lumaGate = clampMask((lumaMatrix.outputImage ?? workingBase).cropped(to: extent), extent: extent)

            var combined = multiplyMasks(backgroundPrior, upperPrior, extent: extent)
            combined = multiplyMasks(combined, smoothnessMask, extent: extent)
            combined = multiplyMasks(combined, lumaGate, extent: extent)

            // Smooth final transitions
            let refined = combined
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 2.0)
                .cropped(to: extent)
            return normalizeGrayscaleMask(refined, maxLongEdge: 1024)
        }.value
    }

    // MARK: - Burst Face Focus Quality

    /// Evaluates primary/highest face capture quality (`0.0...1.0`) for burst culling using Vision ANE.
    public static func detectFaceFocusQuality(in cgImage: CGImage) -> Double? {
        let request = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let faces = request.results, !faces.isEmpty else {
            return nil
        }

        let primary = faces
            .filter { $0.faceCaptureQuality != nil }
            .max { lhs, rhs in
                let areaL = lhs.boundingBox.width * lhs.boundingBox.height
                let areaR = rhs.boundingBox.width * rhs.boundingBox.height
                if abs(areaL - areaR) > 0.01 {
                    return areaL < areaR
                }
                return (lhs.faceCaptureQuality ?? 0) < (rhs.faceCaptureQuality ?? 0)
            }

        guard let quality = primary?.faceCaptureQuality else {
            return nil
        }
        return min(1.0, max(0.0, Double(quality)))
    }

    // MARK: - Mask File Storage & In-Memory Cache

    public static func saveMaskCIImage(_ mask: CIImage, fileName: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent(fileName)
        let srgbCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let normalized = normalizeGrayscaleMask(mask, maxLongEdge: nil)
        let extent = normalized.extent

        guard extent.width > 0, extent.height > 0 else {
            throw VisionMaskError.writeFailed(fileURL)
        }

        do {
            try maskCIContext.writePNGRepresentation(
                of: normalized,
                to: fileURL,
                format: .RGBA8,
                colorSpace: srgbCS,
                options: [:]
            )
        } catch {
            throw VisionMaskError.writeFailed(fileURL)
        }

        let key = cacheKey(fileName: fileName, directory: directory)
        maskCacheBox.cache.setObject(normalized, forKey: key)
    }

    public static func loadMaskCIImage(fileName: String, in directory: URL) -> CIImage? {
        let key = cacheKey(fileName: fileName, directory: directory)
        if let cached = maskCacheBox.cache.object(forKey: key) {
            return cached
        }

        let fileURL = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let loaded = CIImage(contentsOf: fileURL) else {
            return nil
        }

        let cachedGPU = loaded.insertingIntermediate(cache: true)
        maskCacheBox.cache.setObject(cachedGPU, forKey: key)
        return cachedGPU
    }

    public static func invalidateCachedMask(fileName: String, in directory: URL) {
        maskCacheBox.cache.removeObject(forKey: cacheKey(fileName: fileName, directory: directory))
    }

    public static func clearCache() {
        maskCacheBox.cache.removeAllObjects()
    }

    // MARK: - Helpers

    private static func cacheKey(fileName: String, directory: URL) -> NSString {
        "\(directory.path)/\(fileName)" as NSString
    }

    private static func downsampleToMaxLongEdge(_ image: CIImage, maxLongEdge: Int) -> CIImage {
        let extent = image.extent
        let longEdge = max(extent.width, extent.height)
        guard longEdge > CGFloat(maxLongEdge), longEdge > 0 else { return image }
        let scale = CGFloat(maxLongEdge) / longEdge
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(x: 0, y: 0, width: round(extent.width * scale), height: round(extent.height * scale)))
    }

    private static func scaleMask(_ mask: CIImage, to targetExtent: CGRect) -> CIImage {
        let src = mask.extent
        guard src.width > 0, src.height > 0 else { return mask }
        let sx = targetExtent.width / src.width
        let sy = targetExtent.height / src.height
        return mask
            .transformed(by: CGAffineTransform(translationX: -src.minX, y: -src.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: targetExtent.minX, y: targetExtent.minY))
            .cropped(to: targetExtent)
    }

    private static func clampMask(_ mask: CIImage, extent: CGRect) -> CIImage {
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = mask
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        return (clamp.outputImage ?? mask).cropped(to: extent)
    }

    private static func multiplyMasks(_ a: CIImage, _ b: CIImage, extent: CGRect) -> CIImage {
        a.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: b
        ]).cropped(to: extent)
    }

    private static func normalizeGrayscaleMask(_ image: CIImage, maxLongEdge: Int?) -> CIImage {
        var working = image
        if let maxEdge = maxLongEdge {
            working = downsampleToMaxLongEdge(working, maxLongEdge: maxEdge)
        }
        let extent = working.extent
        let luma = CIFilter.colorMatrix()
        luma.inputImage = working
        let vec = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.rVector = vec
        luma.gVector = vec
        luma.bVector = vec
        luma.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        luma.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return clampMask((luma.outputImage ?? working).cropped(to: extent), extent: extent)
    }
}
