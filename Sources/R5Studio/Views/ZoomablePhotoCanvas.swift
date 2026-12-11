import AppKit
import CoreImage
import SwiftUI

enum SpatialGuideTool: String, CaseIterable, Identifiable {
    case grid = "網格"
    case horizontalDrag = "水平參考線 (拖曳)"
    case verticalDrag = "垂直參考線 (拖曳)"

    var id: String { rawValue }
}

struct DrawnGuideLine: Identifiable {
    let id = UUID()
    var start: CGPoint
    var end: CGPoint
    var isVertical: Bool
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
    @Binding var cropRect: NormalizedRect?
    var cropAspectRatio: CropAspectRatio
    var activeAITool: AIToolMode = .none
    var aiMaskBrushSize: CGFloat = 28
    @Binding var aiMaskStrokes: [[CGPoint]]
    @Binding var aiMaskBox: CGRect?
    var onApplyGeometry: (_ rotationDelta: Double, _ perspVDelta: Double, _ perspHDelta: Double) -> Void
    var onCommitCrop: () -> Void
    var onZoomChanged: () -> Void

    @State private var dragStartOffset: CGSize = .zero
    @State private var isDragging = false
    @State private var guideTool: SpatialGuideTool = .grid
    @State private var activeGuideLine: DrawnGuideLine?
    @State private var drawnLines: [DrawnGuideLine] = []
    @State private var currentMaskStroke: [CGPoint] = []

