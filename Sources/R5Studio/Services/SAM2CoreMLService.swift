import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation

public enum SAM2CoreMLError: Error, LocalizedError, Sendable {
    case modelsUnavailable
    case modelLoadFailed(String)
    case invalidImage
    case emptyPrompt
    case predictionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelsUnavailable:
            return "尚未安裝完整 SAM 2.1 Tiny 模型（需包含 ImageEncoder、PromptEncoder、MaskDecoder）"
        case .modelLoadFailed(let detail):
            return "無法載入 SAM 2.1 Core ML 模型：\(detail)"
        case .invalidImage:
            return "無法處理輸入影像尺寸"
        case .emptyPrompt:
            return "請提供至少一個點擊座標或框選區域"
        case .predictionFailed(let detail):
            return "SAM 2.1 推論失敗：\(detail)"
        }
    }
}

private final class SAM2EncoderCacheEntry: NSObject {
    let features: [String: MLFeatureValue]

    init(features: [String: MLFeatureValue]) {
        self.features = features
    }
}

public final class SAM2CoreMLService: @unchecked Sendable {
    public static let shared = SAM2CoreMLService()

    private static let inputSize = 1024

    private let modelsDirectory: URL
    private let stateLock = NSLock()
    private let encoderCache: NSCache<NSString, SAM2EncoderCacheEntry> = {
        let cache = NSCache<NSString, SAM2EncoderCacheEntry>()
        cache.countLimit = 8
        return cache
    }()

    private var imageEncoder: MLModel?
    private var promptEncoder: MLModel?
    private var maskDecoder: MLModel?

