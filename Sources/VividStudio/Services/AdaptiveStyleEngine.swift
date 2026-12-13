import CoreGraphics
import CoreImage
import Foundation
import Vision

public enum ImageSourceKind: String, Sendable {
    case linearRAW
    case developedSDR

    public var displayLabel: String {
        switch self {
        case .linearRAW: return "RAW"
        case .developedSDR: return "JPG/SDR"
        }
    }

    public static func detect(from url: URL) -> ImageSourceKind {
        let ext = url.pathExtension.lowercased()
        let rawExtensions: Set<String> = ["cr3", "cr2", "dng", "nef", "arw", "raf"]
        return rawExtensions.contains(ext) ? .linearRAW : .developedSDR
    }
}

public enum AdaptiveSceneKind: String, Sendable {
    case portrait
    case landscape
    case night
    case food
    case indoor
    case general

    public var displayLabel: String {
        switch self {
        case .portrait: return "人像"
        case .landscape: return "風景"
        case .night: return "夜景/低光"
        case .food: return "美食"
        case .indoor: return "室內"
        case .general: return "一般場景"
        }
    }
}

public struct ImageAnalysisStats: Sendable {
    public var sourceKind: ImageSourceKind
    public var meanLuma: Double
    public var medianLuma: Double
    public var p02Luma: Double
    public var p05Luma: Double
    public var p10Luma: Double
    public var p90Luma: Double
    public var p95Luma: Double
    public var p98Luma: Double
    public var contrastSpread: Double
    public var midtoneContrast: Double
    public var shadowRatio: Double
    public var highlightRatio: Double
    public var shadowClipFraction: Double
    public var highlightClipFraction: Double
    public var meanR: Double
    public var meanG: Double
    public var meanB: Double
    public var rP50: Double
    public var gP50: Double
    public var bP50: Double
    public var meanSaturation: Double
    public var peakHeadroomStops: Double
    public var hdrPixelFraction: Double
    public var scene: AdaptiveSceneKind
    public var hasFaces: Bool

    public static func fallback(sourceKind: ImageSourceKind) -> ImageAnalysisStats {
        ImageAnalysisStats(
            sourceKind: sourceKind,
            meanLuma: sourceKind == .linearRAW ? 0.25 : 0.46,
            medianLuma: sourceKind == .linearRAW ? 0.24 : 0.46,
            p02Luma: 0.04,
            p05Luma: 0.08,
            p10Luma: 0.14,
            p90Luma: 0.78,
            p95Luma: 0.84,
            p98Luma: 0.90,
            contrastSpread: 0.76,
            midtoneContrast: 0.64,
            shadowRatio: 0.22,
            highlightRatio: 0.18,
            shadowClipFraction: 0.02,
            highlightClipFraction: 0.01,
            meanR: 0.45,
            meanG: 0.45,
            meanB: 0.45,
            rP50: 0.45,
            gP50: 0.45,
            bP50: 0.45,
            meanSaturation: 0.30,
            peakHeadroomStops: 0.0,
            hdrPixelFraction: 0.0,
            scene: .general,
            hasFaces: false
        )
    }
}

public struct AIStyleRecommendation: Sendable {
    public var exposure: Double
    public var contrast: Double
    public var highlights: Double   // New convention: <0 brighter, >0 darker/recovered
    public var shadows: Double      // New convention: <0 brighter/lifted, >0 darker/deeper
    public var whites: Double
    public var blacks: Double
    public var temperatureShift: Double
    public var tintShift: Double
    public var vibrance: Double
    public var saturation: Double
    public var clarity: Double
    public var levelsBlack: Double
    public var levelsGamma: Double
    public var levelsWhite: Double
    public var detectedTraits: [String]
    public var stats: ImageAnalysisStats
    public var rationale: String
}

