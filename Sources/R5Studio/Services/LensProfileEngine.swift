import CoreImage
import Foundation
import Metal

public struct MatchedLensProfile: Equatable, Sendable {
    public let lensName: String
    public let distortionCorrection: Double
    public let vignetteCorrection: Double
    public let summary: String

    public init(
        lensName: String,
        distortionCorrection: Double,
        vignetteCorrection: Double,
        summary: String
    ) {
        self.lensName = lensName
        self.distortionCorrection = distortionCorrection
        self.vignetteCorrection = vignetteCorrection
        self.summary = summary
    }
}

public enum LensProfileEngine {
    private struct CalibrationPoint: Sendable {
        let focalLength: Double
        let distortion: Double
        let vignette: Double
    }

    private struct LensProfile: Sendable {
        let displayName: String
        let requiredTokens: [String]
        let points: [CalibrationPoint]

        func evaluate(at focalLength: Double?) -> (distortion: Double, vignette: Double) {
            guard !points.isEmpty else { return (0, 0) }
            guard points.count > 1, let fl = focalLength, fl.isFinite, fl > 0 else {
                return (points[0].distortion, points[0].vignette)
            }
            if fl <= points[0].focalLength {
                return (points[0].distortion, points[0].vignette)
            }
            if fl >= points[points.count - 1].focalLength {
                return (points[points.count - 1].distortion, points[points.count - 1].vignette)
            }
            for i in 0..<(points.count - 1) {
                let a = points[i]
                let b = points[i + 1]
                if fl >= a.focalLength && fl <= b.focalLength {
                    let span = max(0.0001, b.focalLength - a.focalLength)
                    let t = (fl - a.focalLength) / span
                    let dist = a.distortion + (b.distortion - a.distortion) * t
                    let vig = a.vignette + (b.vignette - a.vignette) * t
                    return (dist, vig)
                }
            }
            return (points[0].distortion, points[0].vignette)
        }
    }

