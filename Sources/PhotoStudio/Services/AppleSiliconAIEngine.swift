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
            .appendingPathComponent("Library/Application Support/PhotoStudio/Models", isDirectory: true)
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

    public var isGenerativeInpaintAvailable: Bool {
        isLocalAIRunnerAvailable
    }

    public var isGenerativeOutpaintAvailable: Bool {
        isLocalAIRunnerAvailable
    }

    public var isVicLUTAvailable: Bool {
        VicLUTEngine.shared.isAvailable
    }

    public var isSuperResModelAvailable: Bool {
        guard let spec = ModelRegistry.model(for: "realesrgan-x4-coreml") else {
            return false
        }
        let primary = modelsDirectory.appendingPathComponent(spec.fileName)
        if isNonEmptyDirectoryOrFile(at: primary) {
            return true
        }
        if spec.fileName.hasSuffix(".mlpackage") {
            let compiled = String(spec.fileName.dropLast(".mlpackage".count)) + ".mlmodelc"
            let compiledURL = modelsDirectory.appendingPathComponent(compiled)
            if isNonEmptyDirectoryOrFile(at: compiledURL) {
                return true
            }
        }
        return false
    }

    private func isNonEmptyDirectoryOrFile(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        if !isDir.boolValue {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size >= 1024
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                totalSize += Int64(values?.fileSize ?? 0)
                if totalSize >= 1024 { return true }
            }
        }
        return false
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

    // MARK: - 2. Three-Tier Inpainting (Fast / Fine / Generative + Crop-and-Stitch)

    /// Runs local inpainting on the masked region (white = remove, black = keep) using the
    /// requested `InpaintTier`, with crop-and-stitch around the mask and a 10px feathered
    /// Gaussian blend so pixels outside the mask remain 100% untouched.
    public func inpaint(
        image: CIImage,
        mask: CIImage,
        tier: InpaintTier = .fine,
        prompt: String = "",
        seed: Int = 0,
        maxDim: Int? = nil,
        cacheKey: String? = nil
    ) -> CIImage? {
        guard isLocalAIRunnerAvailable else { return nil }
        let ext = image.extent
        guard ext.width > 8, ext.height > 8 else { return nil }

        let effectiveMaxDim = maxDim ?? (tier == .fast ? 512 : 1024)
        let tierArg: String
        switch tier {
        case .fast: tierArg = "fast"
        case .fine: tierArg = "fine"
        case .generative: tierArg = "generative"
        }

        let key = makeCacheKey(
            op: "inpaint",
            base: cacheKey,
            params: [
                tierArg,
                prompt,
                "\(seed)",
                "\(effectiveMaxDim)",
                "\(Int(ext.width))x\(Int(ext.height))"
            ]
        )
        if let cached = resultCache.object(forKey: key) {
            return alignOutput(cached, to: ext)
        }

        if tier == .generative {
            MLXModelLifecycle.shared.activateModelSync(MLXModelLifecycle.LargeModelID.fluxFill)
        }

        // Crop-and-stitch: isolate the mask bounding box + context padding when possible
        let maskBounds = computeMaskBoundingBox(mask: mask, in: ext)
        guard let maskBounds else {
            return image
        }
        let pad = max(96.0, min(ext.width, ext.height) * 0.15)
        let paddedCrop = maskBounds.insetBy(dx: -pad, dy: -pad).intersection(ext).integral
        let useCrop = paddedCrop.width >= 32 && paddedCrop.height >= 32
            && (paddedCrop.width * paddedCrop.height) < (ext.width * ext.height * 0.85)
        let workExtent = useCrop ? paddedCrop : ext
        let workImage = useCrop ? image.cropped(to: workExtent) : image
        let workMask = mask.cropped(to: workExtent)

        let workDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.png")
        let maskURL = workDir.appendingPathComponent("mask.png")
        let outputURL = workDir.appendingPathComponent("output.png")

        guard writePNG(workImage, to: inputURL),
              writePNG(workMask, to: maskURL) else {
            return nil
        }

        var args = [
            "inpaint",
            "--input", inputURL.path,
            "--mask", maskURL.path,
            "--output", outputURL.path,
            "--max-dim", "\(effectiveMaxDim)",
            "--tier", tierArg
        ]
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            args.append(contentsOf: ["--prompt", trimmedPrompt])
        }
        if seed != 0 {
            args.append(contentsOf: ["--seed", "\(seed)"])
        }

        let timeout: TimeInterval = (tier == .generative) ? 180 : 60
        guard runRunner(arguments: args, timeoutSeconds: timeout),
              let inpaintedRaw = CIImage(contentsOf: outputURL) else {
            return nil
        }

        let inpaintedAligned = alignOutput(inpaintedRaw, to: workExtent)

        // 10px feathered Gaussian mask blend so pixels outside the mask stay 100% untouched
        let featherRadius: Double = 10.0
        let featheredMask = workMask
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: featherRadius])
            .cropped(to: workExtent)

        let blended = inpaintedAligned.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: featheredMask
        ]).cropped(to: ext)

        resultCache.setObject(blended, forKey: key)
        return blended
    }

    private func computeMaskBoundingBox(mask: CIImage, in extent: CGRect) -> CGRect? {
        let sampleW = min(256, max(16, Int(extent.width)))
        let sampleH = min(256, max(16, Int(extent.height)))
        let scaleX = CGFloat(sampleW) / extent.width
        let scaleY = CGFloat(sampleH) / extent.height
        let normalized = mask
            .cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        var buffer = [UInt8](repeating: 0, count: sampleW * sampleH)
        ciContext.render(
            normalized,
            toBitmap: &buffer,
            rowBytes: sampleW,
            bounds: CGRect(x: 0, y: 0, width: sampleW, height: sampleH),
            format: .L8,
            colorSpace: nil
        )

        var minX = sampleW
        var minY = sampleH
        var maxX = -1
        var maxY = -1
        for y in 0..<sampleH {
            let rowOffset = y * sampleW
            for x in 0..<sampleW {
                if buffer[rowOffset + x] > 4 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }
        // Bitmap row 0 is top in CIContext.render? Map back conservatively
        let rx = extent.minX + (CGFloat(minX) / CGFloat(sampleW)) * extent.width
        let rw = (CGFloat(maxX - minX + 1) / CGFloat(sampleW)) * extent.width
        // Flip Y for Core Image bottom-left origin
        let ry = extent.minY + (CGFloat(sampleH - 1 - maxY) / CGFloat(sampleH)) * extent.height
        let rh = (CGFloat(maxY - minY + 1) / CGFloat(sampleH)) * extent.height
        return CGRect(x: rx, y: ry, width: rw, height: rh).intersection(extent)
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
            .appendingPathComponent("PhotoStudioAI_\(UUID().uuidString)", isDirectory: true)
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