    var body: some View {
        GeometryReader { geo in
            let isSideBySide = showBeforeAfter && !isCropping
            let dividerWidth: CGFloat = 2
            let halfWidth = max(1, (geo.size.width - dividerWidth) / 2)
            let activeContainerSize = isSideBySide
                ? CGSize(width: halfWidth, height: geo.size.height)
                : geo.size
            let imageFrame = fittedImageRect(imageSize: ciImage.extent.size, containerSize: activeContainerSize)

            ZStack {
                if isSideBySide {
                    HStack(spacing: dividerWidth) {
                        ZStack(alignment: .topLeading) {
                            MetalPhotoView(
                                ciImage: beforeCIImage ?? ciImage,
                                hdrEnabled: hdrEnabled,
                                zoomScale: zoomScale,
                                panOffset: panOffset
                            )
                            .frame(width: halfWidth, height: geo.size.height)
                            .clipped()

                            Text("原圖 (Before)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(10)
                        }
                        .frame(width: halfWidth, height: geo.size.height)

                        Rectangle()
                            .fill(Color.white.opacity(0.35))
                            .frame(width: dividerWidth, height: geo.size.height)

                        ZStack(alignment: .topLeading) {
                            ZStack {
                                MetalPhotoView(
                                    ciImage: ciImage,
                                    hdrEnabled: hdrEnabled,
                                    zoomScale: zoomScale,
                                    panOffset: panOffset
                                )

                                if activeAITool == .inpaint {
                                    AIMaskOverlay(
                                        imageFrame: imageFrame,
                                        strokes: aiMaskStrokes,
                                        currentStroke: currentMaskStroke,
                                        brushSize: aiMaskBrushSize,
                                        maskBox: aiMaskBox
                                    )
                                    .scaleEffect(zoomScale)
                                    .offset(panOffset)
                                    .animation(.interactiveSpring(response: 0.2, dampingFraction: 0.85), value: zoomScale)
                                }
                            }
                            .frame(width: halfWidth, height: geo.size.height)
                            .clipped()

                            Text("修圖後 (After)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(10)
                        }
                        .frame(width: halfWidth, height: geo.size.height)
                    }
                } else {
                    ZStack {
                        MetalPhotoView(
                            ciImage: ciImage,
                            hdrEnabled: hdrEnabled,
                            zoomScale: isCropping ? 1.0 : zoomScale,
                            panOffset: isCropping ? .zero : panOffset
                        )

                        if activeAITool == .inpaint && !isCropping {
                            AIMaskOverlay(
                                imageFrame: imageFrame,
                                strokes: aiMaskStrokes,
                                currentStroke: currentMaskStroke,
                                brushSize: aiMaskBrushSize,
                                maskBox: aiMaskBox
                            )
                            .scaleEffect(zoomScale)
                            .offset(panOffset)
                            .animation(.interactiveSpring(response: 0.2, dampingFraction: 0.85), value: zoomScale)
                        }
                    }
                }

                if showSpatialGuides && !isCropping {
                    SpatialGuideOverlay(
                        size: geo.size,
                        drawnLines: drawnLines,
                        activeLine: activeGuideLine
                    )
                }

                if isCropping {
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
                    ScrollWheelCatcher { deltaY, cursorLocation in
                        let oldScale = zoomScale
                        let factor = 1.0 + deltaY * 0.03
                        let newScale = min(6.0, max(1.0, oldScale * factor))
                        let crossedUp = oldScale <= 1.05 && newScale > 1.05

                        if newScale <= 1.01 {
                            zoomScale = 1.0
                            panOffset = .zero
                        } else {
                            let localX: CGFloat = isSideBySide
                                ? (cursorLocation.x <= halfWidth ? cursorLocation.x : cursorLocation.x - halfWidth - dividerWidth)
                                : cursorLocation.x
                            let center = CGPoint(x: activeContainerSize.width / 2, y: activeContainerSize.height / 2)
                            let ratio = newScale / oldScale
                            let dx = localX - center.x
                            let dy = cursorLocation.y - center.y
                            let rawPan = CGSize(
                                width: dx * (1 - ratio) + panOffset.width * ratio,
                                height: dy * (1 - ratio) + panOffset.height * ratio
                            )
                            zoomScale = newScale
                            panOffset = clampedPanOffset(rawPan, zoom: newScale, imageFrame: imageFrame, containerSize: activeContainerSize)
                            if crossedUp {
                                onZoomChanged()
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !isCropping else { return }

                        // AI Mask Brush / Box mode (normalized [0...1] image coordinates)
                        if activeAITool == .inpaint {
                            let startLoc = isSideBySide
                                ? CGPoint(x: value.startLocation.x <= halfWidth ? value.startLocation.x : value.startLocation.x - halfWidth - dividerWidth, y: value.startLocation.y)
                                : value.startLocation
                            let curLoc = isSideBySide
                                ? CGPoint(x: value.location.x <= halfWidth ? value.location.x : value.location.x - halfWidth - dividerWidth, y: value.location.y)
                                : value.location
                            if NSEvent.modifierFlags.contains(.shift) {
                                let p1 = screenToNormImage(startLoc, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let p2 = screenToNormImage(curLoc, containerSize: activeContainerSize, imageFrame: imageFrame)
                                let x = min(p1.x, p2.x)
                                let y = min(p1.y, p2.y)
                                let w = abs(p2.x - p1.x)
                                let h = abs(p2.y - p1.y)
                                aiMaskBox = CGRect(x: x, y: y, width: w, height: h)
                            } else {
                                let normPt = screenToNormImage(curLoc, containerSize: activeContainerSize, imageFrame: imageFrame)
                                currentMaskStroke.append(normPt)
                            }
                            return
                        }

                        // Drawing Guided Upright line
                        if showSpatialGuides && guideTool != .grid {
                            activeGuideLine = DrawnGuideLine(
                                start: value.startLocation,
                                end: value.location,
                                isVertical: guideTool == .verticalDrag
                            )
                            return
                        }

                        let dist = hypot(value.translation.width, value.translation.height)
                        if dist > 4 && zoomScale > 1.01 {
                            if !isDragging {
                                isDragging = true
                                dragStartOffset = panOffset
                            }
                            let rawPan = CGSize(
                                width: dragStartOffset.width + value.translation.width,
                                height: dragStartOffset.height + value.translation.height
                            )
                            panOffset = clampedPanOffset(rawPan, zoom: zoomScale, imageFrame: imageFrame, containerSize: activeContainerSize)
                        }
                    }
                    .onEnded { value in
                        guard !isCropping else { return }

                        if activeAITool == .inpaint {
                            if !currentMaskStroke.isEmpty {
                                aiMaskStrokes.append(currentMaskStroke)
                                currentMaskStroke.removeAll()
                            }
                            return
                        }

                        if showSpatialGuides && guideTool != .grid {
                            let len = hypot(value.translation.width, value.translation.height)
                            if len > 15 {
                                let line = DrawnGuideLine(
                                    start: value.startLocation,
                                    end: value.location,
                                    isVertical: guideTool == .verticalDrag
                                )
                                drawnLines.append(line)
                                applyGuidedUpright()
                            }
                            activeGuideLine = nil
                            return
                        }

                        let dist = hypot(value.translation.width, value.translation.height)
                        if isDragging {
                            isDragging = false
                            return
                        }
                        guard dist <= 4 else { return }

                        // Lightroom-style click to zoom in/out
                        if zoomScale <= 1.05 {
                            let localX: CGFloat = isSideBySide
                                ? (value.location.x <= halfWidth ? value.location.x : value.location.x - halfWidth - dividerWidth)
                                : value.location.x
                            let center = CGPoint(x: activeContainerSize.width / 2, y: activeContainerSize.height / 2)
                            let dx = center.x - localX
                            let dy = center.y - value.location.y
                            zoomScale = 2.0
                            panOffset = clampedPanOffset(CGSize(width: dx, height: dy), zoom: 2.0, imageFrame: imageFrame, containerSize: activeContainerSize)
                            onZoomChanged()
                        } else {
                            zoomScale = 1.0
                            panOffset = .zero
                        }
                    }
            )
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard !isCropping else { return }
                        let next = min(6.0, max(1.0, value.magnification))
                        zoomScale = next
                        if next <= 1.01 { panOffset = .zero }
                    }
                    .onEnded { _ in
                        if zoomScale > 1.05 { onZoomChanged() }
                    }
            )
            .overlay(alignment: .top) {
                if showSpatialGuides && !isCropping {
                    HStack(spacing: 8) {
                        Picker("", selection: $guideTool) {
                            ForEach(SpatialGuideTool.allCases) { tool in
                                Text(tool.rawValue).tag(tool)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 340)

                        if !drawnLines.isEmpty {
                            Button("清除 (\(drawnLines.count))") {
                                drawnLines.removeAll()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 10)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if zoomScale > 1.05 && !isCropping {
                    HStack(spacing: 6) {
                        Text(String(format: "%.1fx", zoomScale))
                            .font(.caption.monospacedDigit())
                        Button("Fit") {
                            zoomScale = 1.0
                            panOffset = .zero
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

    private func screenToNormImage(_ pt: CGPoint, containerSize: CGSize, imageFrame: CGRect) -> CGPoint {
        let center = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
        let unscaledX = (pt.x - center.x - panOffset.width) / zoomScale + center.x
        let unscaledY = (pt.y - center.y - panOffset.height) / zoomScale + center.y
        let nx = (unscaledX - imageFrame.minX) / max(1, imageFrame.width)
        let ny = (unscaledY - imageFrame.minY) / max(1, imageFrame.height)
        return CGPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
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

    private func applyGuidedUpright() {
        let vLines = drawnLines.filter { $0.isVertical }
        let hLines = drawnLines.filter { !$0.isVertical }

        var rotDelta = 0.0
        var perspVDelta = 0.0
        var perspHDelta = 0.0

        if vLines.count >= 2 {
            // Compute vertical convergence from last two vertical lines
            let l1 = vLines[vLines.count - 2]
            let l2 = vLines[vLines.count - 1]
            let leftLine = l1.start.x < l2.start.x ? l1 : l2
            let rightLine = l1.start.x < l2.start.x ? l2 : l1

            let a1 = verticalAngleDeg(leftLine)
            let a2 = verticalAngleDeg(rightLine)
            rotDelta = (a1 + a2) / 2.0
            let convergence = a2 - a1
            perspVDelta = max(-0.8, min(0.8, -convergence * 0.045))
        } else if let lastV = vLines.last {
            rotDelta = verticalAngleDeg(lastV)
        }

        if hLines.count >= 2 {
            let l1 = hLines[hLines.count - 2]
            let l2 = hLines[hLines.count - 1]
            let topLine = l1.start.y < l2.start.y ? l1 : l2
            let botLine = l1.start.y < l2.start.y ? l2 : l1

            let a1 = horizontalAngleDeg(topLine)
            let a2 = horizontalAngleDeg(botLine)
            if vLines.isEmpty {
                rotDelta = (a1 + a2) / 2.0
            }
            let convergence = a2 - a1
            perspHDelta = max(-0.8, min(0.8, convergence * 0.045))
        } else if let lastH = hLines.last, vLines.isEmpty {
            rotDelta = horizontalAngleDeg(lastH)
        }

        onApplyGeometry(rotDelta, perspVDelta, perspHDelta)
    }

    private func horizontalAngleDeg(_ line: DrawnGuideLine) -> Double {
        let dx = line.end.x - line.start.x
        let dy = line.end.y - line.start.y
        var angle = -atan2(dy, dx) * 180.0 / .pi
        while angle > 90 { angle -= 180 }
        while angle < -90 { angle += 180 }
        return angle
    }

    private func verticalAngleDeg(_ line: DrawnGuideLine) -> Double {
        let dx = line.end.x - line.start.x
        let dy = line.end.y - line.start.y
        var angle = atan2(dx, dy) * 180.0 / .pi
        while angle > 90 { angle -= 180 }
        while angle < -90 { angle += 180 }
        return angle
    }
}

// MARK: - Interactive Crop Box Overlay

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
    let drawnLines: [DrawnGuideLine]
    let activeLine: DrawnGuideLine?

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
                lineView(line, color: line.isVertical ? .yellow : .cyan)
            }

            if let activeLine {
                lineView(activeLine, color: .white)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func lineView(_ line: DrawnGuideLine, color: Color) -> some View {
        Path { path in
            path.move(to: line.start)
            path.addLine(to: line.end)
        }
        .stroke(color, lineWidth: 2.0)

        Circle().fill(color).frame(width: 8, height: 8).position(line.start)
        Circle().fill(color).frame(width: 8, height: 8).position(line.end)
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
    var onScroll: (CGFloat, CGPoint) -> Void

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
    var onScroll: ((CGFloat, CGPoint) -> Void)?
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
                let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
                    ? event.scrollingDeltaY
                    : event.scrollingDeltaX
                if abs(delta) > 0.01 {
                    let normalized = event.hasPreciseScrollingDeltas ? delta * 0.15 : delta
                    self.onScroll?(normalized, pt)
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