/// Native Apple Silicon adaptive style engine (Core Image pixel statistics + Vision NPU scene/face cues).
/// Computes an MLXStudio-style AI baseline tailored to the actual photo (RAW vs already-developed JPG/SDR,
/// tonal distribution, color cast, HDR headroom, scene type) and refines the requested MasterLook on top.
public enum AdaptiveStyleEngine {
    /// Analyzes a linear working-space CIImage (recommended ~256px long edge) plus optional EXIF metadata.
    public static func analyze(
        linearImage: CIImage,
        url: URL,
        metadata: PhotoImporter.ExtractedMetadata?,
        context: CIContext
    ) -> ImageAnalysisStats {
        let sourceKind = ImageSourceKind.detect(from: url)
        let extent = linearImage.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        guard w > 4, h > 4 else {
            return .fallback(sourceKind: sourceKind)
        }

        // Render linear float RGBA for exact HDR headroom + perceptual tone statistics
        let pixelCount = w * h
        var linearBuf = [Float](repeating: 0, count: pixelCount * 4)
        context.render(
            linearImage,
            toBitmap: &linearBuf,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil
        )

        var lumaBins = [Int](repeating: 0, count: 256)
        var rBins = [Int](repeating: 0, count: 256)
        var gBins = [Int](repeating: 0, count: 256)
        var bBins = [Int](repeating: 0, count: 256)
        var sumLuma = 0.0
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var wbSamples = 0
        var sumSat = 0.0
        var shadowClipCount = 0
        var highlightClipCount = 0
        var shadowCount = 0
        var highlightCount = 0
        var hdrCount = 0
        var peakLinear: Float = 1.0

        // Sample every pixel (256px long edge is at most ~45k pixels, < 0.5ms on Apple Silicon)
        for i in 0..<pixelCount {
            let base = i * 4
            let lr = max(0.0, linearBuf[base])
            let lg = max(0.0, linearBuf[base + 1])
            let lb = max(0.0, linearBuf[base + 2])

            let maxC = max(lr, max(lg, lb))
            if maxC > peakLinear { peakLinear = maxC }
            if maxC > 1.02 { hdrCount += 1 }

            let pr = linearToSRGB(lr)
            let pg = linearToSRGB(lg)
            let pb = linearToSRGB(lb)

            let clampedR = min(1.0, max(0.0, pr))
            let clampedG = min(1.0, max(0.0, pg))
            let clampedB = min(1.0, max(0.0, pb))

            let luma = 0.2126 * Double(clampedR) + 0.7152 * Double(clampedG) + 0.0722 * Double(clampedB)
            sumLuma += luma

            let bin = min(255, max(0, Int(luma * 255.0)))
            lumaBins[bin] += 1

            if luma < 0.04 { shadowClipCount += 1 }
            if luma < 0.25 { shadowCount += 1 }
            if luma > 0.75 { highlightCount += 1 }
            if luma > 0.96 || maxC > 1.0 { highlightClipCount += 1 }

            // Measure white-balance color cast on non-clipped midtones (mean + per-channel histogram)
            if luma > 0.08 && luma < 0.92 {
                sumR += Double(clampedR)
                sumG += Double(clampedG)
                sumB += Double(clampedB)
                rBins[min(255, max(0, Int(clampedR * 255.0)))] += 1
                gBins[min(255, max(0, Int(clampedG * 255.0)))] += 1
                bBins[min(255, max(0, Int(clampedB * 255.0)))] += 1
                wbSamples += 1
            }

            let cMax = Double(max(clampedR, max(clampedG, clampedB)))
            let cMin = Double(min(clampedR, min(clampedG, clampedB)))
            if cMax > 0.05 {
                sumSat += (cMax - cMin) / cMax
            }
        }

        let invCount = 1.0 / Double(max(1, pixelCount))
        let meanLuma = sumLuma * invCount
        let shadowClip = Double(shadowClipCount) * invCount
        let highlightClip = Double(highlightClipCount) * invCount
        let shadowRatio = Double(shadowCount) * invCount
        let highlightRatio = Double(highlightCount) * invCount
        let hdrFraction = Double(hdrCount) * invCount
        let peakStops = peakLinear > 1.0 ? Double(log2(peakLinear)) : 0.0
        let meanSat = sumSat * invCount

        let meanR = wbSamples > 16 ? sumR / Double(wbSamples) : meanLuma
        let meanG = wbSamples > 16 ? sumG / Double(wbSamples) : meanLuma
        let meanB = wbSamples > 16 ? sumB / Double(wbSamples) : meanLuma

        func percentile(from bins: [Int], total: Int, _ p: Double) -> Double {
            guard total > 0 else { return 0.5 }
            let target = max(1, Int(Double(total) * p))
            var acc = 0
            for b in 0..<256 {
                acc += bins[b]
                if acc >= target {
                    return Double(b) / 255.0
                }
            }
            return 1.0
        }

        let p02 = percentile(from: lumaBins, total: pixelCount, 0.02)
        let p05 = percentile(from: lumaBins, total: pixelCount, 0.05)
        let p10 = percentile(from: lumaBins, total: pixelCount, 0.10)
        let p50 = percentile(from: lumaBins, total: pixelCount, 0.50)
        let p90 = percentile(from: lumaBins, total: pixelCount, 0.90)
        let p95 = percentile(from: lumaBins, total: pixelCount, 0.95)
        let p98 = percentile(from: lumaBins, total: pixelCount, 0.98)
        let spread = max(0.05, p95 - p05)
        let midContrast = max(0.04, p90 - p10)

        let rP50 = wbSamples > 16 ? percentile(from: rBins, total: wbSamples, 0.50) : meanR
        let gP50 = wbSamples > 16 ? percentile(from: gBins, total: wbSamples, 0.50) : meanG
        let bP50 = wbSamples > 16 ? percentile(from: bBins, total: wbSamples, 0.50) : meanB

        // Vision NPU scene & face detection on perceptual sRGB CGImage
        let (visionScene, hasFaces) = detectVisionScene(
            linearImage: linearImage,
            context: context,
            metadata: metadata,
            medianLuma: p50
        )

        return ImageAnalysisStats(
            sourceKind: sourceKind,
            meanLuma: meanLuma,
            medianLuma: p50,
            p02Luma: p02,
            p05Luma: p05,
            p10Luma: p10,
            p90Luma: p90,
            p95Luma: p95,
            p98Luma: p98,
            contrastSpread: spread,
            midtoneContrast: midContrast,
            shadowRatio: shadowRatio,
            highlightRatio: highlightRatio,
            shadowClipFraction: shadowClip,
            highlightClipFraction: highlightClip,
            meanR: meanR,
            meanG: meanG,
            meanB: meanB,
            rP50: rP50,
            gP50: gP50,
            bP50: bP50,
            meanSaturation: meanSat,
            peakHeadroomStops: peakStops,
            hdrPixelFraction: hdrFraction,
            scene: visionScene,
            hasFaces: hasFaces
        )
    }

