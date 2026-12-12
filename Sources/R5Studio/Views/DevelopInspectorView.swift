import SwiftUI

enum DevelopInspectorLayoutMode {
    case singleColumn
    case dualScreenSpread
}

struct DevelopInspectorView: View {
    @Bindable var viewModel: LibraryViewModel
    var layoutMode: DevelopInspectorLayoutMode = .singleColumn

    @State private var expandLooks = true
    @State private var expandLight = true
    @State private var expandColor = false
    @State private var expandCurveLevels = false
    @State private var expandDetail = false
    @State private var expandHDR = false
    @State private var expandGeometry = false
    @State private var showPastePopover = false
    @State private var showSyncPopover = false

    var body: some View {
        switch layoutMode {
        case .singleColumn:
            singleColumnBody
        case .dualScreenSpread:
            dualScreenSpreadBody
        }
    }

    private var singleColumnBody: some View {
        ScrollView {
            if let photo = viewModel.primaryPhoto {
                VStack(alignment: .leading, spacing: 8) {
                    headerSection()
                    HistogramView(histogram: viewModel.histogram)

                    Divider()

                    CollapsibleInspectorSection(
                        title: "風格",
                        isExpanded: $expandLooks,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: { viewModel.applyAutoTone() },
                                onReset: { viewModel.resetLookAndTone() }
                            )
                        }
                    ) {
                        looksSection()
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "光影",
                        isExpanded: $expandLight,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: { viewModel.autoLight() },
                                onReset: { viewModel.resetLight() }
                            )
                        }
                    ) {
                        lightSection()
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "色彩",
                        isExpanded: $expandColor,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: { viewModel.autoColor() },
                                onReset: { viewModel.resetColor() }
                            )
                        }
                    ) {
                        colorSection()
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "色階曲線",
                        isExpanded: $expandCurveLevels,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: { viewModel.autoLevels() },
                                onReset: { viewModel.resetLevelsAndCurve() }
                            )
                        }
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            levelsSection()
                            ToneCurveView(
                                masterPoints: binding(\.curvePoints),
                                redPoints: binding(\.curveRed),
                                greenPoints: binding(\.curveGreen),
                                bluePoints: binding(\.curveBlue)
                            )
                        }
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "細節",
                        isExpanded: $expandDetail,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: { viewModel.autoDetail() },
                                onReset: { viewModel.resetDetail() }
                            )
                        }
                    ) {
                        detailSection()
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "HDR",
                        isExpanded: $expandHDR,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: nil,
                                onReset: { viewModel.resetHDR() }
                            )
                        }
                    ) {
                        hdrSection()
                    }

                    Divider()

                    CollapsibleInspectorSection(
                        title: "空間裁切",
                        isExpanded: $expandGeometry,
                        headerActions: {
                            SectionHeaderActions(
                                autoTitle: viewModel.isComputingAutoGeometry ? "分析中" : "自動",
                                autoDisabled: viewModel.isComputingAutoGeometry || viewModel.primaryPhoto == nil,
                                onAuto: { viewModel.applyAutoGeometry() },
                                onReset: { viewModel.resetGeometry() }
                            )
                        }
                    ) {
                        geometrySection(photo: photo)
                    }
                }
                .padding(8)
            } else {
                ContentUnavailableView(
                    "未選取照片",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("請從下方膠片列或左側匯入 Canon R5 RAW 照片")
                )
                .padding(.top, 60)
            }
        }
        .frame(minWidth: 180, maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var dualScreenSpreadBody: some View {
        GeometryReader { geo in
            let isTight = geo.size.height < 690
            let colSpacing: CGFloat = isTight ? 6 : 8
            let pad: CGFloat = isTight ? 6 : 10
            let usableW = max(600, geo.size.width - pad * 2 - colSpacing * 2)
            let col1W = usableW * 0.35
            let col2W = usableW * 0.33
            let col3W = usableW * 0.32

            if let photo = viewModel.primaryPhoto {
                HStack(alignment: .top, spacing: colSpacing) {
                    // Column 1: Header, Histogram, 3x2 Style Grid, Levels & Tone Curve
                    VStack(alignment: .leading, spacing: isTight ? 5 : 7) {
                        headerSection(compact: true)
                        HistogramView(histogram: viewModel.histogram)

                        CompactSectionCard(
                            title: "風格",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.applyAutoTone() },
                                    onReset: { viewModel.resetLookAndTone() }
                                )
                            }
                        ) {
                            looksSection(compact: true)
                        }

                        CompactSectionCard(
                            title: "色階曲線",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.autoLevels() },
                                    onReset: { viewModel.resetLevelsAndCurve() }
                                )
                            }
                        ) {
                            VStack(alignment: .leading, spacing: isTight ? 4 : 6) {
                                levelsSection(compact: true)
                                ToneCurveView(
                                    masterPoints: binding(\.curvePoints),
                                    redPoints: binding(\.curveRed),
                                    greenPoints: binding(\.curveGreen),
                                    bluePoints: binding(\.curveBlue)
                                )
                            }
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col1W, alignment: .topLeading)

                    // Column 2: Light, Color, Detail & HDR
                    VStack(alignment: .leading, spacing: isTight ? 5 : 7) {
                        CompactSectionCard(
                            title: "光影",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.autoLight() },
                                    onReset: { viewModel.resetLight() }
                                )
                            }
                        ) {
                            lightSection(compact: true)
                        }

                        CompactSectionCard(
                            title: "色彩",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.autoColor() },
                                    onReset: { viewModel.resetColor() }
                                )
                            }
                        ) {
                            colorSection(compact: true)
                        }

                        CompactSectionCard(
                            title: "細節與 HDR",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.autoDetail() },
                                    onReset: {
                                        viewModel.resetDetail()
                                        viewModel.resetHDR()
                                    }
                                )
                            }
                        ) {
                            VStack(alignment: .leading, spacing: isTight ? 4 : 6) {
                                detailSection(compact: true)
                                Divider()
                                hdrSection(compact: true)
                            }
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col2W, alignment: .topLeading)

                    // Column 3: Geometry
                    VStack(alignment: .leading, spacing: isTight ? 5 : 7) {
                        CompactSectionCard(
                            title: "空間裁切",
                            compact: isTight,
                            headerActions: {
                                SectionHeaderActions(
                                    autoTitle: viewModel.isComputingAutoGeometry ? "分析中" : "自動",
                                    autoDisabled: viewModel.isComputingAutoGeometry || viewModel.primaryPhoto == nil,
                                    onAuto: { viewModel.applyAutoGeometry() },
                                    onReset: { viewModel.resetGeometry() }
                                )
                            }
                        ) {
                            geometrySection(photo: photo, compact: true)
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col3W, alignment: .topLeading)
                }
                .padding(pad)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            } else {
                ContentUnavailableView(
                    "未選取照片",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("請從上方「檔案」選單匯入 Canon R5 RAW 照片")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func headerSection(compact: Bool = false) -> some View {
        HStack(spacing: 3) {
            Button("複製") {
                viewModel.copyEditsFromPrimary()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .lineLimit(1)
            .help("複製目前照片的編輯參數")

            if viewModel.copiedEdits != nil {
                Button("貼上") {
                    showPastePopover = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .lineLimit(1)
                .help("選擇要貼上的參數分類並套用至所選照片")
                .popover(isPresented: $showPastePopover, arrowEdge: .bottom) {
                    SelectiveSyncPopover(
                        title: "選擇性貼上參數",
                        options: $viewModel.syncOptions,
                        targetCount: max(1, viewModel.selectedPhotoIDs.count)
                    ) {
                        viewModel.pasteEditsToSelected()
                        showPastePopover = false
                    }
                }
            }

            if viewModel.selectedPhotoIDs.count > 1 {
                Button("同步(\(viewModel.selectedPhotoIDs.count))") {
                    showSyncPopover = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .lineLimit(1)
                .help("選擇要同步的參數分類並批次套用至所有已選照片")
                .popover(isPresented: $showSyncPopover, arrowEdge: .bottom) {
                    SelectiveSyncPopover(
                        title: "選擇性批次同步",
                        options: $viewModel.syncOptions,
                        targetCount: viewModel.selectedPhotoIDs.count
                    ) {
                        viewModel.syncPrimaryEditsToSelected()
                        showSyncPopover = false
                    }
                }
            }

            Spacer(minLength: 2)

            Button("重設") {
                viewModel.resetPrimaryEdits()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .lineLimit(1)
            .help("重設全部編輯參數")
        }
    }

    private func setStyleHDRMode(_ isHDR: Bool) {
        guard viewModel.hdrPreviewEnabled != isHDR else { return }
        viewModel.hdrPreviewEnabled = isHDR
        viewModel.schedulePreviewRender()
        viewModel.showToast(
            isHDR ? "風格輸出：HDR" : "風格輸出：SDR",
            icon: isHDR ? "sun.max.fill" : "sun.min"
        )
    }

    @ViewBuilder
    private func styleHDRModeToggle(compact: Bool = false) -> some View {
        HStack(spacing: 0) {
            styleHDRSegmentButton(title: "HDR", isSelected: viewModel.hdrPreviewEnabled, compact: compact) {
                setStyleHDRMode(true)
            }
            styleHDRSegmentButton(title: "SDR", isSelected: !viewModel.hdrPreviewEnabled, compact: compact) {
                setStyleHDRMode(false)
            }
        }
        .padding(1.5)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 0.7)
        )
        .help("切換 AI 色調風格輸出模式（HDR / SDR，預設 HDR）")
    }

    @ViewBuilder
    private func styleHDRSegmentButton(title: String, isSelected: Bool, compact: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 9.5 : 10, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, compact ? 2 : 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 3.5)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func looksSection(compact: Bool = false) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 4),
            GridItem(.flexible(), spacing: 4),
            GridItem(.flexible(), spacing: 4)
        ]
        let activeID = viewModel.activeStyleButtonID

        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 4) {
                Text("輸出")
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                styleHDRModeToggle(compact: compact)
            }

            LazyVGrid(columns: columns, spacing: 4) {
                styleGridButton(title: "無風格", isActive: activeID == "none", compact: compact) {
                    viewModel.resetLookAndTone()
                }
                styleGridButton(title: "自動", isActive: activeID == "aiRecommend", compact: compact) {
                    viewModel.applyAIRecommendation()
                }
                styleGridButton(title: "Vic", isActive: activeID == MasterLook.vicStyle.rawValue, compact: compact) {
                    viewModel.applyMasterLook(.vicStyle)
                }
                styleGridButton(title: "3D LUT", isActive: activeID == MasterLook.vicNeuralLUT.rawValue, compact: compact) {
                    viewModel.applyMasterLook(.vicNeuralLUT)
                }
                styleGridButton(title: "現實", isActive: activeID == MasterLook.natural.rawValue, compact: compact) {
                    viewModel.applyMasterLook(.natural)
                }
                styleGridButton(title: "黑白", isActive: activeID == MasterLook.blackAndWhite.rawValue, compact: compact) {
                    viewModel.applyMasterLook(.blackAndWhite)
                }
            }
        }
    }

    @ViewBuilder
    private func styleGridButton(title: String, isActive: Bool, compact: Bool, action: @escaping () -> Void) -> some View {
        let height: CGFloat = compact ? 21 : 24
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 10 : 10.5, weight: isActive ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .foregroundStyle(isActive ? Color.white : Color.primary)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .padding(.horizontal, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isActive ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(isActive ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func lightSection(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            GradientEditSlider(
                title: "曝光",
                value: binding(\.exposure),
                range: -4.0...4.0,
                step: 0.05,
                format: "%.2f",
                gradient: [.black, .gray, .white],
                compact: compact
            )
            GradientEditSlider(
                title: "對比",
                value: binding(\.contrast),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.45), Color(white: 0.2), .white],
                compact: compact
            )
            GradientEditSlider(
                title: "亮部",
                value: binding(\.highlights),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.98), Color(white: 0.72), Color(white: 0.42)],
                compact: compact
            )
            GradientEditSlider(
                title: "暗部",
                value: binding(\.shadows),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.58), Color(white: 0.28), .black],
                compact: compact
            )
            GradientEditSlider(
                title: "白色",
                value: binding(\.whites),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.7), .white],
                compact: compact
            )
            GradientEditSlider(
                title: "黑色",
                value: binding(\.blacks),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.black, Color(white: 0.3)],
                compact: compact
            )
        }
    }

    @ViewBuilder
    private func colorSection(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            GradientEditSlider(
                title: "色溫",
                value: binding(\.temperatureShift),
                range: -2000...2000,
                step: 25,
                format: "%.0fK",
                gradient: [.blue, Color(white: 0.85), .orange],
                compact: compact
            )
            GradientEditSlider(
                title: "色調",
                value: binding(\.tintShift),
                range: -150...150,
                step: 2,
                format: "%.0f",
                gradient: [.green, Color(white: 0.85), .pink],
                compact: compact
            )
            GradientEditSlider(
                title: "色相",
                value: binding(\.hueRotation),
                range: -180.0...180.0,
                step: 1.0,
                format: "%+.0f°",
                defaultValue: 0.0,
                gradient: [.cyan, .blue, .purple, .pink, .red, .orange, .yellow, .green, .cyan],
                compact: compact
            )
            GradientEditSlider(
                title: "鮮豔",
                value: binding(\.vibrance),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .teal, .orange],
                compact: compact
            )
            GradientEditSlider(
                title: "飽和",
                value: binding(\.saturation),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .red, .yellow, .green, .blue],
                compact: compact
            )
        }
    }

    @ViewBuilder
    private func levelsSection(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            GradientEditSlider(
                title: "黑階",
                value: binding(\.levelsBlack),
                range: 0.0...0.4,
                step: 0.01,
                gradient: [.black, .gray],
                compact: compact
            )
            GradientEditSlider(
                title: "灰階",
                value: binding(\.levelsGamma),
                range: 0.5...2.0,
                step: 0.02,
                defaultValue: 1.0,
                gradient: [Color(white: 0.25), Color(white: 0.55), Color(white: 0.85)],
                compact: compact
            )
            GradientEditSlider(
                title: "白階",
                value: binding(\.levelsWhite),
                range: 0.6...1.0,
                step: 0.01,
                defaultValue: 1.0,
                gradient: [.gray, .white],
                compact: compact
            )
        }
    }

    @ViewBuilder
    private func detailSection(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            GradientEditSlider(title: "清晰", value: binding(\.clarity), range: -1.0...1.0, step: 0.02, compact: compact)
            GradientEditSlider(title: "銳利", value: binding(\.sharpness), range: 0.0...1.0, step: 0.02, defaultValue: 0.35, compact: compact)
        }
    }

    @ViewBuilder
    private func hdrSection(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            HStack(spacing: 4) {
                Text("模式")
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                styleHDRModeToggle(compact: compact)
            }
            GradientEditSlider(
                title: "動態",
                value: binding(\.hdrHeadroom),
                range: 1.0...4.0,
                step: 0.1,
                format: "%.1f",
                defaultValue: 2.5,
                gradient: [.gray, .white, .yellow],
                compact: compact
            )
        }
    }

    @ViewBuilder
    private func geometrySection(photo: PhotoAsset, compact: Bool = false) -> some View {
        let edits = photo.edits
        let matchedLens = LensProfileEngine.matchProfile(lensModel: photo.lensModel, focalLength: photo.focalLength)
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 4) {
                if viewModel.showSpatialGuides {
                    Button {
                        viewModel.showSpatialGuides.toggle()
                    } label: {
                        Label("參考線", systemImage: "lines.measurement.horizontal")
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                    .help("在畫面上拖曳畫線，自動偵測水平或垂直校正")
                } else {
                    Button {
                        viewModel.showSpatialGuides.toggle()
                    } label: {
                        Label("參考線", systemImage: "lines.measurement.horizontal")
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help("在畫面上拖曳畫線，自動偵測水平或垂直校正")
                }

                Spacer(minLength: 2)
            }

            Toggle("自動鏡頭校正", isOn: binding(\.lensCorrectionEnabled))
                .controlSize(.mini)
                .font(.system(size: compact ? 10 : 10.5))

            if edits.lensCorrectionEnabled {
                HStack(spacing: 4) {
                    Image(systemName: matchedLens != nil ? "checkmark.seal.fill" : "camera.aperture")
                        .font(.system(size: 9))
                        .foregroundStyle(matchedLens != nil ? Color.green : Color.secondary)
                    if let profile = matchedLens {
                        Text("已套用：\(profile.summary)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("內建鏡頭校正")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 2)
            }

            VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                GradientEditSlider(title: "變形", value: binding(\.lensDistortion), range: -0.5...0.5, step: 0.01, compact: compact)
                GradientEditSlider(title: "暗角", value: binding(\.lensVignette), range: -1.0...1.0, step: 0.02, compact: compact)
                GradientEditSlider(title: "垂直", value: binding(\.perspectiveVertical), range: -1.0...1.0, step: 0.02, compact: compact)
                GradientEditSlider(title: "水平", value: binding(\.perspectiveHorizontal), range: -1.0...1.0, step: 0.02, compact: compact)
                GradientEditSlider(title: "旋轉", value: binding(\.rotationDegrees), range: -45...45, step: 0.2, format: "%.1f°", compact: compact)
            }

            HStack(spacing: 4) {
                Text("轉向")
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Button {
                    viewModel.updatePrimaryEdits { $0.quarterTurns = ($0.quarterTurns + 3) % 4 }
                } label: {
                    Label("左轉", systemImage: "rotate.left")
                }
                .controlSize(.mini)

                Button {
                    viewModel.updatePrimaryEdits { $0.quarterTurns = ($0.quarterTurns + 1) % 4 }
                } label: {
                    Label("右轉", systemImage: "rotate.right")
                }
                .controlSize(.mini)
            }

            HStack(spacing: 4) {
                Picker("", selection: binding(\.cropAspectRatio)) {
                    ForEach(CropAspectRatio.allCases) { ratio in
                        Text(ratio.rawValue).tag(ratio)
                    }
                }
                .labelsHidden()
                .controlSize(.mini)
                .frame(minWidth: 56, maxWidth: 96)
                .onChange(of: edits.cropAspectRatio) { _, newRatio in
                    applyAspectCrop(newRatio)
                }

                Spacer(minLength: 2)

                Button(viewModel.isCropping ? "完成" : "裁切") {
                    viewModel.isCropping.toggle()
                    viewModel.schedulePreviewRender()
                }
                .controlSize(.mini)
                .buttonStyle(.borderedProminent)
                .fixedSize()

                if edits.cropRect != nil {
                    Button("清除") {
                        viewModel.updatePrimaryEdits { $0.cropRect = nil }
                    }
                    .controlSize(.mini)
                    .fixedSize()
                }
            }
        }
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

struct SelectiveSyncPopover: View {
    let title: String
    @Binding var options: EditSyncOptions
    let targetCount: Int
    let onApply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Button(L("僅光影色彩", "Light & Color")) {
                    options = .defaultLightAndColor
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button(L("全選", "All")) {
                    options = .all
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle(L("光影", "Light"), isOn: $options.light)
                Toggle(L("色彩", "Color"), isOn: $options.color)
                Toggle(L("風格與色彩匹配", "Looks & Color Match"), isOn: $options.styleAndLook)
                Toggle(L("色階與曲線", "Levels & Curves"), isOn: $options.levelsAndCurves)
                Toggle(L("細節與 HDR", "Detail & HDR"), isOn: $options.detailAndHDR)
                Toggle(L("空間與裁切", "Geometry & Crop"), isOn: $options.geometryAndCrop)
                Toggle(L("AI 效果", "AI Edits"), isOn: $options.aiEdits)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.caption)

            Divider()

            Button {
                onApply()
            } label: {
                Text(L("套用至 \(targetCount) 張照片", "Apply to \(targetCount) Photo\(targetCount == 1 ? "" : "s")"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(!options.hasAnySelection)
        }
        .padding(12)
        .frame(width: 248)
    }
}

struct SectionHeaderActions: View {
    var autoTitle: String = "自動"
    var autoDisabled: Bool = false
    var onAuto: (() -> Void)? = nil
    var onReset: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 3) {
            if let onAuto {
                Button(autoTitle) { onAuto() }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .disabled(autoDisabled)
            }
            if let onReset {
                Button("重設") { onReset() }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
            }
        }
        .fixedSize()
    }
}

private struct CollapsibleInspectorSection<Actions: View, Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder var headerActions: () -> Actions
    @ViewBuilder var content: () -> Content

    init(
        title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder headerActions: @escaping () -> Actions,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self._isExpanded = isExpanded
        self.headerActions = headerActions
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 11, height: 13)

                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("點擊標題列可立即收折／展開")

                headerActions()
            }
            .padding(.vertical, 3)

            if isExpanded {
                content()
                    .padding(.top, 5)
            }
        }
    }
}

