import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import ImageIO

public enum ResidentGenerativeEngine: String, CaseIterable, Identifiable, Sendable {
    case flux2 = "flux2"
    case qwen = "qwen"

    public static let userDefaultsKey = "VividStudio.residentGenerativeEngine"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .flux2: return "FLUX.2-klein-4B (預設)"
        case .qwen: return "Qwen-Image-2.1-Turbo"
        }
    }

    public static var current: ResidentGenerativeEngine {
        get {
            if let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
               let value = ResidentGenerativeEngine(rawValue: raw) {
                return value
            }
            return .flux2
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: userDefaultsKey)
        }
    }
}

public struct Flux2DebugSnapshot: Sendable {
    public let strokeID: UUID
    public let roiInput: CGImage
    public let maskImage: CGImage
    public let flux2RawOutput: CGImage
    public let colorMatchedOutput: CGImage
    public let finalComposited: CGImage
    public let finalStyledComposite: CGImage?
    public let appliedStyleSummary: String
    public let roiPixelSize: CGSize
    public let workResolution: Int
    public let outputPixelSize: CGSize
    public let roiScale: Double
    public let steps: Int
    public let seed: UInt32
    public let quantBits: Int
    public let prompt: String
    public let upscalerUsed: String
    public let borderMatchSummary: String
    public let elapsedSeconds: Double

    public func withStyledComposite(_ cg: CGImage?, summary: String) -> Flux2DebugSnapshot {
        Flux2DebugSnapshot(
            strokeID: strokeID,
            roiInput: roiInput,
            maskImage: maskImage,
            flux2RawOutput: flux2RawOutput,
            colorMatchedOutput: colorMatchedOutput,
            finalComposited: finalComposited,
            finalStyledComposite: cg,
            appliedStyleSummary: summary,
            roiPixelSize: roiPixelSize,
            workResolution: workResolution,
            outputPixelSize: outputPixelSize,
            roiScale: roiScale,
            steps: steps,
            seed: seed,
            quantBits: quantBits,
            prompt: prompt,
            upscalerUsed: upscalerUsed,
            borderMatchSummary: borderMatchSummary,
            elapsedSeconds: elapsedSeconds
        )
    }
}

/// FLUX.2-klein-4B (Black Forest Labs, Apache 2.0) 4-step MMDiT editing & object-removal engine on Apple Silicon MLX.
/// Uses `mflux-generate-flux2-edit --model flux2-klein-4b --quantize 4` (Qwen3-4B text encoder, native Chinese & English).
/// Runs cleanly on 16GB M4 (~8-14s) and 32GB M1 Max (~3-6s) with SeedVR2-3B 1-step DiT upscaling & persistent disk cache.
public final class Flux2InpaintingEngine: @unchecked Sendable {
    public static let shared = Flux2InpaintingEngine()

    public static let defaultModelName = "flux2-klein-4b"
    public static let defaultRemovalPrompt = "Remove the noisy patch in the center and seamlessly reconstruct the surrounding background with identical texture, pattern, grain, lighting, and exact focus softness of the adjacent pixels."

    private final class CachedFlux2Patch: NSObject {
        let cgImage: CGImage
        let normalizedCIROIRect: CGRect

        init(cgImage: CGImage, normalizedCIROIRect: CGRect) {
            self.cgImage = cgImage
            self.normalizedCIROIRect = normalizedCIROIRect
        }
    }

    private struct DiskPatchMeta: Codable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private let lock = NSLock()
    private let workerIOQueue = DispatchQueue(label: "com.vividstudio.flux2.resident.io", qos: .userInitiated)
    private let patchCache = NSCache<NSString, CachedFlux2Patch>()
    private var _latestDebugSnapshot: Flux2DebugSnapshot?
    private var activeProcess: Process?
    private var residentProcess: Process?
    private var residentStdin: FileHandle?
    private var residentStdout: FileHandle?
    private var residentReadBuffer = Data()
    private var _isResidentLoaded = false
    private var _isResidentLoading = false
    private var _residentActiveGB: Double = 0.0
    private var ciContext: CIContext { ImagePipeline.shared.context }

    public var isResidentLoaded: Bool {
        lock.withLock { _isResidentLoaded && (residentProcess?.isRunning == true) }
    }

    public var isResidentLoading: Bool {
        lock.withLock { _isResidentLoading }
    }

    public var residentActiveGB: Double {
        lock.withLock { _residentActiveGB }
    }

    public var residentStatusSummary: String {
        lock.withLock {
            if _isResidentLoaded && (residentProcess?.isRunning == true) {
                if _residentActiveGB > 0.1 {
                    return String(format: "已常駐記憶體 ⚡ (%.1f GB)", _residentActiveGB)
                }
                return "已常駐記憶體 ⚡"
            }
            if _isResidentLoading {
                return "正在背景預載 FLUX.2-klein-4B..."
            }
            return Self.isModelCached ? "待命（將於背景自動預載）" : "尚未下載模型權重"
        }
    }

    public static var pythonExecutableURL: URL? {
        guard let bin = executableURL else { return nil }
        let py = bin.deletingLastPathComponent().appendingPathComponent("python")
        return FileManager.default.isExecutableFile(atPath: py.path) ? py : nil
    }

    private static var residentWorkerScriptURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("flux2_resident_worker.py")
    }

    private static let residentWorkerPythonSource: String = #"""
import argparse
import json
import os
import sys
import time

protocol_out = os.fdopen(os.dup(sys.stdout.fileno()), "w", buffering=1)
sys.stdout = sys.stderr

import mlx.core as mx
from mflux.models.common.config.model_config import ModelConfig
from mflux.models.flux2.variants.edit.flux2_klein_edit import Flux2KleinEdit


def emit(obj):
    protocol_out.write(json.dumps(obj, ensure_ascii=False) + "\n")
    protocol_out.flush()


