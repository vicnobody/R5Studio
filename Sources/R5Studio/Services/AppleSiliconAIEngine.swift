import AppKit
import CoreImage
import CoreML
import Foundation
import Vision

public final class AppleSiliconAIEngine: @unchecked Sendable {
    public static let shared = AppleSiliconAIEngine()

    /// Default Core ML configuration targeting CPU + GPU + Apple Neural Engine (NPU).
    public static var preferredComputeConfig: MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        return config
    }

    private init() {}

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
}
