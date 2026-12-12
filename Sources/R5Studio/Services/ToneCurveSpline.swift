import Foundation

/// Fritsch–Carlson Monotone Cubic Hermite Spline (PCHIP) for Lightroom / Photoshop-grade tone curves.
///
/// Guarantees:
/// - Collinear control points (e.g. the default diagonal) evaluate to an exact straight line `y == x` with zero wiggle.
/// - Classic S-curve control points produce a smooth, strictly monotonic S-curve with continuous non-zero slopes
///   at interior points and zero overshoot.
/// - Arbitrary point counts (`>= 2`), unsorted inputs, duplicate X coordinates, and out-of-range inputs are handled safely.
public enum ToneCurveSpline {
    /// Precomputed PCHIP spline representation for fast repeated evaluation (e.g. LUT generation or UI sampling).
    private struct PreparedSpline {
        let xs: [Double]
        let ys: [Double]
        let hs: [Double]
        let ms: [Double]
        let constantValue: Double?

        init(_ points: [CurvePoint]) {
            guard !points.isEmpty else {
                self.xs = []
                self.ys = []
                self.hs = []
                self.ms = []
                self.constantValue = nil
                return
            }

            if points.count == 1 {
                self.xs = []
                self.ys = []
                self.hs = []
                self.ms = []
                self.constantValue = Self.clamp01(points[0].y)
                return
            }

            // Sort by X ascending (preserving relative order for equal X), then deduplicate near-vertical pairs.
            let sorted = points.enumerated()
                .sorted { lhs, rhs in
                    if lhs.element.x != rhs.element.x {
                        return lhs.element.x < rhs.element.x
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)

            var cleanX: [Double] = []
            var cleanY: [Double] = []
            cleanX.reserveCapacity(sorted.count)
            cleanY.reserveCapacity(sorted.count)

            let eps = 1e-6
            for pt in sorted {
                let x = Self.clamp01(pt.x)
                let y = Self.clamp01(pt.y)
                if let lastX = cleanX.last, abs(x - lastX) < eps {
                    // Replace near-duplicate X with latest Y to avoid division by zero.
                    cleanY[cleanY.count - 1] = y
                } else {
                    cleanX.append(x)
                    cleanY.append(y)
                }
            }

            let n = cleanX.count
            if n < 2 {
                self.xs = []
                self.ys = []
                self.hs = []
                self.ms = []
                self.constantValue = cleanY.first ?? 0.0
                return
            }

            var h = [Double](repeating: 0.0, count: n - 1)
            var delta = [Double](repeating: 0.0, count: n - 1)
            for i in 0..<(n - 1) {
                let dx = cleanX[i + 1] - cleanX[i]
                h[i] = dx
                delta[i] = (cleanY[i + 1] - cleanY[i]) / dx
            }

            var m = [Double](repeating: 0.0, count: n)
            if n == 2 {
                m[0] = delta[0]
                m[1] = delta[0]
            } else {
                // Interior tangents via Brodlie / PCHIP weighted harmonic mean.
                for i in 1..<(n - 1) {
                    let dPrev = delta[i - 1]
                    let dNext = delta[i]
                    if dPrev * dNext <= 0.0 {
                        m[i] = 0.0
                    } else {
                        let w1 = 2.0 * h[i] + h[i - 1]
                        let w2 = h[i] + 2.0 * h[i - 1]
                        m[i] = (w1 + w2) / (w1 / dPrev + w2 / dNext)
                    }
                }

                // Shape-preserving non-centered three-point endpoint tangents (PCHIP standard).
                var m0 = ((2.0 * h[0] + h[1]) * delta[0] - h[0] * delta[1]) / (h[0] + h[1])
                if m0 * delta[0] <= 0.0 {
                    m0 = 0.0
                } else if delta[0] * delta[1] < 0.0 && abs(m0) > abs(3.0 * delta[0]) {
                    m0 = 3.0 * delta[0]
                }
                m[0] = m0

                var mn = ((2.0 * h[n - 2] + h[n - 3]) * delta[n - 2] - h[n - 2] * delta[n - 3]) / (h[n - 2] + h[n - 3])
                if mn * delta[n - 2] <= 0.0 {
                    mn = 0.0
                } else if delta[n - 2] * delta[n - 3] < 0.0 && abs(mn) > abs(3.0 * delta[n - 2]) {
                    mn = 3.0 * delta[n - 2]
                }
                m[n - 1] = mn

                // Fritsch–Carlson monotonicity circle enforcement (alpha^2 + beta^2 <= 9).
                for i in 0..<(n - 1) {
                    let d = delta[i]
                    if abs(d) < 1e-12 {
                        m[i] = 0.0
                        m[i + 1] = 0.0
                    } else {
                        let alpha = m[i] / d
                        let beta = m[i + 1] / d
                        let sumSq = alpha * alpha + beta * beta
                        if sumSq > 9.0 {
                            let tau = 3.0 / sumSq.squareRoot()
                            m[i] = tau * alpha * d
                            m[i + 1] = tau * beta * d
                        }
                    }
                }
            }

            self.xs = cleanX
            self.ys = cleanY
            self.hs = h
            self.ms = m
            self.constantValue = nil
        }

        func evaluate(at x: Double) -> Double {
            let cx = Self.clamp01(x)
            if let constantValue {
                return constantValue
            }
            let n = xs.count
            guard n >= 2 else { return cx }

            if cx <= xs[0] {
                return ys[0]
            }
            if cx >= xs[n - 1] {
                return ys[n - 1]
            }

            // Binary search for segment i where xs[i] <= cx <= xs[i + 1].
            var low = 0
            var high = n - 2
            while low < high {
                let mid = (low + high + 1) >> 1
                if xs[mid] <= cx {
                    low = mid
                } else {
                    high = mid - 1
                }
            }

            let i = low
            let hi = hs[i]
            let t = (cx - xs[i]) / hi
            let t2 = t * t
            let t3 = t2 * t

            let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
            let h10 = t3 - 2.0 * t2 + t
            let h01 = -2.0 * t3 + 3.0 * t2
            let h11 = t3 - t2

            let y = h00 * ys[i] + h10 * hi * ms[i] + h01 * ys[i + 1] + h11 * hi * ms[i + 1]
            return Self.clamp01(y)
        }

        private static func clamp01(_ v: Double) -> Double {
            max(0.0, min(1.0, v))
        }
    }

    /// Evaluates the monotone cubic Hermite spline defined by `points` at input luminance `x` in `[0, 1]`.
    public static func evaluate(_ points: [CurvePoint], at x: Double) -> Double {
        PreparedSpline(points).evaluate(at: x)
    }

    /// Builds a 1D floating-point lookup table of length `count` uniformly sampled across `[0, 1]`.
    public static func buildLUT(_ points: [CurvePoint], count: Int = 256) -> [Float] {
        guard count > 0 else { return [] }
        let spline = PreparedSpline(points)
        if count == 1 {
            return [Float(spline.evaluate(at: 0.0))]
        }
        let denom = Double(count - 1)
        var lut = [Float](repeating: 0.0, count: count)
        for i in 0..<count {
            lut[i] = Float(spline.evaluate(at: Double(i) / denom))
        }
        return lut
    }
}