class _StepCallback:
    def __init__(self, total_steps):
        self.total_steps = max(1, int(total_steps))

    def call_in_loop(self, t, seed, prompt, latents, config, time_steps):
        try:
            idx = int(t) + 1
        except Exception:
            idx = 1
        emit({"type": "progress", "step": min(idx, self.total_steps), "total": self.total_steps})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--quantize", type=int, default=4)
    parser.add_argument("--cache-limit-gb", type=int, default=10)
    parser.add_argument("--prewarm-prompt", type=str, default="")
    args = parser.parse_args()

    mx.set_cache_limit(args.cache_limit_gb * (1024 ** 3))
    t0 = time.perf_counter()
    model = Flux2KleinEdit(
        quantize=args.quantize,
        model_config=ModelConfig.flux2_klein_4b(),
        compute_precision=mx.float16,
    )
    # Cache encoded prompt embeddings in memory so repeated prompts skip Qwen3-4B text encoding
    prompt_cache = {}
    orig_encode = model._encode_prompt_pair

    def cached_encode(prompt, negative_prompt=" ", guidance=1.0):
        key = (prompt, negative_prompt, float(guidance))
        cached = prompt_cache.get(key)
        if cached is not None:
            return cached
        res = orig_encode(prompt=prompt, negative_prompt=negative_prompt, guidance=guidance)
        mx.eval(*[x for x in res if x is not None])
        if len(prompt_cache) >= 8:
            prompt_cache.pop(next(iter(prompt_cache)))
        prompt_cache[key] = res
        return res

    model._encode_prompt_pair = cached_encode
    if args.prewarm_prompt:
        try:
            cached_encode(args.prewarm_prompt, " ", 1.0)
        except Exception:
            pass

    load_sec = time.perf_counter() - t0
    emit({
        "type": "ready",
        "load_sec": round(load_sec, 3),
        "active_gb": round(mx.get_active_memory() / 1e9, 2),
    })

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception as exc:
            emit({"type": "error", "error": str(exc)})
            continue

        cmd = req.get("cmd")
        if cmd == "quit":
            emit({"type": "bye"})
            break
        if cmd == "ping":
            emit({"type": "pong", "active_gb": round(mx.get_active_memory() / 1e9, 2)})
            continue
        if cmd == "prewarm":
            prompt = req.get("prompt", "")
            tp = time.perf_counter()
            if prompt:
                try:
                    cached_encode(prompt, " ", 1.0)
                except Exception:
                    pass
            emit({
                "type": "prewarmed",
                "elapsed": round(time.perf_counter() - tp, 3),
                "active_gb": round(mx.get_active_memory() / 1e9, 2),
            })
            continue
        if cmd == "generate":
            ts = time.perf_counter()
            steps = int(req.get("steps", 4))
            seed = int(req.get("seed", 42))
            width = int(req.get("width", 512))
            height = int(req.get("height", 512))
            prompt = req.get("prompt", "")
            image_path = req.get("image_path", "")
            output_path = req.get("output_path", "")
            try:
                cb = _StepCallback(steps)
                model.callbacks.in_loop_callbacks = [cb]
                img = model.generate_image(
                    seed=seed,
                    prompt=prompt,
                    num_inference_steps=steps,
                    width=width,
                    height=height,
                    image_paths=[image_path],
                    use_kv_cache=False,
                )
                img.save(output_path)
                mx.clear_cache()
                emit({
                    "type": "done",
                    "ok": True,
                    "elapsed": round(time.perf_counter() - ts, 3),
                    "active_gb": round(mx.get_active_memory() / 1e9, 2),
                    "peak_gb": round(mx.get_peak_memory() / 1e9, 2),
                })
            except Exception as exc:
                emit({"type": "done", "ok": False, "error": str(exc)})
            finally:
                model.callbacks.in_loop_callbacks = []


if __name__ == "__main__":
    main()
