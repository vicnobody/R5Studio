import AppKit
import CoreImage
import Metal
import MetalKit
import simd
import SwiftUI

private struct QuadUniforms {
    var centerNDC: SIMD2<Float>
    var halfSizeNDC: SIMD2<Float>
}

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
}

/// Lightweight main-actor relay that pushes live zoom/pan transforms directly into
/// one or more `MetalPhotoView` coordinators (e.g. Before + After split) so MTKView
/// redraws at locked 60/120fps without triggering SwiftUI view-tree re-layout on every
/// scroll, pinch, or drag tick.
@MainActor
final class MetalTransformRelay {
    private var observers: [ObjectIdentifier: (CGFloat, CGSize) -> Void] = [:]
    private(set) var zoomScale: CGFloat = 1.0
    private(set) var panOffset: CGSize = .zero

    func register(id: ObjectIdentifier, handler: @escaping (CGFloat, CGSize) -> Void) {
        observers[id] = handler
    }

    func unregister(id: ObjectIdentifier) {
        observers.removeValue(forKey: id)
    }

    func push(zoomScale: CGFloat, panOffset: CGSize) {
        guard self.zoomScale != zoomScale || self.panOffset != panOffset else { return }
        self.zoomScale = zoomScale
        self.panOffset = panOffset
        for handler in observers.values {
            handler(zoomScale, panOffset)
        }
    }

    func sync(zoomScale: CGFloat, panOffset: CGSize) {
        self.zoomScale = zoomScale
        self.panOffset = panOffset
    }
}

/// Shared Metal render pipeline for zero-overhead textured quad presentation.
/// Renders a cached `.rgba16Float` GPU texture directly to the MTKView drawable
/// without re-evaluating any Core Image filter graph during pan/zoom.
private final class MetalPhotoQuadPipeline: @unchecked Sendable {
    static let shared = MetalPhotoQuadPipeline()