    /// Computes an MLXStudio-style AI baseline parameter recommendation from measured image stats and EXIF.
    public static func recommendBaseline(
        stats: ImageAnalysisStats,
        metadata: PhotoImporter.ExtractedMetadata?,
        hdrEnabled: Bool = true
    ) -> AIStyleRecommendation {
        let isRAW = stats.sourceKind == .linearRAW
        var traits: [String] = []

        // 1. Exposure: driven by weighted median + mean perceptual luminance vs. scene target
        let targetLuma: Double
        switch stats.scene {
        case .portrait:
            targetLuma = 0.50
        case .night:
            targetLuma = 0.30
        case .food:
            targetLuma = 0.49
        case .landscape:
            targetLuma = 0.46
        case .indoor:
            targetLuma = 0.45
        case .general:
            targetLuma = 0.46
        }

        let effectiveLuma = stats.medianLuma * 0.65 + stats.meanLuma * 0.35
        let currentLinear = pow(max(0.025, min(0.96, effectiveLuma)), 2.2)
        let targetLinear = pow(targetLuma, 2.2)
        let rawEVDelta = log2(targetLinear / currentLinear)

        if effectiveLuma < targetLuma - 0.11 {
            traits.append("偏暗")
        } else if effectiveLuma > targetLuma + 0.11 {
            traits.append("偏亮")
        }

        var exposure: Double
        if isRAW {
            let maxRAWExposure = hdrEnabled ? 1.55 : 0.95
            exposure = clamp(rawEVDelta * 0.80, min: -1.10, max: maxRAWExposure)
            // Protect bright speculars from clipping when lifting RAW exposure
            if (stats.highlightClipFraction > 0.08 || stats.p98Luma > 0.96) && exposure > 0.35 {
                exposure = min(exposure, 0.35 + (exposure - 0.35) * 0.55)
            }
        } else {
            // Responsive to actual luminance delta on JPG/HEIC/PNG while keeping 8-bit headroom safe
            let maxSDRExposure = hdrEnabled ? 0.85 : 0.55
            exposure = clamp(rawEVDelta * 0.58, min: -0.85, max: maxSDRExposure)
            if stats.highlightClipFraction > 0.06 && exposure > 0.25 {
                exposure = min(exposure, 0.25 + (exposure - 0.25) * 0.5)
            }
        }

        // SDR highlight headroom protection: cap positive exposure so p95 does not clip past ~0.94 perceptual sRGB
        var sdrWithheldEV = 0.0
        if !hdrEnabled {
            let uncappedExposure = exposure
            let p95Linear = pow(max(0.02, min(0.99, stats.p95Luma)), 2.2)
            let targetMaxLinear = pow(0.94, 2.2)
            let maxSafeEV = log2(targetMaxLinear / p95Linear)

            if stats.p95Luma > 0.85 || stats.highlightClipFraction > 0.02 || stats.p98Luma > 0.92 {
                let brightCap = (stats.p95Luma > 0.88 || stats.highlightClipFraction > 0.025)
                    ? -clamp((stats.p95Luma - 0.85) * 1.1 + stats.highlightClipFraction * 1.6, min: 0.04, max: 0.28)
                    : 0.15
                exposure = min(exposure, min(brightCap, max(maxSafeEV, -0.35)))
            } else if stats.contrastSpread > 0.78 && stats.p90Luma > 0.74 {
                exposure = min(exposure, min(0.15, max(maxSafeEV, -0.15)))
            } else {
                exposure = min(exposure, max(maxSafeEV + 0.08, -0.20))
            }
            sdrWithheldEV = max(0.0, uncappedExposure - exposure)
        }

        // 2. Highlights (NEW convention: <0 = brighter highlights, >0 = darker/recovered highlights)
        var highlights = 0.0
        if !hdrEnabled && (stats.p90Luma > 0.68 || stats.p95Luma > 0.78 || stats.p98Luma > 0.86 || stats.highlightClipFraction > 0.015) {
            let p90Pressure = max(0.0, (stats.p90Luma - 0.65) * 1.8)
            let p95Pressure = max(0.0, (stats.p95Luma - 0.75) * 2.2)
            let p98Pressure = max(0.0, (stats.p98Luma - 0.82) * 2.4)
            let clipPressure = stats.highlightClipFraction * 3.6
            let hdrBonus = min(0.18, stats.peakHeadroomStops * 0.10)
            let rawH = max(clipPressure, max(p98Pressure, max(p95Pressure, p90Pressure))) + hdrBonus
            let minSDRRecovery = stats.p90Luma > 0.68 ? 0.25 : 0.12
            highlights = clamp(rawH * (isRAW ? 0.82 : 0.65), min: minSDRRecovery, max: 0.65)
            if stats.highlightClipFraction > 0.025 || stats.p95Luma > 0.86 || stats.p98Luma > 0.92 {
                traits.append("高光偏強")
            }
        } else if stats.highlightClipFraction > 0.015 || stats.p98Luma > 0.88 || stats.peakHeadroomStops > 0.35 {
            let p98Pressure = max(0.0, (stats.p98Luma - 0.84) * 2.4)
            let p90Pressure = max(0.0, (stats.p90Luma - 0.78) * 1.4)
            let clipPressure = stats.highlightClipFraction * 3.2
            let hdrBonus = min(0.20, stats.peakHeadroomStops * 0.09)
            let rawH = max(clipPressure, max(p98Pressure, p90Pressure)) + hdrBonus
            highlights = clamp(rawH * (isRAW ? 0.72 : 0.50), min: 0.05, max: isRAW ? 0.65 : 0.45)
            if stats.highlightClipFraction > 0.04 || stats.p98Luma > 0.94 {
                traits.append("高光偏強")
            }
        } else if stats.p90Luma < 0.65 {
            // Dim/flat upper tones: gently open highlights (negative!)
            let deficit = (0.68 - stats.p90Luma) * 1.2 + max(0.0, 0.80 - stats.p98Luma) * 0.5
            highlights = -clamp(deficit * (isRAW ? 0.60 : 0.42), min: 0.04, max: hdrEnabled ? 0.35 : 0.20)
        }

        // 3. Shadows (NEW convention: <0 = brighter/lifted shadows, >0 = darker/deeper shadows)
        var shadows = 0.0
        if stats.shadowClipFraction > 0.03 || stats.p10Luma < 0.16 || stats.shadowRatio > 0.42 {
            let p10Need = max(0.0, (0.18 - stats.p10Luma) * 2.6)
            let clipNeed = stats.shadowClipFraction * 2.2
            let ratioNeed = max(0.0, (stats.shadowRatio - 0.35) * 1.2)
            let shadowNeed = max(clipNeed, max(p10Need, ratioNeed))
            let liftScale = isRAW ? 0.65 : 0.42
            let nightScale = stats.scene == .night ? 0.65 : 1.0
            shadows = -clamp(shadowNeed * liftScale * nightScale, min: 0.05, max: isRAW ? 0.58 : 0.38)
            if stats.shadowClipFraction > 0.06 || stats.p10Luma < 0.10 {
                traits.append("暗部偏沉")
            }
        } else if stats.p02Luma > 0.10 && stats.p10Luma > 0.22 {
            // Milky/lifted shadows: deepen (positive!)
            let excess = (stats.p10Luma - 0.18) * 1.1 + (stats.p02Luma - 0.08) * 0.9
            shadows = clamp(excess * (isRAW ? 0.75 : 0.55), min: 0.05, max: 0.32)
        }
        // In SDR, lift shadows instead of blowing out highlights when exposure was capped
        if !hdrEnabled && sdrWithheldEV > 0.05 {
            let shadowComp = min(0.28, sdrWithheldEV * (isRAW ? 0.35 : 0.25))
            shadows = clamp(shadows - shadowComp, min: isRAW ? -0.68 : -0.45, max: 0.32)
        }

        // 4. Contrast, Whites & Blacks (continuously driven by p02/p10/p90/p98 spread)
        var contrast = 0.0
        if stats.contrastSpread < 0.66 || stats.midtoneContrast < 0.48 {
            let spreadGap = max(0.0, 0.68 - stats.contrastSpread)
            let midGap = max(0.0, 0.50 - stats.midtoneContrast)
            contrast = clamp((spreadGap * 0.45 + midGap * 0.35), min: 0.04, max: 0.26)
            traits.append("低對比")
        } else if stats.contrastSpread > 0.84 && (stats.shadowRatio + stats.highlightRatio) > 0.45 {
            let excess = (stats.contrastSpread - 0.82) * 0.65
            contrast = -clamp(excess, min: 0.04, max: 0.18)
            traits.append("高反差")
        }
        if stats.hasFaces {
            contrast = min(contrast, 0.12)
        }

        var whites = 0.0
        if !hdrEnabled {
            if stats.p95Luma > 0.82 || stats.highlightClipFraction > 0.02 {
                let pull = 0.08 + max(0.0, stats.p95Luma - 0.82) * 0.55 + stats.highlightClipFraction * 0.9
                whites = -clamp(pull, min: 0.08, max: 0.24)
            } else if stats.p98Luma < 0.84 && stats.highlightClipFraction < 0.01 {
                whites = clamp((0.88 - stats.p98Luma) * 0.25, min: 0.0, max: 0.05)
            }
        } else {
            if stats.p98Luma < 0.88 && stats.highlightClipFraction < 0.015 {
                whites = clamp((0.92 - stats.p98Luma) * (isRAW ? 0.65 : 0.42), min: 0.03, max: 0.28)
            } else if stats.highlightClipFraction > 0.05 {
                whites = -clamp(stats.highlightClipFraction * 1.2, min: 0.04, max: 0.18)
            }
        }

        var blacks = 0.0
        if stats.p02Luma > 0.06 {
            blacks = -clamp((stats.p02Luma - 0.04) * (isRAW ? 0.95 : 0.70), min: 0.03, max: 0.26)
        } else if stats.shadowClipFraction > 0.08 {
            blacks = clamp((stats.shadowClipFraction - 0.06) * 0.85, min: 0.03, max: 0.16)
        }

        // 4b. Adaptive Levels (色階: Black / Gamma / White) driven by p02 / p50 / p98
        var levelsBlack = 0.0
        if stats.p02Luma > 0.055 {
            levelsBlack = clamp((stats.p02Luma - 0.03) * 0.50, min: 0.0, max: 0.14)
        }

        var levelsWhite = 1.0
        if stats.p98Luma < 0.90 && stats.peakHeadroomStops < 0.10 && (hdrEnabled || stats.p95Luma < 0.78) {
            levelsWhite = clamp(stats.p98Luma + 0.05, min: 0.84, max: 1.0)
        }

        let midCenter = (stats.p02Luma + stats.p98Luma) * 0.5
        let midSkew = midCenter - stats.medianLuma
        var levelsGamma = 1.0
        if abs(midSkew) > 0.04 {
            levelsGamma = clamp(1.0 + midSkew * (isRAW ? 0.48 : 0.35), min: 0.86, max: 1.16)
        }

        // 5. White Balance (blended midtone mean + median R/G/B cast neutralization)
        let estR = 0.5 * stats.meanR + 0.5 * stats.rP50
        let estG = 0.5 * stats.meanG + 0.5 * stats.gP50
        let estB = 0.5 * stats.meanB + 0.5 * stats.bP50
        let avgRGB = max(0.05, (estR + estG + estB) / 3.0)
        let rbDiff = (estR - estB) / avgRGB       // >0 warm/orange cast -> cool (-K); <0 cool/blue cast -> warm (+K)
        let gDiff = (estG - 0.5 * (estR + estB)) / avgRGB // >0 green cast -> magenta (+tint)

        let wbGain = isRAW ? 0.65 : 0.48
        let tempLimit = isRAW ? 650.0 : 420.0
        let tintLimit = isRAW ? 24.0 : 16.0

        var temperatureShift = 0.0
        if abs(rbDiff) > 0.025 {
            temperatureShift = clamp(-rbDiff * 1150.0 * wbGain, min: -tempLimit, max: tempLimit)
            if rbDiff > 0.08 {
                traits.append("偏暖")
            } else if rbDiff < -0.08 {
                traits.append("偏冷")
            }
        }
        var tintShift = 0.0
        if abs(gDiff) > 0.02 {
            tintShift = clamp(gDiff * 120.0 * wbGain, min: -tintLimit, max: tintLimit)
        }
        // Protect skin warmth gently on portraits
        if stats.hasFaces && temperatureShift < -140 {
            temperatureShift *= 0.65
        }

        // 6. Vibrance, Saturation & Clarity (driven by actual saturation & midtone contrast)
        var vibrance = 0.0
        var saturation = 0.0
        if stats.meanSaturation < 0.30 {
            vibrance = clamp((0.34 - stats.meanSaturation) * 0.85, min: 0.04, max: 0.26)
            if stats.meanSaturation < 0.16 {
                saturation = clamp((0.18 - stats.meanSaturation) * 0.60, min: 0.02, max: 0.10)
                traits.append("低飽和")
            }
        } else if stats.meanSaturation > 0.46 {
            saturation = -clamp((stats.meanSaturation - 0.44) * 0.35, min: 0.03, max: 0.16)
            if stats.meanSaturation > 0.55 {
                vibrance = -clamp((stats.meanSaturation - 0.52) * 0.30, min: 0.02, max: 0.10)
            }
        }

        var clarity = clamp((0.56 - stats.midtoneContrast) * 0.45, min: -0.06, max: 0.20)
        switch stats.scene {
        case .landscape:
            clarity += isRAW ? 0.06 : 0.04
        case .food:
            clarity += 0.05
        case .portrait:
            clarity = min(clarity, 0.02)
        case .night:
            clarity = min(clarity, 0.0)
        case .indoor, .general:
            break
        }
        clarity = clamp(clarity, min: -0.06, max: 0.24)

        if stats.peakHeadroomStops > 0.5 {
            traits.append("高動態 HDR")
        }

        // High-ISO safety: avoid lifting noise too aggressively
        if let iso = metadata?.iso, iso >= 3200 {
            clarity = min(clarity, 0.0)
            if shadows < -0.26 { shadows = -0.26 }
        }

        // 7. Apply online learned user preference bias for this scene bucket
        let sceneBucket = VicPreferenceLearner.sceneBucket(for: stats)
        let learnedBias = VicPreferenceLearner.shared.learnedBias(for: sceneBucket)
        if learnedBias.sampleCount > 0 {
            exposure = clamp(exposure + learnedBias.exposure, min: isRAW ? -1.40 : -0.90, max: hdrEnabled ? (isRAW ? 1.80 : 0.95) : (isRAW ? 1.00 : 0.60))
            contrast = clamp(contrast + learnedBias.contrast, min: -0.45, max: 0.45)
            highlights = clamp(highlights + learnedBias.highlights, min: -0.75, max: 0.75)
            shadows = clamp(shadows + learnedBias.shadows, min: -0.75, max: 0.75)
            whites = clamp(whites + learnedBias.whites, min: -0.40, max: 0.40)
            blacks = clamp(blacks + learnedBias.blacks, min: -0.40, max: 0.40)
            temperatureShift = clamp(temperatureShift + learnedBias.temperatureShift, min: -900.0, max: 900.0)
            tintShift = clamp(tintShift + learnedBias.tintShift, min: -36.0, max: 36.0)
            vibrance = clamp(vibrance + learnedBias.vibrance, min: -0.45, max: 0.45)
            saturation = clamp(saturation + learnedBias.saturation, min: -0.45, max: 0.45)
            clarity = clamp(clarity + learnedBias.clarity, min: -0.35, max: 0.45)
        }

        let rExposure = round2(exposure)
        let rContrast = round2(contrast)
        let rHighlights = round2(highlights)
        let rShadows = round2(shadows)
        let rWhites = round2(whites)
        let rBlacks = round2(blacks)
        let rTemp = round(temperatureShift)
        let rTint = round(tintShift)
        let rVibrance = round2(vibrance)
        let rSaturation = round2(saturation)
        let rClarity = round2(clarity)
        let rLevelsBlack = round2(levelsBlack)
        let rLevelsGamma = round2(levelsGamma)
        let rLevelsWhite = round2(levelsWhite)

        let rationale = buildRationale(
            stats: stats,
            traits: traits,
            exposure: rExposure,
            contrast: rContrast,
            highlights: rHighlights,
            shadows: rShadows,
            temp: rTemp,
            vibrance: rVibrance,
            hdrEnabled: hdrEnabled,
            learnedSamples: learnedBias.sampleCount
        )

        return AIStyleRecommendation(
            exposure: rExposure,
            contrast: rContrast,
            highlights: rHighlights,
            shadows: rShadows,
            whites: rWhites,
            blacks: rBlacks,
            temperatureShift: rTemp,
            tintShift: rTint,
            vibrance: rVibrance,
            saturation: rSaturation,
            clarity: rClarity,
            levelsBlack: rLevelsBlack,
            levelsGamma: rLevelsGamma,
            levelsWhite: rLevelsWhite,
            detectedTraits: traits,
            stats: stats,
            rationale: rationale
        )
    }