private extension CollapsibleInspectorSection where Actions == EmptyView {
    init(
        title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(title: title, isExpanded: isExpanded, headerActions: { EmptyView() }, content: content)
    }
}

struct CompactSectionCard<Actions: View, Content: View>: View {
    let title: String
    var compact: Bool = false
    @ViewBuilder var headerActions: () -> Actions
    @ViewBuilder var content: () -> Content

    init(
        title: String,
        compact: Bool = false,
        @ViewBuilder headerActions: @escaping () -> Actions,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.compact = compact
        self.headerActions = headerActions
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                headerActions()
            }
            content()
        }
        .padding(compact ? 6 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.7)
        )
    }
}

extension CompactSectionCard where Actions == EmptyView {
    init(
        title: String,
        compact: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(title: title, compact: compact, headerActions: { EmptyView() }, content: content)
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
    var compact: Bool = false

    var body: some View {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        let normalized = max(0, min(1, (value - range.lowerBound) / span))
        let rowHeight: CGFloat = compact ? 14 : 16
        let thumbSize: CGFloat = compact ? 9.5 : 11
        let trackHeight: CGFloat = compact ? 4 : 5

        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    value = defaultValue
                }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let thumbX = CGFloat(normalized) * w

                ZStack(alignment: .leading) {
                    if let gradient {
                        LinearGradient(colors: gradient, startPoint: .leading, endPoint: .trailing)
                            .frame(height: trackHeight)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                            .frame(height: max(3.5, trackHeight - 1))
                    }

                    Circle()
                        .fill(Color.white)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: .black.opacity(0.45), radius: compact ? 1.2 : 1.6, y: 0.8)
                        .position(x: max(thumbSize / 2, min(w - thumbSize / 2, thumbX)), y: geo.size.height / 2)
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
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .onEnded {
                            value = defaultValue
                        }
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: rowHeight)

            Text(String(format: format, value))
                .font(.system(size: compact ? 9.5 : 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    value = defaultValue
                }
        }
        .frame(height: rowHeight)
        .help("雙擊標題、滑桿或數值可立即歸零")
    }
}
