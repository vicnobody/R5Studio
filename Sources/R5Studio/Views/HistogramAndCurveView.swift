import SwiftUI

struct HistogramView: View {
    let histogram: HistogramData

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.55))

                if histogram.isEmpty {
                    Text("直方圖計算中...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(height: 76)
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

    @State private var selectedChannel: CurveChannel = .rgb
    @State private var activeIndex: Int?

    private var activePointsBinding: Binding<[CurvePoint]> {
        switch selectedChannel {
        case .rgb: return $masterPoints
        case .red: return $redPoints
        case .green: return $greenPoints
        case .blue: return $bluePoints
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
            HStack {
                Picker("", selection: $selectedChannel) {
                    ForEach(CurveChannel.allCases) { ch in
                        Text(ch.rawValue).tag(ch)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                Spacer()

                Button("重設") {
                    masterPoints = CurvePoint.defaultPoints
                    redPoints = CurvePoint.defaultPoints
                    greenPoints = CurvePoint.defaultPoints
                    bluePoints = CurvePoint.defaultPoints
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .disabled(isDefault)
            }

            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.black.opacity(0.45))

                    Path { path in
                        for i in 1..<4 {
                            let f = CGFloat(i) / 4.0
                            path.move(to: CGPoint(x: size.width * f, y: 0))
                            path.addLine(to: CGPoint(x: size.width * f, y: size.height))
                            path.move(to: CGPoint(x: 0, y: size.height * f))
                            path.addLine(to: CGPoint(x: size.width, y: size.height * f))
                        }
                    }
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)

                    Path { path in
                        path.move(to: CGPoint(x: 0, y: size.height))
                        path.addLine(to: CGPoint(x: size.width, y: 0))
                    }
                    .stroke(Color.white.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    if points.count >= 2 {
                        Path { path in
                            let pts = points.map {
                                CGPoint(x: $0.x * size.width, y: (1.0 - $0.y) * size.height)
                            }
                            path.move(to: pts[0])
                            for i in 1..<pts.count {
                                let prev = pts[i - 1]
                                let curr = pts[i]
                                let midX = (prev.x + curr.x) / 2
                                path.addCurve(
                                    to: curr,
                                    control1: CGPoint(x: midX, y: prev.y),
                                    control2: CGPoint(x: midX, y: curr.y)
                                )
                            }
                        }
                        .stroke(selectedChannel.strokeColor, lineWidth: 1.8)
                    }

                    ForEach(points.indices, id: \.self) { idx in
                        let pt = points[idx]
                        let pos = CGPoint(x: pt.x * size.width, y: (1.0 - pt.y) * size.height)

                        Circle()
                            .fill(activeIndex == idx ? Color.accentColor : selectedChannel.strokeColor)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(Color.black, lineWidth: 1.5))
                            .position(pos)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        activeIndex = idx
                                        let nx = max(0, min(1, value.location.x / size.width))
                                        let ny = max(0, min(1, 1.0 - value.location.y / size.height))

                                        var updated = activePointsBinding.wrappedValue
                                        if idx == 0 {
                                            updated[idx] = CurvePoint(x: 0.0, y: ny)
                                        } else if idx == updated.count - 1 {
                                            updated[idx] = CurvePoint(x: 1.0, y: ny)
                                        } else {
                                            let minX = updated[idx - 1].x + 0.04
                                            let maxX = updated[idx + 1].x - 0.04
                                            updated[idx] = CurvePoint(x: max(minX, min(maxX, nx)), y: ny)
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
            .frame(height: 148)
        }
    }
}
