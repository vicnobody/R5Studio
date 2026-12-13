import SwiftUI

private struct InspectorControlMetrics {
    var compact: Bool = false
    var sliderBarHeight: CGFloat = 16
    var sliderKnobSize: CGFloat = 14
    var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var isDragging: Bool = false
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
    @State private var selectedMixerBand: HSLColorBand = .red
    @State private var showingExperienceEditor = false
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
                    if viewModel.showHistogram {
                        HistogramView(histogram: viewModel.histogram)
                    }

                    if viewModel.showPanelLooks {
                        Divider()

                        CollapsibleInspectorSection(
                            title: "風格",
                            isExpanded: $expandLooks,
                            headerActions: {
                                SectionHeaderActions(
                                    onReset: { viewModel.resetLookAndTone() }
                                )
                            }
                        ) {
                            looksSection()
                        }
                    }

                    if viewModel.showPanelLight {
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
                    }

                    if viewModel.showPanelColor {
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
                    }

                    if viewModel.showPanelCurveLevels {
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
                                    bluePoints: binding(\.curveBlue),
                                    histogram: viewModel.histogram
                                )
                            }
                        }
                    }

                    if viewModel.showPanelDetail {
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
                    }

                    if viewModel.showPanelHDR {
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
                    }

                    if viewModel.showPanelLensBlur {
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
                    }

                    if viewModel.showPanelGeometry {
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
                        if viewModel.showHistogram {
                            HistogramView(histogram: viewModel.histogram)
                        }

                        if viewModel.showPanelLooks {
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
                        }

                        if viewModel.showPanelCurveLevels {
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
                                        bluePoints: binding(\.curveBlue),
                                        histogram: viewModel.histogram
                                    )
                                }
                            }
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col1W, alignment: .topLeading)

                    // Column 2: Light, Color
                    VStack(alignment: .leading, spacing: vSpacing) {
                        if viewModel.showPanelLight {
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
                        }

                        if viewModel.showPanelColor {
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
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(width: col2W, alignment: .topLeading)

                    // Column 3: Detail & HDR, Geometry, Lens Blur
                    VStack(alignment: .leading, spacing: vSpacing) {
                        if viewModel.showPanelDetail || viewModel.showPanelHDR {
                            CompactSectionCard(
                                title: viewModel.showPanelDetail && viewModel.showPanelHDR ? "細節與 HDR" : (viewModel.showPanelDetail ? "細節" : "HDR"),
                                compact: false,
                                headerActions: {
                                    SectionHeaderActions(
                                        onAuto: (viewModel.showPanelDetail && viewModel.selectedMaskID == nil) ? { viewModel.autoDetail() } : nil,
                                        onReset: {
                                            if viewModel.showPanelDetail { resetCurrentDetail() }
                                            if viewModel.showPanelHDR && viewModel.selectedMaskID == nil {
                                                viewModel.resetHDR()
                                            }
                                        }
                                    )
                                }
                            ) {
                                VStack(alignment: .leading, spacing: rowSpacing) {
                                    if viewModel.showPanelDetail {
                                        detailSection(metrics: metrics)
                                    }
                                    if viewModel.showPanelDetail && viewModel.showPanelHDR {
                                        Divider()
                                    }
                                    if viewModel.showPanelHDR {
                                        hdrSection(metrics: metrics)
                                    }
                                }
                            }
                        }

                        if viewModel.showPanelGeometry {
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
                        }

                        if viewModel.showPanelLensBlur {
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
                .help("關閉 Apple 優化與所有風格，退回純淨 RAW 原圖")

                styleGridButton(title: "Apple", isActive: activeID == MasterLook.appleNative.rawValue, metrics: metrics) {
                    viewModel.applyMasterLook(.appleNative)
                }
                .help("Apple 風格（與匯入預設一致）")

                styleGridButton(
                    title: "智慧修圖",
                    isActive: activeID == "smartEdit",
                    isUnavailable: !viewModel.isSmartEnhanceAvailable,
                    metrics: metrics
                ) {
                    let alreadyEnabled = viewModel.primaryPhoto?.edits.smartEnhance.enabled ?? false
                    viewModel.activateOrRerunSmartEnhance(forceRerun: false, applyPreset: !alreadyEnabled)
                }
                .disabled(!viewModel.isSmartEnhanceAvailable)
                .help(
                    viewModel.isSmartEnhanceAvailable
                        ? "智慧修圖：兩階段 ANE + Metal Guided Filter 語意調色（地平線、景深、主體、皮膚保護）"
                        : "無法啟動：請先於上方選單「AI 模型管理」下載 DepthAnythingV2Small 模型"
                )

                styleGridButton(
                    title: "ML 修圖",
                    isActive: activeID == "mlEdit",
                    isUnavailable: !viewModel.isMLEnhanceAvailable,
                    metrics: metrics
                ) {
                    viewModel.activateOrRerunMLEnhance(mode: .full, forceRerun: false)
                }
                .disabled(!viewModel.isMLEnhanceAvailable)
                .help(
                    viewModel.isMLEnhanceAvailable
                        ? "ML 修圖：4 層 Priority 多模型語意引擎 (FaceParsing + BiRefNet + DepthAnything + SegFormer + NAFNet)"
                        : "無法啟動：請確認模型已放置於 ~/Library/Application Support/R5Studio/Models/"
                )
            }

            if (viewModel.primaryPhoto?.edits.smartEnhance.enabled ?? false) || activeID == "smartEdit" {
                smartEnhancePanel(metrics: metrics)
            } else if (viewModel.primaryPhoto?.edits.mlEnhance.enabled ?? false) || activeID == "mlEdit" {
                mlEnhancePanel(metrics: metrics)
            }

            // Style Intensity Slider (0% - 100%, hidden when Smart Enhance, ML Enhance, or 無風格 is active)
            if activeID != "none" && activeID != "smartEdit" && activeID != "mlEdit" {
                GradientEditSlider(
                    title: "強度",
                    value: binding(\.styleIntensity),
                    range: 0.0...1.0,
                    step: 0.01,
                    format: "%.2f",
                    defaultValue: 1.0,
                    gradient: [.gray.opacity(0.5), .accentColor],
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
            }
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

    @ViewBuilder
    private func smartEnhancePanel(metrics: InspectorControlMetrics) -> some View {
        let compact = metrics.compact
        let current = viewModel.primaryPhoto?.edits.smartEnhance ?? SmartEnhanceSettings()
        let presetCols = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            Divider().padding(.vertical, 2)

            HStack {
                Label("智慧修正", systemImage: "bolt.fill")
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Button {
                    viewModel.activateOrRerunSmartEnhance(forceRerun: true, applyPreset: true)
                } label: {
                    if viewModel.isRunningSmartEnhance {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("重新修圖")
                            .font(.system(size: 10, weight: .medium))
                    }
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .disabled(viewModel.isRunningSmartEnhance)
            }

            // 3 Style Presets (均衡 / 柔美 / 風景)
            LazyVGrid(columns: presetCols, spacing: 4) {
                ForEach(SmartEnhanceStylePreset.uiPresets) { preset in
                    styleGridButton(
                        title: preset.displayName,
                        isActive: current.preset == preset,
                        metrics: metrics
                    ) {
                        viewModel.selectSmartEnhancePreset(preset)
                    }
                }
            }

            // Style Intensity (50% ~ 100%)
            GradientEditSlider(
                title: "強度",
                value: Binding(
                    get: { min(100.0, max(50.0, current.styleIntensity * 100.0)) },
                    set: { pct in
                        let t = max(0.5, min(1.0, pct / 100.0))
                        let base = current.preset.buildSettings(intensity: t)
                        viewModel.updatePrimaryEdits(label: "智慧修正強度") { edits in
                            edits.smartEnhance.styleIntensity = t
                            edits.smartEnhance.subjectPop = base.subjectPop
                            edits.smartEnhance.landscapeClarity = base.landscapeClarity
                            edits.smartEnhance.trueToLifeSkin = base.trueToLifeSkin
                            edits.smartEnhance.warmGlow = base.warmGlow
                            edits.smartEnhance.vibrance = base.vibrance
                            edits.smartEnhance.contrast = base.contrast
                            edits.smartEnhance.warmth = base.warmth
                            edits.smartEnhance.isMonochrome = base.isMonochrome
                        }
                    }
                ),
                range: 50...100,
                step: 1,
                format: "%.0f%%",
                defaultValue: 100,
                gradient: [.gray.opacity(0.4), .accentColor],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )

            // Auto Horizon Level Toggle + angle
            HStack {
                Toggle("自動水平", isOn: smartEnhanceBinding(\.autoLevelEnabled))
                    .font(.system(size: compact ? 10 : 11))
                    .controlSize(.mini)
                Spacer()
                Text(String(format: "%.1f°", current.autoLevelDegrees))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            // 5 Semantic Sliders (2-char labels so labels are always crisp and sliders stay compact)
            GradientEditSlider(
                title: "人物",
                value: smartEnhanceBinding(\.subjectPop),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.50,
                gradient: [.gray.opacity(0.4), .orange],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "風景",
                value: smartEnhanceBinding(\.landscapeClarity),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.20,
                gradient: [.gray.opacity(0.4), .cyan],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            GradientEditSlider(
                title: "寫實",
                value: smartEnhanceBinding(\.trueToLifeSkin),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.25,
                gradient: [.gray.opacity(0.4), .pink],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            .help("壓抑臉部油光與泛紅，保留真實毛孔不磨皮")
            GradientEditSlider(
                title: "氣色",
                value: smartEnhanceBinding(\.warmGlow),
                range: 0.0...1.0,
                step: 0.02,
                format: "%.2f",
                defaultValue: 0.15,
                gradient: [.gray.opacity(0.4), .yellow],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            .help("提升人像臉部紅潤暖調氣色，維持高光白皙")
            GradientEditSlider(
                title: "護膚",
                value: smartEnhanceBinding(\.vibrance),
                range: -1.0...1.0,
                step: 0.02,
                format: "%+.2f",
                defaultValue: 0.10,
                gradient: [.gray, .teal, .orange],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
        }
    }

    private func smartEnhanceBinding<V>(_ keyPath: WritableKeyPath<SmartEnhanceSettings, V>) -> Binding<V> {
        Binding(
            get: { (viewModel.primaryPhoto?.edits.smartEnhance ?? SmartEnhanceSettings())[keyPath: keyPath] },
            set: { newValue in
                viewModel.updatePrimaryEdits(label: "智慧修正") { edits in
                    edits.smartEnhance.enabled = true
                    edits.smartEnhance[keyPath: keyPath] = newValue
                }
            }
        )
    }

    @ViewBuilder
    private func mlEnhancePanel(metrics: InspectorControlMetrics) -> some View {
        let current = viewModel.primaryPhoto?.edits.mlEnhance ?? MLEnhanceSettings()
        let analysis = viewModel.currentMLEnhanceAnalysis

        VStack(alignment: .leading, spacing: 5) {
            Divider().padding(.vertical, 2)

            // AI Photometric Auto-Recommendation Card
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Label("ML 光度建議", systemImage: "brain")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                    Button("套用建議") {
                        viewModel.applyMLAutoRecommendation()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                    .disabled(analysis == nil)

                    Button("重設") {
                        viewModel.resetMLEnhanceSettings()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }

                if let summary = analysis?.recommendation.diagnosisSummary ?? current.lastRecommendation?.diagnosisSummary,
                   !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.08)))

            // Partition Sliders + inline [遮罩] toggle buttons
            mlSliderWithMaskButton(title: "皮膚", value: mlEnhanceBinding(\.skinRefine), range: 0...1, step: 0.02, format: "%.2f", defaultValue: 0, gradient: [.gray.opacity(0.4), .pink], maskMode: .p1Skin, metrics: metrics)
            mlSliderWithMaskButton(title: "主體", value: mlEnhanceBinding(\.subjectRelativeEV), range: -1.0...1.0, step: 0.05, format: "%+.2f", defaultValue: 0, gradient: [.black, .gray, .orange], maskMode: .p2Subject, metrics: metrics)
            mlSliderWithMaskButton(title: "天空", value: mlEnhanceBinding(\.skyBoost), range: 0...1, step: 0.02, format: "%.2f", defaultValue: 0, gradient: [.gray.opacity(0.4), .blue], maskMode: .p3SkyFinal, metrics: metrics)
            mlSliderWithMaskButton(title: "植栽", value: mlEnhanceBinding(\.foliageBoost), range: 0...1, step: 0.02, format: "%.2f", defaultValue: 0, gradient: [.gray.opacity(0.4), .green], maskMode: .p3FoliageFinal, metrics: metrics)
            mlSliderWithMaskButton(title: "背景", value: mlEnhanceBinding(\.backgroundDim), range: 0...1, step: 0.02, format: "%.2f", defaultValue: 0, gradient: [.gray.opacity(0.4), .purple], maskMode: .p4Background, metrics: metrics)

            GradientEditSlider(
                title: "彩度",
                value: mlEnhanceBinding(\.landscapeVibrance),
                range: -0.5...1.0,
                step: 0.02,
                format: "%+.2f",
                defaultValue: 0.0,
                gradient: [.gray, .teal, .orange],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            .help("調整非皮膚區域的環境彩度（自動受 70% P1 皮膚遮罩保護，無獨立遮罩）")
            GradientEditSlider(
                title: "LUT",
                value: mlEnhanceBinding(\.lutStrength),
                range: 0.0...1.2,
                step: 0.02,
                format: "%.2f",
                defaultValue: 1.0,
                gradient: [.gray.opacity(0.4), .accentColor],
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            .help("控制 P3 天空與草地語意 3D LUT 的總強度倍率（無獨立遮罩）")

            // Quality Section (ordered: Denoise -> Grading -> Sharpen)
            VStack(alignment: .leading, spacing: 3) {
                Text("畫質（先降噪 → 調色 → 最後銳化）")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                GradientEditSlider(
                    title: "降噪",
                    value: mlEnhanceBinding(\.denoiseStrength),
                    range: 0.0...0.45,
                    step: 0.01,
                    format: "%.2f",
                    defaultValue: 0.0,
                    gradient: [.gray.opacity(0.4), .mint],
                    compact: true,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
                GradientEditSlider(
                    title: "銳利",
                    value: mlEnhanceBinding(\.sharpenStrength),
                    range: 0.0...1.0,
                    step: 0.02,
                    format: "%.2f",
                    defaultValue: 0.25,
                    gradient: [.gray.opacity(0.4), .white],
                    compact: true,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
            }

            // 3-Stage Rerun Row
            HStack(spacing: 4) {
                Button("完整重跑") { viewModel.activateOrRerunMLEnhance(mode: .full, forceRerun: true) }
                    .controlSize(.mini).buttonStyle(.borderedProminent)
                Button("調色重跑") { viewModel.activateOrRerunMLEnhance(mode: .gradingOnly, forceRerun: true) }
                    .controlSize(.mini).buttonStyle(.bordered)
                Button("後製重跑") { viewModel.activateOrRerunMLEnhance(mode: .postOnly, forceRerun: true) }
                    .controlSize(.mini).buttonStyle(.bordered)
            }
            .disabled(viewModel.isRunningMLEnhance)

            // Collapsible Debug Diagnostics Panel
            DisclosureGroup("Debug 診斷面板") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("疊加在原圖上檢視 (關=純黑白)", isOn: mlEnhanceBinding(\.overlayOnOriginal))
                        .font(.system(size: 10))
                        .controlSize(.mini)
                    Toggle("P3 風景遮罩扣除 P2 主體", isOn: mlEnhanceBinding(\.subtractSubjectFromLandscape))
                        .font(.system(size: 10))
                        .controlSize(.mini)

                    if viewModel.mlEnhanceOverlay != .none {
                        HStack(spacing: 6) {
                            Text("正在檢視：\(viewModel.mlEnhanceOverlay.displayName)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Button("關閉檢視") {
                                viewModel.mlEnhanceOverlay = .none
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    }

                    Text("管線階段對照")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        ForEach(MLEnhanceDebugOverlay.stageCases) { stage in
                            let isSelected = viewModel.mlEnhanceOverlay == stage
                            Button {
                                viewModel.mlEnhanceOverlay = stage
                            } label: {
                                Text(stage.shortTitle)
                                    .font(.system(size: 9, weight: isSelected ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                            .tint(isSelected ? .accentColor : .secondary)
                        }
                    }

                    if let analysis {
                        Text("各層遮罩預覽（點擊切換主畫面）")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)

                        let maskColumns = [
                            GridItem(.flexible(), spacing: 5),
                            GridItem(.flexible(), spacing: 5)
                        ]
                        LazyVGrid(columns: maskColumns, spacing: 5) {
                            ForEach(MLEnhanceDebugOverlay.maskCases) { mode in
                                let isSelected = viewModel.mlEnhanceOverlay == mode
                                let thumb = MLEnhanceEngine.shared.renderDebugThumbnail(for: mode, analysis: analysis)
                                Button {
                                    viewModel.mlEnhanceOverlay = isSelected ? .none : mode
                                } label: {
                                    VStack(spacing: 3) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 4)
                                                .fill(Color(white: 0.12))
                                            if let thumb {
                                                Image(nsImage: thumb)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fit)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            } else {
                                                Text("無")
                                                    .font(.system(size: 9.5))
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        .frame(height: 56)

                                        Text(mode.shortTitle)
                                            .font(.system(size: 9, weight: isSelected ? .semibold : .regular))
                                            .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                            .lineLimit(1)
                                    }
                                    .padding(4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: isSelected ? 1.5 : 0.75)
                                    )
                                }
                                .buttonStyle(.plain)
                                .help("點擊切換主畫面顯示「\(mode.displayName)」")
                            }
                        }

                        if analysis.landscapeAutoGuarded {
                            Text("P2 風景自動保護已觸發 (無人臉且覆蓋 > 55%)")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.orange)
                        }
                        if !analysis.coverageStats.isEmpty {
                            Text(analysis.coverageStats.sorted(by: { $0.key < $1.key }).map {
                                String(format: "%@ %.0f%%", $0.key, $0.value)
                            }.joined(separator: " · "))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        }
                        ForEach(analysis.timingLogs, id: \.self) { log in
                            Text(log)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.top, 2)
            }
            .font(.system(size: 10, weight: .medium))
        }
    }

    private func mlSliderWithMaskButton(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: String,
        defaultValue: Double,
        gradient: [Color],
        maskMode: MLEnhanceDebugOverlay,
        metrics: InspectorControlMetrics
    ) -> some View {
        let isOverlayActive = viewModel.mlEnhanceOverlay == maskMode
        return HStack(spacing: 4) {
            GradientEditSlider(
                title: title,
                value: value,
                range: range,
                step: step,
                format: format,
                defaultValue: defaultValue,
                gradient: gradient,
                compact: true,
                sliderBarHeight: metrics.sliderBarHeight,
                sliderKnobSize: metrics.sliderKnobSize
            )
            Button {
                viewModel.mlEnhanceOverlay = isOverlayActive ? .none : maskMode
            } label: {
                Text("遮罩")
                    .font(.system(size: 9, weight: isOverlayActive ? .semibold : .regular))
            }
            .controlSize(.mini)
            .buttonStyle(.bordered)
            .tint(isOverlayActive ? .accentColor : .secondary)
        }
    }

    private func mlEnhanceBinding<V>(_ keyPath: WritableKeyPath<MLEnhanceSettings, V>) -> Binding<V> {
        Binding(
            get: { (viewModel.primaryPhoto?.edits.mlEnhance ?? MLEnhanceSettings())[keyPath: keyPath] },
            set: { newValue in
                viewModel.updatePrimaryEdits(label: "ML 修圖") { edits in
                    edits.mlEnhance.enabled = true
                    edits.mlEnhance[keyPath: keyPath] = newValue
                }
            }
        )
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

            Divider().padding(.vertical, 2)

            // LR-style Color Mixer (8 color bands)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("色彩混合器")
                        .font(.system(size: compact ? 10 : 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(selectedMixerBand.displayName)
                        .font(.system(size: compact ? 10 : 11, weight: .medium))
                        .foregroundStyle(.primary)
                }
                HStack(spacing: 6) {
                    ForEach(HSLColorBand.allCases, id: \.self) { band in
                        let isSelected = selectedMixerBand == band
                        Button {
                            selectedMixerBand = band
                        } label: {
                            Circle()
                                .fill(mixerSwiftUIColor(for: band))
                                .frame(width: 14, height: 14)
                                .overlay(
                                    Circle()
                                        .stroke(isSelected ? Color.white : Color.clear, lineWidth: 2)
                                )
                                .overlay(
                                    Circle()
                                        .fill(isSelected ? Color.white : Color.clear)
                                        .frame(width: 4, height: 4)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(band.displayName)
                    }
                }
                GradientEditSlider(
                    title: "色相",
                    value: mixerBinding(for: selectedMixerBand, keyPath: \.hue),
                    range: -1.0...1.0,
                    step: 0.02,
                    gradient: [.cyan, mixerSwiftUIColor(for: selectedMixerBand), .purple],
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
                GradientEditSlider(
                    title: "飽和",
                    value: mixerBinding(for: selectedMixerBand, keyPath: \.saturation),
                    range: -1.0...1.0,
                    step: 0.02,
                    gradient: [.gray, mixerSwiftUIColor(for: selectedMixerBand)],
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
                GradientEditSlider(
                    title: "明度",
                    value: mixerBinding(for: selectedMixerBand, keyPath: \.luminance),
                    range: -1.0...1.0,
                    step: 0.02,
                    gradient: [.black, mixerSwiftUIColor(for: selectedMixerBand), .white],
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize
                )
            }
        }
    }


    private func mixerSwiftUIColor(for band: HSLColorBand) -> Color {
        switch band {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .aqua: return .cyan
        case .blue: return .blue
        case .purple: return .purple
        case .magenta: return .pink
        }
    }

    private func mixerBinding(for band: HSLColorBand, keyPath: WritableKeyPath<HSLChannelAdjustment, Double>) -> Binding<Double> {
        Binding(
            get: {
                viewModel.primaryPhoto?.edits.colorMixer[band]?[keyPath: keyPath] ?? 0.0
            },
            set: { newValue in
                viewModel.updatePrimaryEdits(label: "色彩混合器 \(band.displayName)") { edits in
                    var adj = edits.colorMixer[band] ?? HSLChannelAdjustment()
                    adj[keyPath: keyPath] = newValue
                    if adj.isZero {
                        edits.colorMixer.removeValue(forKey: band)
                    } else {
                        edits.colorMixer[band] = adj
                    }
                }
            }
        )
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
                GradientEditSlider(
                    title: "旋轉",
                    value: binding(\.rotationDegrees),
                    range: -45...45,
                    step: 0.2,
                    format: "%.1f°",
                    compact: compact,
                    sliderBarHeight: metrics.sliderBarHeight,
                    sliderKnobSize: metrics.sliderKnobSize,
                    onEditingChanged: { editing in
                        viewModel.setRotatingGeometry(editing)
                    }
                )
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
    var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var isDragging: Bool = false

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
                            if !isDragging {
                                isDragging = true
                                onEditingChanged?(true)
                            }
                            let ratio = max(0, min(1, drag.location.x / w))
                            let raw = range.lowerBound + Double(ratio) * span
                            let stepped = (raw / step).rounded() * step
                            value = max(range.lowerBound, min(range.upperBound, stepped))
                        }
                        .onEnded { _ in
                            if isDragging {
                                isDragging = false
                                onEditingChanged?(false)
                            }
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
    @State private var targetStyleName: String = "強化"
    @State private var editableParams: EditParameters = EditParameters()

    private let styleNames = ["強化", "現實", "黑白", "自訂"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("風格編輯器")
                    .font(.headline)
                Spacer()
                Picker("目標風格", selection: $targetStyleName) {
                    ForEach(styleNames, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            // Sliders + direct numeric input
            ScrollView {
                VStack(spacing: 6) {
                    styleNumericRow(title: "曝光", value: $editableParams.exposure, range: -3.0...3.0, format: "%.2f")
                    styleNumericRow(title: "對比", value: $editableParams.contrast, range: -1.0...1.0, format: "%.2f")
                    styleNumericRow(title: "亮部", value: $editableParams.highlights, range: -1.0...1.0, format: "%.2f")
                    styleNumericRow(title: "暗部", value: $editableParams.shadows, range: -1.0...1.0, format: "%.2f")
                    styleNumericRow(title: "色溫", value: $editableParams.temperatureShift, range: -2000...2000, format: "%.0f")
                    styleNumericRow(title: "色調", value: $editableParams.tintShift, range: -150...150, format: "%.0f")
                    styleNumericRow(title: "鮮豔", value: $editableParams.vibrance, range: -1.0...1.0, format: "%.2f")
                    styleNumericRow(title: "飽和", value: $editableParams.saturation, range: -1.0...1.0, format: "%.2f")
                }
                .padding(.vertical, 4)
            }
            .frame(height: 200)

            DisclosureGroup("進階 JSON 參數（已複製到剪貼簿）") {
                TextEditor(text: $jsonText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
            }

            HStack {
                Button("從目前照片截取參數") {
                    if let data = jsonText.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(EditParameters.self, from: data) {
                        editableParams = decoded
                    }
                }
                Button("同步至 JSON") {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    if let data = try? encoder.encode(editableParams),
                       let str = String(data: data, encoding: .utf8) {
                        jsonText = str
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(str, forType: .string)
                    }
                }
                Spacer()
                Button("關閉") { dismiss() }
                Button("套用到目前照片") {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    if let data = try? encoder.encode(editableParams),
                       let str = String(data: data, encoding: .utf8) {
                        onApplyJSON(str)
                    } else {
                        onApplyJSON(jsonText)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 560, height: 480)
        .onAppear {
            if let data = jsonText.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(EditParameters.self, from: data) {
                editableParams = decoded
            }
        }
    }


    private func styleNumericRow(title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 42, alignment: .leading)
            Slider(value: value, in: range)
            TextField("", value: value, format: .number.precision(.fractionLength(2)))
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 68)
        }
    }
}

struct AbstractExperienceStyleSheet: View {
    @Bindable var viewModel: LibraryViewModel
    var onApplyToCurrent: () -> Void
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSlot: Int = 2
    @State private var styleNameInput: String = ""
    @State private var currentPhotoTarget: AbstractStyleTarget = AbstractStyleTarget()
    @State private var target: AbstractStyleTarget = AbstractStyleTarget.defaultTarget(
        forSlot: 2,
        learnedGlobal: VicPreferenceLearner.shared.abstractTarget(for: "global")
    )
    @State private var baseCopiedEdits: EditParameters? = nil
    @State private var baseCopiedTarget: AbstractStyleTarget? = nil
    @State private var currentPreviewNS: NSImage? = nil
    @State private var candidatePreviewNS: NSImage? = nil
    @State private var renderTask: Task<Void, Never>? = nil

    private let slotDefaults: [(slot: Int, label: String)] = [
        (2, "格3（預設：經驗）"),
        (3, "格4（預設：強化）"),
        (4, "格5（預設：現實）"),
        (5, "格6（預設：黑白）")
    ]

    private func closeEditor() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button {
                    closeEditor()
                } label: {
                    Label("返回修圖", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)

                Text("風格編輯器（雙欄參數 + 雙圖即時比較）")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("無風格、Apple 為系統基準不可編輯 · 可自訂並取代六宮格第 3~6 格")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Slot picker + Custom Style Name
            HStack(spacing: 12) {
                Picker("六宮格位置", selection: $selectedSlot) {
                    ForEach(slotDefaults, id: \.slot) { item in
                        let custom = VicPreferenceLearner.shared.customStyle(atSlot: item.slot)
                        Text(custom != nil ? "格\(item.slot + 1)：\(custom!.name)" : item.label)
                            .tag(item.slot)
                    }
                }
                .pickerStyle(.segmented)

                TextField("輸入自訂風格名稱（例如：日系通透）", text: $styleNameInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)

                Button("新增／覆寫此格") {
                    let trimmed = styleNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalName = trimmed.isEmpty ? "自訂\(selectedSlot - 1)" : trimmed
                    let custom = CustomAbstractStyle(name: finalName, slotIndex: selectedSlot, target: target)
                    VicPreferenceLearner.shared.upsertCustomStyle(custom)
                    viewModel.notifyCustomStylesChanged()
                    viewModel.applyCustomAbstractStyle(custom)
                }
                .buttonStyle(.borderedProminent)
            }

            // Two-column parameter panels: Left = Current Photo Target (Read-Only), Right = Editable Style Target
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("目前照片的視覺參數（現狀基準）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("複製到右側編輯 →") {
                            baseCopiedEdits = viewModel.primaryPhoto?.edits
                            baseCopiedTarget = currentPhotoTarget
                            target = currentPhotoTarget
                            refreshComparison()
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                    readOnlyAbstractRow(title: "目標亮度 (中位)", value: currentPhotoTarget.targetMedianLuma)
                    readOnlyAbstractRow(title: "目標對比跨度", value: currentPhotoTarget.targetContrastSpread)
                    readOnlyAbstractRow(title: "暗部層次 (p10)", value: currentPhotoTarget.targetShadowP10)
                    readOnlyAbstractRow(title: "高光收斂 (p95)", value: currentPhotoTarget.targetHighlightP95)
                    readOnlyAbstractRow(title: "色溫傾向 (暖/冷)", value: currentPhotoTarget.targetWarmthRB)
                    readOnlyAbstractRow(title: "目標色彩飽和度", value: currentPhotoTarget.targetMeanSaturation)
                    HStack {
                        Text("黑白單色模式")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(currentPhotoTarget.isMonochrome ? "開啟" : "關閉")
                            .font(.caption.monospacedDigit())
                    }
                    .frame(height: 20)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("可編輯風格參數（格\(selectedSlot + 1)）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        if VicPreferenceLearner.shared.customStyle(atSlot: selectedSlot) != nil {
                            Button("還原此格預設", role: .destructive) {
                                VicPreferenceLearner.shared.removeCustomStyle(atSlot: selectedSlot)
                                viewModel.notifyCustomStylesChanged()
                                loadSlotState(selectedSlot)
                                refreshComparison()
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                    }
                    abstractRow(title: "目標亮度 (中位)", value: $target.targetMedianLuma, range: 0.20...0.65)
                    abstractRow(title: "目標對比跨度", value: $target.targetContrastSpread, range: 0.25...0.85)
                    abstractRow(title: "暗部層次 (p10)", value: $target.targetShadowP10, range: 0.02...0.30)
                    abstractRow(title: "高光收斂 (p95)", value: $target.targetHighlightP95, range: 0.65...0.98)
                    abstractRow(title: "色溫傾向 (暖/冷)", value: $target.targetWarmthRB, range: -0.15...0.15)
                    abstractRow(title: "目標色彩飽和度", value: $target.targetMeanSaturation, range: 0.00...0.80)
                    Toggle("黑白單色模式（飽和度歸零）", isOn: $target.isMonochrome)
                        .font(.caption)
                        .controlSize(.small)
                        .onChange(of: target.isMonochrome) { _, isBW in
                            if isBW {
                                target.targetMeanSaturation = 0.0
                            } else if target.targetMeanSaturation < 0.05 {
                                target.targetMeanSaturation = 0.34
                            }
                        }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.07)))
                .frame(maxWidth: .infinity)
            }

            // Large side-by-side live photo comparison
            HStack(spacing: 14) {
                comparisonCard(title: "目前照片現狀", image: currentPreviewNS)
                comparisonCard(
                    title: "編輯後預覽（\(styleNameInput.isEmpty ? "格\(selectedSlot + 1)" : styleNameInput)）",
                    image: candidatePreviewNS
                )
            }
            .frame(minHeight: 340, maxHeight: .infinity)

            HStack {
                Button("重設所有經驗與自訂風格", role: .destructive) {
                    VicPreferenceLearner.shared.reset()
                    viewModel.notifyCustomStylesChanged()
                    loadSlotState(selectedSlot)
                    refreshComparison()
                }
                Spacer()
                Button("返回修圖") { closeEditor() }
                Button("儲存至經驗並套用到目前照片") {
                    VicPreferenceLearner.shared.updateGlobalAbstractTarget(target)
                    onApplyToCurrent()
                    closeEditor()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            loadSlotState(selectedSlot)
            refreshComparison()
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
        }
        .onChange(of: selectedSlot) { _, newSlot in
            baseCopiedEdits = nil
            baseCopiedTarget = nil
            loadSlotState(newSlot)
            refreshComparison()
        }
        .onChange(of: target) { _, _ in refreshComparison() }
    }

    private func loadSlotState(_ slot: Int) {
        if let custom = VicPreferenceLearner.shared.customStyle(atSlot: slot) {
            styleNameInput = custom.name
            target = custom.target
        } else {
            styleNameInput = ""
            target = AbstractStyleTarget.defaultTarget(
                forSlot: slot,
                learnedGlobal: VicPreferenceLearner.shared.abstractTarget(for: "global")
            )
        }
    }

    private func readOnlyAbstractRow(title: String, value: Double) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 112, alignment: .leading)
            ProgressView(value: min(1.0, max(0.0, (value + 0.15) / 1.15)))
                .tint(.secondary)
            Text(String(format: "%.2f", value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .frame(width: 56, alignment: .trailing)
        }
        .frame(height: 22)
    }

    private func comparisonCard(title: String, image: NSImage?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func refreshComparison() {
        guard let asset = viewModel.primaryPhoto, let catalog = viewModel.catalog else { return }
        let currentEdits = asset.edits
        let isHDR = viewModel.hdrPreviewEnabled
        let draftTarget = target
        let copiedEdits = baseCopiedEdits
        let copiedTarget = baseCopiedTarget

        renderTask?.cancel()
        renderTask = Task {
            try? await Task.sleep(for: .milliseconds(65))
            guard !Task.isCancelled else { return }
            let url = await catalog.fileURL(for: asset)
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> (NSImage?, NSImage?, AbstractStyleTarget) in
                let leftImg = ImagePipeline.shared.renderPreviewNSImage(
                    from: url,
                    edits: currentEdits,
                    maxLongEdge: 960
                )
                let currentCI = ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: currentEdits,
                    maxLongEdge: 512,
                    hdrEnabled: isHDR
                )
                let curStats = currentCI.map {
                    AdaptiveStyleEngine.analyze(linearImage: $0, url: url, metadata: nil, context: ImagePipeline.shared.context)
                } ?? .fallback(sourceKind: ImagePipeline.isRawURL(url) ? .linearRAW : .developedSDR)
                let measuredCurrent = AbstractStyleTarget(
                    targetMedianLuma: curStats.medianLuma,
                    targetContrastSpread: curStats.contrastSpread,
                    targetShadowP10: curStats.p10Luma,
                    targetHighlightP95: curStats.p95Luma,
                    targetWarmthRB: curStats.meanR - curStats.meanB,
                    targetMeanSaturation: curStats.meanSaturation,
                    isMonochrome: curStats.meanSaturation < 0.01 || currentEdits.selectedLook == .blackAndWhite,
                    sampleCount: 1
                )

                var rightEdits = currentEdits
                if let baseE = copiedEdits, let baseT = copiedTarget {
                    // Exact delta mode from copied photo: identical image when target == baseT!
                    rightEdits = baseE
                    let lumaRatio = max(0.06, draftTarget.targetMedianLuma) / max(0.06, baseT.targetMedianLuma)
                    rightEdits.exposure = max(-4.0, min(4.0, baseE.exposure + log2(lumaRatio)))
                    rightEdits.contrast = max(-1.0, min(1.0, baseE.contrast + (draftTarget.targetContrastSpread - baseT.targetContrastSpread) * 1.15))
                    rightEdits.highlights = max(-1.0, min(1.0, baseE.highlights + (baseT.targetHighlightP95 - draftTarget.targetHighlightP95) * 1.4))
                    rightEdits.shadows = max(-1.0, min(1.0, baseE.shadows + (baseT.targetShadowP10 - draftTarget.targetShadowP10) * 1.5))
                    rightEdits.temperatureShift = max(-2000, min(2000, baseE.temperatureShift + (draftTarget.targetWarmthRB - baseT.targetWarmthRB) * 2600.0))
                    if draftTarget.isMonochrome || draftTarget.targetMeanSaturation <= 0.01 {
                        rightEdits.saturation = -1.0
                        rightEdits.vibrance = 0.0
                        rightEdits.selectedLook = .blackAndWhite
                    } else {
                        let dSat = draftTarget.targetMeanSaturation - baseT.targetMeanSaturation
                        rightEdits.vibrance = max(-1.0, min(1.0, baseE.vibrance + dSat * 1.4))
                        rightEdits.saturation = max(-1.0, min(1.0, baseE.saturation + dSat * 1.2))
                    }
                } else {
                    let baseCI = ImagePipeline.shared.renderCIImage(
                        from: url,
                        edits: EditParameters(),
                        maxLongEdge: 512,
                        hdrEnabled: isHDR
                    )
                    let rawStats = baseCI.map {
                        AdaptiveStyleEngine.analyze(linearImage: $0, url: url, metadata: nil, context: ImagePipeline.shared.context)
                    } ?? .fallback(sourceKind: ImagePipeline.isRawURL(url) ? .linearRAW : .developedSDR)

                    let solved = VicPreferenceLearner.shared.synthesizeEdits(
                        for: rawStats,
                        target: draftTarget,
                        styleName: "預覽",
                        hdrEnabled: isHDR
                    )
                    rightEdits.exposure = solved.edits.exposure
                    rightEdits.contrast = solved.edits.contrast
                    rightEdits.highlights = solved.edits.highlights
                    rightEdits.shadows = solved.edits.shadows
                    rightEdits.whites = solved.edits.whites
                    rightEdits.blacks = solved.edits.blacks
                    rightEdits.temperatureShift = solved.edits.temperatureShift
                    rightEdits.tintShift = solved.edits.tintShift
                    rightEdits.vibrance = solved.edits.vibrance
                    rightEdits.saturation = solved.edits.saturation
                    rightEdits.selectedLook = solved.edits.selectedLook
                }

                let rightImg = ImagePipeline.shared.renderPreviewNSImage(
                    from: url,
                    edits: rightEdits,
                    maxLongEdge: 768
                )
                return (leftImg, rightImg, measuredCurrent)
            }.value
            guard !Task.isCancelled else { return }
            if let left = result.0 { self.currentPreviewNS = left }
            if let right = result.1 { self.candidatePreviewNS = right }
            self.currentPhotoTarget = result.2
        }
    }

    private func abstractRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 112, alignment: .leading)
            Slider(value: value, in: range)
            TextField("", value: value, format: .number.precision(.fractionLength(2)))
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 64)
        }
    }
}
