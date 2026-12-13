import SwiftUI

struct HistogramView: View {
    let histogram: HistogramData

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let binCount = max(2, histogram.red.count)
            let sdrX: CGFloat = histogram.isEmpty
                ? w * CGFloat(histogram.sdrFraction)
                : w * CGFloat(min(binCount - 1, max(1, histogram.sdrCutoffBin))) / CGFloat(binCount - 1)
            let hdrWidth = max(0, w - sdrX)
            let plus1X = sdrX + hdrWidth * 0.5

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.55))

                // Subtle HDR headroom zone background tint (right of SDR 1.0 boundary)
                if hdrWidth > 1 {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.orange.opacity(histogram.hasHDRContent ? 0.16 : 0.07),
                                    Color.yellow.opacity(histogram.hasHDRContent ? 0.10 : 0.04)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: hdrWidth, height: h)
                        .offset(x: sdrX)
                }

                // Subtle SDR tone grid lines (25%, 50%, 75% of SDR range)
                Path { path in
                    for frac in [0.25, 0.5, 0.75] as [CGFloat] {
                        let x = sdrX * frac
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: h))
                    }
                }
                .stroke(Color.white.opacity(0.06), lineWidth: 0.75)

                if histogram.isEmpty {
                    Text("直方圖計算中...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    channelPath(bins: histogram.red, size: geo.size)
                        .fill(Color.red.opacity(0.45))
                    channelPath(bins: histogram.green, size: geo.size)
                        .fill(Color.green.opacity(0.42))
                    channelPath(bins: histogram.blue, size: geo.size)
                        .fill(Color.blue.opacity(0.45))

                    channelStroke(bins: histogram.red, size: geo.size)
                        .stroke(Color.red.opacity(0.8), lineWidth: 1)
                    channelStroke(bins: histogram.green, size: geo.size)
                        .stroke(Color.green.opacity(0.8), lineWidth: 1)
                    channelStroke(bins: histogram.blue, size: geo.size)
                        .stroke(Color.blue.opacity(0.8), lineWidth: 1)
                }

                // Crisp SDR 1.0 boundary line
                Path { path in
                    path.move(to: CGPoint(x: sdrX, y: 0))
                    path.addLine(to: CGPoint(x: sdrX, y: h))
                }
                .stroke(
                    histogram.hasHDRContent ? Color.orange.opacity(0.9) : Color.white.opacity(0.55),
                    style: StrokeStyle(lineWidth: 1.1, dash: [3, 2])
                )

                // +1 EV HDR guide line halfway through the HDR headroom zone
                if hdrWidth > 24 {
                    Path { path in
                        path.move(to: CGPoint(x: plus1X, y: 14))
                        path.addLine(to: CGPoint(x: plus1X, y: h))
                    }
                    .stroke(
                        Color.orange.opacity(histogram.hasHDRContent ? 0.45 : 0.25),
                        style: StrokeStyle(lineWidth: 0.8, dash: [2, 3])
                    )
                }

                // Top SDR / HDR zone labels
                Text("SDR")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .position(x: max(14, sdrX - 14), y: 8)

                if hdrWidth > 20 {
                    let hdrText = histogram.hasHDRContent
                        ? String(format: "HDR +%.1f", min(4.0, histogram.peakHeadroomStops))
                        : "HDR"
                    Text(hdrText)
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(histogram.hasHDRContent ? Color.orange : Color.orange.opacity(0.65))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.black.opacity(histogram.hasHDRContent ? 0.55 : 0.25))
                        )
                        .position(x: min(w - 22, sdrX + hdrWidth * 0.5), y: 8)
                }

                // Subtle bottom EV markers in HDR headroom zone (+1 EV, +2 EV)
                if hdrWidth > 32 {
                    Text("+1")
                        .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.orange.opacity(0.55))
                        .position(x: plus1X, y: h - 6)

                    Text(String(format: "+%.0f", histogram.hdrRangeStops))
                        .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.orange.opacity(0.55))
                        .position(x: w - 9, y: h - 6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(height: 82)
    }

    private func channelPath(bins: [Float], size: CGSize) -> Path {
        Path { path in
            guard !bins.isEmpty else { return }
            let w = size.width
            let h = size.height
            let step = w / CGFloat(max(1, bins.count - 1))
            path.move(to: CGPoint(x: 0, y: h))
            for (idx, val) in bins.enumerated() {
                let x = CGFloat(idx) * step
                let y = h - CGFloat(min(1.0, max(0.0, val))) * (h - 6)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: w, y: h))
            path.closeSubpath()
        }
    }

    private func channelStroke(bins: [Float], size: CGSize) -> Path {
        Path { path in
            guard !bins.isEmpty else { return }
            let w = size.width
            let h = size.height
            let step = w / CGFloat(max(1, bins.count - 1))
            for (idx, val) in bins.enumerated() {
                let x = CGFloat(idx) * step
                let y = h - CGFloat(min(1.0, max(0.0, val))) * (h - 6)
                if idx == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
        }
    }
}

