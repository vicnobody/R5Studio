import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CryptoKit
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

    public static let cacheLimitUserDefaultsKey = "VividStudio.CacheLimitGB"
    public static let defaultCacheLimitGB: Double = 2.0
    public static let minCacheLimitGB: Double = 0.5
    public static let maxCacheLimitGB: Double = 16.0

    public static var cacheLimitGB: Double {
        get {
            guard let raw = UserDefaults.standard.object(forKey: cacheLimitUserDefaultsKey) as? NSNumber else {
                return defaultCacheLimitGB
            }
            let val = raw.doubleValue
            guard val.isFinite, val > 0 else {
                return defaultCacheLimitGB
            }
            return min(maxCacheLimitGB, max(minCacheLimitGB, val))
        }
        set {
            let clamped = min(maxCacheLimitGB, max(minCacheLimitGB, newValue))
            UserDefaults.standard.set(clamped, forKey: cacheLimitUserDefaultsKey)
            shared.refreshCacheBudget()
        }
    }

    public static var maxCacheBytes: Int64 {
        Int64((cacheLimitGB * 1024.0 * 1024.0 * 1024.0).rounded())
    }

    private static let r5ProxyMagic: UInt32 = 0x52355058 // "R5PX"
    private static let r5ProxyHeaderSize = 24
    private static let maxSingleProxyBytes = 128 * 1024 * 1024

    private let baseCache = NSCache<NSString, CIImage>()
    private let colorMatchStatsLock = NSLock()
    private var colorMatchSourceStatsCache: [String: ColorMatchStats] = [:]

    private struct RGBCurveCacheKey: Equatable {
        let dimension: Int
        let master: [CurvePoint]
        let red: [CurvePoint]
        let green: [CurvePoint]
        let blue: [CurvePoint]
    }
    private let curveCubeCacheLock = NSLock()
    private var curveCubeCache: [(key: RGBCurveCacheKey, data: Data)] = []
    private static let maxCurveCubeCacheEntries = 16

    private let superResModelLock = NSLock()
    private var cachedSuperResModel: MLModel?
    private var cachedSuperResModelPath: String?

    private let proxyCacheLock = NSLock()
    private var _proxyCacheDirectory: URL?
    private var inFlightProxyWrites: Set<String> = []
    private let proxyWriteQueue = DispatchQueue(label: "com.r5studio.proxyCacheWrite", qos: .utility)

    public var proxyCacheDirectory: URL? {
        get {
            proxyCacheLock.lock()
            defer { proxyCacheLock.unlock() }
            return _proxyCacheDirectory
        }
        set {
            proxyCacheLock.lock()
            _proxyCacheDirectory = newValue
            proxyCacheLock.unlock()
            if let dir = newValue {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
    }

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
        refreshCacheBudget()
    }

    public func configureDiskProxyCache(directory: URL?) {
        proxyCacheDirectory = directory
        refreshCacheBudget()
    }

    public func refreshCacheBudget(maxBytes: Int64 = ImagePipeline.maxCacheBytes) {
        let clampedBytes = max(Int64(Self.minCacheLimitGB * 1024 * 1024 * 1024), maxBytes)
        let ramLimit = min(1024 * 1024 * 1024, Int(clampedBytes / 4))
        baseCache.totalCostLimit = max(64 * 1024 * 1024, ramLimit)
    }

    public func clearCache() {
        baseCache.removeAllObjects()
        DepthBlurEngine.clearCache()
        colorMatchStatsLock.lock()
        colorMatchSourceStatsCache.removeAll()
        colorMatchStatsLock.unlock()
        curveCubeCacheLock.lock()
        curveCubeCache.removeAll()
        curveCubeCacheLock.unlock()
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

    /// Samples the normalized depth (0 = near, 1 = far) at top-left normalized coordinates for Click-to-Focus.
    public func sampleFocusDepth(
        from url: URL,
        at normalizedPoint: CGPoint,
        lensCorrectionEnabled: Bool = true
    ) -> Double? {
        guard let base = loadBaseCIImage(
            from: url,
            maxLongEdge: 1400,
            hdrEnabled: true,
            lensCorrectionEnabled: lensCorrectionEnabled
        ) else {
            return nil
        }
        guard let depthMap = DepthBlurEngine.estimateDepthMap(
            for: base,
            context: context,
            cacheKey: url.path
        ) else {
            return nil
        }
        return DepthBlurEngine.sampleDepth(at: normalizedPoint, in: depthMap, context: context)
    }

    /// Renders a GPU-ready CIImage over the cached 2560px RGBA16F RAW proxy for zero-copy MTKView display.
    public func renderProxyCIImage(
        from url: URL,
        edits: EditParameters,
        maxLongEdge: Int = 2560,
        hdrEnabled: Bool = true,
        lensModel: String? = nil,
        focalLength: Double? = nil,
        maskDirectory: URL? = nil,
        smartEnhanceOverlay: SmartEnhanceOverlayMode = .none,
        mlEnhanceOverlay: MLEnhanceDebugOverlay = .none,
        preserveUncroppedRotation: Bool = false
    ) -> CIImage? {
        renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensModel: lensModel,
            focalLength: focalLength,
            maskDirectory: maskDirectory,
            smartEnhanceOverlay: smartEnhanceOverlay,
            mlEnhanceOverlay: mlEnhanceOverlay,
            preserveUncroppedRotation: preserveUncroppedRotation
        )
    }

    public static func isRawURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["cr3", "cr2", "dng", "nef", "arw", "raf"].contains(ext)
    }

    // MARK: - Cached Base Decode

    private func loadBaseCIImage(
        from url: URL,
        maxLongEdge: Int?,
        hdrEnabled: Bool,
        lensCorrectionEnabled: Bool,
        rawBoostAmount: Float = 1.0
    ) -> CIImage? {
        let boostKey = Int((rawBoostAmount * 100).rounded())
        let cacheKey = "\(url.path)|\(maxLongEdge ?? 0)|\(hdrEnabled)|\(lensCorrectionEnabled)|b\(boostKey)" as NSString
        if let cached = baseCache.object(forKey: cacheKey) {
            return cached
        }

        // Fast path: if a higher-resolution GPU intermediate is already cached for this photo,
        // downsample it on GPU (<1ms) instead of re-decoding a 45MP RAW file from disk.
        if let requestedEdge = maxLongEdge {
            let candidateEdges = [2560, 4096, 0].filter { $0 == 0 || $0 > requestedEdge }
            for largerEdge in candidateEdges {
                let largerKey = "\(url.path)|\(largerEdge)|\(hdrEnabled)|\(lensCorrectionEnabled)|b\(boostKey)" as NSString
                if let largerCached = baseCache.object(forKey: largerKey) {
                    let downsampled = scaleImage(largerCached, maxLongEdge: requestedEdge)
                        .insertingIntermediate(cache: true)
                    baseCache.setObject(downsampled, forKey: cacheKey, cost: estimatedByteCost(for: downsampled))
                    return downsampled
                }
            }
        }

        // Fast disk proxy cache path (.r5proxy RGBAh in workingColorSpace)
        let diskProxyKey: String? = {
            guard let edge = maxLongEdge, (320...4096).contains(edge) else { return nil }
            return Self.makeDiskProxyKey(
                url: url,
                maxLongEdge: edge,
                hdrEnabled: hdrEnabled,
                lensCorrectionEnabled: lensCorrectionEnabled,
                rawBoostKey: boostKey
            )
        }()

        if let diskProxyKey,
           let proxyDir = proxyCacheDirectory,
           let diskCached = loadDiskProxy(key: diskProxyKey, in: proxyDir, hdrEnabled: hdrEnabled) {
            let cachedGPU = diskCached.insertingIntermediate(cache: true)
            baseCache.setObject(cachedGPU, forKey: cacheKey, cost: estimatedByteCost(for: cachedGPU))
            return cachedGPU
        }

        let isRaw = Self.isRawURL(url)
        var decoded: CIImage?

        if isRaw, let rawFilter = CIRAWFilter(imageURL: url) {
            // Enable native optical lens & chromatic aberration correction when supported (matches Apple Preview / LR)
            if rawFilter.isLensCorrectionSupported {
                rawFilter.isLensCorrectionEnabled = lensCorrectionEnabled
            }
            if rawFilter.isColorNoiseReductionSupported {
                rawFilter.colorNoiseReductionAmount = max(rawFilter.colorNoiseReductionAmount, 0.65)
            }
            if rawFilter.isMoireReductionSupported {
                rawFilter.moireReductionAmount = max(rawFilter.moireReductionAmount, 0.35)
            }
            rawFilter.boostAmount = max(0.0, min(1.0, rawBoostAmount))
            rawFilter.extendedDynamicRangeAmount = hdrEnabled ? 1.5 : 0.0
            rawFilter.exposure = 0.0

            if let maxEdge = maxLongEdge {
                let nativeSize = rawFilter.nativeSize
                let nativeLong = max(nativeSize.width, nativeSize.height)
                if nativeLong > CGFloat(maxEdge), nativeLong > 0 {
                    rawFilter.scaleFactor = Float(CGFloat(maxEdge) / nativeLong)
                }
            }
            decoded = rawFilter.outputImage.map { Self.applyHighlightDefringe($0) }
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
            baseCache.setObject(cachedGPU, forKey: cacheKey, cost: estimatedByteCost(for: cachedGPU))
            if let diskProxyKey, let proxyDir = proxyCacheDirectory {
                scheduleDiskProxyWrite(
                    image: decoded,
                    key: diskProxyKey,
                    in: proxyDir,
                    hdrEnabled: hdrEnabled
                )
            }
            return cachedGPU
        }
        return nil
    }

    private func estimatedByteCost(for image: CIImage) -> Int {
        let extent = image.extent
        guard !extent.isNull, !extent.isInfinite, extent.width > 0, extent.height > 0 else {
            return 16 * 1024 * 1024
        }
        let w = Int(extent.width.rounded(.up))
        let h = Int(extent.height.rounded(.up))
        return max(1, w * h * 8)
    }

    private static func makeDiskProxyKey(
        url: URL,
        maxLongEdge: Int,
        hdrEnabled: Bool,
        lensCorrectionEnabled: Bool,
        rawBoostKey: Int = 100
    ) -> String {
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modTimestamp = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let fileSize = vals?.fileSize ?? 0
        let rawKey = "\(url.path)|\(modTimestamp)|\(fileSize)|\(maxLongEdge)|\(hdrEnabled)|\(lensCorrectionEnabled)|b\(rawBoostKey)|v2_defringe"
        let digest = SHA256.hash(data: Data(rawKey.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func loadDiskProxy(key: String, in directory: URL, hdrEnabled: Bool) -> CIImage? {
        let fileURL = directory.appendingPathComponent("\(key).r5proxy")
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        guard let headerData = try? handle.read(upToCount: Self.r5ProxyHeaderSize),
              headerData.count == Self.r5ProxyHeaderSize else {
            return nil
        }

        let magic = readUInt32LE(from: headerData, offset: 0)
        let width = Int(readUInt32LE(from: headerData, offset: 4))
        let height = Int(readUInt32LE(from: headerData, offset: 8))
        let hdrFlag = readUInt32LE(from: headerData, offset: 12)

        guard magic == Self.r5ProxyMagic,
              width > 0,
              height > 0,
              hdrFlag == (hdrEnabled ? 1 : 0) else {
            return nil
        }

        let bytesPerRow = width * 8
        let expectedPixelBytes = bytesPerRow * height
        guard expectedPixelBytes > 0,
              expectedPixelBytes <= Self.maxSingleProxyBytes,
              let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              fileSize == Self.r5ProxyHeaderSize + expectedPixelBytes,
              let pixelData = try? handle.read(upToCount: expectedPixelBytes),
              pixelData.count == expectedPixelBytes else {
            return nil
        }

        let image = CIImage(
            bitmapData: pixelData,
            bytesPerRow: bytesPerRow,
            size: CGSize(width: width, height: height),
            format: .RGBAh,
            colorSpace: workingColorSpace
        )

        proxyWriteQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
        }
        return image
    }

    private func scheduleDiskProxyWrite(
        image: CIImage,
        key: String,
        in directory: URL,
        hdrEnabled: Bool
    ) {
        let extent = image.extent
        guard !extent.isNull, !extent.isInfinite else { return }
        let width = Int(extent.width.rounded())
        let height = Int(extent.height.rounded())
        guard width > 0, height > 0 else { return }

        let bytesPerRow = width * 8
        let pixelByteCount = bytesPerRow * height
        guard pixelByteCount > 0,
              pixelByteCount <= Self.maxSingleProxyBytes,
              Int64(pixelByteCount) <= max(Int64(64 * 1024 * 1024), Self.maxCacheBytes / 2) else {
            return
        }

        proxyCacheLock.lock()
        let alreadyInFlight = !inFlightProxyWrites.insert(key).inserted
        proxyCacheLock.unlock()
        if alreadyInFlight { return }

        let renderSource: CIImage
        if extent.origin != .zero {
            renderSource = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        } else {
            renderSource = image
        }

        proxyWriteQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.proxyCacheLock.lock()
                self.inFlightProxyWrites.remove(key)
                self.proxyCacheLock.unlock()
            }

            let fileURL = directory.appendingPathComponent("\(key).r5proxy")
            if FileManager.default.fileExists(atPath: fileURL.path) { return }

            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let totalBytes = Self.r5ProxyHeaderSize + pixelByteCount
            var output = Data(count: totalBytes)
            let rendered: Bool = output.withUnsafeMutableBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else { return false }
                self.writeUInt32LE(Self.r5ProxyMagic, to: basePtr, offset: 0)
                self.writeUInt32LE(UInt32(width), to: basePtr, offset: 4)
                self.writeUInt32LE(UInt32(height), to: basePtr, offset: 8)
                self.writeUInt32LE(hdrEnabled ? 1 : 0, to: basePtr, offset: 12)
                self.writeUInt64LE(0, to: basePtr, offset: 16)

                let pixelPtr = basePtr.advanced(by: Self.r5ProxyHeaderSize)
                self.context.render(
                    renderSource,
                    toBitmap: pixelPtr,
                    rowBytes: bytesPerRow,
                    bounds: CGRect(x: 0, y: 0, width: width, height: height),
                    format: .RGBAh,
                    colorSpace: self.workingColorSpace
                )
                return true
            }

            if rendered {
                try? output.write(to: fileURL, options: .atomic)
            }
        }
    }

    private func readUInt32LE(from data: Data, offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return UInt32(ptr[0])
                | (UInt32(ptr[1]) << 8)
                | (UInt32(ptr[2]) << 16)
                | (UInt32(ptr[3]) << 24)
        }
    }

    private func writeUInt32LE(_ value: UInt32, to basePtr: UnsafeMutableRawPointer, offset: Int) {
        let le = value.littleEndian
        withUnsafeBytes(of: le) { bytes in
            basePtr.advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: 4)
        }
    }

    private func writeUInt64LE(_ value: UInt64, to basePtr: UnsafeMutableRawPointer, offset: Int) {
        let le = value.littleEndian
        withUnsafeBytes(of: le) { bytes in
            basePtr.advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: 8)
        }
    }

    // MARK: - Core Rendering Pipeline

    public func renderCIImage(
        from url: URL,
        edits: EditParameters,
        maxLongEdge: Int? = nil,
        hdrEnabled: Bool = true,
        lensModel: String? = nil,
        focalLength: Double? = nil,
        maskDirectory: URL? = nil,
        smartEnhanceOverlay: SmartEnhanceOverlayMode = .none,
        mlEnhanceOverlay: MLEnhanceDebugOverlay = .none,
        preserveUncroppedRotation: Bool = false
    ) -> CIImage? {
        let rawBoost: Float = (edits.selectedLook == nil && !edits.smartEnhance.enabled && !edits.mlEnhance.enabled) ? 0.0 : 1.0
        guard var current = loadBaseCIImage(
            from: url,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrEnabled,
            lensCorrectionEnabled: edits.lensCorrectionEnabled,
            rawBoostAmount: rawBoost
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

        // 0b.4 Geometry (Radial Lens Distortion, Quarter Turns, Free Rotation, Perspective, Crop)
        // Applied BEFORE healing brushes so all brush stroke coordinates align 1:1 with the cropped/rotated canvas,
        // while still remaining strictly PRE-GRADE (before tone, color, styles, Smart Enhance & ML Enhance).
        let autoProfile: MatchedLensProfile? = edits.lensCorrectionEnabled
            ? LensProfileEngine.matchProfile(lensModel: lensModel, focalLength: focalLength)
            : nil
        current = applyGeometry(
            to: current,
            edits: edits,
            autoDistortion: autoProfile?.distortionCorrection ?? 0.0,
            preserveUncroppedRotation: preserveUncroppedRotation
        )

        // 0b.5 Non-Destructive Healing / Clone / Generative Brush (Pre-Grade Stage 0.5, BEFORE all tone,
        // color, curves, styles, Smart Enhance & ML Enhance so switching styles or tweaking sliders never
        // leaves a mismatched circular brush stamp — identical to Lightroom Classic's pre-grade healing pipeline).
        if !edits.healingStrokes.isEmpty {
            let ext = url.pathExtension.lowercased()
            let isRawFile = ["cr3", "cr2", "dng", "arw", "nef", "raf", "orf", "rw2"].contains(ext)
            let isUnboostedRAW = isRawFile && rawBoost < 0.5
            current = HealingBrushEngine.shared.apply(strokes: edits.healingStrokes, to: current, isUnboostedRAW: isUnboostedRAW)
        }
        let unstyledBase = current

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
        current = applyHighlightsAndShadows(to: current, highlights: edits.highlights, shadows: edits.shadows)

        // 4. Whites & Blacks
        current = applyWhitesAndBlacks(to: current, whites: edits.whites, blacks: edits.blacks)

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

        // 8b2. 8-Band HSL Color Mixer (LR-style per-color Hue / Saturation / Luminance)
        if !edits.colorMixer.isEmpty {
            current = Self.applyColorMixer(to: current, mixer: edits.colorMixer)
        }

        // 8c. AI Depth Lens Blur / Bokeh (before sharpening & geometry)
        if edits.lensBlur.enabled && edits.lensBlur.blurAmount > 0.005,
           let depthMap = DepthBlurEngine.estimateDepthMap(for: current, context: context, cacheKey: url.path) {
            current = DepthBlurEngine.applyLensBlur(
                to: current,
                depthMap: depthMap,
                config: edits.lensBlur,
                context: context
            )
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

        // 9a. Local Mask Layers (perceptual tone/color adjustments blended via CIBlendWithMask)
        if let maskDir = maskDirectory, !edits.maskLayers.isEmpty {
            current = applyMaskLayers(
                edits.maskLayers,
                to: current,
                maskDirectory: maskDir
            )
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
        let totalVignette = max(-1.0, min(1.0, edits.lensVignette + (autoProfile?.vignetteCorrection ?? 0.0)))
        if abs(totalVignette) > 0.001 {
            let vig = CIFilter.vignette()
            vig.inputImage = current
            vig.intensity = Float(-totalVignette * 2.0)
            vig.radius = 1.5
            if let out = vig.outputImage { current = out }
        }

        // 10.5 Style Intensity Blending (0% = unstyled base, 100% = full styled look) — pure GPU 60fps
        if edits.selectedLook != nil && edits.styleIntensity < 0.999 {
            let t = Float(max(0.0, min(1.0, edits.styleIntensity)))
            if t <= 0.001 {
                current = unstyledBase
            } else {
                let dissolve = CIFilter.dissolveTransition()
                dissolve.inputImage = unstyledBase
                dissolve.targetImage = current
                dissolve.time = t
                if let blended = dissolve.outputImage?.cropped(to: current.extent) {
                    current = blended
                }
            }
        }

        // 10.6 Smart Enhance (Stage B 60fps GPU semantic color/tone DAG)
        if edits.smartEnhance.enabled {
            let analysis = SmartEnhanceEngine.shared.cachedAnalysis(for: url)
            current = SmartEnhanceEngine.shared.apply(
                to: current,
                settings: edits.smartEnhance,
                analysis: analysis,
                overlayMode: smartEnhanceOverlay
            )
        } else if edits.mlEnhance.enabled {
            // 10.7 ML Enhance (mutually exclusive parallel branch: Stage 1 Denoise -> Stage 2 Semantic LUTs -> Stage 3 Sharpen)
            let analysis = MLEnhanceEngine.shared.cachedAnalysis(for: url)
            current = MLEnhanceEngine.shared.apply(
                to: current,
                settings: edits.mlEnhance,
                analysis: analysis,
                debugOverlay: mlEnhanceOverlay
            )
        }

        return current
    }

    private func applyExposureAndWhiteBalance(to image: CIImage, edits: EditParameters) -> CIImage {
        applyExposureAndWhiteBalance(
            to: image,
            exposure: edits.exposure,
            temperatureShift: edits.temperatureShift,
            tintShift: edits.tintShift
        )
    }

    private func applyExposureAndWhiteBalance(
        to image: CIImage,
        exposure: Double,
        temperatureShift: Double,
        tintShift: Double
    ) -> CIImage {
        var current = image
        if abs(exposure) > 0.001 {
            let expFilter = CIFilter.exposureAdjust()
            expFilter.inputImage = current
            expFilter.ev = Float(exposure)
            if let out = expFilter.outputImage { current = out }
        }

        if abs(temperatureShift) > 1.0 || abs(tintShift) > 0.5 {
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = current
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(
                x: max(2000, min(12000, 6500 - temperatureShift)),
                y: max(-150, min(150, -tintShift))
            )
            if let out = wb.outputImage { current = out }
        }
        return current
    }

    private func applyHighlightsAndShadows(to image: CIImage, highlights: Double, shadows: Double) -> CIImage {
        guard abs(highlights) > 0.001 || abs(shadows) > 0.001 else { return image }
        var current = image

        // Convention:
        //   Highlights (< 0 = LEFT = brighter highlights, > 0 = RIGHT = darker/recovered highlights)
        //   Shadows    (< 0 = LEFT = brighter/lifted shadows, > 0 = RIGHT = darker/deeper shadows)
        let needHSAdjust = highlights > 0.001 || shadows < -0.001
        if needHSAdjust {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = current
            hs.highlightAmount = highlights > 0.001
                ? Float(max(0.0, min(1.0, 1.0 - highlights * 0.85)))
                : 1.0
            hs.shadowAmount = shadows < -0.001
                ? Float(min(1.0, -shadows))
                : 0.0
            if let out = hs.outputImage { current = out }
        }

        if highlights < -0.001 || shadows > 0.001 {
            let boostH = highlights < -0.001 ? min(1.0, -highlights) : 0.0
            let deepenS = shadows > 0.001 ? min(1.0, shadows) : 0.0
            let curve = CIFilter.toneCurve()
            curve.inputImage = current
            curve.point0 = CGPoint(x: 0.0, y: 0.0)
            curve.point1 = CGPoint(x: 0.25, y: max(0.04, 0.25 - deepenS * 0.16))
            curve.point2 = CGPoint(x: 0.50, y: max(0.36, min(0.62, 0.50 + boostH * 0.06 - deepenS * 0.06)))
            curve.point3 = CGPoint(x: 0.75, y: min(0.96, 0.75 + boostH * 0.16 - deepenS * 0.01))
            curve.point4 = CGPoint(x: 1.0, y: 1.0)
            if let out = curve.outputImage { current = out }
        }
        return current
    }

    private func applyWhitesAndBlacks(to image: CIImage, whites: Double, blacks: Double) -> CIImage {
        guard abs(whites) > 0.001 || abs(blacks) > 0.001 else { return image }
        let curve = CIFilter.toneCurve()
        curve.inputImage = image
        let blackY = max(0.0, min(0.15, blacks * 0.12))
        let blackX = max(0.0, min(0.15, -blacks * 0.10))
        let whiteY = min(1.0, max(0.85, 1.0 + whites * 0.12))
        let whiteX = min(1.0, max(0.85, 1.0 - whites * 0.10))
        curve.point0 = CGPoint(x: blackX, y: blackY)
        curve.point1 = CGPoint(x: 0.25, y: 0.25 + blacks * 0.04)
        curve.point2 = CGPoint(x: 0.5, y: 0.5)
        curve.point3 = CGPoint(x: 0.75, y: 0.75 + whites * 0.04)
        curve.point4 = CGPoint(x: whiteX, y: whiteY)
        return curve.outputImage ?? image
    }

    private func applyMaskLayers(
        _ layers: [MaskLayerConfig],
        to image: CIImage,
        maskDirectory: URL
    ) -> CIImage {
        var current = image
        let targetExtent = current.extent
        let longEdge = max(targetExtent.width, targetExtent.height)

        for layer in layers where layer.enabled && layer.opacity > 0.005 && layer.tone.hasEdits {
            guard var mask = VisionMaskService.loadMaskCIImage(fileName: layer.maskFileName, in: maskDirectory) else {
                continue
            }

            let srcExtent = mask.extent
            guard srcExtent.width > 0, srcExtent.height > 0 else { continue }
            let sx = targetExtent.width / srcExtent.width
            let sy = targetExtent.height / srcExtent.height
            mask = mask
                .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: targetExtent.minX, y: targetExtent.minY))
                .cropped(to: targetExtent)

            if layer.invert {
                mask = mask.applyingFilter("CIColorInvert").cropped(to: targetExtent)
            }

            if layer.feather > 0.1, longEdge > 0 {
                let scaledRadius = layer.feather * Double(longEdge) / 2560.0
                if scaledRadius > 0.2 {
                    mask = mask
                        .clampedToExtent()
                        .applyingGaussianBlur(sigma: scaledRadius)
                        .cropped(to: targetExtent)
                }
            }

            let opacity = CGFloat(min(1.0, max(0.0, layer.opacity)))
            if opacity < 0.999 {
                let opFilter = CIFilter.colorMatrix()
                opFilter.inputImage = mask
                opFilter.rVector = CIVector(x: opacity, y: 0, z: 0, w: 0)
                opFilter.gVector = CIVector(x: 0, y: opacity, z: 0, w: 0)
                opFilter.bVector = CIVector(x: 0, y: 0, z: opacity, w: 0)
                opFilter.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                opFilter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
                if let out = opFilter.outputImage?.cropped(to: targetExtent) {
                    mask = out
                }
            }

            let adjusted = applyLocalTone(layer.tone, to: current)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = adjusted
            blend.backgroundImage = current
            blend.maskImage = mask
            if let blended = blend.outputImage?.cropped(to: targetExtent) {
                current = blended
            }
        }

        return current
    }

    private func applyLocalTone(_ tone: LocalToneParameters, to perceptualImage: CIImage) -> CIImage {
        var branch = perceptualImage

        if abs(tone.exposure) > 0.001 || abs(tone.temperatureShift) > 1.0 || abs(tone.tintShift) > 0.5 {
            if let linear = branch.applyingFilter("CISRGBToneCurveToLinear") as CIImage? {
                let gradedLinear = applyExposureAndWhiteBalance(
                    to: linear,
                    exposure: tone.exposure,
                    temperatureShift: tone.temperatureShift,
                    tintShift: tone.tintShift
                )
                if let backToPerceptual = gradedLinear.applyingFilter("CILinearToSRGBToneCurve") as CIImage? {
                    branch = backToPerceptual
                }
            }
        }

        branch = applyHighlightsAndShadows(to: branch, highlights: tone.highlights, shadows: tone.shadows)
        branch = applyWhitesAndBlacks(to: branch, whites: tone.whites, blacks: tone.blacks)

        if abs(tone.contrast) > 0.001 || abs(tone.saturation) > 0.001 {
            let cc = CIFilter.colorControls()
            cc.inputImage = branch
            cc.contrast = Float(1.0 + tone.contrast * 0.45)
            cc.saturation = Float(max(0.0, 1.0 + tone.saturation))
            if let out = cc.outputImage { branch = out }
        }

        if abs(tone.vibrance) > 0.001 {
            let vib = CIFilter.vibrance()
            vib.inputImage = branch
            vib.amount = Float(tone.vibrance)
            if let out = vib.outputImage { branch = out }
        }

        if abs(tone.clarity) > 0.005 {
            let clarityFilter = CIFilter.unsharpMask()
            clarityFilter.inputImage = branch
            clarityFilter.radius = 24.0
            clarityFilter.intensity = Float(tone.clarity * 0.45)
            if let out = clarityFilter.outputImage { branch = out }
        }

        if tone.sharpness > 0.005 {
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = branch
            sharp.sharpness = Float(tone.sharpness * 1.2)
            if let out = sharp.outputImage { branch = out }
        }

        return branch.cropped(to: perceptualImage.extent)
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

        // Fast single-pass fused Metal compute kernel (zero deprecation warnings, full RGBA16F HDR precision)
        if ImagePipelineMetalKernels.shared.hdrRecombinePipeline != nil,
           let out = try? HDRRecombineProcessorKernel.apply(
               withExtent: extent,
               inputs: [preTone, gradedLinear],
               arguments: [
                   "excessScale": Float(excessScale),
                   "maxExcess": Float(maxExcess),
                   "desaturateExcess": Float(edits.saturation <= -0.99 ? 1.0 : 0.0)
               ]
           ) {
            return out.cropped(to: extent)
        }

        // Fallback: multi-filter Core Image path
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
        let cacheKey = RGBCurveCacheKey(
            dimension: dimension,
            master: master,
            red: red,
            green: green,
            blue: blue
        )
        curveCubeCacheLock.lock()
        if let hitIdx = curveCubeCache.firstIndex(where: { $0.key == cacheKey }) {
            let entry = curveCubeCache[hitIdx]
            if hitIdx != curveCubeCache.count - 1 {
                curveCubeCache.remove(at: hitIdx)
                curveCubeCache.append(entry)
            }
            curveCubeCacheLock.unlock()
            return entry.data
        }
        curveCubeCacheLock.unlock()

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
        let cubeData = data.withUnsafeBytes { Data($0) }

        curveCubeCacheLock.lock()
        if !curveCubeCache.contains(where: { $0.key == cacheKey }) {
            if curveCubeCache.count >= Self.maxCurveCubeCacheEntries {
                curveCubeCache.removeFirst()
            }
            curveCubeCache.append((cacheKey, cubeData))
        }
        curveCubeCacheLock.unlock()

        return cubeData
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

        let inpaintKey = "\(cacheKeyPrefix)|r\(edits.aiInpaintRegions.count)|s\(edits.aiInpaintStrokes.count)|t\(edits.inpaintTier.rawValue)|p\(edits.inpaintPrompt.hashValue)|seed\(edits.inpaintSeed)"
        if let aiResult = AppleSiliconAIEngine.shared.inpaint(
            image: image,
            mask: maskCI,
            tier: edits.inpaintTier,
            prompt: edits.inpaintPrompt,
            seed: edits.inpaintSeed,
            cacheKey: inpaintKey
        ) {
            return aiResult
        }

        // Fallback: multi-scale coarse-to-fine pyramid fill using surrounding pixels
        let invMask = maskCI.applyingFilter("CIColorInvert")
        var filled = image

        let zeroed = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.black.cropped(to: ext),
            kCIInputMaskImageKey: invMask
        ])

        let featheredMask = maskCI
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 10.0])
            .cropped(to: ext)

        for radius in [48.0, 24.0, 12.0, 5.0] {
            let blurred = zeroed
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: ext)
            filled = blurred.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: filled,
                kCIInputMaskImageKey: featheredMask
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
            case .appleNative, .vicStyle, .vicNeuralLUT, .natural, .blackAndWhite:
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
        autoDistortion: Double = 0.0,
        preserveUncroppedRotation: Bool = false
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
            if preserveUncroppedRotation {
                // Lightroom-style crop/rotate preview: show the full uncropped rotated original image
                let t = CGAffineTransform(translationX: center.x, y: center.y)
                    .rotated(by: radians)
                    .translatedBy(x: -center.x, y: -center.y)
                let rotated = current.cropped(to: ext).transformed(by: t)
                current = rotated.transformed(by: CGAffineTransform(
                    translationX: -rotated.extent.origin.x,
                    y: -rotated.extent.origin.y
                ))
            } else {
                let s = (cos(a) + sin(a) * max(w / h, h / w)) * 1.002
                let t = CGAffineTransform(translationX: center.x, y: center.y)
                    .rotated(by: radians)
                    .scaledBy(x: s, y: s)
                    .translatedBy(x: -center.x, y: -center.y)
                current = current.transformed(by: t).cropped(to: ext)
            }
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
        focalLength: Double? = nil,
        maskDirectory: URL? = nil
    ) -> NSImage? {
        guard let ciImage = renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: maxLongEdge,
            hdrEnabled: hdrPreview,
            lensModel: lensModel,
            focalLength: focalLength,
            maskDirectory: maskDirectory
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

    /// Precomputed 4096-entry linear [0...1] -> SDR histogram bin (0..<48) lookup table.
    /// Eliminates ~130,000 `powf(v, 1/2.4)` calls on CPU per histogram render.
    private static let sdrHistogramBinLUT: [UInt8] = {
        let count = 4096
        let maxBin = Float(48 - 1)
        var lut = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let value = Float(i) / Float(count - 1)
            let srgb: Float = value <= 0.0031308
                ? value * 12.92
                : 1.055 * powf(value, 1.0 / 2.4) - 0.055
            lut[i] = UInt8(min(47, max(0, Int(srgb * maxBin + 0.5))))
        }
        return lut
    }()

    public func computeHistogram(
        from url: URL,
        edits: EditParameters,
        hdrEnabled: Bool = true,
        maskDirectory: URL? = nil
    ) -> HistogramData {
        guard var linearCI = renderCIImage(
            from: url,
            edits: edits,
            maxLongEdge: 256,
            hdrEnabled: hdrEnabled,
            maskDirectory: maskDirectory
        ) else {
            return .empty
        }
        if !hdrEnabled {
            // Tone-map / clamp to SDR 1.0 so SDR histogram accurately reflects SDR output
            if let tm = CIFilter(name: "CIToneMapHeadroom", parameters: [
                kCIInputImageKey: linearCI,
                "inputSourceHeadroom": max(1.0, edits.hdrHeadroom),
                "inputTargetHeadroom": 1.0
            ])?.outputImage {
                linearCI = tm
            }
            if let clamped = CIFilter(name: "CIColorClamp", parameters: [
                kCIInputImageKey: linearCI,
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
            ])?.outputImage {
                linearCI = clamped
            }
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

        let lut = Self.sdrHistogramBinLUT

        @inline(__always)
        func binIndex(forLinear value: Float) -> Int {
            if value <= 0.0 { return 0 }
            if value <= 1.0 {
                return Int(lut[Int(value * 4095.0 + 0.5)])
            } else {
                let stops = log2f(value)
                let norm = min(1.0, max(0.0, stops / hdrRangeStops))
                return min(totalBins - 1, sdrCutoffBin + Int(norm * Float(hdrBins - 1) + 0.5))
            }
        }

        buffer.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<pixelCount {
                let base = i * 4
                let r = max(0.0, ptr[base])
                let g = max(0.0, ptr[base + 1])
                let b = max(0.0, ptr[base + 2])

                let maxC = max(r, max(g, b))
                if maxC > peakLinear { peakLinear = maxC }
                if maxC > 1.02 { hdrPixelCount += 1 }

                rBins[binIndex(forLinear: r)] += 1
                gBins[binIndex(forLinear: g)] += 1
                bBins[binIndex(forLinear: b)] += 1
            }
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
        case .appleNative:
            let savedIntensity = e.styleIntensity
            e = EditParameters()
            e.selectedLook = .appleNative
            e.styleIntensity = savedIntensity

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
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String) {
        let result = computeAIRecommendedEditsWithSceneBucket(
            from: url,
            metadata: metadata,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )
        return (result.edits, result.summary)
    }

    public func computeAIRecommendedEditsWithSceneBucket(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String, sceneBucket: String) {
        let recommendation = recommendAIStyleBaseline(
            from: url,
            metadata: metadata,
            lensCorrectionEnabled: currentEdits.lensCorrectionEnabled,
            hdrEnabled: hdrEnabled
        )
        let result = AdaptiveStyleEngine.buildRecommendedEdits(
            recommendation: recommendation,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )
        return (result.edits, result.summary, VicPreferenceLearner.sceneBucket(for: recommendation.stats))
    }

    /// Computes an MLXStudio-style AI baseline from the photo's actual pixel statistics, file type (RAW vs JPG/SDR),
    /// EXIF metadata, and Vision NPU scene/face cues, then refines the requested MasterLook dynamically on top.
    public func applyAdaptiveMasterLook(
        _ look: MasterLook,
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String) {
        let result = applyAdaptiveMasterLookWithSceneBucket(
            look,
            from: url,
            metadata: metadata,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )
        return (result.edits, result.summary)
    }

    public func applyAdaptiveMasterLookWithSceneBucket(
        _ look: MasterLook,
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        currentEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> (edits: EditParameters, summary: String, sceneBucket: String) {
        let recommendation = recommendAIStyleBaseline(
            from: url,
            metadata: metadata,
            lensCorrectionEnabled: currentEdits.lensCorrectionEnabled,
            hdrEnabled: hdrEnabled
        )
        let result = AdaptiveStyleEngine.applyLook(
            look,
            recommendation: recommendation,
            currentEdits: currentEdits,
            hdrEnabled: hdrEnabled
        )
        return (result.edits, result.summary, VicPreferenceLearner.sceneBucket(for: recommendation.stats))
    }

    /// Runs the native Apple Silicon AI analysis (256px Core Image stats + Vision NPU scene/face cues)
    /// to produce an MLXStudio-style parameter recommendation baseline for a photo.
    public func recommendAIStyleBaseline(
        from url: URL,
        metadata: PhotoImporter.ExtractedMetadata? = nil,
        lensCorrectionEnabled: Bool = true,
        hdrEnabled: Bool = true
    ) -> AIStyleRecommendation {
        let meta = metadata ?? PhotoImporter.extractMetadata(from: url)
        let sourceKind = ImageSourceKind.detect(from: url)
        guard let base = loadBaseCIImage(
            from: url,
            maxLongEdge: 256,
            hdrEnabled: hdrEnabled,
            lensCorrectionEnabled: lensCorrectionEnabled
        ) else {
            return AdaptiveStyleEngine.recommendBaseline(
                stats: .fallback(sourceKind: sourceKind),
                metadata: meta,
                hdrEnabled: hdrEnabled
            )
        }
        let stats = AdaptiveStyleEngine.analyze(
            linearImage: base,
            url: url,
            metadata: meta,
            context: context
        )
        return AdaptiveStyleEngine.recommendBaseline(
            stats: stats,
            metadata: meta,
            hdrEnabled: hdrEnabled
        )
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
        baseEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> EditParameters {
        applyAdaptiveMasterLook(
            .vicStyle,
            from: url,
            metadata: metadata,
            currentEdits: baseEdits,
            hdrEnabled: hdrEnabled
        ).edits
    }

    public func computeAutoTone(
        from url: URL,
        baseEdits: EditParameters,
        hdrEnabled: Bool = true
    ) -> EditParameters {
        let neutralEdits = resetToneAndColor(preservingGeometryFrom: baseEdits)
        return computeVicAutoStyle(from: url, metadata: nil, baseEdits: neutralEdits, hdrEnabled: hdrEnabled)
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
        options: ExportOptions,
        maskDirectory: URL? = nil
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
            focalLength: asset.focalLength,
            maskDirectory: maskDirectory
        ) else {
            throw NSError(domain: "VividStudio.Export", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render \(asset.fileName)"])
        }

        if options.superResScale != .none {
            hdrCI = applySuperResolution(to: hdrCI, scale: options.superResScale)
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

    // MARK: - Super-Resolution Upscaling (Real-ESRGAN x4 Core ML + Lanczos/Detail Fallback)

    private func applySuperResolution(to image: CIImage, scale: SuperResScale) -> CIImage {
        guard scale != .none else { return image }
        let ext = image.extent
        guard ext.width > 4, ext.height > 4 else { return image }

        let factor = CGFloat(scale.rawValue)
        let targetExtent = CGRect(
            x: 0,
            y: 0,
            width: (ext.width * factor).rounded(),
            height: (ext.height * factor).rounded()
        )

        if let mlUpscaled = upscaleWithRealESRGANIfAvailable(image: image, targetScale: scale, targetExtent: targetExtent) {
            return mlUpscaled
        }

        // High-quality Lanczos + adaptive detail sharpening fallback (preserves extended linear HDR)
        let normalized = image.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = normalized
        lanczos.scale = Float(factor)
        lanczos.aspectRatio = 1.0

        var upscaled = (lanczos.outputImage ?? normalized).cropped(to: targetExtent)
        let sharpen = CIFilter.sharpenLuminance()
        sharpen.inputImage = upscaled
        sharpen.sharpness = scale == .x4 ? 0.55 : 0.40
        sharpen.radius = scale == .x4 ? 1.4 : 1.1
        if let sharpened = sharpen.outputImage?.cropped(to: targetExtent) {
            upscaled = sharpened
        }
        return upscaled
    }

    private func upscaleWithRealESRGANIfAvailable(
        image: CIImage,
        targetScale: SuperResScale,
        targetExtent: CGRect
    ) -> CIImage? {
        let modelsDir = ModelRegistry.modelsDirectory
        let resolvedURL = ModelRegistry.resolveModelURL(fileName: "RealESRGANx4.mlmodelc")
            ?? ModelRegistry.resolveModelURL(fileName: "RealESRGANx4.mlpackage")
        let compiledURL = modelsDir.appendingPathComponent("RealESRGANx4.mlmodelc", isDirectory: true)
        let sourcePath = resolvedURL?.path

        guard let sourcePath, let resolvedSourceURL = resolvedURL else { return nil }

        superResModelLock.lock()
        let model: MLModel?
        if let existing = cachedSuperResModel, cachedSuperResModelPath == sourcePath {
            model = existing
            superResModelLock.unlock()
        } else {
            superResModelLock.unlock()
            let loadURL: URL?
            if resolvedSourceURL.pathExtension == "mlmodelc" {
                loadURL = resolvedSourceURL
            } else if let tmpCompiled = try? MLModel.compileModel(at: resolvedSourceURL) {
                try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: compiledURL.path) {
                    try? FileManager.default.copyItem(at: tmpCompiled, to: compiledURL)
                }
                loadURL = FileManager.default.fileExists(atPath: compiledURL.path) ? compiledURL : tmpCompiled
            } else {
                loadURL = nil
            }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndGPU
            let loaded = loadURL.flatMap { try? MLModel(contentsOf: $0, configuration: cfg) }
            if let loaded {
                superResModelLock.lock()
                cachedSuperResModel = loaded
                cachedSuperResModelPath = sourcePath
                superResModelLock.unlock()
            }
            model = loaded
        }

        guard let model,
              let inputDesc = model.modelDescription.inputDescriptionsByName.first,
              inputDesc.value.type == .image,
              let constraint = inputDesc.value.imageConstraint else {
            return nil
        }

        let inputName = inputDesc.key
        let tileW = max(64, constraint.pixelsWide)
        let tileH = max(64, constraint.pixelsHigh)
        let ext = image.extent
        let normalized = image.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))

        // Render SDR-clamped input for 8-bit Core ML model; only use directly when image fits or tile-free
        // For simplicity and reliability, scale to model input size if image is small, or skip to Lanczos for huge images
        guard ext.width <= CGFloat(tileW * 2), ext.height <= CGFloat(tileH * 2) else {
            return nil
        }

        let sdrInput = toneMapToSDR(normalized)
        let sx = CGFloat(tileW) / ext.width
        let sy = CGFloat(tileH) / ext.height
        let fitted = sdrInput.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: CGRect(x: 0, y: 0, width: tileW, height: tileH))

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            tileW,
            tileH,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let inBuf = pixelBuffer else {
            return nil
        }

        context.render(fitted, to: inBuf, bounds: fitted.extent, colorSpace: srgbColorSpace)

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: inBuf)]),
              let output = try? model.prediction(from: provider),
              let outName = model.modelDescription.outputDescriptionsByName.first?.key,
              let outBuffer = output.featureValue(for: outName)?.imageBufferValue else {
            return nil
        }

        var mlCI = CIImage(cvPixelBuffer: outBuffer)
        let mlExt = mlCI.extent
        guard mlExt.width > 0, mlExt.height > 0 else { return nil }

        let outSX = targetExtent.width / mlExt.width
        let outSY = targetExtent.height / mlExt.height
        mlCI = mlCI
            .transformed(by: CGAffineTransform(translationX: -mlExt.minX, y: -mlExt.minY))
            .transformed(by: CGAffineTransform(scaleX: outSX, y: outSY))
            .cropped(to: targetExtent)

        // Preserve HDR headroom if original had >1.0 linear highlights
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = normalized
        lanczos.scale = Float(targetExtent.width / ext.width)
        lanczos.aspectRatio = 1.0
        if let hdrBase = lanczos.outputImage?.cropped(to: targetExtent) {
            let sdrBase = toneMapToSDR(hdrBase)
            // Keep Core ML crisp detail in SDR range while retaining HDR highlights above 1.0
            let hdrOnly = hdrBase.applyingFilter("CISubtractBlendMode", parameters: [
                kCIInputBackgroundImageKey: sdrBase
            ])
            return mlCI.applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: hdrOnly
            ]).cropped(to: targetExtent)
        }
        return mlCI
    }

    /// Upscales a square sRGB CGImage patch (e.g. 512x512 SD 1.5 output) using Real-ESRGAN x4 CoreML
    /// with automatic tiling when the model's fixed input tile size is smaller than the patch.
    /// Runs 4x Real-ESRGAN super-resolution first, then scales cleanly back to the exact original ROI pixel size.
    public func upscalePatchWithRealESRGAN(_ cgImage: CGImage, targetSize: CGSize) -> CGImage? {
        let targetW = max(1, min(4096, Int(targetSize.width.rounded())))
        let targetH = max(1, min(4096, Int(targetSize.height.rounded())))
        guard targetW > cgImage.width || targetH > cgImage.height else { return nil }

        let modelsDir = ModelRegistry.modelsDirectory
        let resolvedURL = ModelRegistry.resolveModelURL(fileName: "RealESRGANx4.mlmodelc")
            ?? ModelRegistry.resolveModelURL(fileName: "RealESRGANx4.mlpackage")
        guard let resolvedURL else { return nil }
        let sourcePath = resolvedURL.path
        let compiledURL = modelsDir.appendingPathComponent("RealESRGANx4.mlmodelc", isDirectory: true)

        superResModelLock.lock()
        let model: MLModel?
        if let existing = cachedSuperResModel, cachedSuperResModelPath == sourcePath {
            model = existing
            superResModelLock.unlock()
        } else {
            superResModelLock.unlock()
            let loadURL: URL?
            if resolvedURL.pathExtension == "mlmodelc" {
                loadURL = resolvedURL
            } else if let tmpCompiled = try? MLModel.compileModel(at: resolvedURL) {
                try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: compiledURL.path) {
                    try? FileManager.default.copyItem(at: tmpCompiled, to: compiledURL)
                }
                loadURL = FileManager.default.fileExists(atPath: compiledURL.path) ? compiledURL : tmpCompiled
            } else {
                loadURL = nil
            }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndGPU
            let loaded = loadURL.flatMap { try? MLModel(contentsOf: $0, configuration: cfg) }
            if let loaded {
                superResModelLock.lock()
                cachedSuperResModel = loaded
                cachedSuperResModelPath = sourcePath
                superResModelLock.unlock()
            }
            model = loaded
        }

        guard let model,
              let inputDesc = model.modelDescription.inputDescriptionsByName.first,
              inputDesc.value.type == .image,
              let constraint = inputDesc.value.imageConstraint,
              let outName = model.modelDescription.outputDescriptionsByName.first?.key else {
            return nil
        }

        let inputName = inputDesc.key
        let tileW = max(64, constraint.pixelsWide)
        let tileH = max(64, constraint.pixelsHigh)
        let srcCI = CIImage(cgImage: cgImage)
        let srcW = cgImage.width
        let srcH = cgImage.height

        func runTile(_ tileCI: CIImage) -> CIImage? {
            let ext = tileCI.extent
            let sx = CGFloat(tileW) / max(1.0, ext.width)
            let sy = CGFloat(tileH) / max(1.0, ext.height)
            let fitted = tileCI
                .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: CGRect(x: 0, y: 0, width: tileW, height: tileH))

            var pixelBuffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            guard CVPixelBufferCreate(
                kCFAllocatorDefault,
                tileW,
                tileH,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            ) == kCVReturnSuccess, let inBuf = pixelBuffer else {
                return nil
            }
            context.render(fitted, to: inBuf, bounds: fitted.extent, colorSpace: srgbColorSpace)
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: inBuf)]),
                  let out = try? model.prediction(from: provider),
                  let outBuf = out.featureValue(for: outName)?.imageBufferValue else {
                return nil
            }
            return CIImage(cvPixelBuffer: outBuf)
        }

        let upscaledCI: CIImage
        if srcW <= tileW && srcH <= tileH {
            guard let single = runTile(srcCI) else { return nil }
            upscaledCI = single
        } else {
            // Tiled 2x2 or grid Real-ESRGAN inference with 16px overlap to preserve 100% of 512x512 detail
            let overlap = min(16, tileW / 8)
            let stepX = max(32, tileW - overlap * 2)
            let stepY = max(32, tileH - overlap * 2)
            let scaleFactor: CGFloat = 4.0
            let fullOutRect = CGRect(x: 0, y: 0, width: CGFloat(srcW) * scaleFactor, height: CGFloat(srcH) * scaleFactor)
            var canvas = CIImage(color: .clear).cropped(to: fullOutRect)

            var y = 0
            while y < srcH {
                let y0 = max(0, min(srcH - tileH, y))
                var x = 0
                while x < srcW {
                    if Task.isCancelled { return nil }
                    let x0 = max(0, min(srcW - tileW, x))
                    let tileRect = CGRect(x: x0, y: y0, width: min(tileW, srcW - x0), height: min(tileH, srcH - y0))
                    guard let outTile = runTile(srcCI.cropped(to: tileRect)) else { return nil }
                    let outExt = outTile.extent
                    let sx = (tileRect.width * scaleFactor) / max(1.0, outExt.width)
                    let sy = (tileRect.height * scaleFactor) / max(1.0, outExt.height)
                    // Crop inner non-overlapping region except at outer edges to avoid seam artifacts
                    let trimL: CGFloat = (x0 > 0) ? CGFloat(overlap) * scaleFactor : 0
                    let trimB: CGFloat = (y0 > 0) ? CGFloat(overlap) * scaleFactor : 0
                    let trimR: CGFloat = (x0 + Int(tileRect.width) < srcW) ? CGFloat(overlap) * scaleFactor : 0
                    let trimT: CGFloat = (y0 + Int(tileRect.height) < srcH) ? CGFloat(overlap) * scaleFactor : 0
                    let placedRect = CGRect(
                        x: tileRect.minX * scaleFactor + trimL,
                        y: tileRect.minY * scaleFactor + trimB,
                        width: max(1, tileRect.width * scaleFactor - trimL - trimR),
                        height: max(1, tileRect.height * scaleFactor - trimB - trimT)
                    )
                    let placed = outTile
                        .transformed(by: CGAffineTransform(translationX: -outExt.minX, y: -outExt.minY))
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        .transformed(by: CGAffineTransform(translationX: tileRect.minX * scaleFactor, y: tileRect.minY * scaleFactor))
                        .cropped(to: placedRect)
                    canvas = placed.composited(over: canvas).cropped(to: fullOutRect)
                    if x0 + tileW >= srcW { break }
                    x += stepX
                }
                if y0 + tileH >= srcH { break }
                y += stepY
            }
            upscaledCI = canvas
        }

        let uExt = upscaledCI.extent
        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let normalizedCI = upscaledCI
            .transformed(by: CGAffineTransform(translationX: -uExt.minX, y: -uExt.minY))
        let scaleX = CGFloat(targetW) / max(1.0, uExt.width)
        let scaleY = CGFloat(targetH) / max(1.0, uExt.height)
        let finalCI: CIImage
        if abs(scaleX - scaleY) < 0.005, let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(normalizedCI, forKey: kCIInputImageKey)
            lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
            lanczos.setValue(scaleX / max(1e-6, scaleY), forKey: kCIInputAspectRatioKey)
            finalCI = (lanczos.outputImage ?? normalizedCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY)))
                .cropped(to: targetRect)
        } else {
            finalCI = normalizedCI
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                .cropped(to: targetRect)
        }
        return context.createCGImage(finalCI, from: targetRect, format: .RGBA8, colorSpace: srgbColorSpace)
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

    public static func applyHighlightDefringe(_ image: CIImage) -> CIImage {
        guard ImagePipelineMetalKernels.shared.defringePipeline != nil,
              let out = try? HighlightDefringeProcessorKernel.apply(
                  withExtent: image.extent,
                  inputs: [image],
                  arguments: nil
              ) else {
            return image
        }
        return out
    }

    public static func applyColorMixer(
        to image: CIImage,
        mixer: [HSLColorBand: HSLChannelAdjustment]
    ) -> CIImage {
        guard ImagePipelineMetalKernels.shared.colorMixerPipeline != nil else { return image }
        var current = image
        for band in HSLColorBand.allCases {
            guard let adj = mixer[band], !adj.isZero else { continue }
            let halfWidth: Float = (band == .red || band == .orange || band == .yellow) ? 35.0 : 52.0
            let hueDeg = Float(adj.hue * 36.0)
            let satDelta = Float(adj.saturation)
            let lumDelta = Float(adj.luminance)
            if let out = try? ColorMixerBandProcessorKernel.apply(
                withExtent: current.extent,
                inputs: [current],
                arguments: [
                    "centerDeg": band.centerHueDegrees,
                    "halfWidth": halfWidth,
                    "hueShiftDeg": hueDeg,
                    "satDelta": satDelta,
                    "lumDelta": lumDelta
                ]
            ) {
                current = out
            }
        }
        return current
    }
}

