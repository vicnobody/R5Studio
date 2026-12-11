import SwiftUI

struct DevelopInspectorView: View {
    @Bindable var viewModel: LibraryViewModel

    @State private var expandLooks = true
    @State private var expandLight = true
    @State private var expandColor = false
    @State private var expandCurveLevels = false
    @State private var expandDetail = false
    @State private var expandHDR = false
    @State private var expandGeometry = false
    @State private var expandMetadata = false
    @State private var expandHistory = false

    var body: some View {
        ScrollView {
            if let photo = viewModel.primaryPhoto {
                VStack(alignment: .leading, spacing: 12) {
                    headerSection(photo: photo)
                    HistogramView(histogram: viewModel.histogram)

                    Divider()

                    DisclosureGroup("色調風格與自動調整", isExpanded: $expandLooks) {
                        looksSection(selectedLook: photo.edits.selectedLook)
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("光影 (Light)", isExpanded: $expandLight) {
                        lightSection()
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("色彩 (Color)", isExpanded: $expandColor) {
                        colorSection()
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("色階與 RGB 曲線", isExpanded: $expandCurveLevels) {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionActionRow(onAuto: { viewModel.autoLevels() }, onReset: { viewModel.resetLevelsAndCurve() })
                            levelsSection()
                            ToneCurveView(
                                masterPoints: binding(\.curvePoints),
                                redPoints: binding(\.curveRed),
                                greenPoints: binding(\.curveGreen),
                                bluePoints: binding(\.curveBlue)
                            )
                        }
                        .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("細節與銳利度", isExpanded: $expandDetail) {
                        detailSection()
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("HDR 動態範圍", isExpanded: $expandHDR) {
                        hdrSection()
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("空間校正、旋轉與裁切", isExpanded: $expandGeometry) {
                        geometrySection(edits: photo.edits)
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("照片資訊 (Metadata)", isExpanded: $expandMetadata) {
                        metadataSection(photo: photo)
                            .padding(.top, 8)
                    }

                    Divider()

                    DisclosureGroup("編輯步驟圖譜 (History Graph)", isExpanded: $expandHistory) {
                        historySection(photoID: photo.id)
                            .padding(.top, 8)
                    }
                }
                .padding(14)
            } else {
                ContentUnavailableView(
                    "未選取照片",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("請從下方膠片列或左側匯入 Canon R5 RAW 照片")
                )
                .padding(.top, 60)
            }
        }
        .frame(minWidth: 290, idealWidth: 320, maxWidth: 360)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func headerSection(photo: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(photo.fileName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button("重設全部") {
                    viewModel.resetPrimaryEdits()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 4) {
                Text("星等")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                ForEach(1...5, id: \.self) { star in
                    Button {
                        viewModel.setRating(photo.rating == star ? 0 : star)
                    } label: {
                        Image(systemName: star <= photo.rating ? "star.fill" : "star")
                            .foregroundStyle(star <= photo.rating ? .yellow : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 6) {
                Button("複製參數") {
                    viewModel.copyEditsFromPrimary()
                }
                .controlSize(.small)

                Button("貼上") {
                    viewModel.pasteEditsToSelected()
                }
                .controlSize(.small)
                .disabled(viewModel.copiedEdits == nil)

                Button("批次同步 (\(viewModel.selectedPhotoIDs.count))") {
                    viewModel.syncPrimaryEditsToSelected()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.selectedPhotoIDs.count < 2)
            }
        }
    }

    @ViewBuilder
    private func looksSection(selectedLook: MasterLook?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(MasterLook.allCases) { look in
                    if selectedLook == look {
                        Button(look.rawValue) {
                            viewModel.applyMasterLook(look)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    } else {
                        Button(look.rawValue) {
                            viewModel.applyMasterLook(look)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    }
                }
                Button("自動曝光 (Vic)") {
                    viewModel.applyAutoTone()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
            }

            HStack {
                Spacer()
                Button("重設風格與色調") {
                    viewModel.resetLookAndTone()
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private func lightSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionActionRow(onAuto: { viewModel.autoLight() }, onReset: { viewModel.resetLight() })
            GradientEditSlider(
                title: "曝光 (EV)",
                value: binding(\.exposure),
                range: -4.0...4.0,
                step: 0.05,
                format: "%.2f",
                gradient: [.black, .gray, .white]
            )
            GradientEditSlider(
                title: "對比",
                value: binding(\.contrast),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.45), Color(white: 0.2), .white]
            )
            GradientEditSlider(
                title: "亮部 (Highlights)",
                value: binding(\.highlights),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.55), Color(white: 0.95)]
            )
            GradientEditSlider(
                title: "陰影 (Shadows)",
                value: binding(\.shadows),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.black, Color(white: 0.45)]
            )
            GradientEditSlider(
                title: "白色 (Whites)",
                value: binding(\.whites),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.7), .white]
            )
            GradientEditSlider(
                title: "黑色 (Blacks)",
                value: binding(\.blacks),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.black, Color(white: 0.3)]
            )
        }
    }

    @ViewBuilder
    private func colorSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionActionRow(onAuto: { viewModel.autoColor() }, onReset: { viewModel.resetColor() })
            GradientEditSlider(
                title: "色溫 (Temperature)",
                value: binding(\.temperatureShift),
                range: -2000...2000,
                step: 25,
                format: "%.0f K",
                gradient: [.blue, Color(white: 0.85), .orange]
            )
            GradientEditSlider(
                title: "色調 (Tint)",
                value: binding(\.tintShift),
                range: -150...150,
                step: 2,
                format: "%.0f",
                gradient: [.green, Color(white: 0.85), .pink]
            )
            GradientEditSlider(
                title: "鮮豔度 (Vibrance)",
                value: binding(\.vibrance),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .teal, .orange]
            )
            GradientEditSlider(
                title: "飽和度 (Saturation)",
                value: binding(\.saturation),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .red, .yellow, .green, .blue]
            )
        }
    }

    @ViewBuilder
    private func levelsSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            GradientEditSlider(
                title: "黑階 (Black Point)",
                value: binding(\.levelsBlack),
                range: 0.0...0.4,
                step: 0.01,
                gradient: [.black, .gray]
            )
            GradientEditSlider(
                title: "中間調 (Gamma)",
                value: binding(\.levelsGamma),
                range: 0.5...2.0,
                step: 0.02,
                defaultValue: 1.0,
                gradient: [Color(white: 0.25), Color(white: 0.55), Color(white: 0.85)]
            )
            GradientEditSlider(
                title: "白階 (White Point)",
                value: binding(\.levelsWhite),
                range: 0.6...1.0,
                step: 0.01,
                defaultValue: 1.0,
                gradient: [.gray, .white]
            )
        }
    }

    @ViewBuilder
    private func detailSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionActionRow(onAuto: { viewModel.autoDetail() }, onReset: { viewModel.resetDetail() })
            GradientEditSlider(title: "清晰度 (Clarity)", value: binding(\.clarity), range: -1.0...1.0, step: 0.02)
            GradientEditSlider(title: "銳利度 (Sharpness)", value: binding(\.sharpness), range: 0.0...1.0, step: 0.02, defaultValue: 0.35)
        }
    }

    @ViewBuilder
    private func hdrSection() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionActionRow(onAuto: nil, onReset: { viewModel.resetHDR() })
            Toggle("EDR 螢幕 HDR 預覽", isOn: $viewModel.hdrPreviewEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: viewModel.hdrPreviewEnabled) { _, _ in
                    viewModel.schedulePreviewRender()
                }
            GradientEditSlider(
                title: "HDR Headroom (Stops)",
                value: binding(\.hdrHeadroom),
                range: 1.0...4.0,
                step: 0.1,
                format: "%.1f",
                defaultValue: 2.5,
                gradient: [.gray, .white, .yellow]
            )
        }
    }

    @ViewBuilder
    private func geometrySection(edits: EditParameters) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionActionRow(onAuto: nil, onReset: { viewModel.resetGeometry() })
            Toggle("顯示空間校正參考線 (可拖曳畫線)", isOn: $viewModel.showSpatialGuides)
                .controlSize(.small)

            Toggle("自動鏡頭校正 (變形/色散)", isOn: binding(\.lensCorrectionEnabled))
                .controlSize(.small)

            GradientEditSlider(title: "暗角補償", value: binding(\.lensVignette), range: -1.0...1.0, step: 0.02)
            GradientEditSlider(title: "垂直透視 (Upright V)", value: binding(\.perspectiveVertical), range: -1.0...1.0, step: 0.02)
            GradientEditSlider(title: "水平透視 (Upright H)", value: binding(\.perspectiveHorizontal), range: -1.0...1.0, step: 0.02)
            GradientEditSlider(title: "水平拉直 / 旋轉 (°)", value: binding(\.rotationDegrees), range: -45...45, step: 0.2, format: "%.1f°")

            HStack {
                Text("90° 旋轉")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.updatePrimaryEdits { $0.quarterTurns = ($0.quarterTurns + 3) % 4 }
                } label: {
                    Label("左轉", systemImage: "rotate.left")
                }
                .controlSize(.small)

                Button {
                    viewModel.updatePrimaryEdits { $0.quarterTurns = ($0.quarterTurns + 1) % 4 }
                } label: {
                    Label("右轉", systemImage: "rotate.right")
                }
                .controlSize(.small)
            }

            HStack {
                Text("裁切比例")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: binding(\.cropAspectRatio)) {
                    ForEach(CropAspectRatio.allCases) { ratio in
                        Text(ratio.rawValue).tag(ratio)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
                .onChange(of: edits.cropAspectRatio) { _, newRatio in
                    applyAspectCrop(newRatio)
                }
            }

            HStack {
                Button(viewModel.isCropping ? "完成裁切" : "開啟裁切框 (R)") {
                    viewModel.isCropping.toggle()
                    viewModel.schedulePreviewRender()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)

                if edits.cropRect != nil {
                    Button("清除裁切") {
                        viewModel.updatePrimaryEdits { $0.cropRect = nil }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private func metadataSection(photo: PhotoAsset) -> some View {
        let df: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }()

        VStack(alignment: .leading, spacing: 6) {
            MetaRow(label: "檔案名稱", value: photo.fileName)
            MetaRow(label: "路徑", value: photo.relativePath)
            MetaRow(label: "尺寸", value: photo.width > 0 ? "\(photo.width) × \(photo.height) px" : "未知")
            MetaRow(label: "拍攝時間", value: df.string(from: photo.captureDate))
            MetaRow(label: "相機型號", value: photo.cameraModel ?? "Canon EOS R5")
            MetaRow(label: "鏡頭", value: photo.lensModel ?? "—")
            MetaRow(label: "焦距", value: photo.focalLength.map { String(format: "%.0f mm", $0) } ?? "—")
            MetaRow(label: "快門", value: photo.shutterSpeed ?? "—")
            MetaRow(label: "光圈", value: photo.aperture.map { String(format: "f/%.1f", $0) } ?? "—")
            MetaRow(label: "ISO", value: photo.iso.map { "\($0)" } ?? "—")
        }
    }

    @ViewBuilder
    private func historySection(photoID: UUID) -> some View {
        if let graph = viewModel.historyGraphs[photoID], !graph.nodes.isEmpty {
            let flatTree = flattenHistoryGraph(graph)
            let activeLineage = lineageSet(from: graph.activeTipNodeID, in: graph.nodes)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button("復原 (Cmd+Z)") { viewModel.undo() }
                        .controlSize(.mini)
                        .disabled(!viewModel.canUndo)
                    Button("重做 (Cmd+Shift+Z)") { viewModel.redo() }
                        .controlSize(.mini)
                        .disabled(!viewModel.canRedo)
                }
                .padding(.bottom, 4)

                ForEach(flatTree, id: \.node.id) { item in
                    let isCurrent = item.node.id == graph.currentNodeID
                    let isOnActiveBranch = activeLineage.contains(item.node.id)

                    Button {
                        viewModel.jumpToHistoryNode(item.node)
                    } label: {
                        HStack(spacing: 6) {
                            if item.depth > 0 {
                                HStack(spacing: 3) {
                                    ForEach(0..<min(4, item.depth), id: \.self) { _ in
                                        Rectangle()
                                            .fill(isOnActiveBranch ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.3))
                                            .frame(width: 2, height: 14)
                                    }
                                }
                            }

                            Circle()
                                .fill(isCurrent ? Color.accentColor : (isOnActiveBranch ? Color.white : Color.secondary.opacity(0.5)))
                                .frame(width: isCurrent ? 8 : 6, height: isCurrent ? 8 : 6)

                            Text(item.node.label)
                                .font(.caption)
                                .fontWeight(isCurrent ? .bold : .regular)
                                .foregroundStyle(isCurrent ? Color.accentColor : (isOnActiveBranch ? .primary : .secondary))
                                .lineLimit(1)

                            Spacer()

                            Text(item.node.timestamp, style: .time)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .padding(.horizontal, 4)
                        .background(isCurrent ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            Text("尚無編輯步驟紀錄")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func lineageSet(from tipID: UUID, in nodes: [HistoryNode]) -> Set<UUID> {
        var set: Set<UUID> = []
        var cursor: UUID? = tipID
        while let cid = cursor, let node = nodes.first(where: { $0.id == cid }) {
            set.insert(cid)
            cursor = node.parentID
        }
        return set
    }

    private func flattenHistoryGraph(_ graph: PhotoHistoryGraph) -> [(node: HistoryNode, depth: Int)] {
        var result: [(node: HistoryNode, depth: Int)] = []
        let roots = graph.nodes.filter { $0.parentID == nil }

        func dfs(_ node: HistoryNode, depth: Int) {
            result.append((node, depth))
            let children = graph.nodes.filter { $0.parentID == node.id }
                .sorted { $0.timestamp < $1.timestamp }
            for (idx, child) in children.enumerated() {
                // First child continues at same depth; additional branches indent to visualize fork
                dfs(child, depth: idx == 0 ? depth : depth + 1)
            }
        }

        for r in roots {
            dfs(r, depth: 0)
        }
        return result
    }

    private func binding<T>(_ keyPath: WritableKeyPath<EditParameters, T>) -> Binding<T> {
        Binding(
            get: {
                viewModel.primaryPhoto?.edits[keyPath: keyPath] ?? EditParameters()[keyPath: keyPath]
            },
            set: { newValue in
                viewModel.updatePrimaryEdits { edits in
                    edits[keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func applyAspectCrop(_ ratio: CropAspectRatio) {
        guard let targetRatio = ratio.numericRatio else {
            viewModel.updatePrimaryEdits { $0.cropRect = nil }
            return
        }
        guard let photo = viewModel.primaryPhoto, photo.width > 0, photo.height > 0 else { return }
        let imageRatio = Double(photo.width) / Double(photo.height)

        let rect: NormalizedRect
        if targetRatio > imageRatio {
            let h = imageRatio / targetRatio
            rect = NormalizedRect(x: 0, y: (1.0 - h) / 2.0, width: 1.0, height: h)
        } else {
            let w = targetRatio / imageRatio
            rect = NormalizedRect(x: (1.0 - w) / 2.0, y: 0, width: w, height: 1.0)
        }
        viewModel.updatePrimaryEdits { $0.cropRect = rect }
    }
}

struct SectionActionRow: View {
    var onAuto: (() -> Void)?
    var onReset: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Spacer()
            if let onAuto {
                Button("自動") { onAuto() }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
            }
            Button("重設") { onReset() }
                .controlSize(.mini)
                .buttonStyle(.bordered)
        }
    }
}

struct MetaRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct GradientEditSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var format: String = "%.2f"
    var defaultValue: Double = 0.0
    var gradient: [Color]? = nil

    var body: some View {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        let normalized = max(0, min(1, (value - range.lowerBound) / span))

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .onTapGesture(count: 2) {
                        value = defaultValue
                    }
                    .help("雙擊重設為預設值")
                Spacer()
                Text(String(format: format, value))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let thumbX = CGFloat(normalized) * w

                ZStack(alignment: .leading) {
                    if let gradient {
                        LinearGradient(colors: gradient, startPoint: .leading, endPoint: .trailing)
                            .frame(height: 6)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                            .frame(height: 5)
                    }

                    Circle()
                        .fill(Color.white)
                        .frame(width: 13, height: 13)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                        .position(x: max(6.5, min(w - 6.5, thumbX)), y: geo.size.height / 2)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let ratio = max(0, min(1, drag.location.x / w))
                            let raw = range.lowerBound + Double(ratio) * span
                            let stepped = (raw / step).rounded() * step
                            value = max(range.lowerBound, min(range.upperBound, stepped))
                        }
                )
            }
            .frame(height: 16)
        }
    }
}
