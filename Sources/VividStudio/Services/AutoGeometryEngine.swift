import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

public struct AutoGeometryResult: Sendable, Equatable {
    public var rotationDegrees: Double
    public var perspectiveVertical: Double
    public var perspectiveHorizontal: Double
    public var detectedHorizonDegrees: Double?
    public var summary: String

    public init(
        rotationDegrees: Double = 0.0,
        perspectiveVertical: Double = 0.0,
        perspectiveHorizontal: Double = 0.0,
        detectedHorizonDegrees: Double? = nil,
        summary: String = "畫面已水平，無需校正"
    ) {
        self.rotationDegrees = rotationDegrees
        self.perspectiveVertical = perspectiveVertical
        self.perspectiveHorizontal = perspectiveHorizontal
        self.detectedHorizonDegrees = detectedHorizonDegrees
        self.summary = summary
    }
}

public enum AutoGeometryEngine {
    /// Analyzes a CIImage (typically a 512px proxy) for horizon roll and vertical keystone convergence.
    /// Sign conventions match `ImagePipeline.applyGeometry(to:edits:)`:
    /// - `rotationDegrees > 0` rotates clockwise (corrects a horizon sloping upward to the right).
    /// - `perspectiveVertical < 0` narrows the bottom / widens the top (corrects upward-converging verticals).
    public static func analyze(image: CIImage, context: CIContext) -> AutoGeometryResult {
        guard let cgImage = renderAnalysisCGImage(from: image, context: context, maxLongEdge: 512) else {
            return AutoGeometryResult()
        }

        let visionHorizonDeg = detectVisionHorizonDegrees(in: cgImage)
        let sobel = analyzeSobelGeometry(in: cgImage)

        // 1. Determine horizontal leveling rotation
        var detectedHorizon: Double? = visionHorizonDeg
        var rawRotation: Double = 0.0

        if let vDeg = visionHorizonDeg {
            rawRotation = vDeg
        } else if let hDeg = sobel.horizontalAngleDegrees {
            detectedHorizon = hDeg
            rawRotation = hDeg
        } else if let vCommon = sobel.verticalCommonTiltDegrees {
            // Vertical lines leaning right as they go up (+tilt) indicate CW roll; correct with CCW (-tilt).
            rawRotation = -vCommon
        }

        if abs(rawRotation) < 0.25 {
            rawRotation = 0.0
        }
        let clampedRotation = round2(max(-15.0, min(15.0, rawRotation)))

        // 2. Determine vertical perspective (keystone) correction
        var clampedPerspV = 0.0
        if let convDeg = sobel.verticalConvergenceDegrees, abs(convDeg) >= 0.8 {
            let aspect = Double(cgImage.width) / Double(max(1, cgImage.height))
            let convRad = convDeg * .pi / 180.0
            // ImagePipeline shifts corners horizontally by up to 0.18 * width; edges typically sit ~72% from center.
            let rawPV = tan(convRad) / max(0.05, 0.18 * aspect * 0.72)
            let bounded = max(-0.6, min(0.6, rawPV))
            if abs(bounded) >= 0.01 {
                clampedPerspV = round2(bounded)
            }
        }

        let summary = buildSummary(
            rotationDegrees: clampedRotation,
            perspectiveVertical: clampedPerspV,
            perspectiveHorizontal: 0.0
        )

        return AutoGeometryResult(
            rotationDegrees: clampedRotation,
            perspectiveVertical: clampedPerspV,
            perspectiveHorizontal: 0.0,
            detectedHorizonDegrees: detectedHorizon.map { round2($0) },
            summary: summary
        )
    }

    // MARK: - Vision Horizon Detection

    private static func detectVisionHorizonDegrees(in cgImage: CGImage) -> Double? {
        let request = VNDetectHorizonRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let obs = request.results?.first, obs.confidence >= 0.30 else {
            return nil
        }

        // In Vision, `obs.transform` levels the image in y-up coordinates (rotating by `theta = atan2(t.b, t.a)`).
        // `ImagePipeline.applyGeometry` rotates by `radians = -edits.rotationDegrees * pi / 180`,
        // so `edits.rotationDegrees = -theta * 180 / pi`.
        let t = obs.transform
        let levelingRadians = atan2(Double(t.b), Double(t.a))
        let correctiveDegrees = -levelingRadians * 180.0 / .pi

        guard correctiveDegrees.isFinite, abs(correctiveDegrees) <= 20.0 else {
            return nil
        }
        return correctiveDegrees
    }