// MARK: - Native Metal Compute Kernels (Replaces Deprecated CIColorKernel(source:))

private final class ImagePipelineMetalKernels: @unchecked Sendable {
    static let shared = ImagePipelineMetalKernels()

    let hdrRecombinePipeline: MTLComputePipelineState?
    let defringePipeline: MTLComputePipelineState?
    let colorMixerPipeline: MTLComputePipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HDRRecombineParams {
        float excessScale;
        float maxExcess;
        float desaturateExcess;
    };

    struct ColorMixerParams {
        float centerDeg;
        float halfWidth;
        float hueShiftDeg;
        float satDelta;
        float lumDelta;
    };

    kernel void recombineHDRExcessKernel(
        texture2d<float, access::read> preTone [[texture(0)]],
        texture2d<float, access::read> gradedLinear [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant HDRRecombineParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 pre = preTone.read(gid);
        float4 graded = gradedLinear.read(gid);
        float3 hdrExcess = max(pre.rgb - float3(1.0), float3(0.0));
        if (p.desaturateExcess > 0.5) {
            float luma = dot(hdrExcess, float3(0.2126, 0.7152, 0.0722));
            hdrExcess = float3(luma);
        }
        float3 deficit = clamp(float3(1.0) - graded.rgb, float3(0.0), float3(1.0));
        float3 blend = clamp(hdrExcess * 8.0, float3(0.0), float3(1.0));
        float3 lifted = graded.rgb + deficit * blend;
        float3 scaledExcess = hdrExcess * p.excessScale;
        float3 existingExcess = max(lifted - float3(1.0), float3(0.0));
        float3 missingExcess = clamp(scaledExcess - existingExcess, float3(0.0), float3(p.maxExcess));
        outTex.write(float4(lifted + missingExcess, 1.0), gid);
    }

    kernel void highlightDefringeKernel(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 s = inTex.read(gid);
        float r = s.r;
        float g = s.g;
        float b = s.b;
        float luma = dot(s.rgb, float3(0.2126, 0.7152, 0.0722));
        float maxC = max(r, max(g, b));
        float minRB = min(r, b);
        float purpleExcess = minRB - g;
        float purpleRatio = purpleExcess / max(maxC, 0.05);

        float lumaMask = smoothstep(0.18, 0.65, maxC);
        float purpleMask = smoothstep(0.02, 0.14, purpleRatio);
        float clipMask = smoothstep(0.70, 1.05, maxC) * smoothstep(0.005, 0.06, purpleRatio);
        float strength = clamp(max(lumaMask * purpleMask, clipMask) * 1.15, 0.0, 1.0);

        float targetNeutral = mix(luma, maxC, smoothstep(0.75, 1.20, maxC) * 0.65);
        float3 outRGB = mix(s.rgb, float3(targetNeutral), strength);
        outTex.write(float4(outRGB, s.a), gid);
    }

    static inline float bandWeight(float hueDeg, float centerDeg, float halfWidth) {
        float d = abs(hueDeg - centerDeg);
        d = min(d, 360.0 - d);
        return clamp(1.0 - d / halfWidth, 0.0, 1.0);
    }

    static inline float3 rgb2hsv_vs(float3 c) {
        float maxC = max(c.r, max(c.g, c.b));
        float minC = min(c.r, min(c.g, c.b));
        float delta = maxC - minC;
        float h = 0.0;
        if (delta > 0.00001) {
            if (maxC == c.r) {
                h = fmod((c.g - c.b) / delta, 6.0);
            } else if (maxC == c.g) {
                h = (c.b - c.r) / delta + 2.0;
            } else {
                h = (c.r - c.g) / delta + 4.0;
            }
            h *= 60.0;
            if (h < 0.0) h += 360.0;
        }
        float s = maxC > 0.00001 ? delta / maxC : 0.0;
        return float3(h, s, maxC);
    }

    static inline float3 hsv2rgb_vs(float3 hsv) {
        float h = fmod(hsv.x, 360.0);
        if (h < 0.0) h += 360.0;
        float s = clamp(hsv.y, 0.0, 1.5);
        float v = hsv.z;
        float c = v * s;
        float x = c * (1.0 - abs(fmod(h / 60.0, 2.0) - 1.0));
        float m = v - c;
        float3 rgb;
        if (h < 60.0) rgb = float3(c, x, 0.0);
        else if (h < 120.0) rgb = float3(x, c, 0.0);
        else if (h < 180.0) rgb = float3(0.0, c, x);
        else if (h < 240.0) rgb = float3(0.0, x, c);
        else if (h < 300.0) rgb = float3(x, 0.0, c);
        else rgb = float3(c, 0.0, x);
        return max(rgb + float3(m), float3(0.0));
    }

    kernel void colorMixerBandKernel(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ColorMixerParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 s = inTex.read(gid);
        float3 hsv = rgb2hsv_vs(max(s.rgb, float3(0.0)));
        float w = bandWeight(hsv.x, p.centerDeg, p.halfWidth) * smoothstep(0.03, 0.18, hsv.y);
        if (w <= 0.0001) {
            outTex.write(s, gid);
            return;
        }
        hsv.x = hsv.x + p.hueShiftDeg * w;
        hsv.y = clamp(hsv.y * (1.0 + p.satDelta * w), 0.0, 1.4);
        hsv.z = hsv.z * pow(2.0, p.lumDelta * 0.65 * w);
        outTex.write(float4(hsv2rgb_vs(hsv), s.a), gid);
    }
    """

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil) else {
            self.hdrRecombinePipeline = nil
            self.defringePipeline = nil
            self.colorMixerPipeline = nil
            return
        }
        self.hdrRecombinePipeline = library.makeFunction(name: "recombineHDRExcessKernel")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
        self.defringePipeline = library.makeFunction(name: "highlightDefringeKernel")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
        self.colorMixerPipeline = library.makeFunction(name: "colorMixerBandKernel")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
    }
}

private struct HDRRecombineParamsCPU {
    var excessScale: Float
    var maxExcess: Float
    var desaturateExcess: Float
}

private struct ColorMixerParamsCPU {
    var centerDeg: Float
    var halfWidth: Float
    var hueShiftDeg: Float
    var satDelta: Float
    var lumDelta: Float
}

private final class HDRRecombineProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let inputs, inputs.count >= 2,
              let preTex = inputs[0].metalTexture,
              let gradedTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let pipeline = ImagePipelineMetalKernels.shared.hdrRecombinePipeline,
              let encoder = cmd.makeComputeCommandEncoder() else { return }

        var params = HDRRecombineParamsCPU(
            excessScale: (arguments?["excessScale"] as? Float) ?? 1.0,
            maxExcess: (arguments?["maxExcess"] as? Float) ?? 1.0,
            desaturateExcess: (arguments?["desaturateExcess"] as? Float) ?? 0.0
        )
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(preTex, index: 0)
        encoder.setTexture(gradedTex, index: 1)
        encoder.setTexture(outTex, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<HDRRecombineParamsCPU>.stride, index: 0)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgCount = MTLSize(
            width: (outTex.width + tgSize.width - 1) / tgSize.width,
            height: (outTex.height + tgSize.height - 1) / tgSize.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }
}

private final class HighlightDefringeProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let inTex = inputs?.first?.metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let pipeline = ImagePipelineMetalKernels.shared.defringePipeline,
              let encoder = cmd.makeComputeCommandEncoder() else { return }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgCount = MTLSize(
            width: (outTex.width + tgSize.width - 1) / tgSize.width,
            height: (outTex.height + tgSize.height - 1) / tgSize.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }
}

private final class ColorMixerBandProcessorKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let inTex = inputs?.first?.metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let pipeline = ImagePipelineMetalKernels.shared.colorMixerPipeline,
              let encoder = cmd.makeComputeCommandEncoder() else { return }

        var params = ColorMixerParamsCPU(
            centerDeg: (arguments?["centerDeg"] as? Float) ?? 0.0,
            halfWidth: (arguments?["halfWidth"] as? Float) ?? 35.0,
            hueShiftDeg: (arguments?["hueShiftDeg"] as? Float) ?? 0.0,
            satDelta: (arguments?["satDelta"] as? Float) ?? 0.0,
            lumDelta: (arguments?["lumDelta"] as? Float) ?? 0.0
        )
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<ColorMixerParamsCPU>.stride, index: 0)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgCount = MTLSize(
            width: (outTex.width + tgSize.width - 1) / tgSize.width,
            height: (outTex.height + tgSize.height - 1) / tgSize.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }
}