"""#

    private func readNextJSONLineLocked() -> [String: Any]? {
        guard let stdout = residentStdout else { return nil }
        while true {
            if let nlRange = residentReadBuffer.firstRange(of: Data([0x0A])) {
                let lineData = residentReadBuffer.subdata(in: 0..<nlRange.lowerBound)
                residentReadBuffer.removeSubrange(0..<nlRange.upperBound)
                if lineData.isEmpty { continue }
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    return obj
                }
                continue
            }
            let chunk = stdout.availableData
            if chunk.isEmpty {
                return nil
            }
            residentReadBuffer.append(chunk)
        }
    }

    private func ensureResidentWorkerSync(quantBits: Int = 4) -> Bool {
        if lock.withLock({ _isResidentLoaded && (residentProcess?.isRunning == true) }) {
            return true
        }
        guard let pyURL = Self.pythonExecutableURL, Self.isModelCached else {
            return false
        }

        let scriptURL = Self.residentWorkerScriptURL
        let fm = FileManager.default
        try? fm.createDirectory(at: scriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = try? String(contentsOf: scriptURL, encoding: .utf8)
        if existing != Self.residentWorkerPythonSource {
            try? Self.residentWorkerPythonSource.write(to: scriptURL, atomically: true, encoding: .utf8)
        }

        let memGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)).rounded())
        let cacheGB = memGB <= 24 ? "6" : "10"

        lock.withLock { _isResidentLoading = true }
        defer { lock.withLock { _isResidentLoading = false } }

        let proc = Process()
        proc.executableURL = pyURL
        proc.arguments = [
            "-u",
            scriptURL.path,
            "--quantize", "\(quantBits)",
            "--cache-limit-gb", cacheGB,
            "--prewarm-prompt", Self.defaultRemovalPrompt
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return false
        }

        lock.withLock {
            residentProcess = proc
            residentStdin = inPipe.fileHandleForWriting
            residentStdout = outPipe.fileHandleForReading
            residentReadBuffer.removeAll(keepingCapacity: true)
            _isResidentLoaded = false
        }

        if let readyMsg = readNextJSONLineLocked(),
           (readyMsg["type"] as? String) == "ready" {
            let activeGB = (readyMsg["active_gb"] as? Double) ?? 0.0
            lock.withLock {
                _isResidentLoaded = true
                _residentActiveGB = activeGB
            }
            return true
        }

        shutdownResidentWorkerSync()
        return false
    }

    private func shutdownResidentWorkerSync() {
        let (proc, stdinHandle) = lock.withLock { () -> (Process?, FileHandle?) in
            let p = residentProcess
            let s = residentStdin
            residentProcess = nil
            residentStdin = nil
            residentStdout = nil
            residentReadBuffer.removeAll()
            _isResidentLoaded = false
            _isResidentLoading = false
            _residentActiveGB = 0.0
            return (p, s)
        }
        if let stdinHandle {
            if let quitData = "{\"cmd\":\"quit\"}\n".data(using: .utf8) {
                try? stdinHandle.write(contentsOf: quitData)
            }
            try? stdinHandle.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    /// Preloads FLUX.2-klein-4B into unified memory in the background and keeps it resident until app quit.
    public func preloadResidentWorker(onReady: (@Sendable (Bool, Double) -> Void)? = nil) {
        guard Self.isAvailable && Self.isModelCached else {
            onReady?(false, 0)
            return
        }
        workerIOQueue.async {
            let ok = self.ensureResidentWorkerSync(quantBits: 4)
            let gb = self.residentActiveGB
            onReady?(ok, gb)
        }
    }

    /// Pre-encodes a prompt inside the resident FLUX.2 worker (e.g. during 3-second idle dwell).
    public func prewarmPrompt(_ prompt: String) {
        guard Self.isAvailable && Self.isModelCached else { return }
        workerIOQueue.async {
            guard self.ensureResidentWorkerSync(quantBits: 4),
                  let stdinHandle = self.lock.withLock({ self.residentStdin }) else { return }
            let payload: [String: Any] = ["cmd": "prewarm", "prompt": prompt]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            guard let bytes = line.data(using: .utf8) else { return }
            do {
                try stdinHandle.write(contentsOf: bytes)
                if let resp = self.readNextJSONLineLocked(),
                   let gb = resp["active_gb"] as? Double {
                    self.lock.withLock { self._residentActiveGB = gb }
                }
            } catch {
                self.shutdownResidentWorkerSync()
            }
        }
    }

    /// Releases the resident FLUX.2 worker (called on app quit or when switching resident engine to Qwen).
    public func shutdownResidentWorker() {
        // Terminate immediately if currently running, and clean up on workerIOQueue
        let activeResident: Process? = lock.withLock { residentProcess }
        if let activeResident, activeResident.isRunning {
            let stdinHandle = lock.withLock { residentStdin }
            if let stdinHandle, let quitData = "{\"cmd\":\"quit\"}\n".data(using: .utf8) {
                try? stdinHandle.write(contentsOf: quitData)
                try? stdinHandle.close()
            }
            activeResident.terminate()
        }
        lock.withLock {
            residentProcess = nil
            residentStdin = nil
            residentStdout = nil
            residentReadBuffer.removeAll()
            _isResidentLoaded = false
            _isResidentLoading = false
            _residentActiveGB = 0.0
        }
    }

    private func runViaResidentWorker(
        inputPNG: URL,
        outputPNG: URL,
        prompt: String,
        steps: Int,
        seed: UInt32,
        workSize: Int,
        quantBits: Int,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) -> Bool {
        workerIOQueue.sync {
            guard self.ensureResidentWorkerSync(quantBits: quantBits),
                  let stdinHandle = self.lock.withLock({ self.residentStdin }) else {
                return false
            }
            let payload: [String: Any] = [
                "cmd": "generate",
                "image_path": inputPNG.path,
                "output_path": outputPNG.path,
                "prompt": prompt,
                "steps": steps,
                "seed": Int(seed),
                "width": workSize,
                "height": workSize
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  var line = String(data: data, encoding: .utf8) else {
                return false
            }
            line.append("\n")
            guard let bytes = line.data(using: .utf8) else { return false }
            do {
                try stdinHandle.write(contentsOf: bytes)
            } catch {
                self.shutdownResidentWorkerSync()
                return false
            }

            while let msg = self.readNextJSONLineLocked() {
                let type = msg["type"] as? String ?? ""
                if type == "progress" {
                    let cur = Double((msg["step"] as? Int) ?? 1)
                    let tot = max(1.0, Double((msg["total"] as? Int) ?? steps))
                    let frac = 0.22 + 0.58 * min(1.0, cur / tot)
                    onProgress?(frac, "FLUX.2-klein-4B 常駐引擎去噪中 (Step \(Int(cur)) / \(Int(tot)))...")
                } else if type == "done" {
                    if let gb = msg["active_gb"] as? Double {
                        self.lock.withLock { self._residentActiveGB = gb }
                    }
                    return (msg["ok"] as? Bool) == true
                } else if type == "error" {
                    return false
                }
            }
            // Worker exited unexpectedly (e.g. manual cancel)
            self.shutdownResidentWorkerSync()
            return false
        }
    }

    public var latestDebugSnapshot: Flux2DebugSnapshot? {
        lock.withLock { _latestDebugSnapshot }
    }

    private func setLatestDebugSnapshot(_ snapshot: Flux2DebugSnapshot) {
        lock.withLock { _latestDebugSnapshot = snapshot }
    }

    public static var executableURL: URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [URL] = [
            home.appendingPathComponent(".gemini/antigravity/scratch/qwen-image-2.1-ane/.venv/bin/mflux-generate-flux2-edit"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .deletingLastPathComponent()
                .appendingPathComponent("qwen-image-2.1-ane/.venv/bin/mflux-generate-flux2-edit"),
            URL(fileURLWithPath: "/opt/homebrew/bin/mflux-generate-flux2-edit"),
            URL(fileURLWithPath: "/usr/local/bin/mflux-generate-flux2-edit"),
            home.appendingPathComponent(".local/bin/mflux-generate-flux2-edit")
        ]
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    public static var isAvailable: Bool {
        executableURL != nil
    }

    public static var isModelCached: Bool {
        let fm = FileManager.default
        let snapshots = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--black-forest-labs--FLUX.2-klein-4B/snapshots", isDirectory: true)
        guard let revs = try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil) else {
            return false
        }
        for rev in revs {
            let transformer = rev.appendingPathComponent("transformer", isDirectory: true)
            let vae = rev.appendingPathComponent("vae", isDirectory: true)
            if let tFiles = try? fm.contentsOfDirectory(at: transformer, includingPropertiesForKeys: nil),
               let vFiles = try? fm.contentsOfDirectory(at: vae, includingPropertiesForKeys: nil),
               tFiles.contains(where: { $0.pathExtension == "safetensors" }),
               vFiles.contains(where: { $0.pathExtension == "safetensors" }) {
                return true
            }
        }
        return false
    }

    public static var diskPatchCacheFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("VividStudio", isDirectory: true)
            .appendingPathComponent("Flux2Patches", isDirectory: true)
    }

    public func clearMemoryCacheForTesting() {
        patchCache.removeAllObjects()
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
        // Only called on explicit user Cancel: terminate active resident inference cleanly
        if isResidentLoaded || isResidentLoading {
            shutdownResidentWorker()
        }
    }

    private init() {
        patchCache.countLimit = 32
    }

    // MARK: - Shared ROI Geometry (replaces legacy SD 1.5 ROI helpers)

    public static func computeCIROIRect(for stroke: HealingStroke, extent: CGRect) -> CGRect? {
        guard !stroke.points.isEmpty, extent.width >= 16, extent.height >= 16 else { return nil }
        let shortEdge = min(extent.width, extent.height)
        let longEdge = max(extent.width, extent.height)
        let radiusPx = max(6.0, CGFloat(stroke.radius) * longEdge)
        let contextScale = CGFloat(max(1.5, min(4.0, stroke.roiScale)))

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for pt in stroke.points {
            let x = extent.minX + CGFloat(pt.x) * extent.width
            let y = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        let strokeBox = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
            .insetBy(dx: -radiusPx, dy: -radiusPx)
            .intersection(extent)
        let strokeSpan = max(strokeBox.width, strokeBox.height)
        let sidePx = min(shortEdge, max(512.0, strokeSpan * contextScale))
        let originX = max(extent.minX, min(extent.maxX - sidePx, strokeBox.midX - sidePx * 0.5))
        let originY = max(extent.minY, min(extent.maxY - sidePx, strokeBox.midY - sidePx * 0.5))
        let roiRect = CGRect(x: originX, y: originY, width: sidePx, height: sidePx)
            .intersection(extent)
            .integral
        return (roiRect.width >= 16 && roiRect.height >= 16) ? roiRect : nil
    }

    public static func normalizedDisplayROIRect(for stroke: HealingStroke, imageSize: CGSize) -> CGRect? {
        guard imageSize.width > 1, imageSize.height > 1 else { return nil }
        let aspect = imageSize.width / imageSize.height
        let refLong: CGFloat = 4096.0
        let w: CGFloat = aspect >= 1.0 ? refLong : refLong * aspect
        let h: CGFloat = aspect >= 1.0 ? refLong / aspect : refLong
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        guard let ciRect = computeCIROIRect(for: stroke, extent: extent) else { return nil }
        let nx = ciRect.minX / w
        let nyTop = 1.0 - (ciRect.maxY / h)
        return CGRect(x: nx, y: nyTop, width: ciRect.width / w, height: ciRect.height / h)
    }

    // MARK: - Persistent Disk & Memory Cache

    private static func deterministicPromptHash(_ prompt: String, _ negativePrompt: String) -> String {
        let digest = SHA256.hash(data: Data("\(prompt)|\(negativePrompt)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func cacheKeyString(for stroke: HealingStroke) -> String {
        let promptHash = deterministicPromptHash(stroke.prompt, stroke.negativePrompt)
        let roiKey = Int((max(1.5, min(4.0, stroke.roiScale)) * 100.0).rounded())
        return "flux2_\(stroke.id.uuidString)_\(stroke.seed)_\(stroke.steps)_\(stroke.points.count)_\(Int((stroke.radius * 10000).rounded()))_r\(roiKey)_\(promptHash)"
    }

    public func storePatchForTesting(stroke: HealingStroke, cgImage: CGImage, normalizedCIROIRect: CGRect) {
        let keyStr = Self.cacheKeyString(for: stroke)
        let entry = CachedFlux2Patch(cgImage: cgImage, normalizedCIROIRect: normalizedCIROIRect)
        patchCache.setObject(entry, forKey: keyStr as NSString)
        savePatchToDisk(key: keyStr, cgImage: cgImage, normalizedCIROIRect: normalizedCIROIRect)
    }

    private func savePatchToDisk(key: String, cgImage: CGImage, normalizedCIROIRect: CGRect) {
        let dir = Self.diskPatchCacheFolder
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let pngURL = dir.appendingPathComponent("\(key).png")
        let metaURL = dir.appendingPathComponent("\(key).json")
        if let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, nil)
            CGImageDestinationFinalize(dest)
        }
        let meta = DiskPatchMeta(
            x: Double(normalizedCIROIRect.origin.x),
            y: Double(normalizedCIROIRect.origin.y),
            width: Double(normalizedCIROIRect.size.width),
            height: Double(normalizedCIROIRect.size.height)
        )
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    private func loadPatchFromDisk(key: String) -> CachedFlux2Patch? {
        let dir = Self.diskPatchCacheFolder
        let pngURL = dir.appendingPathComponent("\(key).png")
        let metaURL = dir.appendingPathComponent("\(key).json")
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(DiskPatchMeta.self, from: metaData),
              let src = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
              let rawCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cgImage = (rawCG.colorSpace?.name == CGColorSpace.sRGB) ? rawCG : (rawCG.copy(colorSpace: srgb) ?? rawCG)
        let rect = CGRect(x: meta.x, y: meta.y, width: meta.width, height: meta.height)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let entry = CachedFlux2Patch(cgImage: cgImage, normalizedCIROIRect: rect)
        patchCache.setObject(entry, forKey: key as NSString)
        return entry
    }

    private func placePatch(_ entry: CachedFlux2Patch, onto extent: CGRect) -> CIImage {
        let norm = entry.normalizedCIROIRect
        let roiRect = CGRect(
            x: extent.minX + norm.minX * extent.width,
            y: extent.minY + norm.minY * extent.height,
            width: norm.width * extent.width,
            height: norm.height * extent.height
        )
        return CIImage(cgImage: entry.cgImage)
            .transformed(by: CGAffineTransform(
                scaleX: roiRect.width / max(1.0, CGFloat(entry.cgImage.width)),
                y: roiRect.height / max(1.0, CGFloat(entry.cgImage.height))
            ))
            .transformed(by: CGAffineTransform(translationX: roiRect.origin.x, y: roiRect.origin.y))
            .cropped(to: roiRect)
    }

    public func cachedPatch(for stroke: HealingStroke, extent: CGRect) -> CIImage? {
        let keyStr = Self.cacheKeyString(for: stroke)
        if let entry = patchCache.object(forKey: keyStr as NSString) {
            return placePatch(entry, onto: extent)
        }
        if let diskEntry = loadPatchFromDisk(key: keyStr) {
            return placePatch(diskEntry, onto: extent)
        }
        return nil
    }

    // MARK: - Public Inpaint Entry

    public func inpaint(
        stroke: HealingStroke,
        on baseImage: CIImage,
        useSeedVR2: Bool = true,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> CIImage? {
        guard let binURL = Self.executableURL, !stroke.points.isEmpty else { return nil }
        let extent = baseImage.extent
        guard !extent.isEmpty, !extent.isInfinite else { return nil }

        let keyStr = Self.cacheKeyString(for: stroke)
        let key = keyStr as NSString
        if let cachedEntry = patchCache.object(forKey: key) ?? loadPatchFromDisk(key: keyStr) {
            onProgress?(1.0, "使用 FLUX.2 快取結果")
            return placePatch(cachedEntry, onto: extent)
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let workSize = 512
        let quantBits = 4

        let work = Task.detached(priority: .userInitiated) { () -> CIImage? in
            if Task.isCancelled { return nil }
            onProgress?(0.06, "裁切原解析度 ROI...")
            guard let roiRect = Self.computeCIROIRect(for: stroke, extent: extent) else { return nil }

            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let roiOrigRect = CGRect(origin: .zero, size: roiRect.size)
            let roiOriginalCI = baseImage
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)

            let sx = CGFloat(workSize) / max(1.0, roiRect.width)
            let sy = CGFloat(workSize) / max(1.0, roiRect.height)
            let rectWork = CGRect(x: 0, y: 0, width: workSize, height: workSize)
            let roiWorkCI = roiOriginalCI
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: rectWork)

            guard let origROICG = self.ciContext.createCGImage(roiOriginalCI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb),
                  let workRefCG = self.ciContext.createCGImage(roiWorkCI, from: rectWork, format: .RGBA8, colorSpace: srgb),
                  let maskBytes = self.rasterizeMaskBytes(stroke: stroke, roiRect: roiRect, extent: extent, size: workSize) else {
                return nil
            }
            if Task.isCancelled { return nil }

            let rawPrompt = stroke.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let isRemoval = rawPrompt.isEmpty
            let effectivePrompt = isRemoval ? Self.defaultRemovalPrompt : rawPrompt

            // In removal mode, pre-fill the masked region with blurred surrounding background pixels
            // so FLUX.2-klein-4B never copies the original person/object back into the scene.
            let condCG = isRemoval
                ? (self.prefillMaskedRegion(workRefCG, maskBytes: maskBytes, size: workSize, srgb: srgb) ?? workRefCG)
                : workRefCG

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("vividstudio_flux2_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputPNG = tempDir.appendingPathComponent("roi_input.png")
            let outputPNG = tempDir.appendingPathComponent("flux2_output.png")
            guard let dest = CGImageDestinationCreateWithURL(inputPNG as CFURL, "public.png" as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, condCG, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }

            let stepCount = max(2, min(12, stroke.steps))
            let memGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)).rounded())
            let cacheGB = memGB <= 24 ? "6" : "10"

            onProgress?(0.15, self.isResidentLoaded
                ? "FLUX.2-klein-4B 常駐引擎 (4-bit FP16 · \(stepCount) steps) 生成中..."
                : "FLUX.2-klein-4B (4-bit FP16 · \(stepCount) steps) 載入並生成中...")

            var generatedViaResident = false
            if Self.pythonExecutableURL != nil && Self.isModelCached {
                generatedViaResident = self.runViaResidentWorker(
                    inputPNG: inputPNG,
                    outputPNG: outputPNG,
                    prompt: effectivePrompt,
                    steps: stepCount,
                    seed: stroke.seed,
                    workSize: workSize,
                    quantBits: quantBits,
                    onProgress: onProgress
                )
            }

            if !generatedViaResident && !Task.isCancelled {
                let proc = Process()
                proc.executableURL = binURL
                proc.arguments = [
                    "--model", Self.defaultModelName,
                    "--quantize", "\(quantBits)",
                    "--compute-precision", "float16",
                    "--steps", "\(stepCount)",
                    "--image-paths", inputPNG.path,
                    "--prompt", effectivePrompt,
                    "--seed", "\(stroke.seed)",
                    "--width", "\(workSize)",
                    "--height", "\(workSize)",
                    "--mlx-cache-limit-gb", cacheGB,
                    "--no-exif",
                    "--output", outputPNG.path
                ]

                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = outPipe
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { return }
                    if trimmed.contains("Downloading") || trimmed.contains("Fetching") {
                        if let range = trimmed.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression) {
                            let parts = trimmed[range].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                            if parts.count == 2, let cur = Double(parts[0]), let tot = Double(parts[1]), tot > 0 {
                                let frac = 0.08 + 0.14 * min(1.0, cur / tot)
                                onProgress?(frac, "首次下載 FLUX.2-klein-4B 模型中 (\(Int(cur)) / \(Int(tot)))...")
                                return
                            }
                        }
                        onProgress?(0.12, "首次下載 FLUX.2-klein-4B 模型中...")
                        return
                    }
                    if let range = trimmed.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression) {
                        let parts = trimmed[range].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                        if parts.count == 2, let cur = Double(parts[0]), let tot = Double(parts[1]), tot > 0 {
                            let frac = 0.25 + 0.55 * min(1.0, cur / tot)
                            onProgress?(frac, "FLUX.2-klein-4B MMDiT 去噪中 (Step \(Int(cur)) / \(Int(tot)))...")
                        }
                    }
                }

                self.lock.withLock { self.activeProcess = proc }
                defer {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    self.lock.withLock {
                        if self.activeProcess === proc { self.activeProcess = nil }
                    }
                }

                do {
                    try proc.run()
                    proc.waitUntilExit()
                } catch {
                    return nil
                }

                guard proc.terminationStatus == 0 else { return nil }
            }

            guard !Task.isCancelled,
                  let src = CGImageSourceCreateWithURL(outputPNG as CFURL, nil),
                  let decodedFluxCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            // PIL/mflux outputs untagged PNGs; explicitly tag as sRGB so CoreGraphics never misinterprets them as Display P3 / DeviceRGB.
            let rawFluxCG = (decodedFluxCG.colorSpace?.name == CGColorSpace.sRGB)
                ? decodedFluxCG
                : (decodedFluxCG.copy(colorSpace: srgb) ?? decodedFluxCG)

            // 1. Only invoke neural super-resolution when explicitly enabled by the user AND ROI exceeds workSize by >15%.
            // Keeping super-resolution OFF by default avoids GAN over-sharpening on out-of-focus / bokeh backgrounds.
            var upscaledCG = rawFluxCG
            var upscalerUsed = "無（原生柔順縮放）"
            let roiW = Int(roiRect.width.rounded())
            let roiH = Int(roiRect.height.rounded())
            let srThreshold = Int((Double(workSize) * 1.15).rounded())
            if useSeedVR2 && !Task.isCancelled && (roiW > srThreshold || roiH > srThreshold) {
                if SeedVR2UpscalerEngine.isAvailable {
                    onProgress?(0.84, "SeedVR2-3B 1-Step DiT 超解析度強化細節...")
                    if let upscaled = SeedVR2UpscalerEngine.shared.upscalePatch(rawFluxCG, targetSize: roiRect.size) {
                        upscaledCG = (upscaled.colorSpace?.name == CGColorSpace.sRGB) ? upscaled : (upscaled.copy(colorSpace: srgb) ?? upscaled)
                        upscalerUsed = "SeedVR2-3B (1-Step DiT)"
                    }
                }
                if upscalerUsed == "無（原生柔順縮放）" {
                    onProgress?(0.86, "Real-ESRGAN 4× 放大縮放回原 ROI 尺寸...")
                    if let upscaled = ImagePipeline.shared.upscalePatchWithRealESRGAN(rawFluxCG, targetSize: roiRect.size) {
                        upscaledCG = (upscaled.colorSpace?.name == CGColorSpace.sRGB) ? upscaled : (upscaled.copy(colorSpace: srgb) ?? upscaled)
                        upscalerUsed = "Real-ESRGAN 4×"
                    }
                }
            }

            // 2. Run 2-stage Affine (Contrast + Mean) + 24px Spatially-Varying Border Harmonization AFTER any upscaler
            // so neither FLUX.2's contrast/brightness boost nor Real-ESRGAN's color drift survives into the final composite.
            onProgress?(0.92, "對比 + 24px 空間漸變邊界無縫對色...")
            let harmSize = max(workSize, min(1024, max(upscaledCG.width, upscaledCG.height)))
            let harmMaskBytes: [UInt8]
            if harmSize == workSize {
                harmMaskBytes = maskBytes
            } else {
                harmMaskBytes = self.rasterizeMaskBytes(stroke: stroke, roiRect: roiRect, extent: extent, size: harmSize) ?? maskBytes
            }
            let effectiveHarmSize = (harmMaskBytes.count == harmSize * harmSize) ? harmSize : workSize
            let (finalCG, matchSummary) = Self.harmonizeBorderColor(
                generatedCG: upscaledCG,
                referenceCG: origROICG,
                maskBytes: harmMaskBytes,
                size: effectiveHarmSize,
                srgb: srgb
            )

            onProgress?(0.97, "寫入持久化磁碟快取...")
            let normCI = CGRect(
                x: (roiRect.minX - extent.minX) / extent.width,
                y: (roiRect.minY - extent.minY) / extent.height,
                width: roiRect.width / extent.width,
                height: roiRect.height / extent.height
            )
            let entry = CachedFlux2Patch(cgImage: finalCG, normalizedCIROIRect: normCI)
            self.patchCache.setObject(entry, forKey: key)
            self.savePatchToDisk(key: keyStr, cgImage: finalCG, normalizedCIROIRect: normCI)
            let placedPatch = self.placePatch(entry, onto: extent)

            let compositedFull = HealingBrushEngine.shared.apply(strokes: [stroke], to: baseImage)
            let compositedROI = compositedFull
                .cropped(to: roiRect)
                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                .cropped(to: roiOrigRect)
            if let finalCompositedCG = self.ciContext.createCGImage(compositedROI, from: roiOrigRect, format: .RGBA8, colorSpace: srgb) {
                let maskVisCG = self.renderMaskVisualCG(maskBytes: maskBytes, size: workSize, srgb: srgb) ?? origROICG
                let snap = Flux2DebugSnapshot(
                    strokeID: stroke.id,
                    roiInput: origROICG,
                    maskImage: maskVisCG,
                    flux2RawOutput: rawFluxCG,
                    colorMatchedOutput: finalCG,
                    finalComposited: finalCompositedCG,
                    finalStyledComposite: nil,
                    appliedStyleSummary: "無修圖基底",
                    roiPixelSize: roiRect.size,
                    workResolution: workSize,
                    outputPixelSize: CGSize(width: finalCG.width, height: finalCG.height),
                    roiScale: stroke.roiScale,
                    steps: stepCount,
                    seed: stroke.seed,
                    quantBits: quantBits,
                    prompt: effectivePrompt,
                    upscalerUsed: upscalerUsed,
                    borderMatchSummary: matchSummary,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
                self.setLatestDebugSnapshot(snap)
            }

            onProgress?(1.0, "完成")
            return placedPatch
        }

        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            self.cancelActiveProcess()
            SeedVR2UpscalerEngine.shared.cancelActiveProcess()
            work.cancel()
        }
    }

    // MARK: - Helpers

    private func rasterizeMaskBytes(stroke: HealingStroke, roiRect: CGRect, extent: CGRect, size: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size * size)
        let ok: Bool = bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let scaleX = CGFloat(size) / max(1.0, roiRect.width)
            let scaleY = CGFloat(size) / max(1.0, roiRect.height)
            let longEdge = max(extent.width, extent.height)
            let strokeDia = max(4.0, CGFloat(stroke.radius) * longEdge * 2.0 * max(scaleX, scaleY)) + 6.0
            ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.setLineWidth(strokeDia)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let pts = stroke.points.map { pt -> CGPoint in
                let ix = extent.minX + CGFloat(pt.x) * extent.width
                let iy = extent.minY + (1.0 - CGFloat(pt.y)) * extent.height
                return CGPoint(x: (ix - roiRect.minX) * scaleX, y: (iy - roiRect.minY) * scaleY)
            }
            if pts.count == 1, let p = pts.first {
                let r = strokeDia * 0.5
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeDia, height: strokeDia))
            } else if let first = pts.first {
                ctx.beginPath()
                ctx.move(to: first)
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }
            return true
        }
        return ok ? bytes : nil
    }

    private func renderMaskVisualCG(maskBytes: [UInt8], size: Int, srgb: CGColorSpace) -> CGImage? {
        guard maskBytes.count == size * size else { return nil }
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        for i in 0..<(size * size) {
            let v = maskBytes[i]
            rgba[i * 4] = v
            rgba[i * 4 + 1] = v
            rgba[i * 4 + 2] = v
            rgba[i * 4 + 3] = 255
        }
        return rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                    space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
    }

    /// Replaces the masked foreground pixels with spatially-diffused local surrounding background colors
    /// plus local-variance Gaussian noise (`0.55 * ringStd`). Breaking the flat smooth surface triggers
    /// FLUX.2-klein-4B's denoising prior so it reconstructs exact surrounding texture & optical bokeh softness
    /// instead of leaving a flat blurry smudge.
    private func prefillMaskedRegion(_ cg: CGImage, maskBytes: [UInt8], size: Int, srgb: CGColorSpace) -> CGImage? {
        let plane = size * size
        var rgba = [UInt8](repeating: 255, count: plane * 4)
        guard let ctx = CGContext(
            data: &rgba, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))

        let ringRadius = max(8, min(28, size / 20))
        let dilated = Self.dilateMaskBinary(maskBytes, width: size, height: size, radius: ringRadius)
        var rField = [Float](repeating: 0, count: plane)
        var gField = [Float](repeating: 0, count: plane)
        var bField = [Float](repeating: 0, count: plane)
        var wField = [Float](repeating: 0, count: plane)
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0, count: Double = 0
        for i in 0..<plane where maskBytes[i] <= 127 && dilated[i] > 127 {
            let r = Float(rgba[i * 4])
            let g = Float(rgba[i * 4 + 1])
            let b = Float(rgba[i * 4 + 2])
            rField[i] = r; gField[i] = g; bField[i] = b; wField[i] = 1.0
            sumR += Double(r); sumG += Double(g); sumB += Double(b); count += 1.0
        }
        guard count >= 32 else { return cg }
        let mR = Float(sumR / count)
        let mG = Float(sumG / count)
        let mB = Float(sumB / count)

        var varR: Double = 0, varG: Double = 0, varB: Double = 0
        for i in 0..<plane where maskBytes[i] <= 127 && dilated[i] > 127 {
            let dr = Double(rgba[i * 4]) - Double(mR)
            let dg = Double(rgba[i * 4 + 1]) - Double(mG)
            let db = Double(rgba[i * 4 + 2]) - Double(mB)
            varR += dr * dr; varG += dg * dg; varB += db * db
        }
        let stdR = Float(max(4.0, min(24.0, sqrt(varR / count) * 0.45)))
        let stdG = Float(max(4.0, min(24.0, sqrt(varG / count) * 0.45)))
        let stdB = Float(max(4.0, min(24.0, sqrt(varB / count) * 0.45)))

        let blurR = max(18, min(48, size / 10))
        let bR = Self.separableBoxBlur(rField, width: size, height: size, radius: blurR, passes: 3)
        let bG = Self.separableBoxBlur(gField, width: size, height: size, radius: blurR, passes: 3)
        let bB = Self.separableBoxBlur(bField, width: size, height: size, radius: blurR, passes: 3)
        let bW = Self.separableBoxBlur(wField, width: size, height: size, radius: blurR, passes: 3)

        // Deterministic Box-Muller Gaussian noise seeded by image size & ring mean
        var rngState: UInt64 = 0x9E3779B97F4A7C15 ^ UInt64(plane)
        func nextGauss() -> Float {
            func nextU() -> Float {
                rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
                return max(1e-6, Float((rngState >> 33) % 1_000_000) / 1_000_000.0)
            }
            let u1 = nextU()
            let u2 = nextU()
            return sqrt(-2.0 * log(u1)) * cos(2.0 * Float.pi * u2)
        }

        for i in 0..<plane where maskBytes[i] > 127 {
            let w = bW[i]
            let fr: Float
            let fg: Float
            let fb: Float
            if w > 0.002 {
                let conf = min(1.0, w / 0.05)
                fr = (bR[i] / w) * conf + mR * (1.0 - conf)
                fg = (bG[i] / w) * conf + mG * (1.0 - conf)
                fb = (bB[i] / w) * conf + mB * (1.0 - conf)
            } else {
                fr = mR; fg = mG; fb = mB
            }
            let nr = fr + nextGauss() * stdR
            let ng = fg + nextGauss() * stdG
            let nb = fb + nextGauss() * stdB
            rgba[i * 4] = UInt8(max(0.0, min(255.0, nr.rounded())))
            rgba[i * 4 + 1] = UInt8(max(0.0, min(255.0, ng.rounded())))
            rgba[i * 4 + 2] = UInt8(max(0.0, min(255.0, nb.rounded())))
        }
        guard let filledCG = ctx.makeImage() else { return cg }
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        var maskCopy = maskBytes
        guard let mCtx = CGContext(
            data: &maskCopy, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let maskCG = mCtx.makeImage() else { return filledCG }
        let softMask = CIImage(cgImage: maskCG)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 5.0)
            .cropped(to: rect)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = CIImage(cgImage: filledCG)
        blend.backgroundImage = CIImage(cgImage: cg)
        blend.maskImage = softMask
        guard let outCI = blend.outputImage?.cropped(to: rect) else { return filledCG }
        return ciContext.createCGImage(outCI, from: rect, format: .RGBA8, colorSpace: srgb)
    }

    /// Spatially-varying boundary-ring color harmonization (Poisson-like normalized convolution).
    /// Measures exact local `reference - generated` RGB residuals strictly on the 24px ring outside the mask,
    /// smoothly diffuses that residual field across the mask interior and feather band, and applies it to all
    /// pixels so sky/mountain/water boundaries match seamlessly with zero color step.
    public static func harmonizeBorderColor(
        generatedCG: CGImage,
        referenceCG: CGImage,
        maskBytes: [UInt8],
        size: Int,
        srgb: CGColorSpace
    ) -> (CGImage, String) {
        let plane = size * size
        guard plane > 0, maskBytes.count == plane else { return (generatedCG, "無邊界調整") }

        let taggedGen = (generatedCG.colorSpace?.name == CGColorSpace.sRGB)
            ? generatedCG
            : (generatedCG.copy(colorSpace: srgb) ?? generatedCG)
        let taggedRef = (referenceCG.colorSpace?.name == CGColorSpace.sRGB)
            ? referenceCG
            : (referenceCG.copy(colorSpace: srgb) ?? referenceCG)

        var genRGBA = [UInt8](repeating: 255, count: plane * 4)
        var refRGBA = [UInt8](repeating: 255, count: plane * 4)
        guard let gCtx = CGContext(
            data: &genRGBA, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let rCtx = CGContext(
            data: &refRGBA, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (taggedGen, "無邊界調整")
        }
        gCtx.draw(taggedGen, in: CGRect(x: 0, y: 0, width: size, height: size))
        rCtx.draw(taggedRef, in: CGRect(x: 0, y: 0, width: size, height: size))

        // 1. Build 24px exterior boundary ring via fast separable dilation
        let ringRadius = max(8, min(28, size / 20))
        let dilated = dilateMaskBinary(maskBytes, width: size, height: size, radius: ringRadius)

        // Stage 1: Per-channel Affine Contrast (Gain) + Mean (Bias) alignment on the 24px boundary ring.
        // Generative models (e.g. FLUX.2-klein-4B) often boost global contrast & brightness on overcast/flat photos;
        // matching std + mean first prevents crushed shadows and bright halos before spatial residual blending.
        var ringIndices: [Int] = []
        ringIndices.reserveCapacity(plane / 4)
        for i in 0..<plane {
            guard maskBytes[i] <= 127 && dilated[i] > 127 else { continue }
            ringIndices.append(i)
        }
        if ringIndices.count < 48 {
            ringIndices.removeAll(keepingCapacity: true)
            for i in 0..<plane where maskBytes[i] <= 127 {
                ringIndices.append(i)
            }
        }
        guard ringIndices.count >= 32 else { return (taggedGen, "無邊界調整") }

        let n = Double(ringIndices.count)
        var refMean = [0.0, 0.0, 0.0]
        var genMean = [0.0, 0.0, 0.0]
        for i in ringIndices {
            let p = i * 4
            refMean[0] += Double(refRGBA[p]); refMean[1] += Double(refRGBA[p + 1]); refMean[2] += Double(refRGBA[p + 2])
            genMean[0] += Double(genRGBA[p]); genMean[1] += Double(genRGBA[p + 1]); genMean[2] += Double(genRGBA[p + 2])
        }
        for c in 0..<3 {
            refMean[c] /= n
            genMean[c] /= n
        }

        var refVar = [0.0, 0.0, 0.0]
        var genVar = [0.0, 0.0, 0.0]
        for i in ringIndices {
            let p = i * 4
            for c in 0..<3 {
                let dr = Double(refRGBA[p + c]) - refMean[c]
                let dg = Double(genRGBA[p + c]) - genMean[c]
                refVar[c] += dr * dr
                genVar[c] += dg * dg
            }
        }

        var gain = [1.0, 1.0, 1.0]
        var bias = [0.0, 0.0, 0.0]
        for c in 0..<3 {
            let refStd = sqrt(refVar[c] / n)
            let genStd = sqrt(genVar[c] / n)
            if genStd >= 6.0 && refStd >= 3.0 {
                gain[c] = max(0.55, min(1.45, refStd / genStd))
            }
            bias[c] = max(-55.0, min(55.0, refMean[c] - gain[c] * genMean[c]))
        }

        // Apply Stage 1 affine contrast+color transfer to every pixel in genRGBA
        var genAff = [Float](repeating: 0, count: plane * 3)
        for i in 0..<plane {
            let p = i * 4
            let q = i * 3
            genAff[q]     = Float(max(0.0, min(255.0, Double(genRGBA[p])     * gain[0] + bias[0])))
            genAff[q + 1] = Float(max(0.0, min(255.0, Double(genRGBA[p + 1]) * gain[1] + bias[1])))
            genAff[q + 2] = Float(max(0.0, min(255.0, Double(genRGBA[p + 2]) * gain[2] + bias[2])))
        }

        // Stage 2: Measure remaining local residual on the 24px ring & diffuse spatially via normalized convolution
        var dR = [Float](repeating: 0, count: plane)
        var dG = [Float](repeating: 0, count: plane)
        var dB = [Float](repeating: 0, count: plane)
        var wField = [Float](repeating: 0, count: plane)

        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0
        for i in ringIndices {
            let p = i * 4
            let q = i * 3
            let rr = max(-45.0, min(45.0, Double(refRGBA[p])     - Double(genAff[q])))
            let gg = max(-45.0, min(45.0, Double(refRGBA[p + 1]) - Double(genAff[q + 1])))
            let bb = max(-45.0, min(45.0, Double(refRGBA[p + 2]) - Double(genAff[q + 2])))
            dR[i] = Float(rr); dG[i] = Float(gg); dB[i] = Float(bb); wField[i] = 1.0
            sumR += rr; sumG += gg; sumB += bb
        }

        let meanR = Float(max(-35.0, min(35.0, sumR / n)))
        let meanG = Float(max(-35.0, min(35.0, sumG / n)))
        let meanB = Float(max(-35.0, min(35.0, sumB / n)))

        let blurRadius = max(14, min(44, size / 12))
        let bR = separableBoxBlur(dR, width: size, height: size, radius: blurRadius, passes: 3)
        let bG = separableBoxBlur(dG, width: size, height: size, radius: blurRadius, passes: 3)
        let bB = separableBoxBlur(dB, width: size, height: size, radius: blurRadius, passes: 3)
        let bW = separableBoxBlur(wField, width: size, height: size, radius: blurRadius, passes: 3)

        // Apply Stage 2 spatial residual to ALL pixels (mask interior + feather transition zone)
        for i in 0..<plane {
            let w = bW[i]
            let sR: Float
            let sG: Float
            let sB: Float
            if w > 0.002 {
                let conf = min(1.0, w / 0.06)
                sR = (bR[i] / w) * conf + meanR * (1.0 - conf)
                sG = (bG[i] / w) * conf + meanG * (1.0 - conf)
                sB = (bB[i] / w) * conf + meanB * (1.0 - conf)
            } else {
                sR = meanR; sG = meanG; sB = meanB
            }
            let cR = max(-40.0, min(40.0, sR))
            let cG = max(-40.0, min(40.0, sG))
            let cB = max(-40.0, min(40.0, sB))
            let p = i * 4
            let q = i * 3
            genRGBA[p]     = UInt8(max(0.0, min(255.0, (genAff[q]     + cR).rounded())))
            genRGBA[p + 1] = UInt8(max(0.0, min(255.0, (genAff[q + 1] + cG).rounded())))
            genRGBA[p + 2] = UInt8(max(0.0, min(255.0, (genAff[q + 2] + cB).rounded())))
        }
        let avgGain = (gain[0] + gain[1] + gain[2]) / 3.0
        let summary = String(
            format: "Affine(g=%.2f) + 24px 空間對色 (n=%d) ΔRGB(%+.1f, %+.1f, %+.1f)",
            avgGain, ringIndices.count, refMean[0] - genMean[0], refMean[1] - genMean[1], refMean[2] - genMean[2]
        )
        return (gCtx.makeImage() ?? taggedGen, summary)
    }

    private static func dilateMaskBinary(_ src: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
        var horiz = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = y * width
            var running = 0
            for x in 0..<min(width, radius + 1) {
                if src[row + x] > 127 { running += 1 }
            }
            for x in 0..<width {
                horiz[row + x] = running > 0 ? 255 : 0
                let removeIdx = x - radius
                if removeIdx >= 0 && src[row + removeIdx] > 127 { running -= 1 }
                let addIdx = x + radius + 1
                if addIdx < width && src[row + addIdx] > 127 { running += 1 }
            }
        }
        var out = [UInt8](repeating: 0, count: width * height)
        for x in 0..<width {
            var running = 0
            for y in 0..<min(height, radius + 1) {
                if horiz[y * width + x] > 127 { running += 1 }
            }
            for y in 0..<height {
                out[y * width + x] = running > 0 ? 255 : 0
                let removeIdx = y - radius
                if removeIdx >= 0 && horiz[removeIdx * width + x] > 127 { running -= 1 }
                let addIdx = y + radius + 1
                if addIdx < height && horiz[addIdx * width + x] > 127 { running += 1 }
            }
        }
        return out
    }

    private static func separableBoxBlur(_ input: [Float], width: Int, height: Int, radius: Int, passes: Int) -> [Float] {
        var cur = input
        var tmp = [Float](repeating: 0, count: width * height)
        let r = max(1, radius)
        for _ in 0..<passes {
            // Horizontal pass
            for y in 0..<height {
                let row = y * width
                var sum: Float = 0
                var count = 0
                for x in 0..<min(width, r + 1) {
                    sum += cur[row + x]
                    count += 1
                }
                for x in 0..<width {
                    tmp[row + x] = sum / Float(max(1, count))
                    let removeIdx = x - r
                    if removeIdx >= 0 {
                        sum -= cur[row + removeIdx]
                        count -= 1
                    }
                    let addIdx = x + r + 1
                    if addIdx < width {
                        sum += cur[row + addIdx]
                        count += 1
                    }
                }
            }
            // Vertical pass
            for x in 0..<width {
                var sum: Float = 0
                var count = 0
                for y in 0..<min(height, r + 1) {
                    sum += tmp[y * width + x]
                    count += 1
                }
                for y in 0..<height {
                    cur[y * width + x] = sum / Float(max(1, count))
                    let removeIdx = y - r
                    if removeIdx >= 0 {
                        sum -= tmp[removeIdx * width + x]
                        count -= 1
                    }
                    let addIdx = y + r + 1
                    if addIdx < height {
                        sum += tmp[addIdx * width + x]
                        count += 1
                    }
                }
            }
        }
        return cur
    }
}