enum CurveChannel: String, CaseIterable, Identifiable {
    case rgb = "RGB"
    case red = "R"
    case green = "G"
    case blue = "B"

    var id: String { rawValue }

    var strokeColor: Color {
        switch self {
        case .rgb: return .white
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        }
    }
}

struct ToneCurveView: View {
    @Binding var masterPoints: [CurvePoint]
    @Binding var redPoints: [CurvePoint]
    @Binding var greenPoints: [CurvePoint]
    @Binding var bluePoints: [CurvePoint]
    var histogram: HistogramData = .empty

    @State private var selectedChannel: CurveChannel = .rgb
    @State private var activeIndex: Int?

    private static let sampleSegments = 128
    private static let hitRadius: CGFloat = 14.0
    private static let minPointGap: Double = 0.02
    private static let addXRange: ClosedRange<Double> = 0.03...0.97

    private var activePointsBinding: Binding<[CurvePoint]> {
        switch selectedChannel {
        case .rgb: return $masterPoints
        case .red: return $redPoints
        case .green: return $greenPoints
        case .blue: return $bluePoints
        }
    }

    private func points(for channel: CurveChannel) -> [CurvePoint] {
        switch channel {
        case .rgb: return masterPoints
        case .red: return redPoints
        case .green: return greenPoints
        case .blue: return bluePoints
        }
    }

    private var isDefault: Bool {
        masterPoints == CurvePoint.defaultPoints &&
        redPoints == CurvePoint.defaultPoints &&
        greenPoints == CurvePoint.defaultPoints &&
        bluePoints == CurvePoint.defaultPoints
    }

