import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import Foundation
import Metal

public final class VicLUTEngine: @unchecked Sendable {
    public static let shared = VicLUTEngine()

    private let lutDim = 33
    private let numBasis = 5
    private let inputSize = 256

    private let modelDirectory: URL
    private let packageURL: URL
    private let compiledURL: URL
    private let basisURL: URL

    private let lock = NSLock()
    private var mlModel: MLModel?
    private var basisFloats: [Float]?
    private var didAttemptLoad = false

    private let ciContext: CIContext
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let cubeCache = NSCache<NSString, NSData>()

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VividStudio/Models/vic_ia3dlut", isDirectory: true)
        self.modelDirectory = dir
        self.packageURL = dir.appendingPathComponent("VicIA3DLUT.mlpackage", isDirectory: true)
        self.compiledURL = dir.appendingPathComponent("VicIA3DLUT.mlmodelc", isDirectory: true)
        self.basisURL = dir.appendingPathComponent("vic_basis_luts.bin", isDirectory: false)

        let options: [CIContextOption: Any] = [
            .useSoftwareRenderer: false,
            .highQualityDownsample: true
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
        self.cubeCache.countLimit = 64
    }

    public var isAvailable: Bool {
        FileManager.default.fileExists(atPath: basisURL.path)
            && (FileManager.default.fileExists(atPath: compiledURL.path)
                || FileManager.default.fileExists(atPath: packageURL.path))
    }

    /// Applies the personalized Vic Image-Adaptive 3D LUT to a perceptual sRGB CIImage.
    public func apply(to perceptualImage: CIImage, cacheKey: String) -> CIImage {
        let key = cacheKey as NSString
        let cubeData: Data
        if let cached = cubeCache.object(forKey: key) {
            cubeData = cached as Data
        } else {
            guard let generated = computeCubeData(for: perceptualImage) else {
                return perceptualImage
            }
            cubeCache.setObject(generated as NSData, forKey: key)
            cubeData = generated
        }

        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = perceptualImage
        filter.cubeDimension = Float(lutDim)
        filter.cubeData = cubeData
        filter.colorSpace = srgbColorSpace
        return filter.outputImage ?? perceptualImage
    }

    // MARK: - Core ML Inference + Basis LUT Blending

    private func ensureLoaded() -> (MLModel, [Float])? {
        lock.lock()
        defer { lock.unlock() }

        if let model = mlModel, let basis = basisFloats {
            return (model, basis)
        }
        if didAttemptLoad {
            return nil
        }
        didAttemptLoad = true

        guard let basisRaw = try? Data(contentsOf: basisURL) else {
            return nil
        }
        let expectedCount = numBasis * lutDim * lutDim * lutDim * 3
        guard basisRaw.count == expectedCount * MemoryLayout<Float>.size else {
            return nil
        }
        let floats = basisRaw.withUnsafeBytes { ptr in
            Array(ptr.bindMemory(to: Float.self))
        }

        let config = MLModelConfiguration()
        config.computeUnits = .all

        let modelToUse: MLModel?
        if FileManager.default.fileExists(atPath: compiledURL.path),
           let loaded = try? MLModel(contentsOf: compiledURL, configuration: config) {
            modelToUse = loaded
        } else if FileManager.default.fileExists(atPath: packageURL.path),
                  let tempCompiled = try? MLModel.compileModel(at: packageURL) {
            try? FileManager.default.removeItem(at: compiledURL)
            try? FileManager.default.copyItem(at: tempCompiled, to: compiledURL)
            let loadTarget = FileManager.default.fileExists(atPath: compiledURL.path) ? compiledURL : tempCompiled
            modelToUse = try? MLModel(contentsOf: loadTarget, configuration: config)
        } else {
            modelToUse = nil
        }

        guard let modelToUse else { return nil }
        self.mlModel = modelToUse
        self.basisFloats = floats
        return (modelToUse, floats)
    }

    private func computeCubeData(for perceptualImage: CIImage) -> Data? {
        guard let (model, basis) = ensureLoaded() else { return nil }
        guard let multiArray = makeInputMultiArray(from: perceptualImage) else { return nil }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["image": multiArray]),
              let output = try? model.prediction(from: provider),
              let weightsArray = output.featureValue(for: "weights")?.multiArrayValue,
              weightsArray.count >= numBasis else {
            return nil
        }

        var weights = [Float](repeating: 0, count: numBasis)
        for k in 0..<numBasis {
            weights[k] = weightsArray[k].floatValue
        }

        let strideK = lutDim * lutDim * lutDim * 3
        let strideR = lutDim * lutDim * 3
        let strideG = lutDim * 3

        let cubeCount = lutDim * lutDim * lutDim * 4
        var cube = [Float](repeating: 1.0, count: cubeCount)

        // CIColorCubeWithColorSpace expects B outermost, G middle, R innermost
        for b in 0..<lutDim {
            for g in 0..<lutDim {
                for r in 0..<lutDim {
                    var outR: Float = 0
                    var outG: Float = 0
                    var outB: Float = 0
                    let rgbOffset = r * strideR + g * strideG + b * 3
                    for k in 0..<numBasis {
                        let w = weights[k]
                        let base = k * strideK + rgbOffset
                        outR += w * basis[base]
                        outG += w * basis[base + 1]
                        outB += w * basis[base + 2]
                    }
                    let cubeIdx = (b * lutDim * lutDim + g * lutDim + r) * 4
                    cube[cubeIdx] = min(1.0, max(0.0, outR))
                    cube[cubeIdx + 1] = min(1.0, max(0.0, outG))
                    cube[cubeIdx + 2] = min(1.0, max(0.0, outB))
                    cube[cubeIdx + 3] = 1.0
                }
            }
        }

        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func makeInputMultiArray(from image: CIImage) -> MLMultiArray? {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return nil }

        let sx = CGFloat(inputSize) / ext.width
        let sy = CGFloat(inputSize) / ext.height
        let resized = image
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        let bounds = CGRect(x: 0, y: 0, width: inputSize, height: inputSize)
        var rgba = [UInt8](repeating: 0, count: inputSize * inputSize * 4)
        ciContext.render(
            resized,
            toBitmap: &rgba,
            rowBytes: inputSize * 4,
            bounds: bounds,
            format: .RGBA8,
            colorSpace: srgbColorSpace
        )

        guard let array = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: inputSize), NSNumber(value: inputSize)],
            dataType: .float32
        ) else {
            return nil
        }

        let planeSize = inputSize * inputSize
        let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<planeSize {
            let p = i * 4
            ptr[i] = Float(rgba[p]) * inv255
            ptr[planeSize + i] = Float(rgba[p + 1]) * inv255
            ptr[planeSize * 2 + i] = Float(rgba[p + 2]) * inv255
        }
        return array
    }
}
