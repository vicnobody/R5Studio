import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// One-step Diffusion Transformer Super-Resolution powered by ByteDance SeedVR2-3B (Apple Silicon MLX via mflux).
/// Replaces 2021 GAN-based Real-ESRGAN for photorealistic micro-textures without plastic over-sharpening.
public final class SeedVR2UpscalerEngine: @unchecked Sendable {
    public static let shared = SeedVR2UpscalerEngine()

    public static let defaultModelName = "seedvr2-3b"
    private let lock = NSLock()
    private var activeProcess: Process?
    private var ciContext: CIContext { ImagePipeline.shared.context }

    private init() {}

    public static var executableURL: URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [URL] = [
            home.appendingPathComponent(".gemini/antigravity/scratch/qwen-image-2.1-ane/.venv/bin/mflux-upscale-seedvr2"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .deletingLastPathComponent()
                .appendingPathComponent("qwen-image-2.1-ane/.venv/bin/mflux-upscale-seedvr2"),
            URL(fileURLWithPath: "/opt/homebrew/bin/mflux-upscale-seedvr2"),
            URL(fileURLWithPath: "/usr/local/bin/mflux-upscale-seedvr2"),
            home.appendingPathComponent(".local/bin/mflux-upscale-seedvr2")
        ]
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    public static var isCLIInstalled: Bool {
        executableURL != nil
    }

    /// Checks whether SeedVR2-3B weights are already downloaded in the local HuggingFace cache.
    /// Prevents interactive healing strokes from silently stalling for minutes downloading multi-GB weights.
    public static var isModelCached: Bool {
        let fm = FileManager.default
        let hubDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: hubDir, includingPropertiesForKeys: nil) else {
            return false
        }
        for dir in entries {
            let name = dir.lastPathComponent.lowercased()
            guard name.contains("seedvr2") else { continue }
            let snapshots = dir.appendingPathComponent("snapshots", isDirectory: true)
            guard let revs = try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil) else { continue }
            for rev in revs {
                if let files = try? fm.contentsOfDirectory(at: rev, includingPropertiesForKeys: nil),
                   files.contains(where: { $0.pathExtension == "safetensors" || $0.lastPathComponent == "config.json" }) {
                    return true
                }
            }
        }
        return false
    }

    public static var isAvailable: Bool {
        isCLIInstalled && isModelCached
    }

    public func cancelActiveProcess() {
        let proc: Process? = lock.withLock {
            let p = activeProcess
            activeProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    /// Runs SeedVR2-3B (4-bit MLX one-step DiT) to upscale `cgImage`, then resizes via Lanczos
    /// to the exact `targetSize` (e.g. original cropped ROI pixel dimensions).
    public func upscalePatch(_ cgImage: CGImage, targetSize: CGSize, quantBits: Int = 4) -> CGImage? {
        guard Self.isAvailable, let binURL = Self.executableURL else { return nil }
        let targetW = max(1, min(4096, Int(targetSize.width.rounded())))
        let targetH = max(1, min(4096, Int(targetSize.height.rounded())))
        guard targetW > cgImage.width || targetH > cgImage.height else { return nil }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vividstudio_seedvr2_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let inPNG = tempDir.appendingPathComponent("in.png")
        let outPNG = tempDir.appendingPathComponent("out.png")
        guard let dest = CGImageDestinationCreateWithURL(inPNG as CFURL, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }

        // SeedVR2 --resolution targets the shortest edge; cap at 1024 (2x of 512px FLUX/Qwen ROI) for fast interactive latency
        let desiredShort = max(cgImage.width, min(1024, min(targetW, targetH)))
        let memGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)).rounded())
        let cacheGB = memGB <= 24 ? "6" : "10"

        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = [
            "--model", Self.defaultModelName,
            "--quantize", "\(quantBits)",
            "--image-path", inPNG.path,
            "--resolution", "\(desiredShort)",
            "--seed", "42",
            "--mlx-cache-limit-gb", cacheGB,
            "--no-exif",
            "--output", outPNG.path
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        lock.withLock { activeProcess = proc }
        defer {
            lock.withLock {
                if activeProcess === proc { activeProcess = nil }
            }
        }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return nil
        }

        guard proc.terminationStatus == 0,
              let src = CGImageSourceCreateWithURL(outPNG as CFURL, nil),
              let upscaledCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        if upscaledCG.width == targetW && upscaledCG.height == targetH {
            return upscaledCG
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let srcCI = CIImage(cgImage: upscaledCG)
        let ext = srcCI.extent
        let scaleX = CGFloat(targetW) / max(1.0, ext.width)
        let scaleY = CGFloat(targetH) / max(1.0, ext.height)
        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let normalizedCI = srcCI.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        let resizedCI: CIImage
        if abs(scaleX - scaleY) < 0.005, let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(normalizedCI, forKey: kCIInputImageKey)
            lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
            lanczos.setValue(scaleX / max(1e-6, scaleY), forKey: kCIInputAspectRatioKey)
            resizedCI = (lanczos.outputImage ?? normalizedCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY)))
                .cropped(to: targetRect)
        } else {
            resizedCI = normalizedCI
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                .cropped(to: targetRect)
        }
        return ciContext.createCGImage(resizedCI, from: targetRect, format: .RGBA8, colorSpace: srgb)
    }
}