    // MARK: - Sobel Gradient Analysis (Horizontal Fallback + Vertical Keystone)

    private struct SobelGeometry {
        var horizontalAngleDegrees: Double?
        var verticalConvergenceDegrees: Double?
        var verticalCommonTiltDegrees: Double?
    }

    private struct WeightedAngle {
        let angle: Double
        let weight: Double
    }

    private static func analyzeSobelGeometry(in cgImage: CGImage) -> SobelGeometry {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 16, h >= 16 else {
            return SobelGeometry()
        }

        var gray = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let drawn: Bool = gray.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return SobelGeometry() }

        // Histogram for near-horizontal edges in [-15°, +15°] at 0.25° resolution (121 bins)
        let hRange = 15.0
        let hStep = 0.25
        let hBinCount = Int((hRange * 2.0) / hStep) + 1
        var hBins = [Double](repeating: 0.0, count: hBinCount)
        var hTotalWeight = 0.0
        var hEdgeCount = 0

        var leftVerticals: [WeightedAngle] = []
        var rightVerticals: [WeightedAngle] = []
        leftVerticals.reserveCapacity(1024)
        rightVerticals.reserveCapacity(1024)

        let tan15 = tan(15.0 * .pi / 180.0)
        let tan18 = tan(18.0 * .pi / 180.0)
        let magThreshold = 42.0
        let invW = 1.0 / Double(w)

        // Exclude 2% border to avoid frame-edge artifacts
        let xStart = max(1, w / 50)
        let xEnd = min(w - 1, w - xStart)
        let yStart = max(1, h / 50)
        let yEnd = min(h - 1, h - yStart)

        for y in yStart..<yEnd {
            let rowAbove = (y - 1) * w
            let rowCurr = y * w
            let rowBelow = (y + 1) * w

            for x in xStart..<xEnd {
                let tl = Double(gray[rowAbove + x - 1])
                let tc = Double(gray[rowAbove + x])
                let tr = Double(gray[rowAbove + x + 1])
                let ml = Double(gray[rowCurr + x - 1])
                let mr = Double(gray[rowCurr + x + 1])
                let bl = Double(gray[rowBelow + x - 1])
                let bc = Double(gray[rowBelow + x])
                let br = Double(gray[rowBelow + x + 1])

                let gx = (tr + 2.0 * mr + br) - (tl + 2.0 * ml + bl)
                let gy = (bl + 2.0 * bc + br) - (tl + 2.0 * tc + tr)

                let mag = hypot(gx, gy)
                if mag < magThreshold { continue }

                let agx = abs(gx)
                let agy = abs(gy)

                // Near-horizontal edges: |gx| <= |gy| * tan(15°)
                if agy > 0.001, agx <= agy * tan15 {
                    let sgx = gy >= 0 ? gx : -gx
                    let sgy = gy >= 0 ? gy : -gy
                    let angleDeg = atan2(sgx, sgy) * 180.0 / .pi
                    let bin = Int(((angleDeg + hRange) / hStep).rounded())
                    if bin >= 0 && bin < hBinCount {
                        hBins[bin] += mag
                        hTotalWeight += mag
                        hEdgeCount += 1
                    }
                }

                // Near-vertical edges: |gy| <= |gx| * tan(18°)
                if agx > 0.001, agy <= agx * tan18 {
                    let sgx = gx >= 0 ? gx : -gx
                    let sgy = gx >= 0 ? gy : -gy
                    let tiltDeg = atan2(sgy, sgx) * 180.0 / .pi
                    let nx = Double(x) * invW
                    if nx < 0.42 {
                        leftVerticals.append(WeightedAngle(angle: tiltDeg, weight: mag))
                    } else if nx > 0.58 {
                        rightVerticals.append(WeightedAngle(angle: tiltDeg, weight: mag))
                    }
                }
            }
        }