    /// Built-in Canon RF & EF optical distortion & vignetting correction database.
    /// Positive `distortion` corrects barrel distortion; negative corrects pincushion distortion.
    /// Positive `vignette` compensates corner darkening.
    private static let builtInProfiles: [LensProfile] = [
        LensProfile(
            displayName: "Canon RF 14-35mm F4L IS USM",
            requiredTokens: ["RF", "1435"],
            points: [
                CalibrationPoint(focalLength: 14, distortion: 0.19, vignette: 0.36),
                CalibrationPoint(focalLength: 18, distortion: 0.12, vignette: 0.28),
                CalibrationPoint(focalLength: 24, distortion: 0.05, vignette: 0.20),
                CalibrationPoint(focalLength: 35, distortion: -0.02, vignette: 0.14)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 15-35mm F2.8L IS USM",
            requiredTokens: ["RF", "1535"],
            points: [
                CalibrationPoint(focalLength: 15, distortion: 0.15, vignette: 0.32),
                CalibrationPoint(focalLength: 20, distortion: 0.08, vignette: 0.24),
                CalibrationPoint(focalLength: 28, distortion: 0.02, vignette: 0.16),
                CalibrationPoint(focalLength: 35, distortion: -0.02, vignette: 0.12)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 16mm F2.8 STM",
            requiredTokens: ["RF", "16MM"],
            points: [
                CalibrationPoint(focalLength: 16, distortion: 0.24, vignette: 0.38)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 24-70mm F2.8L IS USM",
            requiredTokens: ["RF", "2470"],
            points: [
                CalibrationPoint(focalLength: 24, distortion: 0.09, vignette: 0.24),
                CalibrationPoint(focalLength: 35, distortion: 0.02, vignette: 0.16),
                CalibrationPoint(focalLength: 50, distortion: -0.02, vignette: 0.14),
                CalibrationPoint(focalLength: 70, distortion: -0.04, vignette: 0.12)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 24-105mm F4L IS USM",
            requiredTokens: ["RF", "24105"],
            points: [
                CalibrationPoint(focalLength: 24, distortion: 0.12, vignette: 0.28),
                CalibrationPoint(focalLength: 35, distortion: 0.03, vignette: 0.20),
                CalibrationPoint(focalLength: 50, distortion: -0.02, vignette: 0.16),
                CalibrationPoint(focalLength: 70, distortion: -0.04, vignette: 0.15),
                CalibrationPoint(focalLength: 105, distortion: -0.05, vignette: 0.14)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 24-240mm F4-6.3 IS USM",
            requiredTokens: ["RF", "24240"],
            points: [
                CalibrationPoint(focalLength: 24, distortion: 0.21, vignette: 0.36),
                CalibrationPoint(focalLength: 35, distortion: 0.06, vignette: 0.24),
                CalibrationPoint(focalLength: 50, distortion: -0.02, vignette: 0.18),
                CalibrationPoint(focalLength: 105, distortion: -0.06, vignette: 0.16),
                CalibrationPoint(focalLength: 240, distortion: -0.05, vignette: 0.18)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 28-70mm F2L USM",
            requiredTokens: ["RF", "2870"],
            points: [
                CalibrationPoint(focalLength: 28, distortion: 0.07, vignette: 0.24),
                CalibrationPoint(focalLength: 40, distortion: 0.01, vignette: 0.16),
                CalibrationPoint(focalLength: 50, distortion: -0.01, vignette: 0.14),
                CalibrationPoint(focalLength: 70, distortion: -0.03, vignette: 0.12)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 35mm F1.8 Macro IS STM",
            requiredTokens: ["RF", "35MM"],
            points: [
                CalibrationPoint(focalLength: 35, distortion: 0.07, vignette: 0.22)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 50mm F1.2L USM",
            requiredTokens: ["RF", "50MM", "1.2"],
            points: [
                CalibrationPoint(focalLength: 50, distortion: 0.02, vignette: 0.20)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 50mm F1.8 STM",
            requiredTokens: ["RF", "50MM", "1.8"],
            points: [
                CalibrationPoint(focalLength: 50, distortion: 0.04, vignette: 0.24)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 70-200mm F2.8L IS USM",
            requiredTokens: ["RF", "70200"],
            points: [
                CalibrationPoint(focalLength: 70, distortion: -0.02, vignette: 0.14),
                CalibrationPoint(focalLength: 135, distortion: -0.04, vignette: 0.16),
                CalibrationPoint(focalLength: 200, distortion: -0.05, vignette: 0.18)
            ]
        ),
        LensProfile(
            displayName: "Canon RF 85mm F1.2L USM",
            requiredTokens: ["RF", "85MM"],
            points: [
                CalibrationPoint(focalLength: 85, distortion: -0.015, vignette: 0.18)
            ]
        ),
        LensProfile(
            displayName: "Canon EF 16-35mm",
            requiredTokens: ["EF", "1635"],
            points: [
                CalibrationPoint(focalLength: 16, distortion: 0.11, vignette: 0.26),
                CalibrationPoint(focalLength: 24, distortion: 0.04, vignette: 0.16),
                CalibrationPoint(focalLength: 35, distortion: -0.01, vignette: 0.10)
            ]
        ),
        LensProfile(
            displayName: "Canon EF 24-70mm",
            requiredTokens: ["EF", "2470"],
            points: [
                CalibrationPoint(focalLength: 24, distortion: 0.08, vignette: 0.22),
                CalibrationPoint(focalLength: 35, distortion: 0.02, vignette: 0.15),
                CalibrationPoint(focalLength: 50, distortion: -0.02, vignette: 0.12),
                CalibrationPoint(focalLength: 70, distortion: -0.035, vignette: 0.10)
            ]
        ),
        LensProfile(
            displayName: "Canon EF 70-200mm",
            requiredTokens: ["EF", "70200"],
            points: [
                CalibrationPoint(focalLength: 70, distortion: -0.02, vignette: 0.12),
                CalibrationPoint(focalLength: 135, distortion: -0.04, vignette: 0.14),
                CalibrationPoint(focalLength: 200, distortion: -0.05, vignette: 0.16)
            ]
        )
    ]

    public static func matchProfile(lensModel: String?, focalLength: Double?) -> MatchedLensProfile? {
        let trimmedLens = lensModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedLens.isEmpty {
            let normalized = normalizeLensName(trimmedLens)
            for profile in builtInProfiles {
                if profile.requiredTokens.allSatisfy({ normalized.contains($0) }) {
                    let (dist, vig) = profile.evaluate(at: focalLength)
                    return MatchedLensProfile(
                        lensName: profile.displayName,
                        distortionCorrection: dist,
                        vignetteCorrection: vig,
                        summary: formatSummary(
                            lensName: profile.displayName,
                            focalLength: focalLength,
                            distortion: dist,
                            vignette: vig
                        )
                    )
                }
            }
        }

        // Sensible wide-angle fallback when focalLength < 28mm and no exact lens name match
        if let fl = focalLength, fl.isFinite, fl > 0, fl < 28.0 {
            let t = max(0.0, min(1.0, (28.0 - fl) / 14.0)) // 0 at 28mm -> 1 at 14mm
            let dist = 0.03 + 0.13 * t
            let vig = 0.10 + 0.16 * t
            let fallbackName = trimmedLens.isEmpty
                ? "廣角通用描述檔 (\(Int(fl.rounded()))mm)"
                : "\(trimmedLens)（廣角通用校正）"
            return MatchedLensProfile(
                lensName: fallbackName,
                distortionCorrection: dist,
                vignetteCorrection: vig,
                summary: formatSummary(
                    lensName: fallbackName,
                    focalLength: fl,
                    distortion: dist,
                    vignette: vig
                )
            )
        }

        return nil
    }

    private static func normalizeLensName(_ raw: String) -> String {
        let upper = raw.uppercased().replacingOccurrences(of: "1:", with: "F")
        var result = ""
        result.reserveCapacity(upper.count)
        for ch in upper {
            if ch.isLetter || ch.isNumber || ch == "." {
                result.append(ch)
            }
        }
        return result
    }

    private static func formatSummary(
        lensName: String,
        focalLength: Double?,
        distortion: Double,
        vignette: Double
    ) -> String {
        let distPct = Int((distortion * 100.0).rounded())
        let distSign = distPct > 0 ? "+" : ""
        let vigPct = Int((vignette * 100.0).rounded())
        if let fl = focalLength, fl.isFinite, fl > 0 {
            return "\(lensName) · \(Int(fl.rounded()))mm（變形 \(distSign)\(distPct)% / 暗角 +\(vigPct)%）"
        }
        return "\(lensName)（變形 \(distSign)\(distPct)% / 暗角 +\(vigPct)%）"
    }

    // MARK: - GPU Radial Distortion Correction (Metal CIImageProcessorKernel, Zero Warnings)

    /// Applies smooth radial barrel/pincushion lens distortion correction on GPU using a Metal
    /// `CIImageProcessorKernel` that warps normalized radius `r` by `r' = r * (1 + k * r^2)` and
    /// auto-scales inward to keep the largest inscribed rectangle with zero black corners.
    ///
    /// - Parameters:
    ///   - image: Input `CIImage` (extended linear HDR or SDR).
    ///   - amount: Correction amount in `-0.5 ... +0.5`. Positive corrects barrel distortion;
    ///             negative corrects pincushion distortion.
    public static func applyRadialDistortion(to image: CIImage, amount: Double) -> CIImage {
        let clamped = max(-0.5, min(0.5, amount))
        guard abs(clamped) > 0.002 else { return image }

        let ext = image.extent
        guard ext.width > 4, ext.height > 4, ext.width.isFinite, ext.height.isFinite else {
            return image
        }

        // Map amount [-0.5, +0.5] to radial coefficient k in [-0.31, +0.31] so r*(1 + k*r^2)
        // stays strictly monotonic (1 + 3k > 0) across r in [0, 1].
        // Positive amount (barrel correction) -> negative k so destination corners sample inward
        // from barrel-compressed source corners and bowed lines straighten.
        let k = -clamped * 0.62

        let args: [String: Any] = [
            "k": k,
            "extent": ext
        ]

        if let output = try? RadialDistortionProcessorKernel.apply(
            withExtent: ext,
            inputs: [image],
            arguments: args
        ) {
            return output
        }
        return image
    }
}

// MARK: - Metal Compute Pipeline + CIImageProcessorKernel

private struct RadialDistortionUniforms {
    var outMinX: Float
    var outMaxY: Float
    var inMinX: Float
    var inMaxY: Float
    var inWidth: Float
    var inHeight: Float
    var centerX: Float
    var centerY: Float
    var invHalfDiagSq: Float
    var k: Float
    var autoScale: Float
    var padding: Float = 0
}

private final class MetalRadialDistortionCache: @unchecked Sendable {
    static let shared = MetalRadialDistortionCache()
    private let lock = NSLock()
    private var pipelines: [UInt64: MTLComputePipelineState] = [:]

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct RadialDistortionUniforms {
        float outMinX;
        float outMaxY;
        float inMinX;
        float inMaxY;
        float inWidth;
        float inHeight;
        float centerX;
        float centerY;
        float invHalfDiagSq;
        float k;
        float autoScale;
        float padding;
    };

    kernel void radialDistortionKernel(
        texture2d<float, access::sample> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant RadialDistortionUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }

        // Convert Metal texture pixel (top-left origin) to Core Image world coords (bottom-left origin)
        float ciX = u.outMinX + (float(gid.x) + 0.5f);
        float ciY = u.outMaxY - (float(gid.y) + 0.5f);

        float dx = ciX - u.centerX;
        float dy = ciY - u.centerY;
        float rSq = (dx * dx + dy * dy) * u.invHalfDiagSq;
        float factor = (1.0f + u.k * rSq) * u.autoScale;

        float srcX = u.centerX + dx * factor;
        float srcY = u.centerY + dy * factor;

        float uCoord = (srcX - u.inMinX) / u.inWidth;
        float vCoord = (u.inMaxY - srcY) / u.inHeight;

        constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
        float4 color = inTex.sample(linearSampler, float2(uCoord, vCoord));
        outTex.write(color, gid);
    }
    """

    func pipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        let key = device.registryID
        lock.lock()
        if let cached = pipelines[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let library = try? device.makeLibrary(source: Self.metalSource, options: nil),
              let fn = library.makeFunction(name: "radialDistortionKernel"),
              let state = try? device.makeComputePipelineState(function: fn) else {
            return nil
        }

        lock.lock()
        pipelines[key] = state
        lock.unlock()
        return state
    }
}

private final class RadialDistortionProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat {
        .RGBAh
    }

    override class var outputFormat: CIFormat {
        .RGBAh
    }

    override class var synchronizeInputs: Bool {
        false
    }

    override class func roi(
        forInput input: Int32,
        arguments: [String: Any]?,
        outputRect: CGRect
    ) -> CGRect {
        guard let fullExtent = arguments?["extent"] as? CGRect,
              let k = arguments?["k"] as? Double else {
            return outputRect
        }

        // Compute tight bounding box of warped outputRect corners (+2px margin for bilinear filter)
        let cx = fullExtent.midX
        let cy = fullExtent.midY
        let halfW = fullExtent.width * 0.5
        let halfH = fullExtent.height * 0.5
        let invHalfDiagSq = 1.0 / max(1.0, halfW * halfW + halfH * halfH)
        let autoScale = k > 0 ? (1.0 / (1.0 + k)) : 1.0

        func warpPoint(_ x: Double, _ y: Double) -> CGPoint {
            let dx = x - cx
            let dy = y - cy
            let rSq = (dx * dx + dy * dy) * invHalfDiagSq
            let factor = (1.0 + k * rSq) * autoScale
            return CGPoint(x: cx + dx * factor, y: cy + dy * factor)
        }

        let sampleXs = [outputRect.minX, outputRect.midX, outputRect.maxX]
        let sampleYs = [outputRect.minY, outputRect.midY, outputRect.maxY]
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude

        for x in sampleXs {
            for y in sampleYs {
                let p = warpPoint(Double(x), Double(y))
                minX = min(minX, Double(p.x))
                minY = min(minY, Double(p.y))
                maxX = max(maxX, Double(p.x))
                maxY = max(maxY, Double(p.y))
            }
        }

        let expanded = CGRect(
            x: minX - 2.0,
            y: minY - 2.0,
            width: max(1.0, maxX - minX + 4.0),
            height: max(1.0, maxY - minY + 4.0)
        ).integral
        let clamped = expanded.intersection(fullExtent)
        return clamped.isNull ? fullExtent : clamped
    }

    override class func process(
        with inputs: [CIImageProcessorInput]?,
        arguments: [String: Any]?,
        output: CIImageProcessorOutput
    ) throws {
        guard let input = inputs?.first,
              let fullExtent = arguments?["extent"] as? CGRect,
              let k = arguments?["k"] as? Double else {
            return
        }

        guard let commandBuffer = output.metalCommandBuffer,
              let inTex = input.metalTexture,
              let outTex = output.metalTexture,
              let pipeline = MetalRadialDistortionCache.shared.pipeline(for: commandBuffer.device),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            // Software fallback: copy input region to output if Metal is unavailable
            let inBase = input.baseAddress
            let outBase = output.baseAddress
            let copyRows = min(Int(input.region.height), Int(output.region.height))
            let copyBytes = min(input.bytesPerRow, output.bytesPerRow)
            for row in 0..<copyRows {
                memcpy(
                    outBase.advanced(by: row * output.bytesPerRow),
                    inBase.advanced(by: row * input.bytesPerRow),
                    copyBytes
                )
            }
            return
        }

        let halfW = Float(fullExtent.width * 0.5)
        let halfH = Float(fullExtent.height * 0.5)
        let invHalfDiagSq = 1.0 / max(1.0, halfW * halfW + halfH * halfH)
        let kf = Float(k)
        let autoScale: Float = kf > 0 ? (1.0 / (1.0 + kf)) : 1.0

        var uniforms = RadialDistortionUniforms(
            outMinX: Float(output.region.minX),
            outMaxY: Float(output.region.maxY),
            inMinX: Float(input.region.minX),
            inMaxY: Float(input.region.maxY),
            inWidth: max(1.0, Float(input.region.width)),
            inHeight: max(1.0, Float(input.region.height)),
            centerX: Float(fullExtent.midX),
            centerY: Float(fullExtent.midY),
            invHalfDiagSq: invHalfDiagSq,
            k: kf,
            autoScale: autoScale
        )

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<RadialDistortionUniforms>.stride, index: 0)

        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: outTex.width, height: outTex.height, depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()
    }
}
