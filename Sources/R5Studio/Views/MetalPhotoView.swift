import AppKit
import CoreImage
import Metal
import MetalKit
import SwiftUI

struct MetalPhotoView: NSViewRepresentable {
    let ciImage: CIImage?
    let hdrEnabled: Bool
    let zoomScale: CGFloat
    let panOffset: CGSize

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: ImagePipeline.shared.metalDevice)
        mtkView.delegate = context.coordinator
        mtkView.framebufferOnly = false
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        mtkView.colorPixelFormat = .rgba16Float
        mtkView.clearColor = MTLClearColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
        mtkView.colorspace = hdrEnabled
            ? ImagePipeline.shared.workingColorSpace
            : ImagePipeline.shared.displayP3ColorSpace
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = hdrEnabled
        }
        return mtkView
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.ciImage = ciImage
        context.coordinator.hdrEnabled = hdrEnabled
        context.coordinator.zoomScale = zoomScale
        context.coordinator.panOffset = panOffset

        let targetSpace = hdrEnabled
            ? ImagePipeline.shared.workingColorSpace
            : ImagePipeline.shared.displayP3ColorSpace
        if nsView.colorspace != targetSpace {
            nsView.colorspace = targetSpace
        }
        if let metalLayer = nsView.layer as? CAMetalLayer,
           metalLayer.wantsExtendedDynamicRangeContent != hdrEnabled {
            metalLayer.wantsExtendedDynamicRangeContent = hdrEnabled
        }

        nsView.setNeedsDisplay(nsView.bounds)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var ciImage: CIImage?
        var hdrEnabled: Bool = true
        var zoomScale: CGFloat = 1.0
        var panOffset: CGSize = .zero

        private let commandQueue: MTLCommandQueue?

        override init() {
            self.commandQueue = ImagePipeline.shared.metalDevice?.makeCommandQueue()
            super.init()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay(view.bounds)
        }

        func draw(in view: MTKView) {
            guard let commandBuffer = commandQueue?.makeCommandBuffer(),
                  let drawable = view.currentDrawable else {
                return
            }

            let drawableWidth = Int(view.drawableSize.width)
            let drawableHeight = Int(view.drawableSize.height)
            guard drawableWidth > 0, drawableHeight > 0 else { return }

            let targetBounds = CGRect(x: 0, y: 0, width: drawableWidth, height: drawableHeight)
            let background = CIImage(color: CIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0))
                .cropped(to: targetBounds)

            var composite = background
            if let image = ciImage,
               image.extent.width > 0,
               image.extent.height > 0,
               view.bounds.width > 0 {
                let backingScale = view.drawableSize.width / view.bounds.width
                let fitScale = min(
                    view.drawableSize.width / image.extent.width,
                    view.drawableSize.height / image.extent.height
                )
                let totalScale = fitScale * max(1.0, zoomScale)
                let panX = panOffset.width * backingScale
                let panY = -panOffset.height * backingScale
                let tx = view.drawableSize.width / 2.0 - image.extent.midX * totalScale + panX
                let ty = view.drawableSize.height / 2.0 - image.extent.midY * totalScale + panY

                let transform = CGAffineTransform(translationX: tx, y: ty)
                    .scaledBy(x: totalScale, y: totalScale)
                let positioned = image.transformed(by: transform)
                composite = positioned.composited(over: background).cropped(to: targetBounds)
            }

            let destination = CIRenderDestination(
                width: drawableWidth,
                height: drawableHeight,
                pixelFormat: view.colorPixelFormat,
                commandBuffer: commandBuffer,
                mtlTextureProvider: { () -> MTLTexture in
                    drawable.texture
                }
            )
            destination.colorSpace = view.colorspace

            do {
                try ImagePipeline.shared.context.startTask(
                    toRender: composite,
                    from: targetBounds,
                    to: destination,
                    at: .zero
                )
            } catch {
                // Keep previous frame on transient render error
            }

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
