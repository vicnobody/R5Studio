import SwiftUI

private struct InspectorControlMetrics {
    var compact: Bool = false
    var sliderBarHeight: CGFloat = 16
    var sliderKnobSize: CGFloat = 14
    var rowSpacing: CGFloat = 4
    var buttonHeight: CGFloat = 24
    var fontSize: CGFloat = 10.5
}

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
    @State private var showingStyleExportSheet = false
    @State private var exportedStyleJSON: String = ""
    @State private var expandHDR = false
    @State private var expandLensBlur = false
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

                    maskTargetSelectorBar(photo: photo)

                    Divider()

                    CollapsibleInspectorSection(
                        title: "光影",
                        isExpanded: $expandLight,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoLight() } : nil,
                                onReset: { resetCurrentLight() }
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
                                onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoColor() } : nil,
                                onReset: { resetCurrentColor() }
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
                                onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoDetail() } : nil,
                                onReset: { resetCurrentDetail() }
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
                        title: "鏡頭景深",
                        isExpanded: $expandLensBlur,
                        headerActions: {
                            SectionHeaderActions(
                                onAuto: nil,
                                onReset: { viewModel.resetLensBlur() }
                            )
                        }
                    ) {
                        lensBlurSection()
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
            let widthScale = min(max(geo.size.width / 1100.0, 0.85), 1.55)
            let heightScale = min(max(geo.size.height / 720.0, 0.85), 1.50)
            let scale = min(widthScale, heightScale)
            let t = min(1.0, max(0.0, (scale - 0.85) / (1.50 - 0.85)))

            let sliderBarHeight: CGFloat = 24 + t * 6      // 24...30pt
            let sliderKnobSize: CGFloat = 18 + t * 4       // 18...22pt
            let rowSpacing: CGFloat = 7 + t * 3            // 7...10pt
            let buttonHeight: CGFloat = 26 + t * 6         // 26...32pt
            let fontSize: CGFloat = 11 + t * 2             // 11...13pt

            let metrics = InspectorControlMetrics(
                compact: false,
                sliderBarHeight: sliderBarHeight,
                sliderKnobSize: sliderKnobSize,
                rowSpacing: rowSpacing,
                buttonHeight: buttonHeight,
                fontSize: fontSize
            )

            let colSpacing: CGFloat = min(18, max(10, geo.size.width * 0.012))
            let vSpacing: CGFloat = min(14, max(8, geo.size.height * 0.014))
            let pad: CGFloat = min(16, max(10, geo.size.width * 0.012))
            let usableW = max(600, geo.size.width - pad * 2 - colSpacing * 2)
            let col1W = usableW * 0.34
            let col2W = usableW * 0.33
            let col3W = usableW * 0.33

            if let photo = viewModel.primaryPhoto {
                HStack(alignment: .top, spacing: colSpacing) {
                    // Column 1: Header, Histogram, 5-Button Style Grid, Levels & Tone Curve
                    VStack(alignment: .leading, spacing: vSpacing) {
                        headerSection(compact: false)
                        HistogramView(histogram: viewModel.histogram)

                        CompactSectionCard(
                            title: "風格",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.applyAutoTone() },
                                    onReset: { viewModel.resetLookAndTone() }
                                )
                            }
                        ) {
                            looksSection(metrics: metrics)
                        }

                        CompactSectionCard(
                            title: "色階曲線",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: { viewModel.autoLevels() },
                                    onReset: { viewModel.resetLevelsAndCurve() }
                                )
                            }
                        ) {
                            VStack(alignment: .leading, spacing: rowSpacing) {
                                levelsSection(metrics: metrics)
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

                    // Column 2: Target Selector, Light, Color
                    VStack(alignment: .leading, spacing: vSpacing) {
                        maskTargetSelectorBar(photo: photo, metrics: metrics)

                        CompactSectionCard(
                            title: "光影",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoLight() } : nil,
                                    onReset: { resetCurrentLight() }
                                )
                            }
                        ) {
                            lightSection(metrics: metrics)
                        }

                        CompactSectionCard(
                            title: "色彩",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoColor() } : nil,
                                    onReset: { resetCurrentColor() }
                                )
                            }
                        ) {
                            colorSection(metrics: metrics)
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col2W, alignment: .topLeading)

                    // Column 3: Detail & HDR, Geometry, Lens Blur
                    VStack(alignment: .leading, spacing: vSpacing) {
                        CompactSectionCard(
                            title: "細節與 HDR",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: viewModel.selectedMaskID == nil ? { viewModel.autoDetail() } : nil,
                                    onReset: {
                                        resetCurrentDetail()
                                        if viewModel.selectedMaskID == nil {
                                            viewModel.resetHDR()
                                        }
                                    }
                                )
                            }
                        ) {
                            VStack(alignment: .leading, spacing: rowSpacing) {
                                detailSection(metrics: metrics)
                                Divider()
                                hdrSection(metrics: metrics)
                            }
                        }

                        CompactSectionCard(
                            title: "空間裁切",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    autoTitle: viewModel.isComputingAutoGeometry ? "分析中" : "自動",
                                    autoDisabled: viewModel.isComputingAutoGeometry || viewModel.primaryPhoto == nil,
                                    onAuto: { viewModel.applyAutoGeometry() },
                                    onReset: { viewModel.resetGeometry() }
                                )
                            }
                        ) {
                            geometrySection(photo: photo, metrics: metrics)
                        }

                        CompactSectionCard(
                            title: "鏡頭景深",
                            compact: false,
                            headerActions: {
                                SectionHeaderActions(
                                    onAuto: nil,
                                    onReset: { viewModel.resetLensBlur() }
                                )
                            }
                        ) {
                            lensBlurSection(metrics: metrics)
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
    private func looksSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        let columns = [
            GridItem(.flexible(), spacing: 4),
            GridItem(.flexible(), spacing: 4),
            GridItem(.flexible(), spacing: 4)
        ]
        let activeID = viewModel.activeStyleButtonID

        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 4) {
                Text("輸出")
                    .font(.system(size: compact ? 10 : metrics.fontSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                styleHDRModeToggle(compact: compact)
            }

            LazyVGrid(columns: columns, spacing: 4) {
                styleGridButton(title: "無風格", isActive: activeID == "none", metrics: metrics) {
                    viewModel.resetLookAndTone()
                }
                styleGridButton(title: "強化", isActive: activeID == "aiRecommend", metrics: metrics) {
                    viewModel.applyAIRecommendation()
                }
                .help("強化 (直方圖+Vision)：依據影像亮度直方圖與 Apple Vision 分析自動調整曝光與色調")

                styleGridButton(
                    title: "3D LUT",
                    isActive: activeID == MasterLook.vicNeuralLUT.rawValue,
                    isUnavailable: !viewModel.isVicLUTAvailable,
                    metrics: metrics
                ) {
                    viewModel.applyMasterLook(.vicNeuralLUT)
                }
                .disabled(!viewModel.isVicLUTAvailable)
                .help(
                    viewModel.isVicLUTAvailable
                        ? "套用個人化 Vic 3D LUT Core ML 模型"
                        : "無法啟動：找不到 VicIA3DLUT.mlpackage 或 vic_basis_luts.bin，請放置於 ~/Library/Application Support/VividStudio/Models/vic_ia3dlut/"
                )
                styleGridButton(title: "現實", isActive: activeID == MasterLook.natural.rawValue, metrics: metrics) {
                    viewModel.applyMasterLook(.natural)
                }
                styleGridButton(title: "黑白", isActive: activeID == MasterLook.blackAndWhite.rawValue, metrics: metrics) {
                    viewModel.applyMasterLook(.blackAndWhite)
                }
                styleGridButton(title: "匯出參數", isActive: false, metrics: metrics) {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    if let current = viewModel.selectedPhotos.first?.edits,
                       let data = try? encoder.encode(current),
                       let json = String(data: data, encoding: .utf8) {
                        exportedStyleJSON = json
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(json, forType: .string)
                        showingStyleExportSheet = true
                    }
                }
                .help("讀出並匯出目前照片的風格與調色參數 (JSON)，同時複製到剪貼簿")
            }
            .sheet(isPresented: $showingStyleExportSheet) {
                StyleParametersExportSheet(
                    jsonText: $exportedStyleJSON,
                    onApplyJSON: { json in
                        if let data = json.data(using: .utf8),
                           let decoded = try? JSONDecoder().decode(EditParameters.self, from: data),
                           let id = viewModel.selectedPhotos.first?.id,
                           let idx = viewModel.photos.firstIndex(where: { $0.id == id }) {
                            viewModel.photos[idx].edits = decoded
                            showingStyleExportSheet = false
                        }
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func styleGridButton(
        title: String,
        isActive: Bool,
        isUnavailable: Bool = false,
        metrics: InspectorControlMetrics,
        action: @escaping () -> Void
    ) -> some View {
        let height: CGFloat = metrics.compact ? 21 : metrics.buttonHeight
        Button(action: action) {
            HStack(spacing: 3) {
                if isUnavailable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: metrics.compact ? 8 : 9))
                        .foregroundStyle(.orange)
                }
                Text(title)
                    .font(.system(size: metrics.compact ? 10 : metrics.fontSize, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(isActive ? Color.white : (isUnavailable ? Color.secondary : Color.primary))
            }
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
            .opacity(isUnavailable ? 0.65 : 1.0)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func maskTargetSelectorBar(photo: PhotoAsset, metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        let layers = photo.edits.maskLayers
        let selectedMask = layers.first(where: { $0.id == viewModel.selectedMaskID })

        VStack(alignment: .leading, spacing: compact ? 4 : 5) {
            HStack(spacing: 4) {
                Text("編輯對象")
                    .font(.system(size: compact ? 10 : metrics.fontSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        targetPillButton(
                            title: "全圖",
                            isSelected: viewModel.selectedMaskID == nil,
                            compact: compact
                        ) {
                            viewModel.selectedMaskID = nil
                            viewModel.showMaskOverlay = false
                        }

                        ForEach(layers) { layer in
                            targetPillButton(
                                title: layer.name,
                                isSelected: viewModel.selectedMaskID == layer.id,
                                compact: compact
                            ) {
                                viewModel.selectedMaskID = layer.id
                            }
                        }
                    }
                }

                Button {
                    viewModel.createVisionMask(kind: .subject)
                } label: {
                    Text("+主體")
                        .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .padding(.horizontal, compact ? 6 : 7)
                        .padding(.vertical, compact ? 2.5 : 3)
                        .background(
                            Capsule()
                                .fill(Color.accentColor.opacity(0.12))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color.accentColor.opacity(0.45), lineWidth: 0.7)
                        )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isGeneratingMask)
                .help("一鍵主體遮罩 (ANE)")

                let samAvailable = SAM2CoreMLService.shared.isAvailable
                Button {
                    viewModel.toggleSAMObjectSelection()
                } label: {
                    HStack(spacing: 3) {
                        if !samAvailable {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: compact ? 8.5 : 9))
                                .foregroundStyle(.orange)
                        }
                        Text("+物件")
                            .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                            .foregroundStyle(
                                samAvailable
                                    ? (viewModel.isSelectingSAMObject ? Color.white : Color.cyan)
                                    : Color.secondary
                            )
                            .lineLimit(1)
                    }
                    .padding(.horizontal, compact ? 6 : 7)
                    .padding(.vertical, compact ? 2.5 : 3)
                    .background(
                        Capsule()
                            .fill(
                                samAvailable
                                    ? (viewModel.isSelectingSAMObject ? Color.cyan : Color.cyan.opacity(0.12))
                                    : Color.secondary.opacity(0.12)
                            )
                    )
                    .overlay(
                        Capsule()
                            .stroke(
                                samAvailable ? Color.cyan.opacity(0.55) : Color.secondary.opacity(0.3),
                                lineWidth: 0.7
                            )
                    )
                }
                .buttonStyle(.plain)
                .opacity(samAvailable ? 1.0 : 0.65)
                .disabled(!samAvailable || viewModel.isGeneratingMask)
                .help(
                    samAvailable
                        ? "SAM 2.1 點選或框選物件遮罩 (支援調色或移除)"
                        : "無法啟動：請至「輔助說明 → AI 模型與開源授權」下載完整 SAM 2.1 Tiny (含 PromptEncoder / MaskDecoder)"
                )

                Menu {
                    Button("一鍵主體遮罩") {
                        viewModel.createVisionMask(kind: .subject)
                    }
                    Button("一鍵人像遮罩") {
                        viewModel.createVisionMask(kind: .person)
                    }
                    Button("一鍵天空遮罩") {
                        viewModel.createVisionMask(kind: .sky)
                    }
                } label: {
                    if viewModel.isGeneratingMask {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "plus")
                            .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                            .frame(width: 20, height: 18)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(viewModel.isGeneratingMask)
                .help("新增 ANE 智慧遮罩")
            }

            if let selectedMask {
                VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                    GradientEditSlider(
                        title: "羽化",
                        value: maskPropertyBinding(\.feather, default: 8.0, label: "調整遮罩羽化"),
                        range: 0.0...40.0,
                        step: 0.5,
                        format: "%.0f",
                        defaultValue: 8.0,
                        compact: compact,
                        sliderBarHeight: metrics.sliderBarHeight,
                        sliderKnobSize: metrics.sliderKnobSize
                    )

                    HStack(spacing: 4) {
                        Button {
                            let current = selectedMask.invert
                            maskPropertyBinding(\.invert, default: false, label: "反轉遮罩").wrappedValue = !current
                        } label: {
                            Label("反轉", systemImage: "circle.lefthalf.filled")
                                .font(.system(size: compact ? 9.5 : 10))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(selectedMask.invert ? .accentColor : nil)

                        Button {
                            viewModel.showMaskOverlay.toggle()
                        } label: {
                            Label("顯示遮罩", systemImage: viewModel.showMaskOverlay ? "eye.fill" : "eye")
                                .font(.system(size: compact ? 9.5 : 10))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(viewModel.showMaskOverlay ? .pink : nil)

                        let inpaintAvailable = viewModel.isGenerativeInpaintAvailable
                        Button {
                            viewModel.removeAndInpaintSelectedMask(selectedMask.id)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: inpaintAvailable ? "wand.and.stars" : "exclamationmark.triangle.fill")
                                    .font(.system(size: compact ? 8.5 : 9))
                                    .foregroundStyle(inpaintAvailable ? Color.primary : Color.orange)
                                Text("移除並生成")
                                    .font(.system(size: compact ? 9.5 : 10))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .opacity(inpaintAvailable ? 1.0 : 0.65)
                        .disabled(!inpaintAvailable || viewModel.isRunningAITask)
                        .help(
                            inpaintAvailable
                                ? "使用本機生成式模型移除此遮罩物件"
                                : "無法啟動生成式移除：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py) 與 LaMa 模型；目前仍可直接用右側滑桿對該物件調色"
                        )

                        Spacer(minLength: 2)

                        Button(role: .destructive) {
                            viewModel.deleteMaskLayer(selectedMask.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: compact ? 9.5 : 10))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("刪除此遮罩")
                    }
                }
                .padding(compact ? 5 : 6)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.accentColor.opacity(0.35), lineWidth: 0.7)
                )
            }
        }
    }

    @ViewBuilder
    private func targetPillButton(title: String, isSelected: Bool, compact: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 9.5 : 10, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .lineLimit(1)
                .padding(.horizontal, compact ? 7 : 8)
                .padding(.vertical, compact ? 2.5 : 3)
                .background(
                    Capsule()
                        .fill(isSelected ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func lightSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            GradientEditSlider(
                title: "曝光",
                value: toneBinding(\.exposure, local: \.exposure),
                range: -4.0...4.0,
                step: 0.05,
                format: "%.2f",
                gradient: [.black, .gray, .white],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "對比",
                value: toneBinding(\.contrast, local: \.contrast),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.45), Color(white: 0.2), .white],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "亮部",
                value: toneBinding(\.highlights, local: \.highlights),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.98), Color(white: 0.72), Color(white: 0.42)],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "暗部",
                value: toneBinding(\.shadows, local: \.shadows),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.58), Color(white: 0.28), .black],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "白色",
                value: toneBinding(\.whites, local: \.whites),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [Color(white: 0.7), .white],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "黑色",
                value: toneBinding(\.blacks, local: \.blacks),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.black, Color(white: 0.3)],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    @ViewBuilder
    private func colorSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            GradientEditSlider(
                title: "色溫",
                value: toneBinding(\.temperatureShift, local: \.temperatureShift),
                range: -2000...2000,
                step: 25,
                format: "%.0fK",
                gradient: [.blue, Color(white: 0.85), .orange],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "色調",
                value: toneBinding(\.tintShift, local: \.tintShift),
                range: -150...150,
                step: 2,
                format: "%.0f",
                gradient: [.green, Color(white: 0.85), .pink],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            if viewModel.selectedMaskID == nil {
                GradientEditSlider(
                    title: "色相",
                    value: binding(\.hueRotation),
                    range: -180.0...180.0,
                    step: 1.0,
                    format: "%+.0f°",
                    defaultValue: 0.0,
                    gradient: [.cyan, .blue, .purple, .pink, .red, .orange, .yellow, .green, .cyan],
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
            }
            GradientEditSlider(
                title: "鮮豔",
                value: toneBinding(\.vibrance, local: \.vibrance),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .teal, .orange],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "飽和",
                value: toneBinding(\.saturation, local: \.saturation),
                range: -1.0...1.0,
                step: 0.02,
                gradient: [.gray, .red, .yellow, .green, .blue],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    @ViewBuilder
    private func levelsSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            GradientEditSlider(
                title: "黑階",
                value: binding(\.levelsBlack),
                range: 0.0...0.4,
                step: 0.01,
                gradient: [.black, .gray],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "灰階",
                value: binding(\.levelsGamma),
                range: 0.5...2.0,
                step: 0.02,
                defaultValue: 1.0,
                gradient: [Color(white: 0.25), Color(white: 0.55), Color(white: 0.85)],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "白階",
                value: binding(\.levelsWhite),
                range: 0.6...1.0,
                step: 0.01,
                defaultValue: 1.0,
                gradient: [.gray, .white],
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    @ViewBuilder
    private func detailSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            GradientEditSlider(title: "清晰", value: toneBinding(\.clarity, local: \.clarity), range: -1.0...1.0, step: 0.02, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
            GradientEditSlider(title: "銳利", value: toneBinding(\.sharpness, local: \.sharpness), range: 0.0...1.0, step: 0.02, defaultValue: viewModel.selectedMaskID == nil ? 0.35 : 0.0, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
        }
    }

    @ViewBuilder
    private func hdrSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            HStack(spacing: 4) {
                Text("模式")
                    .font(.system(size: compact ? 10 : metrics.fontSize, weight: .medium))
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
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    @ViewBuilder
    private func lensBlurSection(metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
            HStack(spacing: 4) {
                Toggle("啟用", isOn: binding(\.lensBlur.enabled))
                    .controlSize(.mini)
                    .font(.system(size: compact ? 10 : metrics.fontSize))

                Spacer(minLength: 2)

                if viewModel.isPickingFocusPoint {
                    Button {
                        viewModel.isPickingFocusPoint.toggle()
                    } label: {
                        Label("點選對焦", systemImage: "scope")
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                    .help("點擊預覽畫面以設定景深對焦點")
                } else {
                    Button {
                        viewModel.isPickingFocusPoint.toggle()
                    } label: {
                        Label("點選對焦", systemImage: "scope")
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help("點擊預覽畫面以設定景深對焦點")
                }
            }

            GradientEditSlider(
                title: "模糊",
                value: binding(\.lensBlur.blurAmount),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.45,
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "景深",
                value: binding(\.lensBlur.focusDepth),
                range: 0.0...1.0,
                step: 0.01,
                format: "%.2f",
                defaultValue: 0.5,
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "光斑",
                value: binding(\.lensBlur.bokehBoost),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.25,
                compact: compact,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    @ViewBuilder
    private func geometrySection(photo: PhotoAsset, metrics: InspectorControlMetrics = InspectorControlMetrics()) -> some View {
        let compact = metrics.compact
        let edits = photo.edits
        let matchedLens = LensProfileEngine.matchProfile(lensModel: photo.lensModel, focalLength: photo.focalLength)
        VStack(alignment: .leading, spacing: compact ? 4 : metrics.rowSpacing) {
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

            VStack(alignment: .leading, spacing: compact ? 3 : metrics.rowSpacing) {
                GradientEditSlider(title: "變形", value: binding(\.lensDistortion), range: -0.5...0.5, step: 0.01, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
                GradientEditSlider(title: "暗角", value: binding(\.lensVignette), range: -1.0...1.0, step: 0.02, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
                GradientEditSlider(title: "垂直", value: binding(\.perspectiveVertical), range: -1.0...1.0, step: 0.02, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
                GradientEditSlider(title: "水平", value: binding(\.perspectiveHorizontal), range: -1.0...1.0, step: 0.02, compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
                GradientEditSlider(title: "旋轉", value: binding(\.rotationDegrees), range: -45...45, step: 0.2, format: "%.1f°", compact: compact, sliderBarHeight: metrics.sliderBarHeight, sliderKnobSize: metrics.sliderKnobSize)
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

    private func toneBinding(
        _ globalKeyPath: WritableKeyPath<EditParameters, Double>,
        local localKeyPath: WritableKeyPath<LocalToneParameters, Double>
    ) -> Binding<Double> {
        Binding(
            get: {
                guard let edits = viewModel.primaryPhoto?.edits else {
                    return EditParameters()[keyPath: globalKeyPath]
                }
                if let maskID = viewModel.selectedMaskID,
                   let layer = edits.maskLayers.first(where: { $0.id == maskID }) {
                    return layer.tone[keyPath: localKeyPath]
                }
                return edits[keyPath: globalKeyPath]
            },
            set: { newValue in
                if let maskID = viewModel.selectedMaskID {
                    viewModel.updatePrimaryEdits(label: "調整局部遮罩") { edits in
                        guard let idx = edits.maskLayers.firstIndex(where: { $0.id == maskID }) else { return }
                        edits.maskLayers[idx].tone[keyPath: localKeyPath] = newValue
                    }
                } else {
                    viewModel.updatePrimaryEdits { edits in
                        edits[keyPath: globalKeyPath] = newValue
                    }
                }
            }
        )
    }

    private func maskPropertyBinding<T>(
        _ keyPath: WritableKeyPath<MaskLayerConfig, T>,
        default defaultValue: T,
        label: String = "調整遮罩屬性"
    ) -> Binding<T> {
        Binding(
            get: {
                guard let maskID = viewModel.selectedMaskID,
                      let layer = viewModel.primaryPhoto?.edits.maskLayers.first(where: { $0.id == maskID }) else {
                    return defaultValue
                }
                return layer[keyPath: keyPath]
            },
            set: { newValue in
                guard let maskID = viewModel.selectedMaskID else { return }
                viewModel.updatePrimaryEdits(label: label) { edits in
                    guard let idx = edits.maskLayers.firstIndex(where: { $0.id == maskID }) else { return }
                    edits.maskLayers[idx][keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func resetCurrentLight() {
        if let maskID = viewModel.selectedMaskID {
            viewModel.updatePrimaryEdits(label: "重設遮罩光影") { edits in
                guard let idx = edits.maskLayers.firstIndex(where: { $0.id == maskID }) else { return }
                edits.maskLayers[idx].tone.exposure = 0
                edits.maskLayers[idx].tone.contrast = 0
                edits.maskLayers[idx].tone.highlights = 0
                edits.maskLayers[idx].tone.shadows = 0
                edits.maskLayers[idx].tone.whites = 0
                edits.maskLayers[idx].tone.blacks = 0
            }
        } else {
            viewModel.resetLight()
        }
    }

    private func resetCurrentColor() {
        if let maskID = viewModel.selectedMaskID {
            viewModel.updatePrimaryEdits(label: "重設遮罩色彩") { edits in
                guard let idx = edits.maskLayers.firstIndex(where: { $0.id == maskID }) else { return }
                edits.maskLayers[idx].tone.temperatureShift = 0
                edits.maskLayers[idx].tone.tintShift = 0
                edits.maskLayers[idx].tone.vibrance = 0
                edits.maskLayers[idx].tone.saturation = 0
            }
        } else {
            viewModel.resetColor()
        }
    }

    private func resetCurrentDetail() {
        if let maskID = viewModel.selectedMaskID {
            viewModel.updatePrimaryEdits(label: "重設遮罩細節") { edits in
                guard let idx = edits.maskLayers.firstIndex(where: { $0.id == maskID }) else { return }
                edits.maskLayers[idx].tone.clarity = 0
                edits.maskLayers[idx].tone.sharpness = 0
            }
        } else {
            viewModel.resetDetail()
        }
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
    var sliderBarHeight: CGFloat = 16
    var sliderKnobSize: CGFloat = 14

    var body: some View {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        let normalized = max(0, min(1, (value - range.lowerBound) / span))
        let isSpacious = sliderBarHeight > 18
        let rowHeight: CGFloat = isSpacious ? sliderBarHeight : (compact ? 14 : sliderBarHeight)
        let thumbSize: CGFloat = isSpacious ? sliderKnobSize : (compact ? min(9.5, sliderKnobSize) : min(11, sliderKnobSize))
        let trackHeight: CGFloat = isSpacious ? max(8, sliderBarHeight * 0.42) : (compact ? 4 : 5)
        let titleFontSize: CGFloat = isSpacious ? min(13.5, max(11.5, sliderBarHeight * 0.46)) : (compact ? 10 : 10.5)
        let valueFontSize: CGFloat = isSpacious ? min(12.5, max(10.5, sliderBarHeight * 0.42)) : (compact ? 9.5 : 10)
        let labelW: CGFloat = isSpacious ? min(44, max(34, sliderBarHeight * 1.45)) : 26
        let valueW: CGFloat = isSpacious ? min(54, max(42, sliderBarHeight * 1.75)) : 36

        HStack(spacing: isSpacious ? 8 : 5) {
            Text(title)
                .font(.system(size: titleFontSize, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: labelW, alignment: .leading)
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
                            .frame(height: isSpacious ? trackHeight : max(3.5, trackHeight - 1))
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
                .font(.system(size: valueFontSize).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: valueW, alignment: .trailing)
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

private struct StyleParametersExportSheet: View {
    @Binding var jsonText: String
    var onApplyJSON: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("風格與調色參數 (JSON)")
                    .font(.headline)
                Spacer()
                Text("已自動複製到剪貼簿")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("可直接修改下方數值後點「套用到目前照片」，或複製給其他照片 / 腳本使用。")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $jsonText)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 280)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
            HStack {
                Button("複製") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(jsonText, forType: .string)
                }
                Spacer()
                Button("關閉") { dismiss() }
                Button("套用到目前照片") {
                    onApplyJSON(jsonText)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
    }
}
