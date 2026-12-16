import CoreGraphics
import CoreImage
import Foundation
import ImageIO

public struct SAM3ClickSegmentResult: Sendable {
    public let normalizedBox: CGRect
    public let strokePoints: [HealingPoint]
    public let suggestedRadius: Double
    public let elapsedMs: Double
    public let maskOverlayImage: CGImage?
}

/// Client for local SAM 3 interactive one-click object segmentation (`qwen-image-2.1-ane/pipeline/server.py`).
/// Caches per-image SAM 3 vision backbone features on the warm local server so each click returns in < 0.5s.
public final class SAM3ServerClient: @unchecked Sendable {
    public static let shared = SAM3ServerClient()

    private static let serverPort: Int = 8765
    private static var serverBaseURL: URL { URL(string: "http://127.0.0.1:\(serverPort)")! }

    private struct PreparedCache {
        let photoID: UUID
        let imagePath: String
        let width: Int
        let height: Int
    }

    private let lock = NSLock()
    private var preparedCache: PreparedCache?

    private static var prefillFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vividstudio_sam_prefill", isDirectory: true)
    }

    private init() {}

    public static var isAvailable: Bool {
        QwenImageInpaintingEngine.hasLocalQwen21Server
    }

    public func isPrepared(for photoID: UUID) -> Bool {
        lock.withLock {
            guard let c = preparedCache, c.photoID == photoID else { return false }
            return FileManager.default.fileExists(atPath: c.imagePath)
        }
    }

    /// Pre-computes and caches SAM 3 vision backbone features on the local warm server after the user
    /// dwells on a photo for 3+ seconds, so subsequent one-click object selection completes in < 0.5s.
    public func prefillImage(photoID: UUID, baseImage: CIImage) async -> Double? {
        guard Self.isAvailable else { return nil }
        if isPrepared(for: photoID) {
            return 0.0
        }
        guard await QwenImageInpaintingEngine.shared.ensureLocalQwen21ServerRunning(onProgress: nil) else {
            return nil
        }
        if Task.isCancelled { return nil }

        guard let rendered = renderPrefillPNG(photoID: photoID, baseImage: baseImage) else {
            return nil
        }
        if Task.isCancelled { return nil }

        var req = URLRequest(url: Self.serverBaseURL.appendingPathComponent("sam/prepare"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let payload: [String: Any] = [
            "image": rendered.path,
            "backend": "auto"
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        req.httpBody = body

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled,
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "ok" else {
                return nil
            }
            lock.withLock {
                preparedCache = PreparedCache(
                    photoID: photoID,
                    imagePath: rendered.path,
                    width: rendered.width,
                    height: rendered.height
                )
            }
            return (json["elapsed_ms"] as? Double) ?? 0.0
        } catch {
            return nil
        }
    }

    private func renderPrefillPNG(photoID: UUID, baseImage: CIImage) -> (path: String, width: Int, height: Int)? {
        let extent = baseImage.extent
        guard extent.width >= 32, extent.height >= 32 else { return nil }

        let maxSide: CGFloat = 1024.0
        let scale = min(1.0, maxSide / max(extent.width, extent.height))
        let w = max(32, Int((extent.width * scale).rounded()))
        let h = max(32, Int((extent.height * scale).rounded()))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let scaledCI = baseImage
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height))
            .cropped(to: rect)

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cg = ImagePipeline.shared.context.createCGImage(scaledCI, from: rect, format: .RGBA8, colorSpace: srgb) else {
            return nil
        }

        let fm = FileManager.default
        let dir = Self.prefillFolder
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let imgURL = dir.appendingPathComponent("\(photoID.uuidString).png")
        guard let dest = CGImageDestinationCreateWithURL(imgURL as CFURL, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (imgURL.path, w, h)
    }

    /// Click an object at normalized top-down `(0...1, 0...1)` coordinates on `baseImage`.
    /// Reuses the 3-second idle prefilled SAM 3 feature cache when available (< 0.5s response).
    public func segmentObjectAtClick(
        photoID: UUID,
        normalizedPoint: CGPoint,
        on baseImage: CIImage
    ) async -> SAM3ClickSegmentResult? {
        await segmentObjectAlongStroke(photoID: photoID, normalizedPoints: [normalizedPoint], on: baseImage)
    }

    /// Smart Object Brush: takes a painted brush path (1+ normalized top-down points) across an object,
    /// maximizes the connected object via SAM 3 (`POST /sam/mask` for multi-point strokes, `POST /sam/click`
    /// for single clicks) with tight margin (`dilate_px: 3`) so it does not overshoot by too many pixels,
    /// and returns both tight silhouette stroke points and a crisp cyan contour overlay CGImage.
    public func segmentObjectAlongStroke(
        photoID: UUID,
        normalizedPoints: [CGPoint],
        on baseImage: CIImage
    ) async -> SAM3ClickSegmentResult? {
        guard Self.isAvailable, !normalizedPoints.isEmpty else { return nil }
        guard await QwenImageInpaintingEngine.shared.ensureLocalQwen21ServerRunning(onProgress: nil) else {
            return nil
        }

        let imgPath: String
        let w: Int
        let h: Int
        if let cached = lock.withLock({ preparedCache }),
           cached.photoID == photoID,
           FileManager.default.fileExists(atPath: cached.imagePath) {
            imgPath = cached.imagePath
            w = cached.width
            h = cached.height
        } else if let rendered = renderPrefillPNG(photoID: photoID, baseImage: baseImage) {
            imgPath = rendered.path
            w = rendered.width
            h = rendered.height
            lock.withLock {
                preparedCache = PreparedCache(photoID: photoID, imagePath: imgPath, width: w, height: h)
            }
        } else {
            return nil
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vividstudio_sam3_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Evenly subsample up to 8 positive points along the user's smart-brush stroke
        let sampledNorm: [CGPoint]
        if normalizedPoints.count <= 8 {
            sampledNorm = normalizedPoints
        } else {
            var res: [CGPoint] = []
            let maxSamples = 8
            for i in 0..<maxSamples {
                let idx = Int((Double(i) / Double(maxSamples - 1) * Double(normalizedPoints.count - 1)).rounded())
                res.append(normalizedPoints[max(0, min(normalizedPoints.count - 1, idx))])
            }
            sampledNorm = res
        }

        let pixelPoints: [[Int]] = sampledNorm.map { pt in
            let px = Int((max(0.0, min(1.0, pt.x)) * CGFloat(w)).rounded())
            let py = Int((max(0.0, min(1.0, pt.y)) * CGFloat(h)).rounded())
            return [px, py, 1]
        }

        let isMultiPoint = pixelPoints.count > 1
        let endpoint = isMultiPoint ? "sam/mask" : "sam/click"
        var req = URLRequest(url: Self.serverBaseURL.appendingPathComponent(endpoint))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        var payload: [String: Any] = [
            "image": imgPath,
            "out_dir": tempDir.path,
            "stem": isMultiPoint ? "brush" : "click",
            "feather": 6.0,
            "dilate_px": 3,
            "backend": "auto"
        ]
        if isMultiPoint {
            payload["points"] = pixelPoints
        } else if let first = pixelPoints.first {
            payload["x"] = first[0]
            payload["y"] = first[1]
            payload["positive"] = true
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        req.httpBody = body

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "ok",
                  let maskPath = json["binary_mask"] as? String else {
                return nil
            }
            let elapsedMs = (json["elapsed_ms"] as? Double) ?? 0.0
            let fallbackPt = sampledNorm[sampledNorm.count / 2]
            return extractStrokeFromMaskPNG(
                url: URL(fileURLWithPath: maskPath),
                fallbackPoint: fallbackPt,
                elapsedMs: elapsedMs
            )
        } catch {
            return nil
        }
    }

    private func buildCyanMaskOverlay(bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 4, height > 4, bytes.count == width * height else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                guard bytes[row + x] > 127 else { continue }
                // Detect 2px contour boundary for crisp object outline
                var isEdge = false
                if x <= 1 || x >= width - 2 || y <= 1 || y >= height - 2 {
                    isEdge = true
                } else if bytes[row + (x - 2)] <= 127 || bytes[row + (x + 2)] <= 127
                    || bytes[(y - 2) * width + x] <= 127 || bytes[(y + 2) * width + x] <= 127 {
                    isEdge = true
                }
                let idx = (row + x) * 4
                if isEdge {
                    // Bright crisp cyan contour
                    rgba[idx] = 40
                    rgba[idx + 1] = 240
                    rgba[idx + 2] = 255
                    rgba[idx + 3] = 245
                } else {
                    // Translucent cyan object fill
                    rgba[idx] = 0
                    rgba[idx + 1] = 210
                    rgba[idx + 2] = 255
                    rgba[idx + 3] = 88
                }
            }
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: srgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
    }

    private func extractStrokeFromMaskPNG(
        url: URL,
        fallbackPoint: CGPoint,
        elapsedMs: Double
    ) -> SAM3ClickSegmentResult? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let mw = cg.width
        let mh = cg.height
        guard mw > 4, mh > 4 else { return nil }

        var bytes = [UInt8](repeating: 0, count: mw * mh)
        guard let ctx = CGContext(
            data: &bytes, width: mw, height: mh, bitsPerComponent: 8, bytesPerRow: mw,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: mw, height: mh))

        var minX = mw, minY = mh, maxX = 0, maxY = 0
        var count = 0
        for y in 0..<mh {
            let row = y * mw
            for x in 0..<mw where bytes[row + x] > 127 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                count += 1
            }
        }
        guard count > 8, maxX >= minX, maxY >= minY else {
            let pt = HealingPoint(x: fallbackPoint.x, y: fallbackPoint.y)
            return SAM3ClickSegmentResult(
                normalizedBox: CGRect(x: max(0, fallbackPoint.x - 0.04), y: max(0, fallbackPoint.y - 0.04), width: 0.08, height: 0.08),
                strokePoints: [pt],
                suggestedRadius: 0.025,
                elapsedMs: elapsedMs,
                maskOverlayImage: nil
            )
        }

        let normBox = CGRect(
            x: Double(minX) / Double(mw),
            y: Double(minY) / Double(mh),
            width: Double(max(1, maxX - minX)) / Double(mw),
            height: Double(max(1, maxY - minY)) / Double(mh)
        )

        // Tight, high-resolution scanline sampling inside the SAM 3 mask so the generative brush
        // hugs the object silhouette closely without overshooting by too many pixels.
        let gridSteps = 20
        let stepX = max(1, (maxX - minX) / gridSteps)
        let stepY = max(1, (maxY - minY) / gridSteps)
        var points: [HealingPoint] = []
        var rowIndex = 0
        var y = minY + stepY / 2
        while y <= maxY {
            var rowPts: [HealingPoint] = []
            var x = minX + stepX / 2
            while x <= maxX {
                if bytes[y * mw + x] > 127 {
                    rowPts.append(HealingPoint(x: Double(x) / Double(mw), y: Double(y) / Double(mh)))
                }
                x += stepX
            }
            if rowIndex % 2 == 1 { rowPts.reverse() }
            points.append(contentsOf: rowPts)
            rowIndex += 1
            y += stepY
        }
        if points.isEmpty {
            points.append(HealingPoint(x: normBox.midX, y: normBox.midY))
        }

        let longSide = max(normBox.width, normBox.height)
        let cellNorm = longSide / Double(gridSteps)
        let suggestedRadius = max(0.008, min(0.026, cellNorm * 0.68))
        let overlayCG = buildCyanMaskOverlay(bytes: bytes, width: mw, height: mh)
        return SAM3ClickSegmentResult(
            normalizedBox: normBox,
            strokePoints: points,
            suggestedRadius: suggestedRadius,
            elapsedMs: elapsedMs,
            maskOverlayImage: overlayCG
        )
    }
}