        // 1) Horizontal peak detection with 3-bin smoothing
        var horizontalAngle: Double? = nil
        if hEdgeCount >= 40, hTotalWeight > 0 {
            var bestBin = -1
            var bestScore = 0.0
            for i in 0..<hBinCount {
                let prev = i > 0 ? hBins[i - 1] : 0.0
                let next = i + 1 < hBinCount ? hBins[i + 1] : 0.0
                let score = 0.25 * prev + 0.5 * hBins[i] + 0.25 * next
                if score > bestScore {
                    bestScore = score
                    bestBin = i
                }
            }

            let meanBinWeight = hTotalWeight / Double(hBinCount)
            // Require clear peak prominence over background noise
            if bestBin >= 0, bestScore > meanBinWeight * 3.2 {
                let lo = max(0, bestBin - 4)
                let hi = min(hBinCount - 1, bestBin + 4)
                var weightedSum = 0.0
                var weightSum = 0.0
                for i in lo...hi {
                    let binAngle = -hRange + Double(i) * hStep
                    weightedSum += binAngle * hBins[i]
                    weightSum += hBins[i]
                }
                if weightSum > 0 {
                    horizontalAngle = weightedSum / weightSum
                }
            }
        }

        // 2) Left & right vertical median tilts + consistency check
        var convergenceDeg: Double? = nil
        var commonTiltDeg: Double? = nil

        if leftVerticals.count >= 25, rightVerticals.count >= 25,
           let leftMedian = weightedMedian(leftVerticals),
           let rightMedian = weightedMedian(rightVerticals) {
            let leftSpread = weightedMAD(leftVerticals, around: leftMedian)
            let rightSpread = weightedMAD(rightVerticals, around: rightMedian)

            // Reject scenes with highly scattered diagonal edges (foliage, crowds, etc.)
            if leftSpread <= 4.5, rightSpread <= 4.5 {
                convergenceDeg = (rightMedian - leftMedian) / 2.0
                commonTiltDeg = (leftMedian + rightMedian) / 2.0
            }
        }

        return SobelGeometry(
            horizontalAngleDegrees: horizontalAngle,
            verticalConvergenceDegrees: convergenceDeg,
            verticalCommonTiltDegrees: commonTiltDeg
        )
    }

    private static func weightedMedian(_ samples: [WeightedAngle]) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted { $0.angle < $1.angle }
        let total = sorted.reduce(0.0) { $0 + $1.weight }
        guard total > 0 else { return nil }
        let half = total * 0.5
        var acc = 0.0
        for s in sorted {
            acc += s.weight
            if acc >= half {
                return s.angle
            }
        }
        return sorted.last?.angle
    }

    private static func weightedMAD(_ samples: [WeightedAngle], around center: Double) -> Double {
        let deviations = samples.map { WeightedAngle(angle: abs($0.angle - center), weight: $0.weight) }
        return weightedMedian(deviations) ?? 99.0
    }

    // MARK: - Helpers

    private static func renderAnalysisCGImage(
        from image: CIImage,
        context: CIContext,
        maxLongEdge: Int
    ) -> CGImage? {
        var current = image
        let ext = current.extent
        guard ext.width > 4, ext.height > 4 else { return nil }

        let longEdge = max(ext.width, ext.height)
        if longEdge > CGFloat(maxLongEdge) {
            let scale = CGFloat(maxLongEdge) / longEdge
            let lanczos = CIFilter.lanczosScaleTransform()
            lanczos.inputImage = current
            lanczos.scale = Float(scale)
            lanczos.aspectRatio = 1.0
            if let scaled = lanczos.outputImage {
                current = scaled
            }
        }

        let targetExtent = current.extent.integral
        guard targetExtent.width > 4, targetExtent.height > 4 else { return nil }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return context.createCGImage(current, from: targetExtent, format: .RGBA8, colorSpace: srgb)
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    private static func buildSummary(
        rotationDegrees: Double,
        perspectiveVertical: Double,
        perspectiveHorizontal: Double
    ) -> String {
        var parts: [String] = []
        if abs(rotationDegrees) >= 0.25 {
            let sign = rotationDegrees >= 0 ? "+" : ""
            parts.append(String(format: "水平 %@%.1f°", sign, rotationDegrees))
        }
        if abs(perspectiveVertical) >= 0.01 {
            let sign = perspectiveVertical >= 0 ? "+" : ""
            parts.append(String(format: "垂直透視 %@%.2f", sign, perspectiveVertical))
        }
        if abs(perspectiveHorizontal) >= 0.01 {
            let sign = perspectiveHorizontal >= 0 ? "+" : ""
            parts.append(String(format: "水平透視 %@%.2f", sign, perspectiveHorizontal))
        }
        if parts.isEmpty {
            return "畫面已水平，無需校正"
        }
        return "自動校正：" + parts.joined(separator: "、")
    }
}