    var body: some View {
        let points = activePointsBinding.wrappedValue

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ForEach(CurveChannel.allCases) { ch in
                    let isSelected = selectedChannel == ch
                    Button {
                        selectedChannel = ch
                        activeIndex = nil
                    } label: {
                        ZStack {
                            Circle()
                                .fill(isSelected && ch == .rgb ? Color.white.opacity(0.85) : Color.clear)
                                .frame(width: 16, height: 16)
                            Circle()
                                .stroke(ch.strokeColor.opacity(isSelected ? 1.0 : 0.75), lineWidth: isSelected ? 2.2 : 1.6)
                                .frame(width: 16, height: 16)
                            if isSelected {
                                Circle()
                                    .fill(ch == .rgb ? Color.black.opacity(0.65) : ch.strokeColor)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(ch.rawValue)
                }

                Spacer()

                Button("重設") {
                    masterPoints = CurvePoint.defaultPoints
                    redPoints = CurvePoint.defaultPoints
                    greenPoints = CurvePoint.defaultPoints
                    bluePoints = CurvePoint.defaultPoints
                    activeIndex = nil
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .disabled(isDefault)
            }

            GeometryReader { geo in
                let size = geo.size
                let binCount = max(2, histogram.red.count)
                let sdrX: CGFloat = histogram.isEmpty
                    ? size.width * 0.5
                    : size.width * CGFloat(min(binCount - 1, max(1, histogram.sdrCutoffBin))) / CGFloat(binCount - 1)
                ZStack(alignment: .topLeading) {
                    // LR-style dark/light quadrant backdrop
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(white: 0.14))

                    // Subtle lighter upper-left SDR quadrant like Lightroom
                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: sdrX, height: size.height * 0.5)

                    // Histogram backdrop inside curve box (matches LR)
                    if !histogram.isEmpty {
                        curveHistogramPath(size: size)
                            .fill(curveHistogramColor.opacity(0.32))
                        curveHistogramStroke(size: size)
                            .stroke(curveHistogramColor.opacity(0.45), lineWidth: 0.8)
                    }

                    // Subtle LR/PS 4×4 tonal grid
                    Path { path in
                        for i in 1..<4 {
                            let f = CGFloat(i) / 4.0
                            path.move(to: CGPoint(x: size.width * f, y: 0))
                            path.addLine(to: CGPoint(x: size.width * f, y: size.height))
                            path.move(to: CGPoint(x: 0, y: size.height * f))
                            path.addLine(to: CGPoint(x: size.width, y: size.height * f))
                        }
                    }
                    .stroke(Color.black.opacity(0.45), lineWidth: 0.9)

                    // SDR / HDR vertical boundary & bottom labels (matching LR)
                    Path { path in
                        path.move(to: CGPoint(x: sdrX, y: 0))
                        path.addLine(to: CGPoint(x: sdrX, y: size.height))
                    }
                    .stroke(Color.white.opacity(0.28), lineWidth: 1.0)

                    Text("SDR")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .position(x: sdrX * 0.5, y: size.height - 10)

                    if size.width - sdrX > 28 {
                        Text("HDR")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                            .position(x: sdrX + (size.width - sdrX) * 0.5, y: size.height - 10)
                    }

                    // Faint diagonal reference line (y == x)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: size.height))
                        path.addLine(to: CGPoint(x: size.width, y: 0))
                    }
                    .stroke(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 0.9, dash: [4, 4]))

                    // Faint ghost curves for inactive modified channels
                    ForEach(CurveChannel.allCases) { channel in
                        if channel != selectedChannel {
                            let chPts = self.points(for: channel)
                            if chPts.count >= 2 && chPts != CurvePoint.defaultPoints {
                                splinePath(for: chPts, in: size)
                                    .stroke(
                                        channel.strokeColor.opacity(0.28),
                                        style: StrokeStyle(lineWidth: 1.0, lineCap: .round, lineJoin: .round)
                                    )
                            }
                        }
                    }

                    // Active PCHIP spline curve (matches ImagePipeline 1:1)
                    if points.count >= 2 {
                        splinePath(for: points, in: size)
                            .stroke(
                                selectedChannel.strokeColor,
                                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                            )
                    }

                    // Live LR/PS input/output coordinate readout while dragging
                    if let idx = activeIndex, points.indices.contains(idx) {
                        let pt = points[idx]
                        let inVal = Int((pt.x * 255.0).rounded())
                        let outVal = Int((pt.y * 255.0).rounded())
                        Text("輸入 \(inVal)  輸出 \(outVal)")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.black.opacity(0.65))
                            )
                            .padding(6)
                            .allowsHitTesting(false)
                    }