    /// Builds a neutral baseline `EditParameters` from an `AIStyleRecommendation` without look-specific deltas.
    private static func buildBaseEdits(
        recommendation: AIStyleRecommendation,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> EditParameters {
        let isRAW = recommendation.stats.sourceKind == .linearRAW

        var result = currentEdits
        result.selectedLook = nil
        result.curvePoints = hdrEnabled
            ? CurvePoint.defaultPoints
            : applySDRHighlightRollOff(to: CurvePoint.defaultPoints, stats: recommendation.stats)
        result.curveRed = CurvePoint.defaultPoints
        result.curveGreen = CurvePoint.defaultPoints
        result.curveBlue = CurvePoint.defaultPoints
        result.sharpness = isRAW ? 0.40 : 0.28

        result.exposure = recommendation.exposure
        result.contrast = recommendation.contrast
        result.highlights = recommendation.highlights
        result.shadows = recommendation.shadows
        result.whites = recommendation.whites
        result.blacks = recommendation.blacks
        result.temperatureShift = recommendation.temperatureShift
        result.tintShift = recommendation.tintShift
        result.vibrance = recommendation.vibrance
        result.saturation = recommendation.saturation
        result.clarity = recommendation.clarity
        result.levelsBlack = recommendation.levelsBlack
        result.levelsGamma = recommendation.levelsGamma
        result.levelsWhite = recommendation.levelsWhite
        return result
    }

    /// Converts an `AIStyleRecommendation` into a complete `EditParameters` (for the "強化" action),
    /// preserving geometry, lens correction, HDR headroom, and AI tools from `currentEdits`, with `selectedLook = nil`.
    public static func buildRecommendedEdits(
        recommendation: AIStyleRecommendation,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String) {
        let stats = recommendation.stats
        let isRAW = stats.sourceKind == .linearRAW
        var result = buildBaseEdits(
            recommendation: recommendation,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )

        // "強化" tuning: noticeably brighter (+0.35...+0.75 EV), slightly lower contrast (-0.08...-0.14),
        // higher vibrance (+0.25...+0.40), slightly lower saturation (-0.06...-0.12), with SDR highlight protection.
        let headroomScale = stats.p95Luma < 0.78 ? 1.0 : 0.65
        let exposureBoost = isRAW
            ? (0.42 + 0.26 * headroomScale)
            : (0.35 + 0.16 * headroomScale)
        let uncappedExposure = result.exposure + exposureBoost
        result.exposure = uncappedExposure

        if !hdrEnabled {
            let p95Linear = pow(max(0.02, min(0.99, stats.p95Luma)), 2.2)
            let targetMaxLinear = pow(0.94, 2.2)
            let maxSafeEV = log2(targetMaxLinear / p95Linear)
            let highlightCap: Double
            if stats.p95Luma > 0.88 || stats.highlightClipFraction > 0.025 {
                highlightCap = max(recommendation.exposure, 0.18)
            } else if stats.p95Luma > 0.82 || stats.highlightClipFraction > 0.015 || stats.p98Luma > 0.92 {
                highlightCap = max(recommendation.exposure + 0.22, maxSafeEV + 0.12)
            } else {
                highlightCap = max(recommendation.exposure + 0.35, maxSafeEV + 0.18)
            }
            result.exposure = min(result.exposure, highlightCap)
            let withheldEV = max(0.0, uncappedExposure - result.exposure)
            if withheldEV > 0.04 {
                result.shadows = clamp(result.shadows - min(0.28, withheldEV * 0.40), min: -0.75, max: 0.50)
            }
            if stats.p90Luma > 0.68 {
                result.highlights = max(result.highlights, 0.25)
            }
            if stats.p95Luma > 0.82 || stats.highlightClipFraction > 0.02 {
                result.whites = min(result.whites, -0.08)
            } else {
                result.whites = min(result.whites, 0.05)
            }
        }

        let maxExposure = hdrEnabled ? (isRAW ? 1.85 : 1.05) : (isRAW ? 1.05 : 0.72)
        result.exposure = round2(clamp(result.exposure, min: isRAW ? -1.5 : -0.95, max: maxExposure))
        result.contrast = round2(clamp(result.contrast - 0.11, min: -0.5, max: 0.5))
        result.vibrance = round2(clamp(result.vibrance + (isRAW ? 0.34 : 0.28), min: -0.5, max: 0.5))
        result.saturation = round2(clamp(result.saturation - 0.09, min: -0.5, max: 0.5))
        result.highlights = round2(clamp(result.highlights, min: -0.85, max: 0.85))
        result.shadows = round2(clamp(result.shadows, min: -0.85, max: 0.85))
        result.whites = round2(clamp(result.whites, min: -0.5, max: 0.5))

        return (result, recommendation.rationale)
    }

    /// Combines the image-adaptive AI recommendation, existing user edit state, and the target MasterLook refinement.
    public static func applyLook(
        _ look: MasterLook,
        recommendation: AIStyleRecommendation,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String) {
        let stats = recommendation.stats
        let isRAW = stats.sourceKind == .linearRAW
        let styleScale = isRAW ? 1.0 : 0.65

        // Build dynamically on top of the photo's tailored AI recommendation
        var result = buildBaseEdits(
            recommendation: recommendation,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )
        result.selectedLook = look
        result.sharpness = isRAW ? 0.40 : 0.25

        // Respect manual user intent when user has manually tweaked tone before applying a look
        let preserveManual = (currentEdits.selectedLook == nil)
        let manualExpBias = preserveManual ? clamp(currentEdits.exposure * 0.35, min: -0.45, max: 0.45) : 0.0
        let manualTempBias = preserveManual ? clamp(currentEdits.temperatureShift * 0.35, min: -250, max: 250) : 0.0
        let manualTintBias = preserveManual ? clamp(currentEdits.tintShift * 0.35, min: -15, max: 15) : 0.0

        result.exposure += manualExpBias
        result.temperatureShift += manualTempBias
        result.tintShift += manualTintBias

        // Modulate look deltas using actual histogram headroom so dark/bright/high-contrast photos adapt naturally
        let contrastHeadroom = stats.contrastSpread > 0.80 ? 0.55 : 1.0
        let highlightHeadroom = stats.p95Luma > 0.85 ? 1.15 : 0.75
        let shadowHeadroom = stats.p10Luma < 0.18 ? 1.15 : 0.75

        // Apply look-specific refinement deltas on top of AI baseline (NEW highlight/shadow signs!)
        switch look {
        case .appleNative:
            // Deterministic Apple baseline shared 1:1 with import default (preserves detail & geometry)
            result = EditParameters.appleStylePreset(preservingFrom: currentEdits)
            return (result, "Apple 風格：曝光 +0.25 EV、對比 +0.10、亮部 +0.15、暗部 -0.18、鮮豔 +0.12（與匯入預設一致）")

        case .vicStyle:
            // Vic editorial signature: clean cool-neutral whites, recovered highlights, open shadows, crisp depth
            result.exposure += isRAW ? 0.12 : 0.02
            result.contrast += 0.05 * styleScale * contrastHeadroom
            result.highlights += 0.16 * styleScale * highlightHeadroom  // right (+) = smooth highlight recovery
            result.shadows -= 0.15 * styleScale * shadowHeadroom        // left (-) = open, airy shadows
            result.whites += 0.07 * styleScale
            result.blacks -= 0.06 * styleScale
            result.temperatureShift += isRAW ? -130 : -60
            result.tintShift += isRAW ? 7 : 3
            result.vibrance += 0.09 * styleScale
            result.curvePoints = isRAW ? Self.vicRawCurve : Self.vicSDRCurve

        case .vicNeuralLUT:
            // Core ML 3D LUT handles primary color/tone styling; feed it a clean, image-adaptive AI baseline
            result.exposure = recommendation.exposure * (isRAW ? 0.65 : 0.50) + manualExpBias
            result.contrast = recommendation.contrast * 0.55
            result.highlights = recommendation.highlights * 0.65
            result.shadows = recommendation.shadows * 0.65
            result.temperatureShift = recommendation.temperatureShift * 0.65 + manualTempBias
            result.tintShift = recommendation.tintShift * 0.65 + manualTintBias
            result.vibrance = recommendation.vibrance * 0.55
            result.saturation = recommendation.saturation * 0.5
            result.clarity = recommendation.clarity * 0.55
            result.levelsBlack = round2(recommendation.levelsBlack * 0.5)
            result.levelsGamma = round2(1.0 + (recommendation.levelsGamma - 1.0) * 0.5)
            result.levelsWhite = round2(1.0 - (1.0 - recommendation.levelsWhite) * 0.5)

        case .natural:
            // "現實" tuning: brighter exposure (+0.25...+0.55 EV), slightly higher contrast (+0.12...+0.20),
            // lower vibrance (-0.10...-0.18), higher saturation (+0.12...+0.20), with SDR highlight protection.
            let headroomScale = stats.p95Luma < 0.78 ? 1.0 : 0.60
            result.exposure += isRAW ? (0.32 + 0.18 * headroomScale) : (0.26 + 0.12 * headroomScale)
            result.contrast += clamp(0.16 * contrastHeadroom, min: 0.12, max: 0.20)
            result.highlights += 0.05 * styleScale * highlightHeadroom
            result.shadows -= 0.05 * styleScale * shadowHeadroom
            result.vibrance -= isRAW ? 0.14 : 0.12
            result.saturation += isRAW ? 0.16 : 0.14
            result.clarity += 0.04 * styleScale

        case .leicaClassic:
            result.exposure += 0.04 * styleScale
            result.contrast += 0.10 * styleScale * contrastHeadroom
            result.highlights += 0.09 * styleScale * highlightHeadroom
            result.shadows -= 0.05 * styleScale * shadowHeadroom
            result.blacks -= 0.03 * styleScale
            result.temperatureShift += 110 * styleScale
            result.vibrance += 0.04 * styleScale
            result.saturation -= 0.06 * styleScale
            result.clarity += 0.10 * styleScale
            result.curvePoints = [
                CurvePoint(x: 0.0, y: 0.0),
                CurvePoint(x: 0.25, y: 0.24),
                CurvePoint(x: 0.50, y: 0.515),
                CurvePoint(x: 0.75, y: 0.765),
                CurvePoint(x: 1.0, y: 1.0)
            ]

        case .sonyCrisp:
            result.exposure += 0.07 * styleScale
            result.contrast += 0.06 * styleScale * contrastHeadroom
            result.highlights += 0.08 * styleScale * highlightHeadroom
            result.shadows -= 0.10 * styleScale * shadowHeadroom
            result.temperatureShift -= 85 * styleScale
            result.vibrance += 0.11 * styleScale
            result.saturation += 0.02 * styleScale
            result.clarity += 0.07 * styleScale

        case .fujiChrome:
            result.exposure += 0.04 * styleScale
            result.contrast += 0.08 * styleScale * contrastHeadroom
            result.highlights += 0.09 * styleScale * highlightHeadroom
            result.shadows -= 0.05 * styleScale * shadowHeadroom
            result.temperatureShift += 80 * styleScale
            result.tintShift -= 4 * styleScale
            result.vibrance -= 0.02 * styleScale
            result.saturation -= 0.08 * styleScale
            result.clarity += 0.07 * styleScale
            result.curvePoints = [
                CurvePoint(x: 0.0, y: isRAW ? 0.02 : 0.012),
                CurvePoint(x: 0.25, y: 0.25),
                CurvePoint(x: 0.50, y: 0.515),
                CurvePoint(x: 0.75, y: 0.765),
                CurvePoint(x: 1.0, y: isRAW ? 0.98 : 0.99)
            ]

        case .dramaticHDR:
            result.exposure += 0.04 * styleScale
            result.contrast += 0.04 * styleScale * contrastHeadroom
            result.highlights += 0.24 * styleScale * highlightHeadroom
            result.shadows -= 0.22 * styleScale * shadowHeadroom
            result.whites += 0.06 * styleScale
            result.vibrance += 0.09 * styleScale
            result.clarity += 0.12 * styleScale
            result.hdrHeadroom = max(result.hdrHeadroom, 3.5)

        case .blackAndWhite:
            // Adaptive high-micro-contrast monochrome: crisp tonal separation & classic B&W S-curve
            result.exposure += 0.04 * styleScale
            result.contrast += 0.14 * styleScale * contrastHeadroom
            result.highlights += 0.14 * styleScale * highlightHeadroom
            result.shadows -= 0.10 * styleScale * shadowHeadroom
            result.whites += 0.08 * styleScale
            result.blacks -= 0.08 * styleScale
            result.vibrance = 0.0
            result.saturation = -1.0
            result.clarity += 0.18 * styleScale
            result.sharpness = isRAW ? 0.45 : 0.32
            result.curvePoints = isRAW ? Self.bwRawCurve : Self.bwSDRCurve
        }

        // Clamp final parameters to valid UI slider ranges (with SDR highlight overexposure guard)
        if !hdrEnabled {
            if stats.p95Luma > 0.85 || stats.highlightClipFraction > 0.02 || stats.p98Luma > 0.92 {
                result.exposure = min(result.exposure, max(recommendation.exposure, 0.15))
                if stats.p95Luma > 0.88 || stats.highlightClipFraction > 0.025 {
                    result.exposure = min(result.exposure, 0.05)
                }
            } else if stats.contrastSpread > 0.78 && stats.p90Luma > 0.74 {
                result.exposure = min(result.exposure, max(recommendation.exposure, 0.15))
            }
            if stats.p90Luma > 0.68 {
                result.highlights = max(result.highlights, 0.25)
            }
            if stats.p95Luma > 0.82 || stats.highlightClipFraction > 0.02 {
                result.whites = min(result.whites, -0.08)
            } else {
                result.whites = min(result.whites, 0.05)
            }
            result.curvePoints = applySDRHighlightRollOff(to: result.curvePoints, stats: stats)
        }

        let maxExposure = hdrEnabled ? (isRAW ? 1.85 : 0.95) : (isRAW ? 1.05 : 0.60)
        result.exposure = round2(clamp(result.exposure, min: isRAW ? -1.5 : -0.95, max: maxExposure))
        result.contrast = round2(clamp(result.contrast, min: -0.5, max: 0.5))
        result.highlights = round2(clamp(result.highlights, min: -0.85, max: 0.85))
        result.shadows = round2(clamp(result.shadows, min: -0.85, max: 0.85))
        result.whites = round2(clamp(result.whites, min: -0.5, max: 0.5))
        result.blacks = round2(clamp(result.blacks, min: -0.5, max: 0.5))
        result.temperatureShift = round(clamp(result.temperatureShift, min: -1000, max: 1000))
        result.tintShift = round(clamp(result.tintShift, min: -40, max: 40))
        if look == .blackAndWhite {
            result.vibrance = 0.0
            result.saturation = -1.0
        } else {
            result.vibrance = round2(clamp(result.vibrance, min: -0.5, max: 0.5))
            result.saturation = round2(clamp(result.saturation, min: -0.5, max: 0.5))
        }
        result.clarity = round2(clamp(result.clarity, min: -0.4, max: 0.5))
        result.selectedLook = look

        let summary = "\(recommendation.rationale) → 疊加 \(look.rawValue)"
        return (result, summary)
    }

    // MARK: - Curves

    private static let vicRawCurve: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.22, y: 0.18),
        CurvePoint(x: 0.50, y: 0.47),
        CurvePoint(x: 0.77, y: 0.74),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    private static let vicSDRCurve: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.25, y: 0.235),
        CurvePoint(x: 0.50, y: 0.49),
        CurvePoint(x: 0.75, y: 0.74),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    private static let bwRawCurve: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.25, y: 0.21),
        CurvePoint(x: 0.50, y: 0.51),
        CurvePoint(x: 0.75, y: 0.79),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    private static let bwSDRCurve: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.25, y: 0.225),
        CurvePoint(x: 0.50, y: 0.505),
        CurvePoint(x: 0.75, y: 0.775),
        CurvePoint(x: 1.0, y: 1.0)
    ]

    // MARK: - Vision NPU Scene & Face Classification

    private static func detectVisionScene(
        linearImage: CIImage,
        context: CIContext,
        metadata: PhotoImporter.ExtractedMetadata?,
        medianLuma: Double
    ) -> (AdaptiveSceneKind, Bool) {
        let srgbCS = CGColorSpace(name: CGColorSpace.sRGB)!
        let extent = linearImage.extent.integral
        var hasFaces = false
        var detectedScene: AdaptiveSceneKind?

        if let cgImage = context.createCGImage(
            linearImage,
            from: extent,
            format: .RGBA8,
            colorSpace: srgbCS
        ) {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let faceReq = VNDetectFaceRectanglesRequest()
            let classifyReq = VNClassifyImageRequest()
            do {
                try handler.perform([faceReq, classifyReq])
                if let faces = faceReq.results, !faces.isEmpty {
                    hasFaces = true
                    detectedScene = .portrait
                }
                if detectedScene == nil, let observations = classifyReq.results {
                    let topLabels = observations
                        .prefix(12)
                        .filter { $0.confidence >= 0.18 }
                        .map { $0.identifier.lowercased() }

                    if topLabels.contains(where: { $0.contains("food") || $0.contains("meal") || $0.contains("dish") || $0.contains("cuisine") || $0.contains("dessert") }) {
                        detectedScene = .food
                    } else if topLabels.contains(where: { $0.contains("night") || $0.contains("fireworks") || $0.contains("aurora") }) {
                        detectedScene = .night
                    } else if topLabels.contains(where: { $0.contains("portrait") || $0.contains("people") || $0.contains("person") || $0.contains("crowd") }) {
                        detectedScene = .portrait
                    } else if topLabels.contains(where: { $0.contains("landscape") || $0.contains("mountain") || $0.contains("sky") || $0.contains("ocean") || $0.contains("forest") || $0.contains("beach") || $0.contains("outdoor") }) {
                        detectedScene = .landscape
                    } else if topLabels.contains(where: { $0.contains("indoor") || $0.contains("room") || $0.contains("interior") || $0.contains("stage") }) {
                        detectedScene = .indoor
                    }
                }
            } catch {
                // Gracefully fall back to EXIF / luminance heuristics
            }
        }

        // Refine with EXIF EV100 / ISO if Vision didn't give a strong match or for low-light override
        if let meta = metadata {
            let iso = meta.iso ?? 0
            let ev100 = computeEV100(from: meta)
            if iso >= 3200 || (ev100 != nil && ev100! < 5.5) {
                if !hasFaces {
                    return (.night, false)
                }
            } else if detectedScene == nil, let ev100 {
                return (ev100 >= 10.5 ? .landscape : .indoor, hasFaces)
            }
        }

        if let detectedScene {
            return (detectedScene, hasFaces)
        }
        if medianLuma < 0.18 {
            return (.night, hasFaces)
        }
        return (.general, hasFaces)
    }

    // MARK: - Helpers

    private static func applySDRHighlightRollOff(
        to points: [CurvePoint],
        stats: ImageAnalysisStats
    ) -> [CurvePoint] {
        guard points.count >= 5 else { return points }
        let p90Pressure = max(0.0, (stats.p90Luma - 0.68) * 1.6)
        let p95Pressure = max(0.0, (stats.p95Luma - 0.78) * 2.2)
        let clipPressure = stats.highlightClipFraction * 2.0
        let pressure = clamp(max(p90Pressure, p95Pressure) + clipPressure, min: 0.0, max: 1.0)
        guard pressure > 0.04 else { return points }

        var rolled = points
        // Soften 75% shoulder (point3) and 100% white ceiling (point4) to prevent hard SDR clipping
        let targetShoulderY = rolled[3].x - (0.015 + 0.03 * pressure)
        rolled[3] = CurvePoint(x: rolled[3].x, y: min(rolled[3].y, targetShoulderY))
        let targetWhiteY = 1.0 - (0.015 + 0.035 * pressure)
        rolled[4] = CurvePoint(x: rolled[4].x, y: min(rolled[4].y, targetWhiteY))
        return rolled
    }

    private static func buildRationale(
        stats: ImageAnalysisStats,
        traits: [String],
        exposure: Double,
        contrast: Double,
        highlights: Double,
        shadows: Double,
        temp: Double,
        vibrance: Double,
        hdrEnabled: Bool,
        learnedSamples: Int = 0
    ) -> String {
        var parts: [String] = []
        if abs(exposure) >= 0.05 {
            parts.append(String(format: "曝光 %+.2f EV", exposure))
        }
        if abs(contrast) >= 0.05 {
            parts.append(String(format: "對比 %+.2f", contrast))
        }
        if highlights >= 0.06 {
            parts.append(String(format: "亮部回收 %+.2f", highlights))
        } else if highlights <= -0.05 {
            parts.append(String(format: "亮部提亮 %+.2f", highlights))
        }
        if shadows <= -0.06 {
            parts.append(String(format: "暗部提亮 %+.2f", shadows))
        } else if shadows >= 0.06 {
            parts.append(String(format: "暗部加深 %+.2f", shadows))
        }
        if abs(temp) >= 35 {
            parts.append(String(format: "色溫 %+.0fK", temp))
        }
        if abs(vibrance) >= 0.06 {
            parts.append(String(format: "鮮豔 %+.2f", vibrance))
        }
        let traitSummary = traits.isEmpty
            ? "\(stats.sourceKind.displayLabel)・\(stats.scene.displayLabel)"
            : traits.prefix(3).joined(separator: "/")
        let detail = parts.isEmpty ? "色階已均衡" : parts.joined(separator: "、")
        let modeTag = hdrEnabled ? "(HDR)" : "(SDR 防過曝)"
        let learnedTag = learnedSamples > 0 ? "・已融入 \(learnedSamples) 張個人偏好" : ""
        return "AI 建議 \(modeTag)：\(traitSummary) → \(detail)\(learnedTag)"
    }

    private static func linearToSRGB(_ v: Float) -> Float {
        if v <= 0.0 { return 0.0 }
        if v <= 0.0031308 { return v * 12.92 }
        return 1.055 * powf(v, 1.0 / 2.4) - 0.055
    }

    private static func computeEV100(from meta: PhotoImporter.ExtractedMetadata) -> Double? {
        guard let aperture = meta.aperture, aperture > 0,
              let shutterStr = meta.shutterSpeed,
              let shutterSeconds = parseShutterSeconds(shutterStr), shutterSeconds > 0,
              let iso = meta.iso, iso > 0 else {
            return nil
        }
        return log2((aperture * aperture) / shutterSeconds) - log2(Double(iso) / 100.0)
    }

    private static func parseShutterSeconds(_ raw: String) -> Double? {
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

    private static func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, v))
    }

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }
}
