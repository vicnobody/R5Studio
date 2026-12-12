import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Reference-photo color matching via Monge–Kantorovich Linear (MKL) color transfer
/// (Pitié & Kokaram, 2007) evaluated in a perceptual BT.709 YCbCr space.
///
/// The full transfer collapses to a single 3×3 matrix + bias in perceptual RGB, so it runs
/// as one `CIColorMatrix` GPU pass (< 1 ms), never clamps EDR/HDR values above 1.0,
/// and needs zero Python or Core ML at render time.
public enum ColorMatchEngine {
    public typealias Matrix3 = [Double] // row-major, 9 values
    public typealias Vector3 = [Double] // 3 values

    public struct AffineTransform: Equatable, Sendable {
        public var matrix: Matrix3
        public var bias: Vector3

        public static let identity = AffineTransform(matrix: [1, 0, 0, 0, 1, 0, 0, 0, 1], bias: [0, 0, 0])

        public func apply(_ rgb: Vector3) -> Vector3 {
            let m = mulVec(matrix, rgb)
            return [m[0] + bias[0], m[1] + bias[1], m[2] + bias[2]]
        }
    }

    /// Minimum valid pixels before clipped / near-black samples stop being excluded.
    private static let minimumSamples = 64
    /// Clamp on per-axis gain of the transfer to avoid noise blow-up on flat references.
    private static let gainRange: ClosedRange<Double> = 0.33...3.0

    // MARK: - Statistics

