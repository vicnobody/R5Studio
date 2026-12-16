import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
import SwiftUI

struct DrawnGuideLine: Identifiable {
    let id = UUID()
    var start: CGPoint
    var end: CGPoint
    var isVertical: Bool
    var residualAngleDeg: Double = 0
}

@MainActor
private final class CanvasGestureScratch {
    var dragStartOffset: CGSize = .zero
    var isDragging: Bool = false
    var magnifyStartZoom: CGFloat?
    var magnifyStartPan: CGSize?
    var scrollCommitTask: Task<Void, Never>?
    var zoomDecodeTask: Task<Void, Never>?
    var zoomAnimationTimer: Timer?
    var zoomAnimationTick: (() -> Void)?
    var pendingClickZoomRollback: (zoom: CGFloat, pan: CGSize, time: CFAbsoluteTime, location: CGPoint)?
    var lastReportedPhotoWidth: CGFloat = 0
    var lastDecodedZoomTier: Int = 0
}

struct ZoomablePhotoCanvas: View {
    let ciImage: CIImage
    var beforeCIImage: CIImage? = nil
    var showBeforeAfter: Bool = false
    let hdrEnabled: Bool
    @Binding var zoomScale: CGFloat
    @Binding var panOffset: CGSize
    @Binding var showSpatialGuides: Bool
    @Binding var isCropping: Bool
    var isRotatingGeometry: Bool = false
    var originalAspectRatio: CGFloat = 1.5
    @Binding var cropRect: NormalizedRect?
    var cropAspectRatio: CropAspectRatio
    var activeAITool: AIToolMode = .none
    var activeMaskOverlay: CIImage? = nil
    var aiMaskBrushSize: CGFloat = 28
    @Binding var aiMaskStrokes: [[CGPoint]]
    @Binding var aiMaskBox: CGRect?
    var onApplyGeometry: (_ rotationDelta: Double, _ perspVDelta: Double, _ perspHDelta: Double) -> Void
    var onCommitCrop: () -> Void
    var onZoomChanged: () -> Void
    var interactiveOverlaysEnabled: Bool = true
    var onDoubleClickPhoto: (() -> Void)? = nil
    var onDisplayedPhotoWidthChanged: ((CGFloat) -> Void)? = nil
    var rotationDegrees: Double = 0.0
    var isPickingFocusPoint: Bool = false
    var focusPoint: CGPoint? = nil
    var onPickFocusPoint: ((CGPoint) -> Void)? = nil
    var isSelectingSAMObject: Bool = false
    var onSAMSelectPoint: ((CGPoint) -> Void)? = nil
    var onSAMSelectBox: ((CGRect) -> Void)? = nil
    var onCancelSAMSelection: (() -> Void)? = nil
    var healingStrokes: [HealingStroke] = []
    var healingBrushMode: HealingBrushMode = .heal
    var healingBrushSize: CGFloat = 34
    var photoPixelWidth: CGFloat = 0
    var healingBrushFeather: Double = 0.45
    var healingBrushOpacity: Double = 1.0
    var selectedHealingStrokeID: UUID? = nil
    var customHealingSourcePoint: HealingPoint? = nil
    var onAddHealingStroke: ((HealingStroke) -> Void)? = nil
    var onUpdateHealingStrokeSource: ((UUID, HealingPoint) -> Void)? = nil
    var onSelectHealingStroke: ((UUID?) -> Void)? = nil
    var onDeleteHealingStroke: ((UUID) -> Void)? = nil
    var onSetCustomHealingSource: ((HealingPoint) -> Void)? = nil
    var showHealingBrushCenterPreview: Bool = false
    var isSD15HealingAvailable: Bool = false
    var healingSD15Steps: Int = 4
    var isQwenHealingAvailable: Bool = false
    var healingQwenSteps: Int = 6
    var isSAMClickHealActive: Bool = false
    var onSAMClickHeal: ((CGPoint) -> Void)? = nil
    var onSAMSmartBrush: (([CGPoint]) -> Void)? = nil
    var samSelectionOverlayImage: CGImage? = nil
    var sam3SelectionBox: CGRect? = nil
    var showHealingMaskOverlay: Bool = true
    var showSD15ROIBox: Bool = false
    var pendingSD15Strokes: [HealingStroke] = []
    var activeSD15StrokeID: UUID? = nil
    var onUpdateSD15ROIScale: ((Double, Bool) -> Void)? = nil

    @State private var transformRelay = MetalTransformRelay()
    @State private var gestureScratch = CanvasGestureScratch()
    @State private var overlayZoom: CGFloat = 1.0
    @State private var overlayPan: CGSize = .zero
    @State private var hudZoomScale: CGFloat = 1.0
    @State private var isPressingBefore: Bool = false
    @State private var activeGuideLine: DrawnGuideLine?
    @State private var drawnLines: [DrawnGuideLine] = []
    @State private var lastSyncedRotationDegrees: Double = 0.0
    @State private var currentMaskStroke: [CGPoint] = []
    @State private var currentHealingPoints: [HealingPoint] = []
    @State private var healingHoverLocation: CGPoint? = nil
    @State private var isHoveringHealingPin: Bool = false
    @State private var samSelectionBox: CGRect? = nil
    @State private var zoomLimitHintVisible: Bool = false
    @State private var zoomLimitHintTask: Task<Void, Never>? = nil

    private let standard100ZoomScale: CGFloat = 2.0

    private var effectiveZoomScale: CGFloat {
        transformRelay.zoomScale
    }

    private var effectivePanOffset: CGSize {
        transformRelay.panOffset
    }

    private var needsOverlayTransformSync: Bool {
        guard interactiveOverlaysEnabled && !isCropping else { return false }
        return activeAITool == .inpaint
            || activeAITool == .healingBrush
            || showHealingMaskOverlay
            || !pendingSD15Strokes.isEmpty
            || samSelectionOverlayImage != nil
            || sam3SelectionBox != nil
            || showSpatialGuides
            || isPickingFocusPoint
            || isSelectingSAMObject
    }

    private func applyLiveTransform(zoom: CGFloat, pan: CGSize) {
        transformRelay.push(zoomScale: zoom, panOffset: pan)
        if needsOverlayTransformSync {
            overlayZoom = zoom
            overlayPan = pan
        }
        let crossedThreshold = (zoom > 1.05) != (hudZoomScale > 1.05)
        if crossedThreshold || abs(zoom - hudZoomScale) >= 0.05 {
            hudZoomScale = zoom
        }
    }

    private var isFocusPointPickingActive: Bool {
        interactiveOverlaysEnabled
            && isPickingFocusPoint
            && !showBeforeAfter
            && !isCropping
            && !showSpatialGuides
            && activeAITool != .inpaint
    }

    private var isSAMSelectionActive: Bool {
        interactiveOverlaysEnabled
            && isSelectingSAMObject
            && !showBeforeAfter
            && !isCropping
            && !showSpatialGuides
            && activeAITool != .inpaint
    }

    private var isBeforeAfterPressEnabled: Bool {
        showBeforeAfter
            && !isCropping
            && !showSpatialGuides
            && !(interactiveOverlaysEnabled && activeAITool == .inpaint)
    }