    let pipelineState: MTLRenderPipelineState?
    let mipmappedSamplerState: MTLSamplerState?
    let linearSamplerState: MTLSamplerState?
    let displayCommandQueue: MTLCommandQueue?
    let bakeCommandQueue: MTLCommandQueue?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuadUniforms {
        float2 centerNDC;
        float2 halfSizeNDC;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut photoQuadVertex(
        uint vertexID [[vertex_id]],
        constant QuadUniforms &u [[buffer(0)]]
    ) {
        const float2 corners[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };

        float2 c = corners[vertexID];
        VertexOut out;
        out.position = float4(u.centerNDC + c * u.halfSizeNDC, 0.0, 1.0);
        out.texCoord = uvs[vertexID];
        return out;
    }

    fragment float4 photoQuadFragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> photoTex [[texture(0)]],
        sampler s [[sampler(0)]]
    ) {
        return photoTex.sample(s, in.texCoord);
    }
    """

    private init() {
        guard let device = ImagePipeline.shared.metalDevice else {
            self.pipelineState = nil
            self.mipmappedSamplerState = nil
            self.linearSamplerState = nil
            self.displayCommandQueue = nil
            self.bakeCommandQueue = nil
            return
        }
        self.displayCommandQueue = device.makeCommandQueue()
        self.bakeCommandQueue = device.makeCommandQueue()

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "photoQuadVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "photoQuadFragment")
            descriptor.colorAttachments[0].pixelFormat = .rgba16Float
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].rgbBlendOperation = .add
            descriptor.colorAttachments[0].alphaBlendOperation = .add
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            self.pipelineState = nil
        }

        let mipDesc = MTLSamplerDescriptor()
        mipDesc.minFilter = .linear
        mipDesc.magFilter = .linear
        mipDesc.mipFilter = .linear
        mipDesc.sAddressMode = .clampToEdge
        mipDesc.tAddressMode = .clampToEdge
        self.mipmappedSamplerState = device.makeSamplerState(descriptor: mipDesc)

        let linearDesc = MTLSamplerDescriptor()
        linearDesc.minFilter = .linear
        linearDesc.magFilter = .linear
        linearDesc.mipFilter = .notMipmapped
        linearDesc.sAddressMode = .clampToEdge
        linearDesc.tAddressMode = .clampToEdge
        self.linearSamplerState = device.makeSamplerState(descriptor: linearDesc)
    }
}

struct MetalPhotoView: NSViewRepresentable {
    let ciImage: CIImage?
    let hdrEnabled: Bool
    let zoomScale: CGFloat
    let panOffset: CGSize
    var isInteractive: Bool = false
    var transformRelay: MetalTransformRelay? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private static func clearColor(for hdrEnabled: Bool) -> MTLClearColor {
        hdrEnabled
            ? MTLClearColorMake(0.0, 0.0, 0.0, 1.0)
            : MTLClearColorMake(0.14, 0.14, 0.15, 1.0)
    }

    func makeNSView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: ImagePipeline.shared.metalDevice)
        mtkView.delegate = context.coordinator
        mtkView.framebufferOnly = (MetalPhotoQuadPipeline.shared.pipelineState != nil)
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        mtkView.preferredFramesPerSecond = 120
        mtkView.colorPixelFormat = .rgba16Float
        mtkView.clearColor = Self.clearColor(for: hdrEnabled)
        mtkView.colorspace = hdrEnabled
            ? ImagePipeline.shared.workingColorSpace
            : ImagePipeline.shared.displayP3ColorSpace
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.presentsWithTransaction = false
            metalLayer.maximumDrawableCount = 3
            metalLayer.wantsExtendedDynamicRangeContent = hdrEnabled
        }
        return mtkView
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        let targetSpace = hdrEnabled
            ? ImagePipeline.shared.workingColorSpace
            : ImagePipeline.shared.displayP3ColorSpace
        let targetClearColor = Self.clearColor(for: hdrEnabled)
        var needsDisplayForLayerChange = false
        if nsView.clearColor.red != targetClearColor.red
            || nsView.clearColor.green != targetClearColor.green
            || nsView.clearColor.blue != targetClearColor.blue
            || nsView.clearColor.alpha != targetClearColor.alpha {
            nsView.clearColor = targetClearColor
            needsDisplayForLayerChange = true
        }
        if nsView.colorspace != targetSpace {
            nsView.colorspace = targetSpace
            needsDisplayForLayerChange = true
        }
        if let metalLayer = nsView.layer as? CAMetalLayer {
            if metalLayer.presentsWithTransaction {
                metalLayer.presentsWithTransaction = false
            }
            if metalLayer.wantsExtendedDynamicRangeContent != hdrEnabled {
                metalLayer.wantsExtendedDynamicRangeContent = hdrEnabled
                needsDisplayForLayerChange = true
            }
        }

        context.coordinator.bind(relay: transformRelay, view: nsView)
        context.coordinator.update(
            ciImage: ciImage,
            hdrEnabled: hdrEnabled,
            zoomScale: zoomScale,
            panOffset: panOffset,
            isInteractive: isInteractive,
            in: nsView
        )
        if needsDisplayForLayerChange {
            nsView.setNeedsDisplay(nsView.bounds)
        }
    }

    static func dismantleNSView(_ nsView: MTKView, coordinator: Coordinator) {
        coordinator.unbindRelay()
        coordinator.releaseGPUResources()
    }

    final class Coordinator: NSObject, MTKViewDelegate, @unchecked Sendable {
        private struct PendingBake: @unchecked Sendable {
            let image: CIImage
            let colorSpace: CGColorSpace
            let mipmapped: Bool
            let generation: UInt64
            let weakView: WeakMTKView
        }

        private let device: MTLDevice?
        private let displayCommandQueue: MTLCommandQueue?
        private let bakeCommandQueue: MTLCommandQueue?
        private let bakeQueue = DispatchQueue(
            label: "com.r5studio.metal.texture-bake",
            qos: .userInteractive
        )

        // Main-actor tracked inputs for identity diffing
        private var lastSourceImage: CIImage?
        private var lastSourceExtent: CGRect?
        private var lastHDREnabled: Bool?
        private var lastBakeRequestTime: CFAbsoluteTime = 0
        private var zoomScale: CGFloat = 1.0
        private var panOffset: CGSize = .zero
        private weak var attachedView: MTKView?
        private weak var registeredRelay: MetalTransformRelay?

        // Lock-protected cached GPU texture state & reusable texture pool
        private let stateLock = NSLock()
        private var cachedTexture: MTLTexture?
        private var previousTexture: MTLTexture?
        private var cachedSourceSize: CGSize = .zero
        private var texturePool: [MTLTexture] = []
        private var bakeGeneration: UInt64 = 0
        private var isBakeInFlight: Bool = false
        private var pendingBake: PendingBake?

        private static let maxTextureDimension: Int = 8192
        private static let maxPoolCount: Int = 4

        override init() {
            self.device = ImagePipeline.shared.metalDevice
            self.displayCommandQueue = MetalPhotoQuadPipeline.shared.displayCommandQueue
            self.bakeCommandQueue = MetalPhotoQuadPipeline.shared.bakeCommandQueue
            super.init()
        }

        @MainActor
        func bind(relay: MetalTransformRelay?, view: MTKView) {
            attachedView = view
            if registeredRelay !== relay {
                if let old = registeredRelay {
                    old.unregister(id: ObjectIdentifier(self))
                }
                registeredRelay = relay
                if let relay {
                    relay.register(id: ObjectIdentifier(self)) { [weak self] zoom, pan in
                        self?.applyDirectTransform(zoomScale: zoom, panOffset: pan)
                    }
                }
            }
        }

        @MainActor
        func unbindRelay() {
            if let old = registeredRelay {
                old.unregister(id: ObjectIdentifier(self))
            }
            registeredRelay = nil
            attachedView = nil
        }

        func releaseGPUResources() {
            stateLock.lock()
            bakeGeneration &+= 1
            pendingBake = nil
            cachedTexture = nil
            previousTexture = nil
            texturePool.removeAll()
            cachedSourceSize = .zero
            stateLock.unlock()
        }

        @MainActor
        private func applyDirectTransform(zoomScale: CGFloat, panOffset: CGSize) {
            guard self.zoomScale != zoomScale || self.panOffset != panOffset else { return }
            self.zoomScale = zoomScale
            self.panOffset = panOffset
            if let view = attachedView {
                view.setNeedsDisplay(view.bounds)
            }
        }

        @MainActor
        func update(
            ciImage: CIImage?,
            hdrEnabled: Bool,
            zoomScale: CGFloat,
            panOffset: CGSize,
            isInteractive: Bool,
            in view: MTKView
        ) {
            let imageChanged: Bool
            if let last = lastSourceImage, let current = ciImage {
                imageChanged = (last !== current)
                    || (lastSourceExtent != current.extent)
                    || (lastHDREnabled != hdrEnabled)
            } else {
                imageChanged = (lastSourceImage != nil) != (ciImage != nil)
                    || (lastHDREnabled != hdrEnabled)
            }

            let effectiveZoom = registeredRelay?.zoomScale ?? zoomScale
            let effectivePan = registeredRelay?.panOffset ?? panOffset
            let transformChanged = (self.zoomScale != effectiveZoom) || (self.panOffset != effectivePan)
            self.zoomScale = effectiveZoom
            self.panOffset = effectivePan

            if imageChanged {
                self.lastSourceImage = ciImage
                self.lastSourceExtent = ciImage?.extent
                self.lastHDREnabled = hdrEnabled

                if let image = ciImage {
                    let now = CFAbsoluteTimeGetCurrent()
                    let rapidUpdate = (now - lastBakeRequestTime) < 0.12
                    lastBakeRequestTime = now
                    let useMipmaps = !(isInteractive || rapidUpdate)
                    scheduleTextureBake(
                        image: image,
                        hdrEnabled: hdrEnabled,
                        mipmapped: useMipmaps,
                        view: view
                    )
                } else {
                    // Keep the last valid cachedTexture displayed if ciImage is transiently nil
                    // so switching photos/styles never flashes black or gray.
                    stateLock.lock()
                    bakeGeneration &+= 1
                    pendingBake = nil
                    stateLock.unlock()
                }
            } else if transformChanged {
                // Pan/zoom ONLY: skip CIImage filter graph completely and redraw cached MTLTexture on GPU
                view.setNeedsDisplay(view.bounds)
            }
        }

        @MainActor
        private func scheduleTextureBake(
            image: CIImage,
            hdrEnabled: Bool,
            mipmapped: Bool,
            view: MTKView
        ) {
            let normalizedImage = Self.normalizedToOriginZero(image)
            let extent = normalizedImage.extent
            guard !extent.isEmpty,
                  extent.width.isFinite,
                  extent.height.isFinite,
                  extent.width > 0,
                  extent.height > 0 else {
                // Keep the last valid cachedTexture displayed instead of clearing to blank.
                stateLock.lock()
                bakeGeneration &+= 1
                pendingBake = nil
                stateLock.unlock()
                return
            }

            let targetColorSpace = hdrEnabled
                ? ImagePipeline.shared.workingColorSpace
                : ImagePipeline.shared.displayP3ColorSpace

            stateLock.lock()
            bakeGeneration &+= 1
            let generation = bakeGeneration
            let request = PendingBake(
                image: normalizedImage,
                colorSpace: targetColorSpace,
                mipmapped: mipmapped,
                generation: generation,
                weakView: WeakMTKView(view)
            )
            if isBakeInFlight {
                // Latest-wins: overwrite any queued bake without saturating the GPU command queue
                pendingBake = request
                stateLock.unlock()
                return
            }
            isBakeInFlight = true
            stateLock.unlock()

            dispatchBake(request)
        }

        private func dispatchBake(_ request: PendingBake) {
            bakeQueue.async { [weak self] in
                guard let self else { return }
                self.bakeTextureOffMainThread(request)
            }
        }

        private func finishBakeAndDrainIfNeeded() {
            stateLock.lock()
            if let next = pendingBake {
                pendingBake = nil
                stateLock.unlock()
                dispatchBake(next)
            } else {
                isBakeInFlight = false
                stateLock.unlock()
            }
        }

        private func bakeTextureOffMainThread(_ request: PendingBake) {
            stateLock.lock()
            let isStaleBeforeStart = (request.generation != bakeGeneration)
            stateLock.unlock()
            if isStaleBeforeStart {
                finishBakeAndDrainIfNeeded()
                return
            }

            guard let device, let bakeCommandQueue else {
                finishBakeAndDrainIfNeeded()
                return
            }

            let image = Self.normalizedToOriginZero(request.image)
            let extent = image.extent
            let maxDim = CGFloat(Self.maxTextureDimension)
            let clampScale = min(1.0, min(maxDim / extent.width, maxDim / extent.height))
            let texWidth = max(1, Int(ceil(extent.width * clampScale)))
            let texHeight = max(1, Int(ceil(extent.height * clampScale)))

            // Scale if exceeding maxTextureDimension (origin is already normalized to 0,0)
            var normalized = image
            if clampScale < 1.0 {
                normalized = normalized.transformed(
                    by: CGAffineTransform(scaleX: clampScale, y: clampScale)
                )
            }
            let renderBounds = CGRect(x: 0, y: 0, width: texWidth, height: texHeight)
            normalized = normalized.cropped(to: renderBounds)

            guard let targetTexture = dequeueOrCreateTexture(
                device: device,
                width: texWidth,
                height: texHeight,
                mipmapped: request.mipmapped
            ) else {
                finishBakeAndDrainIfNeeded()
                return
            }

            guard let commandBuffer = bakeCommandQueue.makeCommandBuffer() else {
                recycleTexture(targetTexture)
                finishBakeAndDrainIfNeeded()
                return
            }
            commandBuffer.label = request.mipmapped
                ? "VividStudio.TextureBake.Mipmapped"
                : "VividStudio.TextureBake.Interactive"

            let destination = CIRenderDestination(
                width: texWidth,
                height: texHeight,
                pixelFormat: .rgba16Float,
                commandBuffer: commandBuffer,
                mtlTextureProvider: { () -> MTLTexture in
                    targetTexture
                }
            )
            destination.colorSpace = request.colorSpace

            do {
                try ImagePipeline.shared.context.startTask(
                    toRender: normalized,
                    from: renderBounds,
                    to: destination,
                    at: .zero
                )
            } catch {
                recycleTexture(targetTexture)
                finishBakeAndDrainIfNeeded()
                return
            }

            // Generate hardware mipmaps only for settled frames; skip during rapid slider drags
            if request.mipmapped,
               targetTexture.mipmapLevelCount > 1,
               let blitEncoder = commandBuffer.makeBlitCommandEncoder() {
                blitEncoder.generateMipmaps(for: targetTexture)
                blitEncoder.endEncoding()
            }

            let texBox = UncheckedSendableBox(value: targetTexture)
            let viewBox = UncheckedSendableBox(value: request.weakView)
            let sourceSize = extent.size
            let generation = request.generation

            commandBuffer.addCompletedHandler { [weak self] _ in
                guard let self else { return }
                var shouldRedraw = false
                var nextBake: PendingBake?

                self.stateLock.lock()
                if generation == self.bakeGeneration || self.cachedTexture == nil {
                    let retired = self.previousTexture
                    self.previousTexture = self.cachedTexture
                    self.cachedTexture = texBox.value
                    let newAspect = sourceSize.height > 0 ? (sourceSize.width / sourceSize.height) : 0
                    let oldAspect = self.cachedSourceSize.height > 0 ? (self.cachedSourceSize.width / self.cachedSourceSize.height) : 0
                    if self.cachedSourceSize == .zero || abs(newAspect - oldAspect) > 0.005 {
                        self.cachedSourceSize = sourceSize
                    }
                    if let retired {
                        self.returnToPoolLocked(retired)
                    }
                    shouldRedraw = true
                } else {
                    self.returnToPoolLocked(texBox.value)
                }

                if let pending = self.pendingBake {
                    self.pendingBake = nil
                    nextBake = pending
                } else {
                    self.isBakeInFlight = false
                }
                self.stateLock.unlock()

                if shouldRedraw {
                    DispatchQueue.main.async {
                        if let view = viewBox.value.view {
                            view.setNeedsDisplay(view.bounds)
                        }
                    }
                }

                if let nextBake {
                    self.dispatchBake(nextBake)
                }
            }

            commandBuffer.commit()
        }

        private static func normalizedToOriginZero(_ image: CIImage) -> CIImage {
            let origin = image.extent.origin
            guard origin.x != 0 || origin.y != 0 else { return image }
            return image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }

        private func dequeueOrCreateTexture(
            device: MTLDevice,
            width: Int,
            height: Int,
            mipmapped: Bool
        ) -> MTLTexture? {
            let wantMip = mipmapped && (width > 1 || height > 1)
            stateLock.lock()
            if let idx = texturePool.firstIndex(where: { tex in
                tex.width == width
                    && tex.height == height
                    && tex.pixelFormat == .rgba16Float
                    && (tex.mipmapLevelCount > 1) == wantMip
            }) {
                let reused = texturePool.remove(at: idx)
                stateLock.unlock()
                return reused
            }
            stateLock.unlock()

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: width,
                height: height,
                mipmapped: wantMip
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }

        private func recycleTexture(_ texture: MTLTexture) {
            stateLock.lock()
            returnToPoolLocked(texture)
            stateLock.unlock()
        }

        private func returnToPoolLocked(_ texture: MTLTexture) {
            if texturePool.contains(where: { $0 === texture }) { return }
            if texturePool.count >= Self.maxPoolCount {
                texturePool.removeFirst()
            }
            texturePool.append(texture)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            stateLock.lock()
            let hasTexture = (cachedTexture != nil)
            stateLock.unlock()
            if hasTexture, size.width > 0, size.height > 0, view.bounds.width > 0, view.bounds.height > 0 {
                view.draw()
            } else {
                view.setNeedsDisplay(view.bounds)
            }
        }

        func draw(in view: MTKView) {
            guard let commandBuffer = displayCommandQueue?.makeCommandBuffer(),
                  let drawable = view.currentDrawable else {
                return
            }
            commandBuffer.label = "VividStudio.PhotoDisplay"

            let drawableWidth = view.drawableSize.width
            let drawableHeight = view.drawableSize.height
            guard drawableWidth > 0, drawableHeight > 0 else { return }

            stateLock.lock()
            let texture = cachedTexture
            let sourceSize = cachedSourceSize
            stateLock.unlock()

            let quadPipeline = MetalPhotoQuadPipeline.shared
            if let pipelineState = quadPipeline.pipelineState,
               let mipSampler = quadPipeline.mipmappedSamplerState,
               let linearSampler = quadPipeline.linearSamplerState,
               let renderPassDescriptor = view.currentRenderPassDescriptor {
                renderPassDescriptor.colorAttachments[0].loadAction = .clear
                renderPassDescriptor.colorAttachments[0].clearColor = view.clearColor
                renderPassDescriptor.colorAttachments[0].storeAction = .store

                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    if let texture, view.bounds.width > 0 {
                        let imgW = sourceSize.width > 0 ? sourceSize.width : CGFloat(texture.width)
                        let imgH = sourceSize.height > 0 ? sourceSize.height : CGFloat(texture.height)
                        let backingScale = drawableWidth / view.bounds.width
                        let fitScale = min(drawableWidth / imgW, drawableHeight / imgH)
                        let totalScale = fitScale * max(1.0, zoomScale)

                        let quadW = imgW * totalScale
                        let quadH = imgH * totalScale
                        let halfW = Float(quadW / drawableWidth)
                        let halfH = Float(quadH / drawableHeight)
                        let centerX = Float((2.0 * panOffset.width * backingScale) / drawableWidth)
                        let centerY = Float((-2.0 * panOffset.height * backingScale) / drawableHeight)

                        var uniforms = QuadUniforms(
                            centerNDC: SIMD2<Float>(centerX, centerY),
                            halfSizeNDC: SIMD2<Float>(halfW, halfH)
                        )

                        let sampler = texture.mipmapLevelCount > 1 ? mipSampler : linearSampler
                        encoder.setRenderPipelineState(pipelineState)
                        encoder.setVertexBytes(&uniforms, length: MemoryLayout<QuadUniforms>.stride, index: 0)
                        encoder.setFragmentTexture(texture, index: 0)
                        encoder.setFragmentSamplerState(sampler, index: 0)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    }
                    encoder.endEncoding()
                }

                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            // Fallback path if Metal shader pipeline is unavailable: still draws from cached MTLTexture
            let targetBounds = CGRect(x: 0, y: 0, width: Int(drawableWidth), height: Int(drawableHeight))
            let clear = view.clearColor
            let background = CIImage(color: CIColor(red: clear.red, green: clear.green, blue: clear.blue, alpha: clear.alpha))
                .cropped(to: targetBounds)

            var composite = background
            if let texture, view.bounds.width > 0 {
                let rawTexCI = CIImage(
                    mtlTexture: texture,
                    options: [
                        .colorSpace: view.colorspace ?? ImagePipeline.shared.workingColorSpace
                    ]
                )
                if let rawTexCI, rawTexCI.extent.width > 0, rawTexCI.extent.height > 0 {
                    let texCI = rawTexCI.oriented(.downMirrored)
                    let backingScale = drawableWidth / view.bounds.width
                    let fitScale = min(drawableWidth / texCI.extent.width, drawableHeight / texCI.extent.height)
                    let totalScale = fitScale * max(1.0, zoomScale)
                    let panX = panOffset.width * backingScale
                    let panY = -panOffset.height * backingScale
                    let tx = drawableWidth / 2.0 - texCI.extent.midX * totalScale + panX
                    let ty = drawableHeight / 2.0 - texCI.extent.midY * totalScale + panY
                    let transform = CGAffineTransform(translationX: tx, y: ty)
                        .scaledBy(x: totalScale, y: totalScale)
                    composite = texCI.transformed(by: transform).composited(over: background).cropped(to: targetBounds)
                }
            }

            let destination = CIRenderDestination(
                width: Int(drawableWidth),
                height: Int(drawableHeight),
                pixelFormat: view.colorPixelFormat,
                commandBuffer: commandBuffer,
                mtlTextureProvider: { () -> MTLTexture in
                    drawable.texture
                }
            )
            destination.colorSpace = view.colorspace
            _ = try? ImagePipeline.shared.context.startTask(
                toRender: composite,
                from: targetBounds,
                to: destination,
                at: .zero
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}

private final class WeakMTKView: @unchecked Sendable {
    weak var view: MTKView?
    init(_ view: MTKView) {
        self.view = view
    }
}