    /// Measures mean & covariance of a perceptual (gamma-encoded) RGB CIImage.
    /// Pixels are read back un-color-managed (`colorSpace: nil`) so the numbers match
    /// exactly what downstream pipeline filters see.
    public static func measure(_ image: CIImage, context: CIContext, sampleEdge: Int = 192) -> ColorMatchStats? {
        let ext = image.extent
        guard ext.width >= 1, ext.height >= 1, ext.width.isFinite, ext.height.isFinite else { return nil }

        let scale = min(1.0, CGFloat(sampleEdge) / max(ext.width, ext.height))
        let w = max(1, Int((ext.width * scale).rounded()))
        let h = max(1, Int((ext.height * scale).rounded()))
        let resized = image
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / ext.width, y: CGFloat(h) / ext.height))

        var buffer = [Float](repeating: 0, count: w * h * 4)
        context.render(
            resized,
            toBitmap: &buffer,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBAf,
            colorSpace: nil
        )
        return stats(fromRGBA: buffer)
    }

    /// Computes robust RGB statistics from interleaved RGBA float samples.
    public static func stats(fromRGBA rgba: [Float]) -> ColorMatchStats? {
        let count = rgba.count / 4
        guard count > 0 else { return nil }

        func accumulate(excludeExtremes: Bool) -> ColorMatchStats? {
            var n = 0.0
            var sum = [0.0, 0.0, 0.0]
            var sumSq = [Double](repeating: 0, count: 9)
            for i in 0..<count {
                let r = Double(rgba[i * 4]), g = Double(rgba[i * 4 + 1]), b = Double(rgba[i * 4 + 2])
                guard r.isFinite, g.isFinite, b.isFinite else { continue }
                if excludeExtremes {
                    let maxC = max(r, max(g, b))
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    if maxC >= 0.995 || luma <= 0.005 { continue }
                }
                let v = [r, g, b]
                n += 1
                for a in 0..<3 {
                    sum[a] += v[a]
                    for c in 0..<3 { sumSq[a * 3 + c] += v[a] * v[c] }
                }
            }
            guard n >= 1 else { return nil }
            let mean = sum.map { $0 / n }
            var cov = [Double](repeating: 0, count: 9)
            for a in 0..<3 {
                for c in 0..<3 {
                    cov[a * 3 + c] = sumSq[a * 3 + c] / n - mean[a] * mean[c]
                }
            }
            return ColorMatchStats(mean: mean, covariance: cov, sampleCount: Int(n))
        }

        if let robust = accumulate(excludeExtremes: true), robust.sampleCount >= minimumSamples {
            return robust
        }
        return accumulate(excludeExtremes: false)
    }

    // MARK: - Transfer

    /// Builds the perceptual-RGB affine transform mapping `source` statistics onto `target`.
    public static func transform(
        source: ColorMatchStats,
        target: ColorMatchStats,
        strength: Double,
        preserveLuminance: Bool
    ) -> AffineTransform {
        let s = max(0, min(1, strength))
        guard s > 0.0001, source.isValid, target.isValid else { return .identity }

        let c = ycc
        let cInv = invert(c) ?? identity3

        let muS = mulVec(c, source.mean)
        var muT = mulVec(c, target.mean)
        let covS = mul(mul(c, source.covariance), transpose(c))
        let covT = mul(mul(c, target.covariance), transpose(c))

        var t = mkl(source: covS, target: covT)

        if preserveLuminance {
            t[0] = 1; t[1] = 0; t[2] = 0
            muT[0] = muS[0]
        }

        // Blend with identity by strength
        var tb = identity3
        for i in 0..<9 { tb[i] = identity3[i] + s * (t[i] - identity3[i]) }
        let mu = (0..<3).map { muS[$0] + s * (muT[$0] - muS[$0]) }

        // RGB affine: M = C⁻¹·Tb·C,  bias = C⁻¹·(mu − Tb·muS)
        let m = mul(mul(cInv, tb), c)
        let tbMuS = mulVec(tb, muS)
        let diff: Vector3 = [mu[0] - tbMuS[0], mu[1] - tbMuS[1], mu[2] - tbMuS[2]]
        let bias = mulVec(cInv, diff)

        guard m.allSatisfy(\.isFinite), bias.allSatisfy(\.isFinite) else { return .identity }
        return AffineTransform(matrix: m, bias: bias)
    }

    /// Applies an affine transform as a single GPU `CIColorMatrix` pass (alpha untouched).
    public static func apply(_ transform: AffineTransform, to image: CIImage) -> CIImage {
        guard transform != .identity else { return image }
        let m = transform.matrix
        let f = CIFilter.colorMatrix()
        f.inputImage = image
        f.rVector = CIVector(x: m[0], y: m[1], z: m[2], w: 0)
        f.gVector = CIVector(x: m[3], y: m[4], z: m[5], w: 0)
        f.bVector = CIVector(x: m[6], y: m[7], z: m[8], w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        f.biasVector = CIVector(x: transform.bias[0], y: transform.bias[1], z: transform.bias[2], w: 0)
        return f.outputImage ?? image
    }

    /// MKL optimal linear map: T = Σs^-½ (Σs^½ Σt Σs^½)^½ Σs^-½, with gain clamping.
    static func mkl(source covS: Matrix3, target covT: Matrix3) -> Matrix3 {
        let eps = 1e-6
        let s = regularize(covS, eps: eps)
        let tt = regularize(covT, eps: eps)
        let sHalf = matrixPower(s, 0.5)
        let sInvHalf = matrixPower(s, -0.5)
        let inner = matrixPower(symmetrize(mul(mul(sHalf, tt), sHalf)), 0.5)
        let t = symmetrize(mul(mul(sInvHalf, inner), sInvHalf))

        // Clamp eigen-gains to keep the transfer well behaved
        let (values, vectors) = eigenSymmetric(t)
        let clamped = values.map { max(gainRange.lowerBound, min(gainRange.upperBound, $0)) }
        return compose(vectors: vectors, values: clamped)
    }

    // MARK: - BT.709 perceptual YCbCr

    static let ycc: Matrix3 = {
        let kr = 0.2126, kg = 0.7152, kb = 0.0722
        return [
            kr, kg, kb,
            -kr / 1.8556, -kg / 1.8556, (1 - kb) / 1.8556,
            (1 - kr) / 1.5748, -kg / 1.5748, -kb / 1.5748
        ]
    }()

    // MARK: - 3×3 linear algebra

    static let identity3: Matrix3 = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    static func mul(_ a: Matrix3, _ b: Matrix3) -> Matrix3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 {
            for j in 0..<3 {
                let x = a[i * 3] * b[j]
                let y = a[i * 3 + 1] * b[3 + j]
                let z = a[i * 3 + 2] * b[6 + j]
                r[i * 3 + j] = x + y + z
            }
        }
        return r
    }

    static func mulVec(_ a: Matrix3, _ v: Vector3) -> Vector3 {
        var r: Vector3 = [0, 0, 0]
        for i in 0..<3 {
            let x = a[i * 3] * v[0]
            let y = a[i * 3 + 1] * v[1]
            let z = a[i * 3 + 2] * v[2]
            r[i] = x + y + z
        }
        return r
    }

    static func transpose(_ a: Matrix3) -> Matrix3 {
        [a[0], a[3], a[6], a[1], a[4], a[7], a[2], a[5], a[8]]
    }

    static func symmetrize(_ a: Matrix3) -> Matrix3 {
        let t = transpose(a)
        return (0..<9).map { (a[$0] + t[$0]) * 0.5 }
    }

    static func regularize(_ a: Matrix3, eps: Double) -> Matrix3 {
        var r = symmetrize(a)
        r[0] += eps; r[4] += eps; r[8] += eps
        return r
    }

    static func invert(_ m: Matrix3) -> Matrix3? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return nil }
        let inv = 1.0 / det
        return [
            (e * i - f * h) * inv, (c * h - b * i) * inv, (b * f - c * e) * inv,
            (f * g - d * i) * inv, (a * i - c * g) * inv, (c * d - a * f) * inv,
            (d * h - e * g) * inv, (b * g - a * h) * inv, (a * e - b * d) * inv
        ]
    }

    /// Symmetric matrix power via eigen-decomposition (eigenvalues floored at 1e-9).
    static func matrixPower(_ a: Matrix3, _ p: Double) -> Matrix3 {
        let (values, vectors) = eigenSymmetric(a)
        return compose(vectors: vectors, values: values.map { pow(max($0, 1e-9), p) })
    }

    /// V · diag(values) · Vᵀ, where V columns are eigenvectors.
    static func compose(vectors v: Matrix3, values: [Double]) -> Matrix3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 {
            for j in 0..<3 {
                var s = 0.0
                for k in 0..<3 { s += v[i * 3 + k] * values[k] * v[j * 3 + k] }
                r[i * 3 + j] = s
            }
        }
        return r
    }

    /// Cyclic Jacobi eigen-decomposition for symmetric 3×3 matrices.
    /// Returns eigenvalues and V (row-major, eigenvectors in columns).
    static func eigenSymmetric(_ input: Matrix3) -> ([Double], Matrix3) {
        var a = symmetrize(input)
        var v = identity3
        for _ in 0..<32 {
            let off = a[1] * a[1] + a[2] * a[2] + a[5] * a[5]
            if off < 1e-22 { break }
            for (p, q) in [(0, 1), (0, 2), (1, 2)] {
                let apq = a[p * 3 + q]
                guard abs(apq) > 1e-300 else { continue }
                let app = a[p * 3 + p], aqq = a[q * 3 + q]
                let theta = (aqq - app) / (2 * apq)
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + sqrt(theta * theta + 1))
                let c = 1 / sqrt(t * t + 1)
                let s = t * c
                for k in 0..<3 {
                    let akp = a[k * 3 + p], akq = a[k * 3 + q]
                    a[k * 3 + p] = c * akp - s * akq
                    a[k * 3 + q] = s * akp + c * akq
                }
                for k in 0..<3 {
                    let apk = a[p * 3 + k], aqk = a[q * 3 + k]
                    a[p * 3 + k] = c * apk - s * aqk
                    a[q * 3 + k] = s * apk + c * aqk
                }
                for k in 0..<3 {
                    let vkp = v[k * 3 + p], vkq = v[k * 3 + q]
                    v[k * 3 + p] = c * vkp - s * vkq
                    v[k * 3 + q] = s * vkp + c * vkq
                }
            }
        }
        return ([a[0], a[4], a[8]], v)
    }
}
