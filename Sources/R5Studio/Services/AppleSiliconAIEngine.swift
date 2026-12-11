import AppKit
import CoreImage
import CoreML
import CryptoKit
import Foundation
import Vision

public enum AIStylePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case kodakPortra = "kodak_portra"
    case fujiVelvia = "fuji_velvia"
    case leicaMono = "leica_mono"
    case cinematicTealOrange = "cinematic_teal_orange"
    case tokyoNight = "tokyo_night"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .kodakPortra: return "Kodak Portra"
        case .fujiVelvia: return "Fuji Velvia"
        case .leicaMono: return "Leica Mono"
        case .cinematicTealOrange: return "Teal & Orange"
        case .tokyoNight: return "Tokyo Night"
        }
    }
}

public final class AppleSiliconAIEngine: @unchecked Sendable {
    public static let shared = AppleSiliconAIEngine()

    /// Default Core ML configuration targeting CPU + GPU + Apple Neural Engine (NPU).
    public static var preferredComputeConfig: MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        return config
    }

    public let modelsDirectory: URL
    public let pythonExecutable: URL
    public let runnerScript: URL

    private let ciContext: CIContext
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let resultCache = NSCache<NSString, CIImage>()
    private let runnerSemaphore = DispatchSemaphore(value: 1)

    private init() {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/R5Studio/Models", isDirectory: true)
        self.modelsDirectory = appSupport
        self.pythonExecutable = appSupport.appendingPathComponent(".venv/bin/python")
        self.runnerScript = appSupport.appendingPathComponent("r5_ai_runner.py")

        let options: [CIContextOption: Any] = [
            .useSoftwareRenderer: false,
            .highQualityDownsample: true
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
        self.resultCache.countLimit = 48
    }

    public var isLocalAIRunnerAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: pythonExecutable.path)
            && FileManager.default.fileExists(atPath: runnerScript.path)
    }

    public func clearCache() {
        resultCache.removeAllObjects()
    }

    // MARK: - 1. SAM & Apple Vision Segmentation

    /// Uses Apple Vision (runs on M1/M4 Neural Engine) to detect people in the image
    /// and returns a normalized bounding box in SwiftUI top-left coordinates [0...1].
    public func detectPersonBoundingBox(in nsImage: NSImage) async -> CGRect? {
        guard let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        return await Task.detached(priority: .userInitiated) {
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                guard let first = request.results?.first else { return nil }
                // Vision boundingBox has origin at bottom-left; flip Y to SwiftUI top-left
                let vb = first.boundingBox
                return CGRect(
                    x: vb.origin.x,
                    y: 1.0 - (vb.origin.y + vb.height),
                    width: vb.width,
                    height: vb.height
                )
            } catch {
                return nil
            }
        }.value
    }

    /// Runs SlimSAM-uniform-50 on Apple Silicon MPS to produce a grayscale subject mask
    /// aligned to `image.extent`. `box` and `points` use normalized top-left [0...1] coordinates.
    public func segmentSubjectMask(
        in image: CIImage,
        box: CGRect? = nil,
        points: [CGPoint]? = nil,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return nil }

        let key = makeCacheKey(
            op: "segment",
            base: cacheKey,
            params: [
                box.map { String(format: "%.4f,%.4f,%.4f,%.4f", $0.origin.x, $0.origin.y, $0.width, $0.height) } ?? "none",
                points.map { $0.map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: ";") } ?? "none",
                "\(Int(ext.width))x\(Int(ext.height))"
            ]
        )
        if let cached = resultCache.object(forKey: key) {
            return alignOutput(cached, to: ext)
        }

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.png")
        let outputURL = workDir.appendingPathComponent("mask.png")
        guard writePNG(image, to: inputURL) else { return nil }

        var args = ["segment", "--input", inputURL.path, "--output", outputURL.path]
        if let box {
            args.append(contentsOf: [
                "--box",
                String(format: "%.6f,%.6f,%.6f,%.6f", box.origin.x, box.origin.y, box.width, box.height)
            ])
        }
        if let points, !points.isEmpty {
            let pts = points.map { String(format: "%.6f,%.6f", $0.x, $0.y) }.joined(separator: ";")
            args.append(contentsOf: ["--points", pts])
        }

        guard runRunner(arguments: args, timeoutSeconds: 45),
              let maskCI = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let aligned = alignOutput(maskCI, to: ext)
        resultCache.setObject(aligned, forKey: key)
        return aligned
    }

    public func segmentSubjectMask(
        in nsImage: NSImage,
        box: CGRect? = nil,
        points: [CGPoint]? = nil
    ) async -> NSImage? {
        guard let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let ciImage = CIImage(cgImage: cgImage)
        return await Task.detached(priority: .userInitiated) { [self] in
            guard let maskCI = self.segmentSubjectMask(in: ciImage, box: box, points: points),
                  let outCG = self.ciContext.createCGImage(maskCI, from: maskCI.extent) else {
                return nil
            }
            return NSImage(cgImage: outCG, size: nsImage.size)
        }.value
    }

    // MARK: - 2. Generative Inpainting (LaMa big-lama.pt)

    /// Runs local LaMa generative inpainting on the masked region (white = remove, black = keep)
    /// and composites the inpainted pixels back onto the original image with a soft edge.
    public func inpaint(
        image: CIImage,
        mask: CIImage,
        maxDim: Int = 512,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return nil }

        let key = makeCacheKey(
            op: "inpaint",
            base: cacheKey,
            params: ["\(maxDim)", "\(Int(ext.width))x\(Int(ext.height))"]
        )
        if let cached = resultCache.object(forKey: key) {
            return alignOutput(cached, to: ext)
        }

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.png")
        let maskURL = workDir.appendingPathComponent("mask.png")
        let outputURL = workDir.appendingPathComponent("output.png")

        guard writePNG(image, to: inputURL),
              writePNG(mask.cropped(to: ext), to: maskURL) else {
            return nil
        }

        let args = [
            "inpaint",
            "--input", inputURL.path,
            "--mask", maskURL.path,
            "--output", outputURL.path,
            "--max-dim", "\(maxDim)"
        ]
        guard runRunner(arguments: args, timeoutSeconds: 60),
              let inpaintedRaw = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let inpaintedAligned = alignOutput(inpaintedRaw, to: ext)
        let featheredMask = mask
            .cropped(to: ext)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5])
            .cropped(to: ext)

        let blended = inpaintedAligned.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: featheredMask
        ]).cropped(to: ext)

        resultCache.setObject(blended, forKey: key)
        return blended
    }

    // MARK: - 3. AI Denoise (SCUNet MPS)

    /// Runs SCUNet blind real-world AI denoising on Apple Silicon MPS.
    public func denoise(
        image: CIImage,
        strength: Double,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return nil }

        let clampedStrength = max(0.0, min(1.0, strength))
        let key = makeCacheKey(
            op: "denoise",
            base: cacheKey,
            params: [String(format: "%.3f", clampedStrength), "\(Int(ext.width))x\(Int(ext.height))"]
        )
        if let cached = resultCache.object(forKey: key) {
            return alignOutput(cached, to: ext)
        }

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.png")
        let outputURL = workDir.appendingPathComponent("output.png")
        guard writePNG(image, to: inputURL) else { return nil }

        let args = [
            "denoise",
            "--input", inputURL.path,
            "--output", outputURL.path,
            "--strength", String(format: "%.3f", clampedStrength),
            "--tile-size", "384"
        ]
        guard runRunner(arguments: args, timeoutSeconds: 240),
              let denoisedRaw = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let aligned = alignOutput(denoisedRaw, to: ext)
        resultCache.setObject(aligned, forKey: key)
        return aligned
    }

    // MARK: - 4. AI Outpainting (LaMa Border Synthesis)

    /// Expands the canvas by `paddingFraction` on each side and uses LaMa generative inpainting
    /// to synthesize natural border extensions while preserving the original center pixels.
    public func outpaint(
        image: CIImage,
        paddingFraction: Double,
        maxDim: Int = 512,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8, paddingFraction > 0.005 else { return nil }

        let key = makeCacheKey(
            op: "outpaint",
            base: cacheKey,
            params: [String(format: "%.4f", paddingFraction), "\(maxDim)", "\(Int(ext.width))x\(Int(ext.height))"]
        )
        if let cached = resultCache.object(forKey: key) {
            return cached
        }

        let padX = max(4.0, (ext.width * paddingFraction).rounded())
        let padY = max(4.0, (ext.height * paddingFraction).rounded())
        let expanded = CGRect(
            x: ext.minX - padX,
            y: ext.minY - padY,
            width: ext.width + padX * 2,
            height: ext.height + padY * 2
        )

        // Provide edge-clamped context in the border and mark border as white in the mask
        let borderSeed = image
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 14.0])
            .cropped(to: expanded)
        let paddedCanvas = image.composited(over: borderSeed).cropped(to: expanded)

        let whiteBorder = CIImage(color: .white).cropped(to: expanded)
        let blackCenter = CIImage(color: .black).cropped(to: ext)
        let outpaintMask = blackCenter.composited(over: whiteBorder).cropped(to: expanded)

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("padded.png")
        let maskURL = workDir.appendingPathComponent("mask.png")
        let outputURL = workDir.appendingPathComponent("outpaint.png")

        guard writePNG(paddedCanvas, to: inputURL),
              writePNG(outpaintMask, to: maskURL) else {
            return nil
        }

        let args = [
            "inpaint",
            "--input", inputURL.path,
            "--mask", maskURL.path,
            "--output", outputURL.path,
            "--max-dim", "\(maxDim)"
        ]
        guard runRunner(arguments: args, timeoutSeconds: 60),
              let outpaintedRaw = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let alignedOutpaint = alignOutput(outpaintedRaw, to: expanded)
        let composited = image.composited(over: alignedOutpaint).cropped(to: expanded)
        let normalized = composited.transformed(by: CGAffineTransform(
            translationX: -expanded.origin.x,
            y: -expanded.origin.y
        ))

        resultCache.setObject(normalized, forKey: key)
        return normalized
    }

    // MARK: - 5. AI Master Camera Style Transfer (AdaIN MPS)

    /// Applies AdaIN neural camera style transfer on Apple Silicon MPS.
    public func applyStyleTransfer(
        image: CIImage,
        preset: AIStylePreset,
        alpha: Double = 0.45,
        preserveColor: Bool = false,
        maxDim: Int = 768,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return nil }

        let clampedAlpha = max(0.0, min(1.0, alpha))
        let key = makeCacheKey(
            op: "style",
            base: cacheKey,
            params: [
                preset.rawValue,
                String(format: "%.3f", clampedAlpha),
                "\(preserveColor)",
                "\(maxDim)",
                "\(Int(ext.width))x\(Int(ext.height))"
            ]
        )
        if let cached = resultCache.object(forKey: key) {
            return alignOutput(cached, to: ext)
        }

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.png")
        let outputURL = workDir.appendingPathComponent("styled.png")
        guard writePNG(image, to: inputURL) else { return nil }

        var args = [
            "style",
            "--input", inputURL.path,
            "--output", outputURL.path,
            "--style-preset", preset.rawValue,
            "--alpha", String(format: "%.3f", clampedAlpha),
            "--max-dim", "\(maxDim)"
        ]
        if preserveColor {
            args.append("--preserve-color")
        }

        guard runRunner(arguments: args, timeoutSeconds: 45),
              let styledRaw = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let aligned = alignOutput(styledRaw, to: ext)
        resultCache.setObject(aligned, forKey: key)
        return aligned
    }

    public func applyStyleTransfer(
        to nsImage: NSImage,
        preset: AIStylePreset,
        alpha: Double = 0.45,
        preserveColor: Bool = false
    ) async -> NSImage? {
        guard let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let ciImage = CIImage(cgImage: cgImage)
        return await Task.detached(priority: .userInitiated) { [self] in
            guard let styled = self.applyStyleTransfer(
                image: ciImage,
                preset: preset,
                alpha: alpha,
                preserveColor: preserveColor
            ),
            let outCG = self.ciContext.createCGImage(styled, from: styled.extent) else {
                return nil
            }
            return NSImage(cgImage: outCG, size: nsImage.size)
        }.value
    }

    // MARK: - Helpers

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("R5StudioAI_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCacheKey(op: String, base: String?, params: [String]) -> NSString {
        let raw = ([op, base ?? "ephemeral"] + params).joined(separator: "|")
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return hex as NSString
    }

    private func writePNG(_ image: CIImage, to url: URL) -> Bool {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return false }
        let normalized = image.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
        do {
            try ciContext.writePNGRepresentation(
                of: normalized,
                to: url,
                format: .RGBA8,
                colorSpace: srgbColorSpace,
                options: [:]
            )
            return true
        } catch {
            return false
        }
    }

    private func alignOutput(_ output: CIImage, to targetExtent: CGRect) -> CIImage {
        let outExt = output.extent
        guard outExt.width > 0, outExt.height > 0 else { return output }

        var result = output.transformed(by: CGAffineTransform(
            translationX: -outExt.origin.x,
            y: -outExt.origin.y
        ))

        if abs(outExt.width - targetExtent.width) > 0.5 || abs(outExt.height - targetExtent.height) > 0.5 {
            let sx = targetExtent.width / outExt.width
            let sy = targetExtent.height / outExt.height
            result = result.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }

        if targetExtent.origin != .zero {
            result = result.transformed(by: CGAffineTransform(
                translationX: targetExtent.origin.x,
                y: targetExtent.origin.y
            ))
        }
        return result.cropped(to: targetExtent)
    }

    private func runRunner(arguments: [String], timeoutSeconds: TimeInterval) -> Bool {
        runnerSemaphore.wait()
        defer { runnerSemaphore.signal() }

        let process = Process()
        process.executableURL = pythonExecutable
        process.arguments = [runnerScript.path] + arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            semaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return false
        }

        if semaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            return false
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
              (json["ok"] as? Bool) == true else {
            return false
        }
        return true
    }
}