    @ViewBuilder
    private func sam3SelectionOverlay(imageFrame: CGRect) -> some View {
        ZStack {
            if let samCG = samSelectionOverlayImage {
                Image(decorative: samCG, scale: 1.0)
                    .resizable()
                    .frame(width: imageFrame.width, height: imageFrame.height)
                    .position(x: imageFrame.midX, y: imageFrame.midY)
                    .allowsHitTesting(false)
            }
            if let box = sam3SelectionBox {
                let bw = max(8.0, box.width * imageFrame.width)
                let bh = max(8.0, box.height * imageFrame.height)
                let cx = imageFrame.minX + box.midX * imageFrame.width
                let cy = imageFrame.minY + box.midY * imageFrame.height
                Rectangle()
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                    .frame(width: bw, height: bh)
                    .position(x: cx, y: cy)
                    .allowsHitTesting(false)
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let activeContainerSize = geo.size
            let baseCIImage = (showBeforeAfter && isPressingBefore && !isCropping)
                ? (beforeCIImage ?? ciImage)
                : ciImage
            let displayedCIImage = (showBeforeAfter && isPressingBefore && !isCropping)
                ? baseCIImage
                : Self.compositeMaskOverlay(activeMaskOverlay, onto: baseCIImage)
            let imageFrame = fittedImageRect(imageSize: ciImage.extent.size, containerSize: activeContainerSize)

            ZStack {
                ZStack {
                    MetalPhotoView(
                        ciImage: displayedCIImage,
                        hdrEnabled: hdrEnabled,
                        zoomScale: (isCropping || isRotatingGeometry) ? 1.0 : zoomScale,
                        panOffset: (isCropping || isRotatingGeometry) ? .zero : panOffset,
                        transformRelay: (isCropping || isRotatingGeometry) ? nil : transformRelay
                    )
                    .transaction { $0.animation = nil }

                    if interactiveOverlaysEnabled && (isRotatingGeometry || (isCropping && abs(rotationDegrees) > 0.01)) {
                        RotationInscribedCropOverlay(
                            imageFrame: imageFrame,
                            originalAspectRatio: originalAspectRatio,
                            rotationDegrees: rotationDegrees,
                            showAngleBadge: isRotatingGeometry
                        )
                    }

                    if interactiveOverlaysEnabled && activeAITool == .inpaint && !isCropping {
                        AIMaskOverlay(
                            imageFrame: imageFrame,
                            strokes: aiMaskStrokes,
                            currentStroke: currentMaskStroke,
                            brushSize: aiMaskBrushSize,
                            maskBox: aiMaskBox
                        )
                        .scaleEffect(overlayZoom)
                        .offset(overlayPan)
                        .animation(nil, value: overlayZoom)
                        .animation(nil, value: overlayPan)
                    }

                    if interactiveOverlaysEnabled && !isCropping,
                       (samSelectionOverlayImage != nil || sam3SelectionBox != nil) {
                        sam3SelectionOverlay(imageFrame: imageFrame)
                            .scaleEffect(overlayZoom)
                            .offset(overlayPan)
                            .animation(nil, value: overlayZoom)
                            .animation(nil, value: overlayPan)
                    }

                    let effectiveBrushFeather: Double = healingBrushMode.isGenerative ? 0.10 : healingBrushFeather
                    let shouldShowHealingOverlay = interactiveOverlaysEnabled
                        && !isCropping
                        && (activeAITool == .healingBrush || !pendingSD15Strokes.isEmpty || (showHealingMaskOverlay && !healingStrokes.isEmpty))
                    if shouldShowHealingOverlay {
                        HealingBrushOverlay(
                            imageFrame: imageFrame,
                            strokes: healingStrokes,
                            pendingSD15Strokes: pendingSD15Strokes,
                            activeSD15StrokeID: activeSD15StrokeID,
                            currentPoints: currentHealingPoints,
                            activeMode: healingBrushMode,
                            brushSize: healingBrushSize / max(1.0, overlayZoom),
                            feather: effectiveBrushFeather,
                            selectedStrokeID: selectedHealingStrokeID,
                            customSourcePoint: customHealingSourcePoint,
                            showPins: activeAITool == .healingBrush || showHealingMaskOverlay,
                            showSD15ROIBox: showSD15ROIBox,
                            onSelectStroke: { id in onSelectHealingStroke?(id) },
                            onDeleteStroke: { id in onDeleteHealingStroke?(id) },
                            onUpdateSourceOffset: { id, offset in onUpdateHealingStrokeSource?(id, offset) },
                            onUpdateSD15ROIScale: { scale, reroll in onUpdateSD15ROIScale?(scale, reroll) }
                        )
                        .scaleEffect(overlayZoom)
                        .offset(overlayPan)
                        .animation(nil, value: overlayZoom)
                        .animation(nil, value: overlayPan)
                    }
                }

                let canPaintHealing = (healingBrushMode != .flux2Generative || isSD15HealingAvailable)
                    && (healingBrushMode != .qwenGenerative || isQwenHealingAvailable)
                let effectiveCursorFeather: Double = healingBrushMode.isGenerative ? 0.10 : healingBrushFeather
                if interactiveOverlaysEnabled && activeAITool == .healingBrush && !isCropping && canPaintHealing {
                    if let hoverPt = healingHoverLocation, !isHoveringHealingPin {
                        FeatherBrushPreviewCircle(
                            diameter: healingBrushSize,
                            feather: effectiveCursorFeather
                        )
                        .position(hoverPt)
                        .allowsHitTesting(false)
                    }
                    if showHealingBrushCenterPreview {
                        let actualPhotoPx: Int = {
                            guard photoPixelWidth > 10, imageFrame.width > 10 else {
                                return Int(healingBrushSize.rounded())
                            }
                            let px = (healingBrushSize / max(1.0, effectiveZoomScale)) * (photoPixelWidth / imageFrame.width)
                            return max(1, Int(px.rounded()))
                        }()
                        VStack(spacing: 6) {
                            FeatherBrushPreviewCircle(
                                diameter: healingBrushSize,
                                feather: effectiveCursorFeather
                            )
                            Text("大小 \(Int(healingBrushSize))pt (原圖 \(actualPhotoPx)px) · 羽化 \(Int(effectiveCursorFeather * 100))%")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .position(x: activeContainerSize.width / 2, y: activeContainerSize.height / 2)
                        .allowsHitTesting(false)
                    }
                }

                if interactiveOverlaysEnabled && showSpatialGuides && !isCropping {
                    SpatialGuideOverlay(
                        size: geo.size,
                        imageFrame: imageFrame,
                        zoomScale: overlayZoom,
                        panOffset: overlayPan,
                        drawnLines: drawnLines,
                        activeLine: activeGuideLine
                    )
                }

                if isFocusPointPickingActive, let focusPoint {
                    FocusPointReticleOverlay(
                        size: geo.size,
                        imageFrame: imageFrame,
                        focusPoint: focusPoint,
                        zoomScale: overlayZoom,
                        panOffset: overlayPan
                    )
                }

                if isSAMSelectionActive, let box = samSelectionBox, box.width > 0.002, box.height > 0.002 {
                    SAMSelectionBoxOverlay(imageFrame: imageFrame, box: box)
                        .scaleEffect(overlayZoom)
                        .offset(overlayPan)
                        .animation(nil, value: overlayZoom)
                        .animation(nil, value: overlayPan)
                }

                if interactiveOverlaysEnabled && isCropping {
                    CropOverlayView(
                        imageFrame: imageFrame,
                        cropRect: $cropRect,
                        aspectRatio: cropAspectRatio,
                        onDone: {
                            isCropping = false
                            onCommitCrop()
                        }
                    )
                } else {
                    ScrollWheelCatcher { deltaX, deltaY, isTrackpad, cursorLocation in
                        cancelZoomAnimation()
                        gestureScratch.pendingClickZoomRollback = nil
                        let oldScale = effectiveZoomScale
                        let oldPan = effectivePanOffset
                        let hasControl = NSEvent.modifierFlags.contains(.control)

                        // Two-finger trackpad gesture on photo pans smoothly instead of zooming (unless Control is held)
                        if isTrackpad && !hasControl {
                            guard oldScale > 1.01 else { return }
                            let rawPan = CGSize(
                                width: oldPan.width + deltaX,
                                height: oldPan.height + deltaY
                            )
                            let clamped = clampedPanOffset(rawPan, zoom: oldScale, imageFrame: imageFrame, containerSize: activeContainerSize)
                            applyLiveTransform(zoom: oldScale, pan: clamped)
                            scheduleScrollCommit(zoom: oldScale, pan: clamped)
                            return
                        }

                        let zoomDelta = abs(deltaY) >= abs(deltaX) ? deltaY : deltaX
                        let normalizedDelta = isTrackpad ? zoomDelta * 0.15 : zoomDelta
                        let factor = 1.0 + normalizedDelta * 0.03
                        let requestedScale = oldScale * factor
                        let newScale: CGFloat
                        if hasControl {
                            newScale = min(8.0, max(1.0, requestedScale))
                        } else if normalizedDelta > 0 {
                            if oldScale >= standard100ZoomScale - 0.01 {
                                // Already at or above 100%; do not jump back to Fit, show hint instead
                                showZoomLimitHint()
                                return
                            }
                            let capped = min(standard100ZoomScale, max(1.0, requestedScale))
                            if capped >= standard100ZoomScale - 0.01 {
                                showZoomLimitHint()
                            }
                            newScale = capped
                        } else {
                            // Zooming out smoothly without snapping back
                            newScale = max(1.0, requestedScale)
                        }

                        let newPan: CGSize
                        if newScale <= 1.01 {
                            newPan = .zero
                        } else {
                            let center = CGPoint(x: activeContainerSize.width / 2, y: activeContainerSize.height / 2)
                            let ratio = newScale / oldScale
                            let dx = cursorLocation.x - center.x
                            let dy = cursorLocation.y - center.y
                            let rawPan = CGSize(
                                width: dx * (1 - ratio) + oldPan.width * ratio,
                                height: dy * (1 - ratio) + oldPan.height * ratio
                            )
                            newPan = clampedPanOffset(rawPan, zoom: newScale, imageFrame: imageFrame, containerSize: activeContainerSize)
                        }

                        let finalScale = newScale <= 1.01 ? 1.0 : newScale
                        applyLiveTransform(zoom: finalScale, pan: newPan)

                        scheduleScrollCommit(zoom: finalScale, pan: newPan)
                        scheduleDebouncedHighResDecode(for: finalScale, immediate: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard interactiveOverlaysEnabled && activeAITool == .healingBrush && !isCropping else {
                    if healingHoverLocation != nil { healingHoverLocation = nil }
                    if isHoveringHealingPin { isHoveringHealingPin = false }
                    return
                }
                switch phase {
                case .active(let location):
                    healingHoverLocation = location
                    let hit = hitTestsExistingHealingPin(
                        at: location,
                        containerSize: activeContainerSize,
                        imageFrame: imageFrame
                    )
                    if isHoveringHealingPin != hit {
                        isHoveringHealingPin = hit
                    }
                case .ended:
                    healingHoverLocation = nil
                    if isHoveringHealingPin { isHoveringHealingPin = false }
                }
            }
            .onChange(of: isHoveringHealingPin) { _, hoveringPin in
                if interactiveOverlaysEnabled && activeAITool == .healingBrush && !isCropping && hoveringPin {
                    NSCursor.pointingHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            .onChange(of: "\(activeAITool.rawValue)_\(showHealingMaskOverlay)") { _, _ in
                // Always sync overlay transform with live GPU zoom/pan so brush strokes & masks align 1:1 with the photo
                overlayZoom = transformRelay.zoomScale
                overlayPan = transformRelay.panOffset
                if activeAITool != .healingBrush {
                    isHoveringHealingPin = false
                    healingHoverLocation = nil
                    NSCursor.arrow.set()
                }
            }
            .onAppear {
                overlayZoom = transformRelay.zoomScale
                overlayPan = transformRelay.panOffset
            }
            .onDisappear {
                NSCursor.arrow.set()
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !isCropping else { return }

                        // Healing / Clone / FLUX.2 / Qwen / SAM 3 Smart Brush mode
                        if interactiveOverlaysEnabled && activeAITool == .healingBrush {
                            if isSAMClickHealActive {
                                let normPt = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                currentHealingPoints.append(HealingPoint(x: normPt.x, y: normPt.y))
                                return
                            }
                            guard (healingBrushMode != .flux2Generative || isSD15HealingAvailable),
                                  (healingBrushMode != .qwenGenerative || isQwenHealingAvailable) else {
                                return
                            }
                            if NSEvent.modifierFlags.contains(.option) {
                                let normPt = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                onSetCustomHealingSource?(HealingPoint(x: normPt.x, y: normPt.y))
                                return
                            }
                            let normPt = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                            currentHealingPoints.append(HealingPoint(x: normPt.x, y: normPt.y))
                            return
                        }

                        // AI Mask Brush / Box mode (normalized [0...1] image coordinates)

                        if interactiveOverlaysEnabled && activeAITool == .inpaint {
                            if NSEvent.modifierFlags.contains(.shift) {
                                let p1 = screenToNormImage(value.startLocation, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let p2 = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let x = min(p1.x, p2.x)
                                let y = min(p1.y, p2.y)
                                let w = abs(p2.x - p1.x)
                                let h = abs(p2.y - p1.y)
                                aiMaskBox = CGRect(x: x, y: y, width: w, height: h)
                            } else {
                                let normPt = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                currentMaskStroke.append(normPt)
                            }
                            return
                        }

                        // Unified Auto-Detecting Guided Reference Line mode
                        if interactiveOverlaysEnabled && showSpatialGuides {
                            let dx = value.location.x - value.startLocation.x
                            let dy = value.location.y - value.startLocation.y
                            let isVertical = abs(dy) > abs(dx)
                            let normStart = screenToUnclampedNormImage(
                                value.startLocation,
                                containerSize: activeContainerSize,
                                imageFrame: imageFrame
                            )
                            let normEnd = screenToUnclampedNormImage(
                                value.location,
                                containerSize: activeContainerSize,
                                imageFrame: imageFrame
                            )
                            activeGuideLine = DrawnGuideLine(
                                start: normStart,
                                end: normEnd,
                                isVertical: isVertical
                            )
                            return
                        }

                        // SAM 2.1 Object Selection mode (click point or drag box)
                        if isSAMSelectionActive {
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 12 {
                                let p1 = screenToNormImage(value.startLocation, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let p2 = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                samSelectionBox = CGRect(
                                    x: min(p1.x, p2.x),
                                    y: min(p1.y, p2.y),
                                    width: abs(p2.x - p1.x),
                                    height: abs(p2.y - p1.y)
                                )
                            } else {
                                samSelectionBox = nil
                            }
                            return
                        }

                        // Press-and-hold Before / Release After comparison mode
                        if isSAMSelectionActive {
                            gestureScratch.pendingClickZoomRollback = nil
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 12 {
                                let p1 = screenToNormImage(value.startLocation, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let p2 = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let rect = CGRect(
                                    x: min(p1.x, p2.x),
                                    y: min(p1.y, p2.y),
                                    width: abs(p2.x - p1.x),
                                    height: abs(p2.y - p1.y)
                                )
                                samSelectionBox = nil
                                if rect.width > 0.005, rect.height > 0.005 {
                                    onSAMSelectBox?(rect)
                                }
                            } else {
                                samSelectionBox = nil
                                let normPt = screenToNormImage(
                                    value.location,
                                    containerSize: activeContainerSize,
                                    imageFrame: imageFrame
                                )
                                onSAMSelectPoint?(normPt)
                            }
                            return
                        }

                        if isBeforeAfterPressEnabled {
                            if !isPressingBefore {
                                isPressingBefore = true
                            }
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 4 {
                                cancelZoomAnimation()
                            }
                            let currentZoom = effectiveZoomScale
                            if dist > 4 && currentZoom > 1.01 {
                                if !gestureScratch.isDragging {
                                    gestureScratch.isDragging = true
                                    gestureScratch.scrollCommitTask?.cancel()
                                    gestureScratch.dragStartOffset = effectivePanOffset
                                }
                                let rawPan = CGSize(
                                    width: gestureScratch.dragStartOffset.width + value.translation.width,
                                    height: gestureScratch.dragStartOffset.height + value.translation.height
                                )
                                let clamped = clampedPanOffset(
                                    rawPan,
                                    zoom: currentZoom,
                                    imageFrame: imageFrame,
                                    containerSize: activeContainerSize
                                )
                                applyLiveTransform(zoom: currentZoom, pan: clamped)
                            }
                            return
                        }

                        let dist = hypot(value.translation.width, value.translation.height)
                        if dist > 4 {
                            cancelZoomAnimation()
                        }
                        let currentZoom = effectiveZoomScale
                        if dist > 4 && currentZoom > 1.01 {
                            if !gestureScratch.isDragging {
                                gestureScratch.isDragging = true
                                gestureScratch.pendingClickZoomRollback = nil
                                gestureScratch.scrollCommitTask?.cancel()
                                gestureScratch.dragStartOffset = effectivePanOffset
                            }
                            let rawPan = CGSize(
                                width: gestureScratch.dragStartOffset.width + value.translation.width,
                                height: gestureScratch.dragStartOffset.height + value.translation.height
                            )
                            // Direct GPU uniform update during drag: zero SwiftUI body re-layout
                            let clamped = clampedPanOffset(
                                rawPan,
                                zoom: currentZoom,
                                imageFrame: imageFrame,
                                containerSize: activeContainerSize
                            )
                            applyLiveTransform(zoom: currentZoom, pan: clamped)
                        }
                    }
                    .onEnded { value in
                        guard !isCropping else { return }

                        if interactiveOverlaysEnabled && activeAITool == .healingBrush {
                            if isSAMClickHealActive {
                                let pts = currentHealingPoints.map { CGPoint(x: $0.x, y: $0.y) }
                                currentHealingPoints.removeAll()
                                if pts.count > 1, let onSAMSmartBrush {
                                    onSAMSmartBrush(pts)
                                } else {
                                    let normPt = pts.first ?? screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                    if let onSAMSmartBrush {
                                        onSAMSmartBrush([normPt])
                                    } else {
                                        onSAMClickHeal?(normPt)
                                    }
                                }
                                return
                            }
                            if !currentHealingPoints.isEmpty {
                                let pts = currentHealingPoints
                                currentHealingPoints.removeAll()
                                let longEdge = max(1.0, max(imageFrame.width, imageFrame.height))
                                let currentZoom = max(1.0, effectiveZoomScale)
                                let normRadius = max(0.002, min(0.15, Double(healingBrushSize * 0.5 / (longEdge * currentZoom))))
                                let offset: HealingPoint
                                if let custom = customHealingSourcePoint, let first = pts.first {
                                    offset = HealingPoint(x: custom.x - first.x, y: custom.y - first.y)
                                } else {
                                    offset = HealingBrushEngine.autoSourceOffset(for: pts, radius: normRadius)
                                }
                                let stroke = HealingStroke(
                                    mode: healingBrushMode,
                                    points: pts,
                                    sourceOffset: offset,
                                    radius: normRadius,
                                    feather: healingBrushMode.isGenerative ? 0.10 : healingBrushFeather,
                                    opacity: healingBrushMode.isGenerative ? 1.0 : healingBrushOpacity,
                                    seed: UInt32.random(in: 1...UInt32.max),
                                    steps: healingBrushMode == .qwenGenerative ? healingQwenSteps : healingSD15Steps
                                )
                                onAddHealingStroke?(stroke)
                            }
                            return
                        }

                        if interactiveOverlaysEnabled && activeAITool == .inpaint {
                            if !currentMaskStroke.isEmpty {
                                aiMaskStrokes.append(currentMaskStroke)
                                currentMaskStroke.removeAll()
                            }
                            return
                        }

                        if interactiveOverlaysEnabled && showSpatialGuides {
                            let len = hypot(value.translation.width, value.translation.height)
                            if len > 24 {
                                let dx = value.location.x - value.startLocation.x
                                let dy = value.location.y - value.startLocation.y
                                let isVertical = abs(dy) > abs(dx)
                                let normStart = screenToUnclampedNormImage(
                                    value.startLocation,
                                    containerSize: activeContainerSize,
                                    imageFrame: imageFrame
                                )
                                let normEnd = screenToUnclampedNormImage(
                                    value.location,
                                    containerSize: activeContainerSize,
                                    imageFrame: imageFrame
                                )
                                let line = DrawnGuideLine(
                                    start: normStart,
                                    end: normEnd,
                                    isVertical: isVertical
                                )
                                let aspect = imageFrame.width / max(1, imageFrame.height)
                                recordAndApplyGuideLine(line, aspect: aspect)
                            }
                            activeGuideLine = nil
                            return
                        }

                        if isSAMSelectionActive {
                            gestureScratch.pendingClickZoomRollback = nil
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 12 {
                                let p1 = screenToNormImage(value.startLocation, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let p2 = screenToNormImage(value.location, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let rect = CGRect(
                                    x: min(p1.x, p2.x),
                                    y: min(p1.y, p2.y),
                                    width: abs(p2.x - p1.x),
                                    height: abs(p2.y - p1.y)
                                )
                                samSelectionBox = nil
                                if rect.width > 0.005, rect.height > 0.005 {
                                    onSAMSelectBox?(rect)
                                }
                            } else {
                                samSelectionBox = nil
                                let normPt = screenToNormImage(
                                    value.location,
                                    containerSize: activeContainerSize,
                                    imageFrame: imageFrame
                                )
                                onSAMSelectPoint?(normPt)
                            }
                            return
                        }

                        if isBeforeAfterPressEnabled {
                            isPressingBefore = false
                            if gestureScratch.isDragging {
                                gestureScratch.isDragging = false
                                zoomScale = transformRelay.zoomScale
                                panOffset = transformRelay.panOffset
                            }
                            return
                        }

                        let dist = hypot(value.translation.width, value.translation.height)
                        if gestureScratch.isDragging {
                            gestureScratch.isDragging = false
                            zoomScale = transformRelay.zoomScale
                            panOffset = transformRelay.panOffset
                            return
                        }
                        guard dist <= 4 else { return }

                        if isFocusPointPickingActive {
                            gestureScratch.pendingClickZoomRollback = nil
                            let normPt = screenToNormImage(
                                value.location,
                                containerSize: activeContainerSize,
                                imageFrame: imageFrame
                            )
                            onPickFocusPoint?(normPt)
                            return
                        }

                        // Double-click photo toggles caption editor (when not in special overlay modes)
                        let canDoubleClickPhoto = onDoubleClickPhoto != nil
                            && !showBeforeAfter
                            && !isCropping
                            && !showSpatialGuides
                            && activeAITool != .inpaint
                        if canDoubleClickPhoto {
                            let now = CFAbsoluteTimeGetCurrent()
                            let doubleClickWindow = min(0.32, max(0.18, NSEvent.doubleClickInterval))
                            let clickCount = NSApp.currentEvent?.clickCount ?? 0
                            let isEventDoubleClick = clickCount >= 2 && clickCount % 2 == 0
                            let isTimingDoubleClick: Bool = {
                                guard let rollback = gestureScratch.pendingClickZoomRollback else {
                                    return false
                                }
                                return (now - rollback.time) <= doubleClickWindow
                                    && hypot(value.location.x - rollback.location.x, value.location.y - rollback.location.y) <= 12
                            }()

                            if isEventDoubleClick || isTimingDoubleClick {
                                let rollback = gestureScratch.pendingClickZoomRollback
                                gestureScratch.pendingClickZoomRollback = nil
                                cancelZoomAnimation()
                                if let rollback {
                                    restoreTransformImmediately(zoom: rollback.zoom, pan: rollback.pan)
                                }
                                onDoubleClickPhoto?()
                                return
                            }

                            gestureScratch.pendingClickZoomRollback = (
                                zoom: effectiveZoomScale,
                                pan: effectivePanOffset,
                                time: now,
                                location: value.location
                            )
                            performSingleClickZoom(
                                at: value.location,
                                containerSize: activeContainerSize,
                                imageFrame: imageFrame
                            )
                            return
                        }

                        // Lightroom-style click to zoom in/out
                        performSingleClickZoom(
                            at: value.location,
                            containerSize: activeContainerSize,
                            imageFrame: imageFrame
                        )
                    }
            )
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard !isCropping else { return }
                        if gestureScratch.magnifyStartZoom == nil {
                            cancelZoomAnimation()
                            gestureScratch.pendingClickZoomRollback = nil
                            gestureScratch.scrollCommitTask?.cancel()
                            gestureScratch.magnifyStartZoom = effectiveZoomScale
                            gestureScratch.magnifyStartPan = effectivePanOffset
                        }
                        let startZoom = gestureScratch.magnifyStartZoom ?? 1.0
                        let startPan = gestureScratch.magnifyStartPan ?? .zero
                        let next = min(8.0, max(1.0, startZoom * value.magnification))
                        let nextPan: CGSize
                        if next <= 1.01 {
                            nextPan = .zero
                        } else {
                            let ratio = next / max(1.0, startZoom)
                            let scaledPan = CGSize(
                                width: startPan.width * ratio,
                                height: startPan.height * ratio
                            )
                            nextPan = clampedPanOffset(
                                scaledPan,
                                zoom: next,
                                imageFrame: imageFrame,
                                containerSize: activeContainerSize
                            )
                        }
                        applyLiveTransform(zoom: next, pan: nextPan)
                    }
                    .onEnded { _ in
                        guard !isCropping else { return }
                        let currentZoom = transformRelay.zoomScale
                        let finalZoom = currentZoom <= 1.01 ? 1.0 : currentZoom
                        let finalPan = finalZoom <= 1.01 ? .zero : transformRelay.panOffset
                        applyLiveTransform(zoom: finalZoom, pan: finalPan)
                        zoomScale = finalZoom
                        panOffset = finalPan
                        gestureScratch.magnifyStartZoom = nil
                        gestureScratch.magnifyStartPan = nil
                        scheduleDebouncedHighResDecode(for: finalZoom, immediate: true)
                    }
            )
            .overlay(alignment: .top) {
                if interactiveOverlaysEnabled && showSpatialGuides && !isCropping {
                    HStack(spacing: 10) {
                        Image(systemName: "ruler")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.cyan)
                        Text("拖曳畫線（自動偵測水平／垂直）")
                            .font(.caption.weight(.medium))

                        if !drawnLines.isEmpty {
                            Button("清除線條") {
                                drawnLines.removeAll()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        }

                        Button("完成") {
                            showSpatialGuides = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 10)
                } else if interactiveOverlaysEnabled && showBeforeAfter && !isCropping {
                    Group {
                        if isPressingBefore {
                            Text("原圖 (Before)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Color.orange.gradient, in: Capsule())
                                .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                        } else {
                            Text("修圖後 (After) · 按住畫面查看原圖")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Color.black.opacity(0.62), in: Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                        }
                    }
                    .padding(.top, 10)
                    .allowsHitTesting(false)
                } else if isSAMSelectionActive {
                    HStack(spacing: 10) {
                        Image(systemName: "lasso.badge.sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.cyan)
                        Text("SAM 2.1 選取模式：點擊物件或拖曳框選（支援調色或移除）")
                            .font(.caption.weight(.medium))

                        Button("完成") {
                            samSelectionBox = nil
                            onCancelSAMSelection?()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 10)
                }
            }
            .overlay(alignment: .bottom) {
                if zoomLimitHintVisible {
                    Text("已達 100% · 按住 Ctrl + 滾輪可繼續放大至 8x")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .overlay(
                            Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                        )
                        .padding(.bottom, 18)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if interactiveOverlaysEnabled && hudZoomScale > 1.05 && !isCropping {
                    HStack(spacing: 6) {
                        Text(String(format: "%.1fx", hudZoomScale))
                            .font(.caption.monospacedDigit())
                        Button("Fit") {
                            gestureScratch.pendingClickZoomRollback = nil
                            animateZoom(to: 1.0, pan: .zero)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(12)
                }
            }
            .onAppear {
                let clamped = clampedExternalPan(
                    panOffset,
                    zoom: zoomScale,
                    imageFrame: imageFrame,
                    containerSize: activeContainerSize
                )
                transformRelay.push(zoomScale: zoomScale, panOffset: clamped)
                if clamped != panOffset {
                    panOffset = clamped
                }
                overlayZoom = zoomScale
                overlayPan = clamped
                hudZoomScale = zoomScale
                lastSyncedRotationDegrees = rotationDegrees
                reportDisplayedPhotoWidth(
                    imageSize: ciImage.extent.size,
                    containerSize: activeContainerSize
                )
            }
            .onChange(of: activeContainerSize) { _, newSize in
                reportDisplayedPhotoWidth(imageSize: ciImage.extent.size, containerSize: newSize)
                if !gestureScratch.isDragging && gestureScratch.magnifyStartZoom == nil {
                    let newFrame = fittedImageRect(imageSize: ciImage.extent.size, containerSize: newSize)
                    let clamped = clampedExternalPan(
                        panOffset,
                        zoom: zoomScale,
                        imageFrame: newFrame,
                        containerSize: newSize
                    )
                    applyLiveTransform(zoom: zoomScale, pan: clamped)
                    if clamped != panOffset {
                        panOffset = clamped
                    }
                }
            }
            .onChange(of: ciImage.extent.size) { oldImageSize, newImageSize in
                let oldAspect = (oldImageSize.width > 0 && oldImageSize.height > 0)
                    ? (oldImageSize.width / oldImageSize.height)
                    : 0
                let newAspect = (newImageSize.width > 0 && newImageSize.height > 0)
                    ? (newImageSize.width / newImageSize.height)
                    : 0
                guard oldAspect == 0 || abs(newAspect - oldAspect) > 0.005 else { return }

                reportDisplayedPhotoWidth(imageSize: newImageSize, containerSize: activeContainerSize)
                if !gestureScratch.isDragging && gestureScratch.magnifyStartZoom == nil {
                    let newFrame = fittedImageRect(imageSize: newImageSize, containerSize: activeContainerSize)
                    let clamped = clampedExternalPan(
                        panOffset,
                        zoom: zoomScale,
                        imageFrame: newFrame,
                        containerSize: activeContainerSize
                    )
                    applyLiveTransform(zoom: zoomScale, pan: clamped)
                    if clamped != panOffset {
                        panOffset = clamped
                    }
                }
            }
            .onChange(of: zoomScale) { _, newValue in
                if newValue <= 1.01 {
                    gestureScratch.lastDecodedZoomTier = 0
                }
                if !gestureScratch.isDragging && gestureScratch.magnifyStartZoom == nil {
                    cancelZoomAnimation()
                    let clamped = clampedExternalPan(
                        panOffset,
                        zoom: newValue,
                        imageFrame: imageFrame,
                        containerSize: activeContainerSize
                    )
                    if newValue != transformRelay.zoomScale || clamped != transformRelay.panOffset {
                        gestureScratch.scrollCommitTask?.cancel()
                    }
                    applyLiveTransform(zoom: newValue, pan: clamped)
                    if clamped != panOffset {
                        panOffset = clamped
                    }
                    if newValue > 1.05 {
                        scheduleDebouncedHighResDecode(for: newValue, immediate: true)
                    }
                }
            }
            .onChange(of: panOffset) { _, newPan in
                guard !gestureScratch.isDragging && gestureScratch.magnifyStartZoom == nil else { return }
                let clamped = clampedExternalPan(
                    newPan,
                    zoom: zoomScale,
                    imageFrame: imageFrame,
                    containerSize: activeContainerSize
                )
                if clamped != transformRelay.panOffset || zoomScale != transformRelay.zoomScale {
                    gestureScratch.scrollCommitTask?.cancel()
                    transformRelay.push(zoomScale: zoomScale, panOffset: clamped)
                    if needsOverlayTransformSync {
                        if overlayZoom != zoomScale { overlayZoom = zoomScale }
                        if overlayPan != clamped { overlayPan = clamped }
                    }
                }
                if abs(clamped.width - newPan.width) > 0.001 || abs(clamped.height - newPan.height) > 0.001 {
                    panOffset = clamped
                }
            }
            .onChange(of: activeAITool) { _, newTool in
                if newTool == .inpaint {
                    cancelZoomAnimation()
                    gestureScratch.pendingClickZoomRollback = nil
                    overlayZoom = transformRelay.zoomScale
                    overlayPan = transformRelay.panOffset
                    isPressingBefore = false
                }
            }
            .onChange(of: showBeforeAfter) { _, isEnabled in
                if isEnabled {
                    gestureScratch.pendingClickZoomRollback = nil
                } else {
                    isPressingBefore = false
                }
            }
            .onChange(of: showSpatialGuides) { _, isShowing in
                lastSyncedRotationDegrees = rotationDegrees
                if isShowing {
                    cancelZoomAnimation()
                    gestureScratch.pendingClickZoomRollback = nil
                    overlayZoom = transformRelay.zoomScale
                    overlayPan = transformRelay.panOffset
                    isPressingBefore = false
                } else {
                    drawnLines.removeAll()
                    activeGuideLine = nil
                }
            }
            .onChange(of: isPickingFocusPoint) { _, isPicking in
                if isPicking {
                    cancelZoomAnimation()
                    gestureScratch.pendingClickZoomRollback = nil
                    overlayZoom = transformRelay.zoomScale
                    overlayPan = transformRelay.panOffset
                }
            }
            .onChange(of: rotationDegrees) { _, newRotation in
                let deltaDeg = newRotation - lastSyncedRotationDegrees
                lastSyncedRotationDegrees = newRotation
                guard showSpatialGuides, !drawnLines.isEmpty, abs(deltaDeg) > 0.0001 else { return }
                let aspect = ciImage.extent.width / max(1, ciImage.extent.height)
                for idx in drawnLines.indices {
                    drawnLines[idx].start = Self.rotateNormalizedPoint(
                        drawnLines[idx].start,
                        byDegrees: deltaDeg,
                        aspect: aspect
                    )
                    drawnLines[idx].end = Self.rotateNormalizedPoint(
                        drawnLines[idx].end,
                        byDegrees: deltaDeg,
                        aspect: aspect
                    )
                    drawnLines[idx].residualAngleDeg = drawnLines[idx].isVertical
                        ? Self.verticalAngleDeg(drawnLines[idx], aspect: aspect)
                        : Self.horizontalAngleDeg(drawnLines[idx], aspect: aspect)
                }
            }
            .onChange(of: isCropping) { _, cropping in
                if cropping {
                    cancelZoomAnimation()
                    gestureScratch.pendingClickZoomRollback = nil
                    isPressingBefore = false
                }
            }
            .onDisappear {
                isPressingBefore = false
                cancelZoomAnimation()
                gestureScratch.pendingClickZoomRollback = nil
                gestureScratch.scrollCommitTask?.cancel()
                gestureScratch.zoomDecodeTask?.cancel()
            }
        }
    }

    private func performSingleClickZoom(
        at location: CGPoint,
        containerSize: CGSize,
        imageFrame: CGRect
    ) {
        if effectiveZoomScale <= 1.05 {
            let center = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
            let dx = center.x - location.x
            let dy = center.y - location.y
            let nextPan = clampedPanOffset(
                CGSize(width: dx, height: dy),
                zoom: 2.0,
                imageFrame: imageFrame,
                containerSize: containerSize
            )
            animateZoom(to: 2.0, pan: nextPan)
        } else {
            animateZoom(to: 1.0, pan: .zero)
        }
    }

    private func showZoomLimitHint() {
        withAnimation(.easeInOut(duration: 0.15)) {
            zoomLimitHintVisible = true
        }
        zoomLimitHintTask?.cancel()
        zoomLimitHintTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                zoomLimitHintVisible = false
            }
        }
    }

    private func cancelZoomAnimation() {
        gestureScratch.zoomAnimationTimer?.invalidate()
        gestureScratch.zoomAnimationTimer = nil
        gestureScratch.zoomAnimationTick = nil
    }

    private func animateZoom(to targetZoom: CGFloat, pan targetPan: CGSize) {
        cancelZoomAnimation()
        gestureScratch.scrollCommitTask?.cancel()

        let startZoom = effectiveZoomScale
        let startPan = effectivePanOffset
        let duration: CFTimeInterval = 0.13
        let startTime = CACurrentMediaTime()

        if abs(targetZoom - startZoom) < 0.001
            && abs(targetPan.width - startPan.width) < 0.5
            && abs(targetPan.height - startPan.height) < 0.5 {
            commitZoomTarget(zoom: targetZoom, pan: targetPan)
            return
        }

        let overlaySyncNeeded = needsOverlayTransformSync

        let scratch = gestureScratch
        scratch.zoomAnimationTick = {
            let elapsed = CACurrentMediaTime() - startTime
            let progress = min(1.0, max(0.0, elapsed / duration))
            if progress >= 1.0 {
                cancelZoomAnimation()
                commitZoomTarget(zoom: targetZoom, pan: targetPan)
                return
            }

            let eased = CGFloat(1.0 - pow(1.0 - progress, 3.0))
            let currentZoom = startZoom + (targetZoom - startZoom) * eased
            let currentPan = CGSize(
                width: startPan.width + (targetPan.width - startPan.width) * eased,
                height: startPan.height + (targetPan.height - startPan.height) * eased
            )
            transformRelay.push(zoomScale: currentZoom, panOffset: currentPan)
            if overlaySyncNeeded {
                overlayZoom = currentZoom
                overlayPan = currentPan
            }
        }

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { _ in
            MainActor.assumeIsolated {
                scratch.zoomAnimationTick?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        scratch.zoomAnimationTimer = timer
    }

    private func commitZoomTarget(zoom targetZoom: CGFloat, pan targetPan: CGSize) {
        transformRelay.push(zoomScale: targetZoom, panOffset: targetPan)
        if needsOverlayTransformSync {
            overlayZoom = targetZoom
            overlayPan = targetPan
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            zoomScale = targetZoom
            panOffset = targetPan
        }
        hudZoomScale = targetZoom
        if targetZoom > 1.05 {
            scheduleDebouncedHighResDecode(for: targetZoom, immediate: true)
        } else {
            gestureScratch.lastDecodedZoomTier = 0
            gestureScratch.zoomDecodeTask?.cancel()
        }
    }

    private func restoreTransformImmediately(zoom: CGFloat, pan: CGSize) {
        cancelZoomAnimation()
        gestureScratch.scrollCommitTask?.cancel()
        applyLiveTransform(zoom: zoom, pan: pan)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            zoomScale = zoom
            panOffset = pan
        }
        hudZoomScale = zoom
        if zoom <= 1.05 {
            gestureScratch.lastDecodedZoomTier = 0
            gestureScratch.zoomDecodeTask?.cancel()
        } else {
            scheduleDebouncedHighResDecode(for: zoom, immediate: true)
        }
    }

    private func reportDisplayedPhotoWidth(imageSize: CGSize, containerSize: CGSize) {
        guard let onDisplayedPhotoWidthChanged,
              imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return
        }
        let photoAspect = imageSize.width / imageSize.height
        let fittedWidth = min(containerSize.width, containerSize.height * photoAspect)
        guard fittedWidth.isFinite, fittedWidth > 0 else { return }
        if abs(fittedWidth - gestureScratch.lastReportedPhotoWidth) > 0.5 {
            gestureScratch.lastReportedPhotoWidth = fittedWidth
            onDisplayedPhotoWidthChanged(fittedWidth)
        }
    }

    private func clampedExternalPan(
        _ rawPan: CGSize,
        zoom: CGFloat,
        imageFrame: CGRect,
        containerSize: CGSize
    ) -> CGSize {
        if zoom <= 1.01 {
            return .zero
        }
        guard containerSize.width > 0, containerSize.height > 0,
              imageFrame.width > 0, imageFrame.height > 0 else {
            return rawPan
        }
        return clampedPanOffset(rawPan, zoom: zoom, imageFrame: imageFrame, containerSize: containerSize)
    }

    private func zoomResolutionTier(for scale: CGFloat) -> Int {
        if scale <= 1.05 { return 0 }
        return 1
    }

    private func scheduleScrollCommit(zoom: CGFloat, pan: CGSize) {
        gestureScratch.scrollCommitTask?.cancel()
        let scratch = gestureScratch
        scratch.scrollCommitTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            zoomScale = zoom
            panOffset = pan
        }
    }

    private func scheduleDebouncedHighResDecode(for scale: CGFloat, immediate: Bool) {
        let tier = zoomResolutionTier(for: scale)
        if tier == 0 {
            gestureScratch.lastDecodedZoomTier = 0
            gestureScratch.zoomDecodeTask?.cancel()
            return
        }
        guard tier > gestureScratch.lastDecodedZoomTier else { return }

        gestureScratch.zoomDecodeTask?.cancel()
        if immediate {
            gestureScratch.lastDecodedZoomTier = tier
            onZoomChanged()
        } else {
            let scratch = gestureScratch
            scratch.zoomDecodeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                if zoomResolutionTier(for: effectiveZoomScale) >= tier,
                   tier > scratch.lastDecodedZoomTier {
                    scratch.lastDecodedZoomTier = tier
                    onZoomChanged()
                }
            }
        }
    }

    private func clampedPanOffset(
        _ offset: CGSize,
        zoom: CGFloat,
        imageFrame: CGRect,
        containerSize: CGSize
    ) -> CGSize {
        let scaledW = imageFrame.width * zoom
        let scaledH = imageFrame.height * zoom
        let maxPanX = max(0, (scaledW - containerSize.width) / 2.0)
        let maxPanY = max(0, (scaledH - containerSize.height) / 2.0)
        return CGSize(
            width: max(-maxPanX, min(maxPanX, offset.width)),
            height: max(-maxPanY, min(maxPanY, offset.height))
        )
    }

    private func screenToUnclampedNormImage(_ pt: CGPoint, containerSize: CGSize, imageFrame: CGRect) -> CGPoint {
        let center = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
        let pan = effectivePanOffset
        let zoom = effectiveZoomScale
        let unscaledX = (pt.x - center.x - pan.width) / zoom + center.x
        let unscaledY = (pt.y - center.y - pan.height) / zoom + center.y
        let nx = (unscaledX - imageFrame.minX) / max(1, imageFrame.width)
        let ny = (unscaledY - imageFrame.minY) / max(1, imageFrame.height)
        return CGPoint(x: nx, y: ny)
    }

    private func hitTestsExistingHealingPin(at screenPt: CGPoint, containerSize: CGSize, imageFrame: CGRect) -> Bool {
        guard !healingStrokes.isEmpty else { return false }
        let normPt = screenToNormImage(screenPt, containerSize: containerSize, imageFrame: imageFrame)
        let longEdge = max(1.0, max(imageFrame.width, imageFrame.height))
        let px = normPt.x * imageFrame.width
        let py = normPt.y * imageFrame.height
        let showCloneSource = !HealingBrushEngine.isLaMaAvailable

        for stroke in healingStrokes {
            guard let anchor = stroke.points.first else { continue }
            let hitRadius = max(10.0, CGFloat(stroke.radius) * longEdge)
            let ax = anchor.x * imageFrame.width
            let ay = anchor.y * imageFrame.height
            if hypot(px - ax, py - ay) <= hitRadius {
                return true
            }
            if stroke.mode == .clone || (stroke.mode == .heal && showCloneSource) {
                let sx = (anchor.x + stroke.sourceOffset.x) * imageFrame.width
                let sy = (anchor.y + stroke.sourceOffset.y) * imageFrame.height
                if hypot(px - sx, py - sy) <= hitRadius {
                    return true
                }
            }
        }
        return false
    }

    private func screenToNormImage(_ pt: CGPoint, containerSize: CGSize, imageFrame: CGRect) -> CGPoint {
        let raw = screenToUnclampedNormImage(pt, containerSize: containerSize, imageFrame: imageFrame)
        return CGPoint(x: max(0, min(1, raw.x)), y: max(0, min(1, raw.y)))
    }

    private func fittedImageRect(imageSize: NSSize, containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        let x = (containerSize.width - w) / 2.0
        let y = (containerSize.height - h) / 2.0
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func recordAndApplyGuideLine(_ rawLine: DrawnGuideLine, aspect: CGFloat) {
        var newLine = rawLine
        if newLine.isVertical {
            newLine.residualAngleDeg = Self.verticalAngleDeg(newLine, aspect: aspect)
            var vLines = drawnLines.filter { $0.isVertical }
            let hLines = drawnLines.filter { !$0.isVertical }
            vLines.append(newLine)
            if vLines.count > 2 {
                vLines = Array(vLines.suffix(2))
            }

            var rotDelta = 0.0
            var perspVDelta = 0.0

            if vLines.count == 2 {
                let first = vLines[0]
                let second = vLines[1]
                let midX1 = (first.start.x + first.end.x) * 0.5
                let midX2 = (second.start.x + second.end.x) * 0.5
                let centerX: CGFloat = 0.5
                let spansBothHalves = (midX1 < centerX && midX2 >= centerX) || (midX2 < centerX && midX1 >= centerX)

                if spansBothHalves {
                    let leftLine = midX1 <= midX2 ? first : second
                    let rightLine = midX1 <= midX2 ? second : first
                    let a1 = leftLine.residualAngleDeg
                    let a2 = rightLine.residualAngleDeg
                    rotDelta = (a1 + a2) * 0.5
                    let convergence = a2 - a1
                    perspVDelta = max(-0.8, min(0.8, -convergence * 0.045))
                } else {
                    rotDelta = second.residualAngleDeg
                }
            } else {
                rotDelta = newLine.residualAngleDeg
            }

            drawnLines = hLines + vLines
            onApplyGeometry(rotDelta, perspVDelta, 0)
        } else {
            let rotDelta = Self.horizontalAngleDeg(newLine, aspect: aspect)
            newLine.residualAngleDeg = rotDelta
            let vLines = drawnLines.filter { $0.isVertical }
            drawnLines = vLines + [newLine]
            onApplyGeometry(rotDelta, 0, 0)
        }
    }

    /// Rotates a normalized photo point `[0...1]` around `(0.5, 0.5)` with aspect ratio correction.
    /// Positive `deltaDeg` rotates clockwise in SwiftUI top-left (Y-down) coordinates, matching
    /// `ImagePipeline.applyGeometry`'s `CGAffineTransform(rotationAngle: -radians)` in bottom-left CI coords.
    static func rotateNormalizedPoint(_ pt: CGPoint, byDegrees deltaDeg: Double, aspect: CGFloat) -> CGPoint {
        let safeAspect = max(0.01, aspect)
        let theta = deltaDeg * .pi / 180.0
        let c = cos(theta)
        let s = sin(theta)
        let cx = (pt.x - 0.5) * safeAspect
        let cy = pt.y - 0.5
        let rx = cx * c - cy * s
        let ry = cx * s + cy * c
        return CGPoint(x: rx / safeAspect + 0.5, y: ry + 0.5)
    }

    static func horizontalAngleDeg(_ line: DrawnGuideLine, aspect: CGFloat = 1.0) -> Double {
        let dx = (line.end.x - line.start.x) * max(0.01, aspect)
        let dy = line.end.y - line.start.y
        var angle = -atan2(dy, dx) * 180.0 / .pi
        while angle > 90 { angle -= 180 }
        while angle < -90 { angle += 180 }
        return max(-45.0, min(45.0, angle))
    }

    static func verticalAngleDeg(_ line: DrawnGuideLine, aspect: CGFloat = 1.0) -> Double {
        let dx = (line.end.x - line.start.x) * max(0.01, aspect)
        let dy = line.end.y - line.start.y
        var angle = atan2(dx, dy) * 180.0 / .pi
        while angle > 90 { angle -= 180 }
        while angle < -90 { angle += 180 }
        return max(-45.0, min(45.0, angle))
    }

    static func compositeMaskOverlay(_ mask: CIImage?, onto base: CIImage) -> CIImage {
        guard let mask else { return base }
        let targetExtent = base.extent
        let srcExtent = mask.extent
        guard targetExtent.width > 0, targetExtent.height > 0,
              srcExtent.width > 0, srcExtent.height > 0 else {
            return base
        }

        let sx = targetExtent.width / srcExtent.width
        let sy = targetExtent.height / srcExtent.height
        let alignedMask = mask
            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: targetExtent.minX, y: targetExtent.minY))
            .cropped(to: targetExtent)

        let redTint = CIImage(color: CIColor(red: 1.0, green: 45.0 / 255.0, blue: 85.0 / 255.0, alpha: 0.35))
            .cropped(to: targetExtent)
        let tinted = redTint.composited(over: base).cropped(to: targetExtent)

        let blend = CIFilter.blendWithMask()
        blend.inputImage = tinted
        blend.backgroundImage = base
        blend.maskImage = alignedMask
        return blend.outputImage?.cropped(to: targetExtent) ?? base
    }
}

// MARK: - Interactive Crop Box Overlay

public enum RotationCropGeometry {
    public static func inscribedFractions(aspectRatio: CGFloat, rotationDegrees: Double) -> (widthFraction: CGFloat, heightFraction: CGFloat) {
        let r = max(0.05, aspectRatio)
        let theta = abs(rotationDegrees) * .pi / 180.0
        guard theta > 0.0001 else { return (1.0, 1.0) }
        let c = cos(theta)
        let sSin = sin(theta)
        let scale = (c + sSin * max(r, 1.0 / r)) * 1.002
        let wRot = r * c + sSin
        let hRot = r * sSin + c
        let wFrac = max(0.05, min(1.0, (r / scale) / max(0.0001, wRot)))
        let hFrac = max(0.05, min(1.0, (1.0 / scale) / max(0.0001, hRot)))
        return (CGFloat(wFrac), CGFloat(hFrac))
    }

    public static func rotatedOriginalCorners(in imageFrame: CGRect, aspectRatio: CGFloat, rotationDegrees: Double) -> [CGPoint] {
        let r = max(0.05, aspectRatio)
        let theta = abs(rotationDegrees) * .pi / 180.0
        let wRot = r * cos(theta) + sin(theta)
        let hRot = r * sin(theta) + cos(theta)
        let origW = imageFrame.width * (r / max(0.0001, wRot))
        let origH = imageFrame.height * (1.0 / max(0.0001, hRot))
        let hw = origW / 2.0
        let hh = origH / 2.0
        // In SwiftUI Y-down coords, positive rotationDegrees (clockwise) corresponds to CoreImage -radians in Y-up.
        let angle = rotationDegrees * .pi / 180.0
        let ca = cos(angle)
        let sa = sin(angle)
        let cx = imageFrame.midX
        let cy = imageFrame.midY
        let localCorners = [
            CGPoint(x: -hw, y: -hh),
            CGPoint(x: hw, y: -hh),
            CGPoint(x: hw, y: hh),
            CGPoint(x: -hw, y: hh)
        ]
        return localCorners.map { p in
            CGPoint(x: cx + p.x * ca - p.y * sa, y: cy + p.x * sa + p.y * ca)
        }
    }
}

struct RotationInscribedCropOverlay: View {
    let imageFrame: CGRect
    let originalAspectRatio: CGFloat
    let rotationDegrees: Double
    var showAngleBadge: Bool = true

    var body: some View {
        let fracs = RotationCropGeometry.inscribedFractions(aspectRatio: originalAspectRatio, rotationDegrees: rotationDegrees)
        let box = CGRect(
            x: imageFrame.midX - (imageFrame.width * fracs.widthFraction) / 2.0,
            y: imageFrame.midY - (imageFrame.height * fracs.heightFraction) / 2.0,
            width: imageFrame.width * fracs.widthFraction,
            height: imageFrame.height * fracs.heightFraction
        )
        let poly = RotationCropGeometry.rotatedOriginalCorners(
            in: imageFrame,
            aspectRatio: originalAspectRatio,
            rotationDegrees: rotationDegrees
        )

        ZStack {
            Path { path in
                if let first = poly.first {
                    path.move(to: first)
                    for pt in poly.dropFirst() {
                        path.addLine(to: pt)
                    }
                    path.closeSubpath()
                }
                path.addRect(box)
            }
            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            Path { path in
                for i in 1...2 {
                    let fx = box.minX + box.width * CGFloat(i) / 3.0
                    let fy = box.minY + box.height * CGFloat(i) / 3.0
                    path.move(to: CGPoint(x: fx, y: box.minY))
                    path.addLine(to: CGPoint(x: fx, y: box.maxY))
                    path.move(to: CGPoint(x: box.minX, y: fy))
                    path.addLine(to: CGPoint(x: box.maxX, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
            .allowsHitTesting(false)

            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .allowsHitTesting(false)

            if showAngleBadge {
                Text(String(format: "%.1f°", rotationDegrees))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .position(x: box.midX, y: max(box.minY + 14, 18))
                    .allowsHitTesting(false)
            }
        }
    }
}

struct CropOverlayView: View {
    let imageFrame: CGRect
    @Binding var cropRect: NormalizedRect?
    let aspectRatio: CropAspectRatio
    var onDone: () -> Void

    @State private var dragInitialNorm: CGRect?

    private enum Handle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    private var uiNormRect: CGRect {
        let r = cropRect ?? .full
        let uiY = 1.0 - (r.y + r.height)
        return CGRect(x: r.x, y: uiY, width: r.width, height: r.height)
    }

    private func setFromUINorm(_ ui: CGRect) {
        let clampedX = max(0, min(0.95, ui.origin.x))
        let clampedY = max(0, min(0.95, ui.origin.y))
        let clampedW = max(0.05, min(1.0 - clampedX, ui.size.width))
        let clampedH = max(0.05, min(1.0 - clampedY, ui.size.height))
        let ciY = 1.0 - (clampedY + clampedH)
        cropRect = NormalizedRect(x: clampedX, y: ciY, width: clampedW, height: clampedH)
    }

    var body: some View {
        let norm = uiNormRect
        let box = CGRect(
            x: imageFrame.minX + norm.minX * imageFrame.width,
            y: imageFrame.minY + norm.minY * imageFrame.height,
            width: norm.width * imageFrame.width,
            height: norm.height * imageFrame.height
        )

        ZStack {
            Path { path in
                path.addRect(imageFrame)
                path.addRect(box)
            }
            .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .gesture(dragGesture(for: .move))

            Path { path in
                for i in 1...2 {
                    let fx = box.minX + box.width * CGFloat(i) / 3.0
                    let fy = box.minY + box.height * CGFloat(i) / 3.0
                    path.move(to: CGPoint(x: fx, y: box.minY))
                    path.addLine(to: CGPoint(x: fx, y: box.maxY))
                    path.move(to: CGPoint(x: box.minX, y: fy))
                    path.addLine(to: CGPoint(x: box.maxX, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
            .allowsHitTesting(false)

            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .allowsHitTesting(false)

            handleView(at: CGPoint(x: box.minX, y: box.minY), handle: .topLeft, isCorner: true)
            handleView(at: CGPoint(x: box.maxX, y: box.minY), handle: .topRight, isCorner: true)
            handleView(at: CGPoint(x: box.minX, y: box.maxY), handle: .bottomLeft, isCorner: true)
            handleView(at: CGPoint(x: box.maxX, y: box.maxY), handle: .bottomRight, isCorner: true)

            handleView(at: CGPoint(x: box.midX, y: box.minY), handle: .top, isCorner: false)
            handleView(at: CGPoint(x: box.midX, y: box.maxY), handle: .bottom, isCorner: false)
            handleView(at: CGPoint(x: box.minX, y: box.midY), handle: .left, isCorner: false)
            handleView(at: CGPoint(x: box.maxX, y: box.midY), handle: .right, isCorner: false)
        }
        .overlay(alignment: .top) {
            HStack(spacing: 10) {
                Text("拖曳裁切框四邊或角落調整範圍")
                    .font(.caption)
                Button("重設裁切") {
                    cropRect = nil
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button("完成裁切") {
                    onDone()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 10)
        }
    }

    private func handleView(at point: CGPoint, handle: Handle, isCorner: Bool) -> some View {
        RoundedRectangle(cornerRadius: isCorner ? 3 : 2)
            .fill(Color.white)
            .frame(width: isCorner ? 14 : 10, height: isCorner ? 14 : 10)
            .overlay(RoundedRectangle(cornerRadius: isCorner ? 3 : 2).stroke(Color.black.opacity(0.6), lineWidth: 1))
            .position(point)
            .gesture(dragGesture(for: handle))
    }

    private func dragGesture(for handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragInitialNorm == nil {
                    dragInitialNorm = uiNormRect
                }
                guard let initial = dragInitialNorm,
                      imageFrame.width > 0, imageFrame.height > 0 else { return }

                let dx = value.translation.width / imageFrame.width
                let dy = value.translation.height / imageFrame.height

                var minX = initial.minX
                var minY = initial.minY
                var maxX = initial.maxX
                var maxY = initial.maxY

                switch handle {
                case .move:
                    let w = initial.width
                    let h = initial.height
                    let nx = max(0, min(1 - w, initial.minX + dx))
                    let ny = max(0, min(1 - h, initial.minY + dy))
                    setFromUINorm(CGRect(x: nx, y: ny, width: w, height: h))
                    return
                case .topLeft:
                    minX = min(maxX - 0.08, max(0, initial.minX + dx))
                    minY = min(maxY - 0.08, max(0, initial.minY + dy))
                case .topRight:
                    maxX = max(minX + 0.08, min(1, initial.maxX + dx))
                    minY = min(maxY - 0.08, max(0, initial.minY + dy))
                case .bottomLeft:
                    minX = min(maxX - 0.08, max(0, initial.minX + dx))
                    maxY = max(minY + 0.08, min(1, initial.maxY + dy))
                case .bottomRight:
                    maxX = max(minX + 0.08, min(1, initial.maxX + dx))
                    maxY = max(minY + 0.08, min(1, initial.maxY + dy))
                case .top:
                    minY = min(maxY - 0.08, max(0, initial.minY + dy))
                case .bottom:
                    maxY = max(minY + 0.08, min(1, initial.maxY + dy))
                case .left:
                    minX = min(maxX - 0.08, max(0, initial.minX + dx))
                case .right:
                    maxX = max(minX + 0.08, min(1, initial.maxX + dx))
                }

                if let targetRatio = aspectRatio.numericRatio {
                    let imageAspect = imageFrame.width / imageFrame.height
                    let normRatio = targetRatio / imageAspect
                    let w = maxX - minX
                    let h = w / normRatio
                    if minY + h <= 1.0 {
                        maxY = minY + h
                    } else {
                        let clampedH = 1.0 - minY
                        let clampedW = clampedH * normRatio
                        maxY = 1.0
                        maxX = min(1.0, minX + clampedW)
                    }
                }

                setFromUINorm(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
            }
            .onEnded { _ in
                dragInitialNorm = nil
            }
    }
}

struct SpatialGuideOverlay: View {
    let size: CGSize
    let imageFrame: CGRect
    var zoomScale: CGFloat = 1.0
    var panOffset: CGSize = .zero
    let drawnLines: [DrawnGuideLine]
    let activeLine: DrawnGuideLine?

    private var photoAspect: CGFloat {
        imageFrame.width / max(1, imageFrame.height)
    }

    private func normToScreen(_ norm: CGPoint) -> CGPoint {
        let baseX = imageFrame.minX + norm.x * imageFrame.width
        let baseY = imageFrame.minY + norm.y * imageFrame.height
        let centerX = size.width * 0.5
        let centerY = size.height * 0.5
        return CGPoint(
            x: (baseX - centerX) * zoomScale + centerX + panOffset.width,
            y: (baseY - centerY) * zoomScale + centerY + panOffset.height
        )
    }

    var body: some View {
        ZStack {
            Path { path in
                for i in 1..<6 {
                    let fx = size.width * CGFloat(i) / 6.0
                    let fy = size.height * CGFloat(i) / 6.0
                    path.move(to: CGPoint(x: fx, y: 0))
                    path.addLine(to: CGPoint(x: fx, y: size.height))
                    path.move(to: CGPoint(x: 0, y: fy))
                    path.addLine(to: CGPoint(x: size.width, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.22), lineWidth: 0.75)

            Path { path in
                path.move(to: CGPoint(x: size.width / 2, y: 0))
                path.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                path.move(to: CGPoint(x: 0, y: size.height / 2))
                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            }
            .stroke(Color.cyan.opacity(0.55), style: StrokeStyle(lineWidth: 1.0, dash: [6, 4]))

            ForEach(drawnLines) { line in
                lineView(line, color: line.isVertical ? .orange : .cyan, showBadge: true)
            }

            if let activeLine {
                let p1 = normToScreen(activeLine.start)
                let p2 = normToScreen(activeLine.end)
                lineView(
                    activeLine,
                    color: activeLine.isVertical ? .orange : .cyan,
                    showBadge: hypot(p2.x - p1.x, p2.y - p1.y) > 8
                )
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func lineView(_ line: DrawnGuideLine, color: Color, showBadge: Bool) -> some View {
        let p1 = normToScreen(line.start)
        let p2 = normToScreen(line.end)

        Path { path in
            path.move(to: p1)
            path.addLine(to: p2)
        }
        .stroke(color, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

        Circle().fill(color).frame(width: 8, height: 8).position(p1)
        Circle().fill(color).frame(width: 8, height: 8).position(p2)

        if showBadge {
            let rawAngle = line.isVertical
                ? ZoomablePhotoCanvas.verticalAngleDeg(line, aspect: photoAspect)
                : ZoomablePhotoCanvas.horizontalAngleDeg(line, aspect: photoAspect)
            let angle = abs(rawAngle) < 0.05 ? 0.0 : rawAngle
            let label = line.isVertical
                ? String(format: "垂直線 %+.1f°", angle)
                : String(format: "水平線 %+.1f°", angle)
            let midX = (p1.x + p2.x) * 0.5
            let midY = (p1.y + p2.y) * 0.5
            let badgeX = max(72, min(max(72, size.width - 72), midX))
            let badgeY = max(56, min(max(56, size.height - 28), midY - 22))

            Text(label)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.75), in: Capsule())
                .overlay(Capsule().stroke(color, lineWidth: 1.25))
                .position(x: badgeX, y: badgeY)
        }
    }
}

struct FeatherBrushPreviewCircle: View {
    let diameter: CGFloat
    let feather: Double

    var body: some View {
        let outerD = max(6.0, diameter)
        let clampedFeather = max(0.0, min(1.0, feather))
        let innerD = max(3.0, outerD * CGFloat(1.0 - clampedFeather))
        let innerFraction = max(0.0, min(1.0, innerD / outerD))

        ZStack {
            // Outer feather falloff zone: distinct soft cyan-tinted radial fade from core edge to 0%
            if clampedFeather > 0.02 {
                Circle()
                    .fill(
                        RadialGradient(
                            gradient: Gradient(stops: [
                                .init(color: Color.clear, location: 0.0),
                                .init(color: Color.clear, location: max(0.0, innerFraction - 0.01)),
                                .init(color: Color.cyan.opacity(0.24), location: innerFraction),
                                .init(color: Color.cyan.opacity(0.02), location: 1.0)
                            ]),
                            center: .center,
                            startRadius: 0,
                            endRadius: outerD * 0.5
                        )
                    )
                    .frame(width: outerD, height: outerD)
            }

            // Inner 100% solid core fill: clearly uniform & higher opacity than the feather zone
            Circle()
                .fill(Color.white.opacity(0.24))
                .frame(width: innerD, height: innerD)

            // Outer dashed ring (0% feather falloff boundary)
            Circle()
                .stroke(Color.black.opacity(0.75), style: StrokeStyle(lineWidth: 2.2, dash: [4, 3]))
                .frame(width: outerD, height: outerD)
            Circle()
                .stroke(Color.cyan.opacity(0.95), style: StrokeStyle(lineWidth: 1.1, dash: [4, 3]))
                .frame(width: outerD, height: outerD)

            // Inner solid ring (100% full-strength core)
            if clampedFeather > 0.02 {
                Circle()
                    .stroke(Color.black.opacity(0.75), lineWidth: 2.2)
                    .frame(width: innerD, height: innerD)
                Circle()
                    .stroke(Color.white, lineWidth: 1.2)
                    .frame(width: innerD, height: innerD)
            }
        }
    }
}

struct HealingBrushOverlay: View {
    let imageFrame: CGRect
    let strokes: [HealingStroke]
    var pendingSD15Strokes: [HealingStroke] = []
    var activeSD15StrokeID: UUID? = nil
    let currentPoints: [HealingPoint]
    var activeMode: HealingBrushMode = .heal
    let brushSize: CGFloat
    let feather: Double
    let selectedStrokeID: UUID?
    let customSourcePoint: HealingPoint?
    var showPins: Bool = true
    var showSD15ROIBox: Bool = false
    var onSelectStroke: (UUID?) -> Void
    var onDeleteStroke: (UUID) -> Void
    var onUpdateSourceOffset: (UUID, HealingPoint) -> Void
    var onUpdateSD15ROIScale: ((Double, Bool) -> Void)? = nil

    @State private var dragStartOffset: HealingPoint? = nil
    @State private var roiDragStartScale: Double? = nil

    private func tintColor(for mode: HealingBrushMode) -> Color {
        switch mode {
        case .heal: return .teal
        case .clone: return .green
        case .flux2Generative: return .cyan
        case .qwenGenerative: return .purple
        }
    }

    var body: some View {
        let longEdge = max(1.0, max(imageFrame.width, imageFrame.height))
        ZStack {
            ForEach(strokes) { stroke in
                if stroke.isVisible, let anchor = stroke.points.first {
                    let isSelected = stroke.id == selectedStrokeID
                    let tint = tintColor(for: stroke.mode)
                    let targetCenter = CGPoint(
                        x: imageFrame.minX + anchor.x * imageFrame.width,
                        y: imageFrame.minY + anchor.y * imageFrame.height
                    )
                    let sourceCenter = CGPoint(
                        x: imageFrame.minX + (anchor.x + stroke.sourceOffset.x) * imageFrame.width,
                        y: imageFrame.minY + (anchor.y + stroke.sourceOffset.y) * imageFrame.height
                    )
                    let diameter = max(12.0, CGFloat(stroke.radius) * longEdge * 2.0)
                    let innerDiameter = max(4.0, diameter * CGFloat(1.0 - max(0.0, min(1.0, stroke.feather))))

                    if stroke.mode.isGenerative {
                        // Exact MLXStudio MetalCanvasView rounded bounding rectangle + center pin
                        let r = max(6.0, diameter * 0.5)
                        let screenPts = stroke.points.map { pt in
                            CGPoint(
                                x: imageFrame.minX + pt.x * imageFrame.width,
                                y: imageFrame.minY + pt.y * imageFrame.height
                            )
                        }
                        let minX = (screenPts.map(\.x).min() ?? targetCenter.x) - r
                        let maxX = (screenPts.map(\.x).max() ?? targetCenter.x) + r
                        let minY = (screenPts.map(\.y).min() ?? targetCenter.y) - r
                        let maxY = (screenPts.map(\.y).max() ?? targetCenter.y) + r
                        let rect = CGRect(
                            x: minX,
                            y: minY,
                            width: max(r * 2.0, maxX - minX),
                            height: max(r * 2.0, maxY - minY)
                        )
                        let cornerR = min(r, min(rect.width, rect.height) * 0.5)
                        let center = CGPoint(x: rect.midX, y: rect.midY)

                        RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                            .fill(tint.opacity(isSelected ? 0.10 : 0.03))
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                                    .stroke(
                                        tint.opacity(isSelected ? 0.95 : 0.65),
                                        style: isSelected
                                            ? StrokeStyle(lineWidth: 2.0)
                                            : StrokeStyle(lineWidth: 1.2, dash: [5, 4])
                                    )
                            )
                            .frame(width: rect.width, height: rect.height)
                            .position(center)
                            .allowsHitTesting(false)

                        if showPins {
                            let pinDia: CGFloat = isSelected ? 14.0 : 11.0
                            Circle()
                                .fill(tint)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white, lineWidth: isSelected ? 2.2 : 1.5)
                                )
                                .frame(width: pinDia, height: pinDia)
                                .contentShape(Circle().inset(by: -6))
                                .position(center)
                                .onTapGesture {
                                    onSelectStroke(stroke.id)
                                }

                            if isSelected {
                                if showSD15ROIBox, let normROI = Flux2InpaintingEngine.normalizedDisplayROIRect(for: stroke, imageSize: imageFrame.size) {
                                    let roiScreenRect = CGRect(
                                        x: imageFrame.minX + normROI.minX * imageFrame.width,
                                        y: imageFrame.minY + normROI.minY * imageFrame.height,
                                        width: normROI.width * imageFrame.width,
                                        height: normROI.height * imageFrame.height
                                    )
                                    Rectangle()
                                        .stroke(tint.opacity(0.65), style: StrokeStyle(lineWidth: 1.2, dash: [6, 4]))
                                        .frame(width: roiScreenRect.width, height: roiScreenRect.height)
                                        .position(x: roiScreenRect.midX, y: roiScreenRect.midY)
                                        .allowsHitTesting(false)

                                    // Draggable bottom-right corner handle to resize context ROI (1.5x...4.0x)
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .fill(tint)
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .strokeBorder(Color.white, lineWidth: 1.2)
                                    }
                                    .frame(width: 11, height: 11)
                                    .contentShape(Rectangle().inset(by: -6))
                                    .position(x: roiScreenRect.maxX, y: roiScreenRect.maxY)
                                    .help("拖曳調整 SD 1.5 參考框範圍 (1.5× ~ 4.0×)，放開即重新生成")
                                    .gesture(
                                        DragGesture(minimumDistance: 1)
                                            .onChanged { drag in
                                                if roiDragStartScale == nil {
                                                    roiDragStartScale = stroke.roiScale
                                                }
                                                let base = roiDragStartScale ?? stroke.roiScale
                                                let strokeSpanScreen = max(24.0, max(rect.width, rect.height))
                                                let delta = max(drag.translation.width, drag.translation.height) * 2.0 / strokeSpanScreen
                                                let next = max(1.5, min(4.0, base + Double(delta)))
                                                onUpdateSD15ROIScale?(next, false)
                                            }
                                            .onEnded { drag in
                                                let base = roiDragStartScale ?? stroke.roiScale
                                                let strokeSpanScreen = max(24.0, max(rect.width, rect.height))
                                                let delta = max(drag.translation.width, drag.translation.height) * 2.0 / strokeSpanScreen
                                                let next = max(1.5, min(4.0, base + Double(delta)))
                                                roiDragStartScale = nil
                                                onUpdateSD15ROIScale?(next, true)
                                            }
                                    )
                                }

                                Button {
                                    onDeleteStroke(stroke.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.white, .red)
                                }
                                .buttonStyle(.plain)
                                .position(x: rect.maxX + 6, y: rect.minY - 6)
                            }
                        }
                    } else {
                        // Full brushed stroke path overlay for Heal / Clone (distinct outer feather halo vs inner solid core)
                        if stroke.points.count == 1 {
                            ZStack {
                                Circle()
                                    .fill(tint.opacity(isSelected ? 0.18 : 0.11))
                                    .overlay(
                                        Circle()
                                            .stroke(tint.opacity(isSelected ? 0.75 : 0.40), style: StrokeStyle(lineWidth: 1.0, dash: [4, 3]))
                                    )
                                    .frame(width: diameter, height: diameter)
                                Circle()
                                    .fill(tint.opacity(isSelected ? 0.46 : 0.28))
                                    .overlay(
                                        Circle()
                                            .stroke(Color.white.opacity(isSelected ? 0.80 : 0.45), lineWidth: 1.0)
                                    )
                                    .frame(width: innerDiameter, height: innerDiameter)
                            }
                            .position(targetCenter)
                            .allowsHitTesting(false)
                        } else {
                            let savedPath = Path { p in
                                for (idx, pt) in stroke.points.enumerated() {
                                    let screenPt = CGPoint(
                                        x: imageFrame.minX + pt.x * imageFrame.width,
                                        y: imageFrame.minY + pt.y * imageFrame.height
                                    )
                                    if idx == 0 {
                                        p.move(to: screenPt)
                                    } else {
                                        p.addLine(to: screenPt)
                                    }
                                }
                            }
                            ZStack {
                                // Outer feather falloff halo
                                savedPath
                                    .stroke(
                                        tint.opacity(isSelected ? 0.18 : 0.11),
                                        style: StrokeStyle(lineWidth: diameter, lineCap: .round, lineJoin: .round)
                                    )
                                // Inner 100% solid core
                                savedPath
                                    .stroke(
                                        tint.opacity(isSelected ? 0.48 : 0.28),
                                        style: StrokeStyle(lineWidth: innerDiameter, lineCap: .round, lineJoin: .round)
                                    )
                            }
                            .allowsHitTesting(false)
                        }

                        if showPins {
                            let showSourceHandle = (stroke.mode == .clone || (stroke.mode == .heal && !HealingBrushEngine.isLaMaAvailable))
                            if showSourceHandle {
                                Path { p in
                                    p.move(to: targetCenter)
                                    p.addLine(to: sourceCenter)
                                }
                                .stroke(
                                    isSelected ? Color.white : Color.white.opacity(0.45),
                                    style: StrokeStyle(lineWidth: 1.0, dash: [4, 3])
                                )
                                .allowsHitTesting(false)
                            }

                            ZStack {
                                Circle()
                                    .stroke(
                                        isSelected ? Color.white.opacity(0.9) : tint.opacity(0.75),
                                        style: StrokeStyle(lineWidth: 1.0, dash: [3, 2])
                                    )
                                    .frame(width: diameter, height: diameter)
                                Circle()
                                    .strokeBorder(isSelected ? Color.white : tint.opacity(0.9), lineWidth: isSelected ? 1.8 : 1.1)
                                    .background(Circle().fill(tint.opacity(0.10)))
                                    .frame(width: innerDiameter, height: innerDiameter)
                            }
                            .frame(width: diameter, height: diameter)
                            .contentShape(Circle())
                            .position(targetCenter)
                            .onTapGesture {
                                onSelectStroke(stroke.id)
                            }

                            if showSourceHandle {
                                Circle()
                                    .strokeBorder(Color.green, lineWidth: isSelected ? 2.0 : 1.2)
                                    .background(Circle().fill(Color.green.opacity(0.15)))
                                    .frame(width: diameter, height: diameter)
                                    .position(sourceCenter)
                                    .gesture(
                                        DragGesture(minimumDistance: 1)
                                            .onChanged { drag in
                                                if dragStartOffset == nil {
                                                    dragStartOffset = stroke.sourceOffset
                                                    onSelectStroke(stroke.id)
                                                }
                                                let base = dragStartOffset ?? stroke.sourceOffset
                                                let dxNorm = Double(drag.translation.width / max(1, imageFrame.width))
                                                let dyNorm = Double(drag.translation.height / max(1, imageFrame.height))
                                                onUpdateSourceOffset(
                                                    stroke.id,
                                                    HealingPoint(x: base.x + dxNorm, y: base.y + dyNorm)
                                                )
                                            }
                                            .onEnded { _ in
                                                dragStartOffset = nil
                                            }
                                    )
                            }

                            if isSelected {
                                Button {
                                    onDeleteStroke(stroke.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.white, .red)
                                }
                                .buttonStyle(.plain)
                                .position(x: targetCenter.x + diameter * 0.55, y: targetCenter.y - diameter * 0.55)
                            }
                        }
                    }
                }
            }

            ForEach(pendingSD15Strokes) { pending in
                PulsingSD15StrokeOverlay(
                    stroke: pending,
                    imageFrame: imageFrame,
                    isRunning: pending.id == activeSD15StrokeID
                )
            }

            if !currentPoints.isEmpty {
                let activeTint = tintColor(for: activeMode)
                let outerW = max(6.0, brushSize)
                let clampedFeather = max(0.0, min(0.95, feather))
                let coreW = max(2.5, outerW * CGFloat(1.0 - clampedFeather))
                if currentPoints.count == 1, let first = currentPoints.first {
                    let pt = CGPoint(
                        x: imageFrame.minX + first.x * imageFrame.width,
                        y: imageFrame.minY + first.y * imageFrame.height
                    )
                    ZStack {
                        // Outer feather falloff halo
                        Circle()
                            .fill(activeTint.opacity(0.18))
                            .overlay(
                                Circle()
                                    .stroke(activeTint.opacity(0.75), style: StrokeStyle(lineWidth: 1.0, dash: [4, 3]))
                            )
                            .frame(width: outerW, height: outerW)
                        // Inner 100% solid painted core
                        Circle()
                            .fill(activeTint.opacity(0.62))
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.85), lineWidth: 1.0)
                            )
                            .frame(width: coreW, height: coreW)
                    }
                    .position(pt)
                    .allowsHitTesting(false)
                } else {
                    let livePath = Path { p in
                        for (idx, pt) in currentPoints.enumerated() {
                            let screenPt = CGPoint(
                                x: imageFrame.minX + pt.x * imageFrame.width,
                                y: imageFrame.minY + pt.y * imageFrame.height
                            )
                            if idx == 0 {
                                p.move(to: screenPt)
                            } else {
                                p.addLine(to: screenPt)
                            }
                        }
                    }
                    ZStack {
                        // Outer feather falloff zone (lighter translucent halo)
                        livePath
                            .stroke(
                                activeTint.opacity(0.18),
                                style: StrokeStyle(lineWidth: outerW, lineCap: .round, lineJoin: .round)
                            )
                        // Inner 100% full-strength painted core (vivid & solid)
                        livePath
                            .stroke(
                                activeTint.opacity(0.56),
                                style: StrokeStyle(lineWidth: coreW, lineCap: .round, lineJoin: .round)
                            )
                    }
                    .allowsHitTesting(false)
                }
            }

            if let custom = customSourcePoint {
                let pt = CGPoint(
                    x: imageFrame.minX + custom.x * imageFrame.width,
                    y: imageFrame.minY + custom.y * imageFrame.height
                )
                Image(systemName: "plus.circle")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.green)
                    .position(pt)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Exact MLXStudio MetalCanvasView-style rounded bounding rectangle overlay for pending/running SD 1.5 strokes,
/// featuring marching-ants dashed border, translucent pulsing fill (0.06 <-> 0.24), and pulsing center pin (0.45 <-> 1.0).
private struct PulsingSD15StrokeOverlay: View {
    let stroke: HealingStroke
    let imageFrame: CGRect
    let isRunning: Bool

    var body: some View {
        let longEdge = max(1.0, max(imageFrame.width, imageFrame.height))
        let r = max(6.0, CGFloat(stroke.radius) * longEdge)
        let screenPts = stroke.points.map { pt in
            CGPoint(
                x: imageFrame.minX + pt.x * imageFrame.width,
                y: imageFrame.minY + pt.y * imageFrame.height
            )
        }
        if let first = screenPts.first {
            let minX = (screenPts.map(\.x).min() ?? first.x) - r
            let maxX = (screenPts.map(\.x).max() ?? first.x) + r
            let minY = (screenPts.map(\.y).min() ?? first.y) - r
            let maxY = (screenPts.map(\.y).max() ?? first.y) + r
            let rect = CGRect(
                x: minX,
                y: minY,
                width: max(r * 2.0, maxX - minX),
                height: max(r * 2.0, maxY - minY)
            )
            let cornerR = min(r, min(rect.width, rect.height) * 0.5)
            let center = CGPoint(x: rect.midX, y: rect.midY)

            if isRunning {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let dashPhase = -CGFloat((t / 0.6).truncatingRemainder(dividingBy: 1.0)) * 18.0
                    let fillWave = 0.5 - 0.5 * cos(t * .pi / 0.7) // 0...1 every 0.7s autoreverse
                    let fillAlpha = 0.06 + fillWave * 0.18         // 0.06 <-> 0.24
                    let pinWave = 0.5 - 0.5 * cos(t * .pi / 0.55)  // 0...1 every 0.55s autoreverse
                    let pinAlpha = 0.45 + pinWave * 0.55           // 0.45 <-> 1.0

                    ZStack {
                        RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                            .fill(Color.orange.opacity(fillAlpha))
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                                    .stroke(
                                        Color.orange.opacity(0.95),
                                        style: StrokeStyle(lineWidth: 2.0, dash: [5, 4], dashPhase: dashPhase)
                                    )
                            )
                            .frame(width: rect.width, height: rect.height)
                            .position(center)

                        Circle()
                            .fill(Color.orange)
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: 2.0))
                            .frame(width: 14, height: 14)
                            .opacity(pinAlpha)
                            .position(center)
                    }
                    .allowsHitTesting(false)
                }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                        .fill(Color.orange.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                                .stroke(
                                    Color.orange.opacity(0.70),
                                    style: StrokeStyle(lineWidth: 1.4, dash: [5, 4])
                                )
                        )
                        .frame(width: rect.width, height: rect.height)
                        .position(center)

                    Circle()
                        .fill(Color.orange.opacity(0.85))
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 1.5))
                        .frame(width: 11, height: 11)
                        .position(center)

                    Text("佇列中")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                        .position(x: center.x, y: rect.minY - 12)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

struct AIMaskOverlay: View {
    let imageFrame: CGRect
    let strokes: [[CGPoint]]        // Normalized [0...1]
    let currentStroke: [CGPoint]    // Normalized [0...1]
    let brushSize: CGFloat
    let maskBox: CGRect?            // Normalized [0...1]

    var body: some View {
        ZStack {
            ForEach(strokes.indices, id: \.self) { idx in
                strokePath(strokes[idx])
                    .stroke(Color.red.opacity(0.45), style: StrokeStyle(lineWidth: brushSize, lineCap: .round, lineJoin: .round))
            }
            if !currentStroke.isEmpty {
                strokePath(currentStroke)
                    .stroke(Color.red.opacity(0.55), style: StrokeStyle(lineWidth: brushSize, lineCap: .round, lineJoin: .round))
            }
            if let box = maskBox, box.width > 0.01, box.height > 0.01 {
                let absBox = CGRect(
                    x: imageFrame.minX + box.origin.x * imageFrame.width,
                    y: imageFrame.minY + box.origin.y * imageFrame.height,
                    width: box.width * imageFrame.width,
                    height: box.height * imageFrame.height
                )
                Rectangle()
                    .fill(Color.red.opacity(0.22))
                    .overlay(Rectangle().stroke(Color.red, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                    .frame(width: absBox.width, height: absBox.height)
                    .position(x: absBox.midX, y: absBox.midY)
            }
        }
        .allowsHitTesting(false)
    }

    private func strokePath(_ points: [CGPoint]) -> Path {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: toImagePoint(first))
            for pt in points.dropFirst() {
                path.addLine(to: toImagePoint(pt))
            }
        }
    }

    private func toImagePoint(_ norm: CGPoint) -> CGPoint {
        CGPoint(
            x: imageFrame.minX + norm.x * imageFrame.width,
            y: imageFrame.minY + norm.y * imageFrame.height
        )
    }
}

struct ScrollWheelCatcher: NSViewRepresentable {
    var onScroll: (_ deltaX: CGFloat, _ deltaY: CGFloat, _ isTrackpad: Bool, _ location: CGPoint) -> Void

    func makeNSView(context: Context) -> ScrollWheelNSView {
        let view = ScrollWheelNSView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: ScrollWheelNSView, context: Context) {
        nsView.onScroll = onScroll
    }
}

final class ScrollWheelNSView: NSView {
    var onScroll: ((CGFloat, CGFloat, Bool, CGPoint) -> Void)?
    nonisolated(unsafe) private var monitor: Any?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Transparent to all mouse clicks, drags, and context menus
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let win = self.window, event.window === win else {
                    return event
                }
                let pt = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(pt) else {
                    return event
                }
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                if abs(dx) > 0.01 || abs(dy) > 0.01 {
                    self.onScroll?(dx, dy, event.hasPreciseScrollingDeltas, pt)
                    return nil
                }
                return event
            }
        } else if window == nil, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

struct SAMSelectionBoxOverlay: View {
    let imageFrame: CGRect
    let box: CGRect

    var body: some View {
        let absBox = CGRect(
            x: imageFrame.minX + box.origin.x * imageFrame.width,
            y: imageFrame.minY + box.origin.y * imageFrame.height,
            width: box.width * imageFrame.width,
            height: box.height * imageFrame.height
        )
        Rectangle()
            .fill(Color.cyan.opacity(0.18))
            .overlay(
                Rectangle()
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            )
            .frame(width: absBox.width, height: absBox.height)
            .position(x: absBox.midX, y: absBox.midY)
            .allowsHitTesting(false)
    }
}

struct FocusPointReticleOverlay: View {
    let size: CGSize
    let imageFrame: CGRect
    let focusPoint: CGPoint
    var zoomScale: CGFloat = 1.0
    var panOffset: CGSize = .zero

    private var screenPoint: CGPoint {
        let clampedX = max(0, min(1, focusPoint.x))
        let clampedY = max(0, min(1, focusPoint.y))
        let baseX = imageFrame.minX + clampedX * imageFrame.width
        let baseY = imageFrame.minY + clampedY * imageFrame.height
        let centerX = size.width * 0.5
        let centerY = size.height * 0.5
        return CGPoint(
            x: (baseX - centerX) * zoomScale + centerX + panOffset.width,
            y: (baseY - centerY) * zoomScale + centerY + panOffset.height
        )
    }

    var body: some View {
        let pt = screenPoint
        ZStack {
            // Outer cyan target ring
            Circle()
                .stroke(Color.cyan.opacity(0.95), lineWidth: 1.5)
                .frame(width: 44, height: 44)

            // Inner yellow target ring
            Circle()
                .stroke(Color.yellow.opacity(0.95), lineWidth: 1.5)
                .frame(width: 20, height: 20)

            // Crosshair ticks
            Path { path in
                let outer: CGFloat = 26
                let inner: CGFloat = 12
                // Top
                path.move(to: CGPoint(x: 26, y: 26 - outer))
                path.addLine(to: CGPoint(x: 26, y: 26 - inner))
                // Bottom
                path.move(to: CGPoint(x: 26, y: 26 + inner))
                path.addLine(to: CGPoint(x: 26, y: 26 + outer))
                // Left
                path.move(to: CGPoint(x: 26 - outer, y: 26))
                path.addLine(to: CGPoint(x: 26 - inner, y: 26))
                // Right
                path.move(to: CGPoint(x: 26 + inner, y: 26))
                path.addLine(to: CGPoint(x: 26 + outer, y: 26))
            }
            .stroke(Color.cyan.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: 52, height: 52)

            // Center focus dot
            Circle()
                .fill(Color.yellow)
                .frame(width: 4, height: 4)
        }
        .shadow(color: .black.opacity(0.65), radius: 2.5, x: 0, y: 1)
        .position(pt)
        .allowsHitTesting(false)
    }
}