    private static let ciContext: CIContext = {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: srgb,
            .useSoftwareRenderer: false
        ])
    }()

    public init(modelsDirectory: URL = ModelRegistry.modelsDirectory) {
        self.modelsDirectory = modelsDirectory
    }

    public var isAvailable: Bool {
        resolveModelURL(candidates: ["SAM2.1Tiny.mlpackage", "SAM2_1TinyImageEncoderFLOAT16.mlpackage"]) != nil
            && resolveModelURL(candidates: ["SAM2_1TinyPromptEncoderFLOAT16.mlpackage"]) != nil
            && resolveModelURL(candidates: ["SAM2_1TinyMaskDecoderFLOAT16.mlpackage"]) != nil
    }

    public func clearCache() {
        encoderCache.removeAllObjects()
    }

    /// Segments an object in `image` using normalized top-left `[0...1]` point and/or box prompts.
    /// Returns a `[0, 1]` grayscale `CIImage` mask aligned to `image.extent`.
    public func segment(
        in image: CIImage,
        points: [(point: CGPoint, label: Int)] = [],
        box: CGRect? = nil,
        cacheKey: String
    ) async throws -> CIImage? {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else {
            throw SAM2CoreMLError.invalidImage
        }
        guard !points.isEmpty || box != nil else {
            throw SAM2CoreMLError.emptyPrompt
        }

        return try await Task.detached(priority: .userInitiated) { [self] in
            let (imgEnc, promptEnc, maskDec) = try self.ensureModelsLoaded()

            let widthKey = Int(extent.width.rounded())
            let heightKey = Int(extent.height.rounded())
            let fullCacheKey = "\(cacheKey)|\(widthKey)x\(heightKey)" as NSString

            let encoderFeatures: [String: MLFeatureValue]
            if let cached = self.encoderCache.object(forKey: fullCacheKey) {
                encoderFeatures = cached.features
            } else {
                let inputProvider = try self.makeImageEncoderInput(from: image, model: imgEnc)
                let output = try imgEnc.prediction(from: inputProvider)
                var features: [String: MLFeatureValue] = [:]
                for name in output.featureNames {
                    if let val = output.featureValue(for: name) {
                        features[name] = val
                    }
                }
                guard !features.isEmpty else {
                    throw SAM2CoreMLError.predictionFailed("ImageEncoder 未輸出特徵")
                }
                self.encoderCache.setObject(SAM2EncoderCacheEntry(features: features), forKey: fullCacheKey)
                encoderFeatures = features
            }

            let promptInput = try self.makePromptEncoderInput(
                points: points,
                box: box,
                model: promptEnc
            )
            let promptOutput = try promptEnc.prediction(from: promptInput)
            var promptFeatures: [String: MLFeatureValue] = [:]
            for name in promptOutput.featureNames {
                if let val = promptOutput.featureValue(for: name) {
                    promptFeatures[name] = val
                }
            }

            let decoderInput = try self.makeMaskDecoderInput(
                encoderFeatures: encoderFeatures,
                promptFeatures: promptFeatures,
                model: maskDec
            )
            let decoderOutput = try maskDec.prediction(from: decoderInput)

            return try self.extractMaskCIImage(from: decoderOutput, targetExtent: extent)
        }.value
    }

    // MARK: - Model Loading & Compilation

    private func ensureModelsLoaded() throws -> (MLModel, MLModel, MLModel) {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let imageEncoder, let promptEncoder, let maskDecoder {
            return (imageEncoder, promptEncoder, maskDecoder)
        }

        guard let imgURL = resolveModelURL(candidates: ["SAM2.1Tiny.mlpackage", "SAM2_1TinyImageEncoderFLOAT16.mlpackage"]),
              let promptURL = resolveModelURL(candidates: ["SAM2_1TinyPromptEncoderFLOAT16.mlpackage"]),
              let decoderURL = resolveModelURL(candidates: ["SAM2_1TinyMaskDecoderFLOAT16.mlpackage"]) else {
            throw SAM2CoreMLError.modelsUnavailable
        }

        let imgModel = try compileAndLoad(at: imgURL, label: "ImageEncoder")
        let promptModel = try compileAndLoad(at: promptURL, label: "PromptEncoder")
        let decoderModel = try compileAndLoad(at: decoderURL, label: "MaskDecoder")

        self.imageEncoder = imgModel
        self.promptEncoder = promptModel
        self.maskDecoder = decoderModel

        return (imgModel, promptModel, decoderModel)
    }

    private func compileAndLoad(at url: URL, label: String) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .all

        if url.pathExtension.lowercased() == "mlmodelc" {
            do {
                return try MLModel(contentsOf: url, configuration: config)
            } catch {
                throw SAM2CoreMLError.modelLoadFailed("\(label): \(error.localizedDescription)")
            }
        }

        let compiledURL = url.deletingPathExtension().appendingPathExtension("mlmodelc")
        if isValidModelItem(at: compiledURL),
           let cachedModel = try? MLModel(contentsOf: compiledURL, configuration: config) {
            return cachedModel
        }

        do {
            let tempCompiled = try MLModel.compileModel(at: url)
            let fm = FileManager.default
            var loadURL = tempCompiled
            if !fm.fileExists(atPath: compiledURL.path) {
                do {
                    try fm.moveItem(at: tempCompiled, to: compiledURL)
                    loadURL = compiledURL
                } catch {
                    if fm.fileExists(atPath: compiledURL.path) {
                        try? fm.removeItem(at: tempCompiled)
                        loadURL = compiledURL
                    }
                }
            } else {
                try? fm.removeItem(at: tempCompiled)
                loadURL = compiledURL
            }
            return try MLModel(contentsOf: loadURL, configuration: config)
        } catch {
            throw SAM2CoreMLError.modelLoadFailed("\(label): \(error.localizedDescription)")
        }
    }

    private func resolveModelURL(candidates: [String]) -> URL? {
        for candidate in candidates {
            let packageURL = modelsDirectory.appendingPathComponent(candidate)
            if candidate.hasSuffix(".mlpackage") {
                let compiledURL = packageURL.deletingPathExtension().appendingPathExtension("mlmodelc")
                if isValidModelItem(at: compiledURL) {
                    return compiledURL
                }
            }
            if isValidModelItem(at: packageURL) {
                return packageURL
            }
        }
        return nil
    }

    private func isValidModelItem(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        if !isDirectory.boolValue {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size >= 1024
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                totalSize += Int64(values?.fileSize ?? 0)
                if totalSize >= 1024 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - ImageEncoder Input

    private func makeImageEncoderInput(from image: CIImage, model: MLModel) throws -> MLFeatureProvider {
        let inputs = model.modelDescription.inputDescriptionsByName
        guard let (inputName, desc) = inputs.first(where: { $0.value.type == .image })
                ?? inputs.first(where: { $0.value.type == .multiArray }) else {
            throw SAM2CoreMLError.predictionFailed("無法識別 ImageEncoder 輸入格式")
        }

        let targetW = desc.imageConstraint?.pixelsWide ?? Self.inputSize
        let targetH = desc.imageConstraint?.pixelsHigh ?? Self.inputSize
        let extent = image.extent

        let translated = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        let scaleX = CGFloat(targetW) / extent.width
        let scaleY = CGFloat(targetH) / extent.height
        let resized = translated
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            targetW,
            targetH,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw SAM2CoreMLError.predictionFailed("無法建立 ImageEncoder CVPixelBuffer")
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        Self.ciContext.render(resized, to: pb, bounds: CGRect(x: 0, y: 0, width: targetW, height: targetH), colorSpace: srgb)

        if desc.type == .image {
            return try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)])
        }

        let array = try makeNormalizedRGBMultiArray(from: pb, width: targetW, height: targetH, dataType: desc.multiArrayConstraint?.dataType ?? .float32)
        return try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: array)])
    }

    private func makeNormalizedRGBMultiArray(
        from pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        dataType: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: dataType)
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw SAM2CoreMLError.predictionFailed("無法讀取影像緩衝區")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let mean: [Float] = [0.485, 0.456, 0.406]
        let std: [Float] = [0.229, 0.224, 0.225]
        let planeSize = width * height

        if dataType == .float16 {
            let dst = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for y in 0..<height {
                let row = ptr + y * bytesPerRow
                for x in 0..<width {
                    let px = row + x * 4
                    let r = (Float(px[2]) / 255.0 - mean[0]) / std[0]
                    let g = (Float(px[1]) / 255.0 - mean[1]) / std[1]
                    let b = (Float(px[0]) / 255.0 - mean[2]) / std[2]
                    let idx = y * width + x
                    dst[idx] = Float16(r)
                    dst[planeSize + idx] = Float16(g)
                    dst[2 * planeSize + idx] = Float16(b)
                }
            }
        } else {
            let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
            for y in 0..<height {
                let row = ptr + y * bytesPerRow
                for x in 0..<width {
                    let px = row + x * 4
                    let r = (Float(px[2]) / 255.0 - mean[0]) / std[0]
                    let g = (Float(px[1]) / 255.0 - mean[1]) / std[1]
                    let b = (Float(px[0]) / 255.0 - mean[2]) / std[2]
                    let idx = y * width + x
                    dst[idx] = r
                    dst[planeSize + idx] = g
                    dst[2 * planeSize + idx] = b
                }
            }
        }
        return array
    }

    // MARK: - PromptEncoder Input

    private func makePromptEncoderInput(
        points: [(point: CGPoint, label: Int)],
        box: CGRect?,
        model: MLModel
    ) throws -> MLFeatureProvider {
        let inputs = model.modelDescription.inputDescriptionsByName
        var dict: [String: MLFeatureValue] = [:]

        let scale = Double(Self.inputSize)
        let boxInputEntry = inputs.first {
            let lower = $0.key.lowercased()
            return lower.contains("box")
        }

        var combinedPoints: [(x: Float, y: Float, label: Int32)] = points.map { item in
            let clampedX = min(1.0, max(0.0, item.point.x))
            let clampedY = min(1.0, max(0.0, item.point.y))
            return (Float(clampedX * scale), Float(clampedY * scale), Int32(item.label))
        }

        if let box, boxInputEntry == nil {
            let minX = Float(min(1.0, max(0.0, box.minX)) * scale)
            let minY = Float(min(1.0, max(0.0, box.minY)) * scale)
            let maxX = Float(min(1.0, max(0.0, box.maxX)) * scale)
            let maxY = Float(min(1.0, max(0.0, box.maxY)) * scale)
            combinedPoints.append((minX, minY, 2))
            combinedPoints.append((maxX, maxY, 3))
        }

        let pointsEntry = inputs.first {
            let lower = $0.key.lowercased()
            return lower.contains("point") || lower.contains("coord")
        }
        let labelsEntry = inputs.first {
            $0.key.lowercased().contains("label")
        }

        if let (pointsName, pointsDesc) = pointsEntry {
            let constraint = pointsDesc.multiArrayConstraint
            let count = resolvePromptCount(
                requested: max(1, combinedPoints.count),
                constraint: constraint,
                dimIndex: 1
            )
            let shape = resolvePointsShape(constraint: constraint, count: count)
            let dataType = constraint?.dataType ?? .float32
            let pointsArray = try MLMultiArray(shape: shape, dataType: dataType)
            fillZeros(pointsArray)

            for i in 0..<min(count, combinedPoints.count) {
                let pt = combinedPoints[i]
                setMultiArrayValue(pointsArray, indices: [0, i, 0], value: pt.x)
                setMultiArrayValue(pointsArray, indices: [0, i, 1], value: pt.y)
            }
            dict[pointsName] = MLFeatureValue(multiArray: pointsArray)

            if let (labelsName, labelsDesc) = labelsEntry {
                let labelConstraint = labelsDesc.multiArrayConstraint
                let labelShape = resolveLabelsShape(constraint: labelConstraint, count: count)
                let labelType = labelConstraint?.dataType ?? .int32
                let labelsArray = try MLMultiArray(shape: labelShape, dataType: labelType)
                fillMultiArray(labelsArray, value: -1)
                for i in 0..<min(count, combinedPoints.count) {
                    setMultiArrayValue(labelsArray, indices: [0, i], value: Float(combinedPoints[i].label))
                }
                dict[labelsName] = MLFeatureValue(multiArray: labelsArray)
            }
        }

        if let (boxName, boxDesc) = boxInputEntry {
            let constraint = boxDesc.multiArrayConstraint
            let dataType = constraint?.dataType ?? .float32
            let rawShape = constraint?.shape.map { $0.intValue } ?? [1, 4]
            let boxArray = try MLMultiArray(shape: rawShape.map { NSNumber(value: max(1, $0)) }, dataType: dataType)
            fillZeros(boxArray)
            if let box {
                let minX = Float(min(1.0, max(0.0, box.minX)) * scale)
                let minY = Float(min(1.0, max(0.0, box.minY)) * scale)
                let maxX = Float(min(1.0, max(0.0, box.maxX)) * scale)
                let maxY = Float(min(1.0, max(0.0, box.maxY)) * scale)
                let vals = [minX, minY, maxX, maxY]
                for idx in 0..<min(4, boxArray.count) {
                    setLinearValue(boxArray, index: idx, value: vals[idx])
                }
            }
            dict[boxName] = MLFeatureValue(multiArray: boxArray)
        }

        // Fill any remaining optional/auxiliary multiArray inputs (e.g. mask_input, has_mask_input) with zeros.
        for (name, desc) in inputs where dict[name] == nil && !desc.isOptional {
            if let constraint = desc.multiArrayConstraint {
                let shape = constraint.shape.map { NSNumber(value: max(1, $0.intValue)) }
                let arr = try MLMultiArray(shape: shape, dataType: constraint.dataType)
                fillZeros(arr)
                dict[name] = MLFeatureValue(multiArray: arr)
            }
        }

        return try MLDictionaryFeatureProvider(dictionary: dict)
    }

    private func resolvePromptCount(requested: Int, constraint: MLMultiArrayConstraint?, dimIndex: Int) -> Int {
        guard let constraint else { return requested }
        switch constraint.shapeConstraint.type {
        case .enumerated:
            let valid = constraint.shapeConstraint.enumeratedShapes
                .compactMap { $0.count > dimIndex ? $0[dimIndex].intValue : nil }
                .sorted()
            if let fit = valid.first(where: { $0 >= requested }) {
                return fit
            }
            return valid.last ?? requested
        case .range:
            let ranges = constraint.shapeConstraint.sizeRangeForDimension
            if ranges.count > dimIndex {
                let range = ranges[dimIndex].rangeValue
                let upper = range.length == Int.max ? requested : (range.location + range.length - 1)
                return min(max(requested, range.location), max(range.location, upper))
            }
            return requested
        case .unspecified:
            let fixed = constraint.shape.count > dimIndex ? constraint.shape[dimIndex].intValue : 0
            return fixed > 0 ? fixed : requested
        @unknown default:
            return requested
        }
    }

    private func resolvePointsShape(constraint: MLMultiArrayConstraint?, count: Int) -> [NSNumber] {
        guard let constraint, constraint.shape.count == 3 else {
            return [1, NSNumber(value: count), 2]
        }
        let b = max(1, constraint.shape[0].intValue)
        let c = max(2, constraint.shape[2].intValue)
        return [NSNumber(value: b), NSNumber(value: count), NSNumber(value: c)]
    }

    private func resolveLabelsShape(constraint: MLMultiArrayConstraint?, count: Int) -> [NSNumber] {
        guard let constraint, constraint.shape.count == 2 else {
            return [1, NSNumber(value: count)]
        }
        let b = max(1, constraint.shape[0].intValue)
        return [NSNumber(value: b), NSNumber(value: count)]
    }

    // MARK: - MaskDecoder Input

    private func makeMaskDecoderInput(
        encoderFeatures: [String: MLFeatureValue],
        promptFeatures: [String: MLFeatureValue],
        model: MLModel
    ) throws -> MLFeatureProvider {
        let inputs = model.modelDescription.inputDescriptionsByName
        var combined: [String: MLFeatureValue] = encoderFeatures
        for (k, v) in promptFeatures {
            combined[k] = v
        }

        let normalizedLookup: [String: MLFeatureValue] = Dictionary(
            combined.map { (normalizeFeatureName($0.key), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )

        var dict: [String: MLFeatureValue] = [:]
        for (inputName, desc) in inputs {
            if let exact = combined[inputName] {
                dict[inputName] = exact
                continue
            }
            let norm = normalizeFeatureName(inputName)
            if let matched = normalizedLookup[norm] {
                dict[inputName] = matched
                continue
            }
            // Alias matching for common Core ML SAM 2 export naming variations
            if let aliased = matchFeatureAlias(for: norm, in: combined) {
                dict[inputName] = aliased
                continue
            }
            if !desc.isOptional, let constraint = desc.multiArrayConstraint {
                let shape = constraint.shape.map { NSNumber(value: max(1, $0.intValue)) }
                let arr = try MLMultiArray(shape: shape, dataType: constraint.dataType)
                fillZeros(arr)
                dict[inputName] = MLFeatureValue(multiArray: arr)
            }
        }

        return try MLDictionaryFeatureProvider(dictionary: dict)
    }

    private func normalizeFeatureName(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "_", with: "")
    }

    private func matchFeatureAlias(for normalizedInput: String, in features: [String: MLFeatureValue]) -> MLFeatureValue? {
        for (key, value) in features {
            let normKey = normalizeFeatureName(key)
            if normKey.contains(normalizedInput) || normalizedInput.contains(normKey) {
                return value
            }
        }
        return nil
    }

    // MARK: - Mask Extraction & Upscaling

    private func extractMaskCIImage(from output: MLFeatureProvider, targetExtent: CGRect) throws -> CIImage? {
        var scoresArray: MLMultiArray?
        var masksArray: MLMultiArray?

        for name in output.featureNames {
            guard let arr = output.featureValue(for: name)?.multiArrayValue else { continue }
            let lower = name.lowercased()
            if lower.contains("score") || lower.contains("iou") {
                scoresArray = arr
            } else if lower.contains("mask") {
                masksArray = arr
            }
        }

        // Fallback by rank if names differ
        if masksArray == nil {
            masksArray = output.featureNames
                .compactMap { output.featureValue(for: $0)?.multiArrayValue }
                .first { $0.shape.count >= 3 && $0.shape.last?.intValue ?? 0 >= 64 }
        }
        if scoresArray == nil {
            scoresArray = output.featureNames
                .compactMap { output.featureValue(for: $0)?.multiArrayValue }
                .first { $0.count <= 8 && $0.shape.count <= 2 }
        }

        guard let masks = masksArray else {
            throw SAM2CoreMLError.predictionFailed("MaskDecoder 未輸出遮罩張量")
        }

        let dims = masks.shape.map { $0.intValue }
        let maskCount: Int
        let maskHeight: Int
        let maskWidth: Int

        switch dims.count {
        case 4:
            maskCount = dims[1]
            maskHeight = dims[2]
            maskWidth = dims[3]
        case 3:
            maskCount = dims[0]
            maskHeight = dims[1]
            maskWidth = dims[2]
        case 2:
            maskCount = 1
            maskHeight = dims[0]
            maskWidth = dims[1]
        default:
            throw SAM2CoreMLError.predictionFailed("不支援的遮罩維度：\(dims)")
        }

        guard maskCount > 0, maskHeight > 0, maskWidth > 0 else {
            return nil
        }

        var bestIndex = 0
        if let scores = scoresArray, scores.count > 0 {
            var bestScore = -Float.greatestFiniteMagnitude
            for i in 0..<min(maskCount, scores.count) {
                let s = readFloat(scores, linearIndex: i)
                if s > bestScore {
                    bestScore = s
                    bestIndex = i
                }
            }
        }

        let pixelCount = maskHeight * maskWidth
        let sliceOffset = bestIndex * pixelCount
        var rawValues = [Float](repeating: 0, count: pixelCount)
        var minVal = Float.greatestFiniteMagnitude
        var maxVal = -Float.greatestFiniteMagnitude

        for i in 0..<pixelCount {
            let val = readFloat(masks, linearIndex: sliceOffset + i)
            rawValues[i] = val
            if val < minVal { minVal = val }
            if val > maxVal { maxVal = val }
        }

        let isLogit = minVal < -0.05 || maxVal > 1.05
        var grayBytes = [UInt8](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            let prob: Float
            if isLogit {
                prob = 1.0 / (1.0 + exp(-rawValues[i]))
            } else {
                prob = min(1.0, max(0.0, rawValues[i]))
            }
            grayBytes[i] = UInt8((min(1.0, max(0.0, prob)) * 255.0).rounded())
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        let data = Data(grayBytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgMask = CGImage(
                width: maskWidth,
                height: maskHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: maskWidth,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            throw SAM2CoreMLError.predictionFailed("無法建立灰階遮罩影像")
        }

        let maskCI = CIImage(cgImage: cgMask)
        let scaleX = targetExtent.width / CGFloat(maskWidth)
        let scaleY = targetExtent.height / CGFloat(maskHeight)
        let upscaled = maskCI
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: targetExtent.origin.x, y: targetExtent.origin.y))
            .cropped(to: targetExtent)

        return upscaled
    }

    // MARK: - MLMultiArray Helpers

    private func fillZeros(_ array: MLMultiArray) {
        fillMultiArray(array, value: 0)
    }

    private func fillMultiArray(_ array: MLMultiArray, value: Float) {
        let count = array.count
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { ptr[i] = value }
        case .float16:
            let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
            let v = Float16(value)
            for i in 0..<count { ptr[i] = v }
        case .int32:
            let ptr = array.dataPointer.assumingMemoryBound(to: Int32.self)
            let v = Int32(value)
            for i in 0..<count { ptr[i] = v }
        case .int8:
            let ptr = array.dataPointer.assumingMemoryBound(to: Int8.self)
            let v = Int8(clamping: Int(value))
            for i in 0..<count { ptr[i] = v }
        case .double:
            let ptr = array.dataPointer.assumingMemoryBound(to: Double.self)
            let v = Double(value)
            for i in 0..<count { ptr[i] = v }
        @unknown default:
            for i in 0..<count { array[i] = NSNumber(value: value) }
        }
    }

    private func setMultiArrayValue(_ array: MLMultiArray, indices: [Int], value: Float) {
        let strides = array.strides.map { $0.intValue }
        var offset = 0
        for (dim, idx) in indices.enumerated() where dim < strides.count {
            offset += idx * strides[dim]
        }
        setLinearValue(array, index: offset, value: value)
    }

    private func setLinearValue(_ array: MLMultiArray, index: Int, value: Float) {
        switch array.dataType {
        case .float32:
            array.dataPointer.assumingMemoryBound(to: Float.self)[index] = value
        case .float16:
            array.dataPointer.assumingMemoryBound(to: Float16.self)[index] = Float16(value)
        case .int32:
            array.dataPointer.assumingMemoryBound(to: Int32.self)[index] = Int32(value)
        case .int8:
            array.dataPointer.assumingMemoryBound(to: Int8.self)[index] = Int8(clamping: Int(value))
        case .double:
            array.dataPointer.assumingMemoryBound(to: Double.self)[index] = Double(value)
        @unknown default:
            array[index] = NSNumber(value: value)
        }
    }

    private func readFloat(_ array: MLMultiArray, linearIndex: Int) -> Float {
        switch array.dataType {
        case .float32:
            return array.dataPointer.assumingMemoryBound(to: Float.self)[linearIndex]
        case .float16:
            return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[linearIndex])
        case .int32:
            return Float(array.dataPointer.assumingMemoryBound(to: Int32.self)[linearIndex])
        case .int8:
            return Float(array.dataPointer.assumingMemoryBound(to: Int8.self)[linearIndex])
        case .double:
            return Float(array.dataPointer.assumingMemoryBound(to: Double.self)[linearIndex])
        @unknown default:
            return array[linearIndex].floatValue
        }
    }
}