                    // Interactive control point handles (hidden on pristine default diagonal, like LR)
                    let showHandles = !(points == CurvePoint.defaultPoints && activeIndex == nil)
                    if showHandles {
                    ForEach(points.indices, id: \.self) { idx in
                        let pt = points[idx]
                        let pos = CGPoint(x: pt.x * size.width, y: (1.0 - pt.y) * size.height)
                        let isActive = activeIndex == idx

                        ZStack {
                            if isActive {
                                Circle()
                                    .fill(Color.accentColor.opacity(0.28))
                                    .frame(width: 18, height: 18)
                            }
                            Circle()
                                .fill(isActive ? Color.accentColor : Color.black.opacity(0.85))
                                .frame(width: isActive ? 10 : 8.5, height: isActive ? 10 : 8.5)
                                .overlay(
                                    Circle()
                                        .stroke(
                                            isActive ? Color.white : selectedChannel.strokeColor,
                                            lineWidth: isActive ? 1.8 : 1.5
                                        )
                                )
                        }
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                        .position(pos)
                        .highPriorityGesture(
                            TapGesture(count: 2)
                                .onEnded {
                                    handleDoubleClickOnPoint(at: idx)
                                }
                        )
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    activeIndex = idx
                                    let safeW = max(1.0, size.width)
                                    let safeH = max(1.0, size.height)
                                    let nx = max(0.0, min(1.0, Double(value.location.x / safeW)))
                                    let ny = max(0.0, min(1.0, Double(1.0 - value.location.y / safeH)))

                                    var updated = activePointsBinding.wrappedValue
                                    guard updated.indices.contains(idx) else { return }
                                    if idx == 0 {
                                        updated[idx] = CurvePoint(x: 0.0, y: ny)
                                    } else if idx == updated.count - 1 {
                                        updated[idx] = CurvePoint(x: 1.0, y: ny)
                                    } else {
                                        let minX = updated[idx - 1].x + Self.minPointGap
                                        let maxX = updated[idx + 1].x - Self.minPointGap
                                        let clampedX = minX <= maxX
                                            ? max(minX, min(maxX, nx))
                                            : updated[idx].x
                                        updated[idx] = CurvePoint(x: clampedX, y: ny)
                                    }
                                    activePointsBinding.wrappedValue = updated
                                }
                                .onEnded { _ in
                                    activeIndex = nil
                                }
                        )
                    }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let safeW = max(1.0, size.width)
                            let safeH = max(1.0, size.height)
                            let nx = max(0.0, min(1.0, Double(value.location.x / safeW)))
                            let ny = max(0.0, min(1.0, Double(1.0 - value.location.y / safeH)))

                            var updated = activePointsBinding.wrappedValue

                            if activeIndex == nil {
                                // 1. Hit-test existing control points first
                                if let hitIdx = updated.indices.min(by: { a, b in
                                    let pa = CGPoint(x: updated[a].x * safeW, y: (1.0 - updated[a].y) * safeH)
                                    let pb = CGPoint(x: updated[b].x * safeW, y: (1.0 - updated[b].y) * safeH)
                                    return hypot(pa.x - value.startLocation.x, pa.y - value.startLocation.y)
                                        < hypot(pb.x - value.startLocation.x, pb.y - value.startLocation.y)
                                }) {
                                    let p = CGPoint(x: updated[hitIdx].x * safeW, y: (1.0 - updated[hitIdx].y) * safeH)
                                    if hypot(p.x - value.startLocation.x, p.y - value.startLocation.y) <= Self.hitRadius {
                                        activeIndex = hitIdx
                                    }
                                }

                                // 2. Otherwise add a new point directly on click (LR / PS style)
                                if activeIndex == nil {
                                    let clampedX = max(Self.addXRange.lowerBound, min(Self.addXRange.upperBound, nx))
                                    if !updated.contains(where: { abs($0.x - clampedX) < Self.minPointGap }) {
                                        updated.append(CurvePoint(x: clampedX, y: ny))
                                        updated.sort { $0.x < $1.x }
                                        activePointsBinding.wrappedValue = updated
                                        activeIndex = updated.firstIndex(where: { abs($0.x - clampedX) < 1e-6 })
                                    }
                                }
                            }

                            guard let idx = activeIndex, updated.indices.contains(idx) else { return }
                            if idx == 0 {
                                updated[idx] = CurvePoint(x: 0.0, y: ny)
                            } else if idx == updated.count - 1 {
                                updated[idx] = CurvePoint(x: 1.0, y: ny)
                            } else {
                                let minX = updated[idx - 1].x + Self.minPointGap
                                let maxX = updated[idx + 1].x - Self.minPointGap
                                let clampedX = minX <= maxX ? max(minX, min(maxX, nx)) : updated[idx].x
                                updated[idx] = CurvePoint(x: clampedX, y: ny)
                            }
                            activePointsBinding.wrappedValue = updated
                        }
                        .onEnded { value in
                            if let idx = activeIndex {
                                var updated = activePointsBinding.wrappedValue
                                let outOfBounds = value.location.x < -18 || value.location.x > size.width + 18
                                    || value.location.y < -18 || value.location.y > size.height + 18
                                if outOfBounds && idx > 0 && idx < updated.count - 1 {
                                    updated.remove(at: idx)
                                    activePointsBinding.wrappedValue = updated
                                }
                            }
                            activeIndex = nil
                        }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .frame(height: 152)

            Text("點一下曲線即新增並拖曳 · 拖出框外或雙擊點刪除")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .onChange(of: selectedChannel) { _, _ in
            activeIndex = nil
        }
    }

    private func splinePath(for pts: [CurvePoint], in size: CGSize) -> Path {
        Path { path in
            let segments = Self.sampleSegments
            let denom = Double(segments)
            for step in 0...segments {
                let xNorm = Double(step) / denom
                let yNorm = ToneCurveSpline.evaluate(pts, at: xNorm)
                let cgPt = CGPoint(
                    x: CGFloat(xNorm) * size.width,
                    y: CGFloat(1.0 - yNorm) * size.height
                )
                if step == 0 {
                    path.move(to: cgPt)
                } else {
                    path.addLine(to: cgPt)
                }
            }
        }
    }

    private func handleDoubleClickOnPoint(at idx: Int) {
        let current = activePointsBinding.wrappedValue
        guard current.indices.contains(idx) else { return }
        if idx > 0 && idx < current.count - 1 && current.count > 2 {
            var updated = current
            updated.remove(at: idx)
            activePointsBinding.wrappedValue = updated
            activeIndex = nil
        } else {
            resetPointToDiagonal(at: idx)
        }
    }

    private func handleCanvasDoubleClick(at location: CGPoint, in size: CGSize) {
        let safeW = max(1.0, size.width)
        let safeH = max(1.0, size.height)
        let current = activePointsBinding.wrappedValue

        // Check if the double-click landed near an existing control point (within hitRadius).
        var nearestIdx: Int?
        var nearestDistSq = Self.hitRadius * Self.hitRadius
        for (idx, pt) in current.enumerated() {
            let px = CGFloat(pt.x) * safeW
            let py = CGFloat(1.0 - pt.y) * safeH
            let dx = location.x - px
            let dy = location.y - py
            let distSq = dx * dx + dy * dy
            if distSq <= nearestDistSq {
                nearestDistSq = distSq
                nearestIdx = idx
            }
        }

        if let idx = nearestIdx {
            handleDoubleClickOnPoint(at: idx)
            return
        }

        // Otherwise add a new interior point if X is within the valid interior range.
        let nx = Double(location.x / safeW)
        guard Self.addXRange.contains(nx) else { return }
        let ny = max(0.0, min(1.0, Double(1.0 - location.y / safeH)))

        var updated = current
        let newPoint = CurvePoint(x: nx, y: ny)
        let insertIdx = updated.firstIndex(where: { $0.x > nx }) ?? updated.count
        updated.insert(newPoint, at: insertIdx)
        activePointsBinding.wrappedValue = updated
        activeIndex = insertIdx
    }

    private func resetPointToDiagonal(at idx: Int) {
        var updated = activePointsBinding.wrappedValue
        guard updated.indices.contains(idx) else { return }
        if updated.count == CurvePoint.defaultPoints.count {
            let canonical = CurvePoint.defaultPoints[idx]
            // Ensure canonical X stays strictly ordered between neighbors if neighbors were dragged past it.
            let targetX: Double
            if idx == 0 {
                targetX = 0.0
            } else if idx == updated.count - 1 {
                targetX = 1.0
            } else {
                let minX = updated[idx - 1].x + Self.minPointGap
                let maxX = updated[idx + 1].x - Self.minPointGap
                targetX = minX <= maxX ? max(minX, min(maxX, canonical.x)) : updated[idx].x
            }
            updated[idx] = CurvePoint(x: targetX, y: targetX)
        } else {
            let x = updated[idx].x
            updated[idx] = CurvePoint(x: x, y: x)
        }
        activePointsBinding.wrappedValue = updated
        activeIndex = nil
    }

    private var curveHistogramColor: Color {
        switch selectedChannel {
        case .rgb: return Color(white: 0.72)
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        }
    }

    private var curveHistogramBins: [Float] {
        switch selectedChannel {
        case .rgb:
            let count = min(histogram.red.count, min(histogram.green.count, histogram.blue.count))
            guard count > 0 else { return [] }
            return (0..<count).map { i in
                0.2126 * histogram.red[i] + 0.7152 * histogram.green[i] + 0.0722 * histogram.blue[i]
            }
        case .red: return histogram.red
        case .green: return histogram.green
        case .blue: return histogram.blue
        }
    }

    private func curveHistogramPath(size: CGSize) -> Path {
        let bins = curveHistogramBins
        return Path { path in
            guard !bins.isEmpty else { return }
            let w = size.width
            let h = size.height
            let step = w / CGFloat(max(1, bins.count - 1))
            path.move(to: CGPoint(x: 0, y: h))
            for (idx, val) in bins.enumerated() {
                let x = CGFloat(idx) * step
                let y = h - CGFloat(min(1.0, max(0.0, val))) * (h - 4)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: w, y: h))
            path.closeSubpath()
        }
    }

    private func curveHistogramStroke(size: CGSize) -> Path {
        let bins = curveHistogramBins
        return Path { path in
            guard !bins.isEmpty else { return }
            let w = size.width
            let h = size.height
            let step = w / CGFloat(max(1, bins.count - 1))
            for (idx, val) in bins.enumerated() {
                let x = CGFloat(idx) * step
                let y = h - CGFloat(min(1.0, max(0.0, val))) * (h - 4)
                if idx == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
        }
    }
}
