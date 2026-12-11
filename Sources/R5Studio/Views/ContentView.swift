import AppKit
import SwiftUI

public struct ContentView: View {
    @State private var viewModel = LibraryViewModel()
    @State private var showExportSheet = false

    public init() {}

    public var body: some View {
        NavigationSplitView {
            sidebarView
        } detail: {
            HSplitView {
                centerWorkspace
                if viewModel.showInspector {
                    DevelopInspectorView(viewModel: viewModel)
                }
            }
        }
        .navigationTitle("R5Studio \(AppInfo.displayVersion)")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    viewModel.undo()
                } label: {
                    Label("復原", systemImage: "arrow.uturn.backward")
                }
                .disabled(!viewModel.canUndo)
                .keyboardShortcut("z", modifiers: .command)

                Button {
                    viewModel.redo()
                } label: {
                    Label("重做", systemImage: "arrow.uturn.forward")
                }
                .disabled(!viewModel.canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift])

                Button {
                    viewModel.toggleBeforeAfter()
                } label: {
                    Label("原圖對比", systemImage: "eye")
                }
                .disabled(viewModel.primaryPhoto == nil)
                .help("切換修圖前／修圖後對比 (\\)")

                Button {
                    viewModel.applyAutoTone()
                } label: {
                    Label("自動調整", systemImage: "wand.and.stars")
                }
                .disabled(viewModel.primaryPhoto == nil)
                .keyboardShortcut("u", modifiers: .command)
                .help("自動調整曝光與色彩 (Cmd+U)")

                Button {
                    viewModel.isCropping.toggle()
                    viewModel.schedulePreviewRender()
                } label: {
                    Label("裁切", systemImage: "crop")
                }
                .disabled(viewModel.primaryPhoto == nil)
                .help("開啟／關閉互動式裁切框 (R)")

                Button {
                    viewModel.showSpatialGuides.toggle()
                } label: {
                    Label("參考線", systemImage: "grid")
                }
                .help("顯示垂直與水平校正參考線")

                Button {
                    viewModel.showReferenceSplit.toggle()
                } label: {
                    Label("參考對照", systemImage: "rectangle.split.2x1")
                }
                .help("雙欄顯示過往參考照片與目前編輯照片")

                Button {
                    viewModel.selectAllFiltered()
                } label: {
                    Label("全選", systemImage: "checklist")
                }

                Button {
                    viewModel.showFilmstrip.toggle()
                } label: {
                    Label("膠片列", systemImage: "film")
                }
                .help("顯示／隱藏下方縮圖列")

                Button {
                    viewModel.showInspector.toggle()
                } label: {
                    Label("編輯面板", systemImage: "sidebar.right")
                }
                .help("顯示／隱藏右側編輯面板")

                Button {
                    viewModel.debugModeEnabled.toggle()
                } label: {
                    Label("Debug", systemImage: "gauge.with.dots.needle.33percent")
                }
                .help("顯示／隱藏左側 GPU / CPU / NPU 效能監控面板")

                Button {
                    showExportSheet = true
                } label: {
                    Label("匯出 (\(viewModel.selectedPhotoIDs.count))", systemImage: "square.and.arrow.up")
                }
                .disabled(viewModel.selectedPhotoIDs.isEmpty)
                .keyboardShortcut("e", modifiers: .command)
            }
        }
        .sheet(isPresented: $showExportSheet) {
            ExportSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showImportSheet) {
            ImportSheetView(viewModel: viewModel)
        }
        .task {
            await viewModel.bootstrap()
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "012345rR\\")) { press in
            if let digit = Int(press.characters) {
                viewModel.setRating(digit)
                return .handled
            }
            if press.characters.lowercased() == "r" {
                viewModel.isCropping.toggle()
                viewModel.schedulePreviewRender()
                return .handled
            }
            if press.characters == "\\" {
                viewModel.toggleBeforeAfter()
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.leftArrow) {
            viewModel.selectPreviousPhoto()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            viewModel.selectNextPhoto()
            return .handled
        }
    }

    // MARK: - Left Sidebar

    private var sidebarView: some View {
        List {
            Section("記憶卡與匯入") {
                if viewModel.detectedCards.isEmpty {
                    HStack {
                        Text("未偵測到記憶卡")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                        Spacer()
                        Button {
                            viewModel.refreshMountedCards()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(viewModel.detectedCards, id: \.self) { cardURL in
                        Button {
                            viewModel.prepareImport(from: cardURL)
                        } label: {
                            Label("匯入 \(cardURL.lastPathComponent)", systemImage: "sdcard.fill")
                        }
                    }
                }

                Button {
                    pickImportFolder()
                } label: {
                    Label("從資料夾匯入...", systemImage: "folder.badge.plus")
                }
            }

            Section("星等篩選") {
                Picker("最低星等", selection: $viewModel.minimumRating) {
                    Text("全部照片").tag(0)
                    ForEach(1...5, id: \.self) { star in
                        Text("\(star) 顆星以上").tag(star)
                    }
                }
                .pickerStyle(.menu)
            }

            Section("AI 工具 (Apple Silicon)") {
                VStack(alignment: .leading, spacing: 8) {
                    aiToolButton(mode: .inpaint, title: "AI 去人物 / 移除", icon: "eraser")
                    if viewModel.activeAITool == .inpaint {
                        VStack(alignment: .leading, spacing: 6) {
                            GradientEditSlider(
                                title: "筆刷大小",
                                value: Binding(
                                    get: { Double(viewModel.aiMaskBrushSize) },
                                    set: { viewModel.aiMaskBrushSize = CGFloat($0) }
                                ),
                                range: 8...80,
                                step: 2,
                                format: "%.0f px",
                                defaultValue: 28
                            )
                            HStack(spacing: 6) {
                                Button("NPU 偵測人物") {
                                    viewModel.detectPersonWithNPU()
                                }
                                .controlSize(.mini)
                                Button("清除遮罩") {
                                    viewModel.aiMaskStrokes.removeAll()
                                    viewModel.aiMaskBox = nil
                                }
                                .controlSize(.mini)
                            }
                            Button("預覽 AI 移除") {
                                viewModel.applyAIInpaint()
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .disabled((viewModel.aiMaskStrokes.isEmpty && viewModel.aiMaskBox == nil) || viewModel.isRunningAITask)
                        }
                        .padding(.leading, 4)
                    }

                    aiToolButton(mode: .denoise, title: "AI 降噪", icon: "sparkles")
                    if viewModel.activeAITool == .denoise {
                        VStack(alignment: .leading, spacing: 6) {
                            GradientEditSlider(
                                title: "降噪強度",
                                value: $viewModel.aiDenoiseStrength,
                                range: 0.0...1.0,
                                step: 0.05,
                                defaultValue: 0.5
                            )
                            .onChange(of: viewModel.aiDenoiseStrength) { _, _ in
                                viewModel.applyAIDenoise()
                            }
                            Button("預覽 AI 降噪") {
                                viewModel.applyAIDenoise()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isRunningAITask || viewModel.primaryPhoto == nil)
                        }
                        .padding(.leading, 4)
                    }

                    aiToolButton(mode: .outpaint, title: "AI 擴圖", icon: "arrow.up.left.and.arrow.down.right")
                    if viewModel.activeAITool == .outpaint {
                        VStack(alignment: .leading, spacing: 6) {
                            Button("預覽 AI 擴圖 (+12%)") {
                                viewModel.applyAIOutpaint()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isRunningAITask || viewModel.primaryPhoto == nil)
                        }
                        .padding(.leading, 4)
                    }

                    aiToolButton(mode: .styleTransfer, title: "AI 風格轉換", icon: "paintpalette")
                    if viewModel.activeAITool == .styleTransfer {
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("大師風格", selection: $viewModel.selectedAIStyleLook) {
                                ForEach(MasterLook.allCases) { look in
                                    Text(look.rawValue).tag(look)
                                }
                            }
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .onChange(of: viewModel.selectedAIStyleLook) { _, _ in
                                viewModel.applyAIStyleTransfer()
                            }

                            Button("預覽 AI 風格轉換") {
                                viewModel.applyAIStyleTransfer()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isRunningAITask || viewModel.primaryPhoto == nil)
                        }
                        .padding(.leading, 4)
                    }

                    if viewModel.hasStagedAIEdits {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("已暫存：\(viewModel.stagedAIActionLabels.joined(separator: " + "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Button("確認套用") {
                                    viewModel.commitStagedAIEdits()
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)

                                Button("取消") {
                                    viewModel.cancelStagedAIEdits()
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(8)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }

                    Button("清除此照片 AI 效果") {
                        viewModel.resetAIEdits()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .disabled(viewModel.primaryPhoto == nil)

                    if viewModel.isRunningAITask, let progress = viewModel.aiProgress {
                        ProgressView(value: progress, total: 1.0) {
                            Text(viewModel.aiTaskLabel ?? "AI 處理中...")
                                .font(.caption2)
                        }
                        .padding(.top, 4)
                    }
                }
            }

            Section("拍攝日期 (~/Pictures/R5Studio)") {
                Button {
                    viewModel.selectedDateFolder = nil
                } label: {
                    HStack {
                        Label("所有日期", systemImage: "photo.on.rectangle")
                        Spacer()
                        Text("\(viewModel.photos.count)")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }
                .buttonStyle(.plain)
                .fontWeight(viewModel.selectedDateFolder == nil ? .semibold : .regular)

                ForEach(viewModel.dateFolders, id: \.self) { dateStr in
                    Button {
                        viewModel.selectedDateFolder = dateStr
                    } label: {
                        Label(dateStr, systemImage: "calendar")
                    }
                    .buttonStyle(.plain)
                    .fontWeight(viewModel.selectedDateFolder == dateStr ? .semibold : .regular)
                }
            }

            Section("圖庫快取與維護") {
                HStack {
                    Text(".r5studio 快取")
                        .font(.caption)
                    Spacer()
                    Text(String(format: "%.1f MB", viewModel.libraryCacheMB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let summary = viewModel.lastCleanupSummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(viewModel.isCleaningLibrary ? "清理中..." : "清理孤立快取") {
                    viewModel.runLibraryCleanup(silent: false)
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .disabled(viewModel.isCleaningLibrary || viewModel.catalog == nil)
            }

            Section("Debug 效能監控") {
                Toggle("顯示 GPU / CPU / NPU", isOn: $viewModel.debugModeEnabled)
                    .controlSize(.small)

                if viewModel.debugModeEnabled {
                    DebugMonitorPanel()
                }
            }

            Section {
                Text("R5Studio \(AppInfo.displayVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 210, idealWidth: 230)
    }

    @ViewBuilder
    private func aiToolButton(mode: AIToolMode, title: String, icon: String) -> some View {
        let isActive = viewModel.activeAITool == mode
        Button {
            viewModel.activeAITool = isActive ? .none : mode
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
        .fontWeight(isActive ? .semibold : .regular)
    }

    // MARK: - Center Canvas & Filmstrip

    private var centerWorkspace: some View {
        VStack(spacing: 0) {
            // Top Star Filter Bar
            HStack(spacing: 8) {
                Text("篩選星等：")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(0...5, id: \.self) { star in
                    Button {
                        viewModel.minimumRating = star
                    } label: {
                        Text(star == 0 ? "全部" : "★\(star)+")
                            .font(.caption.weight(viewModel.minimumRating == star ? .bold : .regular))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(viewModel.minimumRating == star ? Color.accentColor : Color.clear, in: Capsule())
                            .foregroundStyle(viewModel.minimumRating == star ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Text("顯示 \(viewModel.filteredPhotos.count) / \(viewModel.photos.count) 張")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            if let progress = viewModel.importProgress {
                ProgressView(
                    value: Double(progress.processedFiles),
                    total: Double(max(1, progress.totalFiles))
                ) {
                    Text("匯入中：\(progress.currentFileName) (\(progress.processedFiles)/\(progress.totalFiles))")
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }

            if viewModel.isRunningAITask, let aiProgress = viewModel.aiProgress {
                ProgressView(value: aiProgress, total: 1.0) {
                    HStack {
                        Text(viewModel.aiTaskLabel ?? "AI 運算中...")
                        Spacer()
                        Text("\(Int(aiProgress * 100))%")
                            .monospacedDigit()
                    }
                    .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }

            // Main Viewer
            ZStack {
                Color.black.opacity(0.92)

                if viewModel.showReferenceSplit {
                    HSplitView {
                        referencePane
                        activePhotoPane
                    }
                } else {
                    activePhotoPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // EXIF & Status Bar
            if let photo = viewModel.primaryPhoto {
                HStack(spacing: 14) {
                    Text(photo.cameraModel ?? "Canon EOS R5")
                        .fontWeight(.medium)
                    if let lens = photo.lensModel {
                        Text(lens).foregroundStyle(.secondary)
                    }
                    if let shutter = photo.shutterSpeed {
                        Text(shutter)
                    }
                    if let aperture = photo.aperture {
                        Text(String(format: "f/%.1f", aperture))
                    }
                    if let iso = photo.iso {
                        Text("ISO \(iso)")
                    }
                    Spacer()
                    if let msg = viewModel.statusMessage {
                        Text(msg)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar)
            }

            // Bottom Filmstrip
            if viewModel.showFilmstrip {
                filmstripView
            }
        }
        .frame(minWidth: 500)
    }

    @ViewBuilder
    private var activePhotoPane: some View {
        ZStack {
            if let ciImage = viewModel.previewCIImage {
                ZoomablePhotoCanvas(
                    ciImage: ciImage,
                    beforeCIImage: viewModel.beforeCIImage,
                    showBeforeAfter: viewModel.showBeforeAfter,
                    hdrEnabled: viewModel.hdrPreviewEnabled,
                    zoomScale: $viewModel.zoomScale,
                    panOffset: $viewModel.panOffset,
                    showSpatialGuides: $viewModel.showSpatialGuides,
                    isCropping: $viewModel.isCropping,
                    cropRect: Binding(
                        get: { viewModel.primaryPhoto?.edits.cropRect },
                        set: { newRect in
                            viewModel.updatePrimaryEdits { $0.cropRect = newRect }
                        }
                    ),
                    cropAspectRatio: viewModel.primaryPhoto?.edits.cropAspectRatio ?? .free,
                    activeAITool: viewModel.activeAITool,
                    aiMaskBrushSize: viewModel.aiMaskBrushSize,
                    aiMaskStrokes: $viewModel.aiMaskStrokes,
                    aiMaskBox: $viewModel.aiMaskBox,
                    onApplyGeometry: { rotDelta, perspVDelta, perspHDelta in
                        viewModel.updatePrimaryEdits { edits in
                            edits.rotationDegrees = max(-45, min(45, edits.rotationDegrees + rotDelta))
                            edits.perspectiveVertical = max(-1, min(1, edits.perspectiveVertical + perspVDelta))
                            edits.perspectiveHorizontal = max(-1, min(1, edits.perspectiveHorizontal + perspHDelta))
                        }
                    },
                    onCommitCrop: {
                        viewModel.schedulePreviewRender()
                    },
                    onZoomChanged: {
                        viewModel.scheduleHighResZoomRender()
                    }
                )
            } else if viewModel.photos.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("插入記憶卡或選擇資料夾匯入 Canon R5 RAW")
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var referencePane: some View {
        ZStack {
            if let refImg = viewModel.referenceImage {
                VStack(spacing: 4) {
                    Text("參考照片 (Reference)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    Image(nsImage: refImg)
                        .resizable()
                        .scaledToFit()
                        .allowedDynamicRange(viewModel.hdrPreviewEnabled ? .high : .standard)
                        .padding(8)
                }
            } else {
                Text("在下方縮圖列按右鍵「設為參考照片」\n即可在此對照調色")
                    .multilineTextAlignment(.center)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.85))
    }

    @State private var filmstripScrollPos = ScrollPosition(x: 0)
    @State private var filmstripOffsetX: CGFloat = 0
    @State private var filmstripContentWidth: CGFloat = 0
    @State private var filmstripVisibleWidth: CGFloat = 0

    private var filmstripView: some View {
        ZStack {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(viewModel.filteredPhotos) { photo in
                        FilmstripCell(
                            photo: photo,
                            thumbnailURL: thumbnailURL(for: photo),
                            isSelected: viewModel.selectedPhotoIDs.contains(photo.id),
                            isPrimary: viewModel.primaryPhotoID == photo.id,
                            isReference: viewModel.referencePhotoID == photo.id
                        )
                        .onTapGesture {
                            if NSEvent.modifierFlags.contains(.command) {
                                viewModel.toggleSelection(photo.id)
                            } else {
                                viewModel.selectSinglePhoto(photo.id)
                            }
                        }
                        .contextMenu {
                            Button("設為參考照片 (Reference)") {
                                viewModel.setAsReference(photo.id)
                            }
                            Divider()
                            ForEach(1...5, id: \.self) { star in
                                Button("標記 \(star) 顆星") {
                                    viewModel.selectSinglePhoto(photo.id)
                                    viewModel.setRating(star)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollPosition($filmstripScrollPos)
            .onScrollGeometryChange(for: [CGFloat].self) { geo in
                [geo.contentOffset.x, geo.contentSize.width, geo.containerSize.width]
            } action: { _, vals in
                if vals.count == 3 {
                    filmstripOffsetX = vals[0]
                    filmstripContentWidth = vals[1]
                    filmstripVisibleWidth = vals[2]
                }
            }

            // Convert vertical mouse wheel over filmstrip into native SwiftUI ScrollPosition updates (syncs scrollbar + thumbnails)
            HorizontalFilmstripScrollBridge { deltaY in
                let maxX = max(0, filmstripContentWidth - filmstripVisibleWidth)
                let nextX = max(0, min(maxX, filmstripOffsetX - deltaY))
                filmstripScrollPos.scrollTo(x: nextX)
            }
        }
        .frame(height: 124)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func thumbnailURL(for photo: PhotoAsset) -> URL {
        viewModel.libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("thumbnails", isDirectory: true)
            .appendingPathComponent("\(photo.id.uuidString).jpg")
    }

    private func pickImportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.prepareImport(from: url)
        }
    }
}

struct FilmstripCell: View {
    let photo: PhotoAsset
    let thumbnailURL: URL
    let isSelected: Bool
    let isPrimary: Bool
    let isReference: Bool

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if let nsImage = ThumbnailMemoryCache.shared.image(for: thumbnailURL) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 112, height: 76)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color.gray.opacity(0.25))
                        .frame(width: 112, height: 76)
                        .overlay {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                }

                if isReference {
                    Text("REF")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(isPrimary ? Color.accentColor : (isSelected ? Color.white.opacity(0.7) : Color.clear), lineWidth: isPrimary ? 2.5 : 1.5)
            )

            HStack(spacing: 1) {
                if photo.rating > 0 {
                    ForEach(1...photo.rating, id: \.self) { _ in
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.yellow)
                    }
                } else {
                    Text(photo.fileName)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 112, height: 14)
        }
    }
}

struct DebugMonitorPanel: View {
    private let monitor = SystemPerformanceMonitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("CPU (App)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f %%", monitor.cpuPercent))
                    .font(.caption2.monospacedDigit().bold())
            }
            ProgressView(value: min(1.0, monitor.cpuPercent / 100.0))
                .controlSize(.mini)

            HStack {
                Text("GPU (\(monitor.gpuName))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f %% • %.0f MB", monitor.gpuPercent, monitor.gpuAllocatedMB))
                    .font(.caption2.monospacedDigit().bold())
            }
            ProgressView(value: min(1.0, monitor.gpuPercent / 100.0))
                .tint(.green)
                .controlSize(.mini)

            HStack {
                Text("NPU (ANE)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f %% • %@", monitor.npuPercent, monitor.npuStatus))
                    .font(.caption2.monospacedDigit().bold())
                    .lineLimit(1)
            }
            ProgressView(value: min(1.0, monitor.npuPercent / 100.0))
                .tint(.purple)
                .controlSize(.mini)

            Divider()

            HStack {
                Text("記憶體 / 渲染耗時")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f MB • %.1f ms", monitor.memoryMB, monitor.lastRenderMs))
                    .font(.caption2.monospacedDigit())
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct HorizontalFilmstripScrollBridge: NSViewRepresentable {
    var onVerticalWheel: (CGFloat) -> Void

    func makeNSView(context: Context) -> HorizontalFilmstripScrollNSView {
        let view = HorizontalFilmstripScrollNSView()
        view.onVerticalWheel = onVerticalWheel
        return view
    }

    func updateNSView(_ nsView: HorizontalFilmstripScrollNSView, context: Context) {
        nsView.onVerticalWheel = onVerticalWheel
    }
}

final class HorizontalFilmstripScrollNSView: NSView {
    var onVerticalWheel: ((CGFloat) -> Void)?
    nonisolated(unsafe) private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let pt = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(pt) else { return event }

                if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
                    let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 22
                    self.onVerticalWheel?(delta)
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
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
