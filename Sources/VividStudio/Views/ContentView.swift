import AppKit
import SwiftUI

public struct ContentView: View {
    @Bindable var viewModel: LibraryViewModel
    @AppStorage("VividStudio.InspectorWidth") private var inspectorWidth: Double = 210.0
    @State private var sidebarHideTask: Task<Void, Never>?
    @State private var centerWorkspaceWidth: CGFloat = 700

    private var clampedInspectorWidth: CGFloat {
        CGFloat(min(360.0, max(180.0, inspectorWidth)))
    }

    private static let historyTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    public init(viewModel: LibraryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            if viewModel.isDualScreenMode {
                DualScreenControlWorkspace(
                    viewModel: viewModel,
                    filmstrip: { filmstripView }
                )
            } else {
                singleScreenWorkspace
            }
        }
        .background(
            WindowKeyboardShortcutMonitor(viewModel: viewModel)
                .allowsHitTesting(false)
        )
        .navigationTitle("")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    viewModel.undo()
                } label: {
                    Label(L("上一步", "Undo"), systemImage: "arrow.uturn.backward")
                }
                .help(L("上一步 (⌘Z)", "Undo (⌘Z)"))
                .disabled(!viewModel.canUndo)
                .keyboardShortcut("z", modifiers: .command)

                Button {
                    viewModel.redo()
                } label: {
                    Label(L("下一步", "Redo"), systemImage: "arrow.uturn.forward")
                }
                .help(L("下一步 (⇧⌘Z)", "Redo (⇧⌘Z)"))
                .disabled(!viewModel.canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift])

                Menu {
                    if let graph = viewModel.currentHistoryGraph {
                        let recentNodes = Array(graph.nodes.reversed().prefix(25))
                        ForEach(recentNodes) { node in
                            let isCurrent = (node.id == graph.currentNodeID)
                            Button {
                                viewModel.jumpToHistoryNode(node)
                            } label: {
                                Text("\(isCurrent ? "✓ " : "    ")\(node.label)  (\(Self.historyTimeFormatter.string(from: node.timestamp)))")
                            }
                        }
                    }
                } label: {
                    Label(L("歷史紀錄", "History"), systemImage: "clock.arrow.circlepath")
                }
                .help(L("修圖歷史步驟", "Edit History Steps"))
                .disabled(viewModel.currentHistoryGraph == nil)

                Button {
                    viewModel.promptImportFromFolder()
                } label: {
                    Label(L("輸入", "Import"), systemImage: "square.and.arrow.down")
                }
                .help(L("從資料夾輸入照片", "Import Photos from Folder"))
                .disabled(viewModel.isScanningImport || viewModel.isImporting)

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.showSidebar.toggle()
                        viewModel.sidebarPinned = viewModel.showSidebar
                    }
                } label: {
                    Label(
                        L("資料夾", "Folders"),
                        systemImage: viewModel.showSidebar ? "folder.fill" : "folder"
                    )
                }
                .tint(viewModel.showSidebar ? .accentColor : nil)
                .help(viewModel.showSidebar ? L("收合左側圖庫欄", "Hide Library Sidebar") : L("顯示左側圖庫欄", "Show Library Sidebar"))
            }

            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    ToolbarStarFilterView(viewModel: viewModel)
                    if viewModel.similarPhotoIDs != nil {
                        Button {
                            viewModel.clearSimilarFilter()
                        } label: {
                            Label(L("清除相似篩選", "Clear Similar"), systemImage: "xmark.circle.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.accentColor)
                    }
                    if viewModel.debugModeEnabled {
                        ToolbarPerfMonitorView()
                    }
                }
            }

            ToolbarItemGroup(placement: .primaryAction) {
                let isDevelop = (viewModel.rightPanelMode == .develop)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.toggleDevelopPanel()
                    }
                } label: {
                    Label(L("調整", "Adjustments"), systemImage: "slider.horizontal.3")
                }
                .tint(isDevelop ? .accentColor : nil)
                .help(isDevelop ? L("隱藏右側調整面板", "Hide Adjustments Panel") : L("顯示右側調整面板", "Show Adjustments Panel"))

                let isHealing = (viewModel.rightPanelMode == .healingBrush)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.toggleHealingBrushTool()
                    }
                } label: {
                    Label(
                        L("修復筆刷", "Healing Brush"),
                        systemImage: isHealing ? "bandage.fill" : "bandage"
                    )
                }
                .tint(isHealing ? .teal : nil)
                .disabled(viewModel.primaryPhoto == nil)
                .help(isHealing ? L("結束修復筆刷並收合右側面板", "Finish Healing Brush & Collapse Panel") : L("啟用修復筆刷並開啟右側面板 (J)", "Enable Healing Brush & Open Panel (J)"))

                Button {
                    viewModel.showExportSheet = true
                } label: {
                    Label(L("輸出 (\(viewModel.selectedPhotoIDs.count))", "Export (\(viewModel.selectedPhotoIDs.count))"), systemImage: "square.and.arrow.up")
                }
                .help(L("輸出所選照片 (⌘E)", "Export Selected Photos (⌘E)"))
                .disabled(viewModel.selectedPhotoIDs.isEmpty)
                .keyboardShortcut("e", modifiers: .command)
            }
        }
        .sheet(isPresented: $viewModel.showExportSheet) {
            ExportSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showImportSheet) {
            ImportSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showSD15DebugSheet) {
            if let snap = viewModel.flux2DebugSnapshot {
                Flux2DebugInspectorSheet(snapshot: snap)
            } else {
                VStack(spacing: 12) {
                    Text(L("尚無 FLUX.2 生成紀錄", "No FLUX.2 generation snapshot yet"))
                        .font(.headline)
                    Text(L("請先使用 FLUX.2 生成筆刷塗抹或 SAM 點選完成一次生成後，再開啟 Debug 檢視。", "Run FLUX.2-klein-4B once to inspect pipeline stages."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(L("關閉", "Close")) {
                        viewModel.showSD15DebugSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .frame(width: 360)
            }
        }
        .sheet(isPresented: $viewModel.showQwenDebugSheet) {
            if let snap = viewModel.qwenDebugSnapshot {
                QwenDebugInspectorSheet(snapshot: snap)
            } else {
                VStack(spacing: 12) {
                    Text(L("尚無 Qwen 生成紀錄", "No Qwen-Image generation snapshot yet"))
                        .font(.headline)
                    Text(L("請先使用 Qwen 生成筆刷塗抹並完成一次生成後，再開啟 Debug 檢視。", "Run Qwen-Image inpainting once to inspect pipeline stages."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(L("關閉", "Close")) {
                        viewModel.showQwenDebugSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .frame(width: 360)
            }
        }
        .alert(
            "偵測到重複照片",
            isPresented: $viewModel.showDuplicateAlert,
            presenting: viewModel.duplicateScanReport
        ) { _ in
            Button("自動排除重複（移至垃圾桶，保留較大檔）", role: .destructive) {
                viewModel.confirmResolveDuplicates()
            }
            Button("取消", role: .cancel) {
                viewModel.duplicateScanReport = nil
            }
        } message: { report in
            let mb = Double(report.reclaimableBytes) / (1024.0 * 1024.0)
            let sampleNames = report.groups
                .flatMap { $0.duplicates.map(\.asset.fileName) }
                .prefix(3)
                .joined(separator: "、")
            let suffix = report.duplicateCount > 3 ? " 等" : ""
            Text(String(
                format: "在 %d 張照片中共發現 %d 組重複（共 %d 張冗餘檔案，例如：%@%@）。\n\n自動排除將保留每組中檔案最大的照片，並將較小或重複副本移至垃圾桶，預計可釋放 %.1f MB 空間。",
                report.totalScanned,
                report.groups.count,
                report.duplicateCount,
                sampleNames,
                suffix,
                mb
            ))
        }
        .alert(
            L("確定要清空垃圾桶？", "Empty Trash?"),
            isPresented: $viewModel.showEmptyTrashAlert
        ) {
            Button(
                L("永久刪除 (\(viewModel.trashedPhotos.count) 張)", "Permanently Delete (\(viewModel.trashedPhotos.count))"),
                role: .destructive
            ) {
                viewModel.emptyTrash()
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(String(
                format: L(
                    "將永久刪除垃圾桶中的 %d 張照片與相關快取（約 %.1f MB），此操作無法復原。",
                    "This will permanently delete %d photo(s) and related caches (about %.1f MB). This action cannot be undone."
                ),
                viewModel.trashedPhotos.count,
                viewModel.trashedSizeMB
            ))
        }
        .overlay {
            if let mlState = viewModel.mlEnhanceProgress {
                MLEnhanceLiveProgressOverlay(
                    state: mlState,
                    onCancel: { viewModel.cancelMLEnhance() }
                )
            } else if let modalTitle = viewModel.mlModalTaskTitle {
                MLModelProgressModalOverlay(
                    title: modalTitle,
                    detail: viewModel.mlModalDetail,
                    progress: viewModel.mlModalProgress,
                    onCancel: { viewModel.cancelMLModalTask() }
                )
            }
        }
        .task {
            await viewModel.bootstrap()
        }
        .onChange(of: viewModel.showSidebar) { _, isShown in
            if !isShown {
                viewModel.sidebarPinned = false
            }
        }
        .onChange(of: viewModel.isDualScreenMode) { _, isDual in
            DualScreenWindowController.shared.sync(isDualScreenMode: isDual, viewModel: viewModel)
        }
        .onDisappear {
            if viewModel.isDualScreenMode {
                DualScreenWindowController.shared.close()
            }
        }
    }

    private var singleScreenWorkspace: some View {
        ZStack {
            // Base HStack: right panel is pinned so the photo recedes cleanly when opened;
            // left sidebar remains a floating overlay so browsing folders never shrinks the photo.
            HStack(spacing: 0) {
                centerWorkspace
                    .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)

                if viewModel.rightPanelMode != .none {
                    InspectorResizeHandle(width: $inspectorWidth, minWidth: 180.0, maxWidth: 360.0)
                    Divider()
                    Group {
                        switch viewModel.rightPanelMode {
                        case .develop:
                            DevelopInspectorView(viewModel: viewModel)
                        case .healingBrush:
                            rightHealingBrushPanel
                        case .none:
                            EmptyView()
                        }
                    }
                    .frame(width: clampedInspectorWidth)
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                EdgeCollapseBar(
                    edge: .left,
                    isExpanded: $viewModel.showSidebar,
                    tooltip: viewModel.showSidebar ? L("收合左側面板", "Collapse Sidebar") : L("展開左側面板（移至邊緣可自動顯示）", "Expand Sidebar (Hover edge to auto-show)")
                )
                .onHover { hovering in
                    if hovering {
                        sidebarHideTask?.cancel()
                        if !viewModel.showSidebar {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                viewModel.showSidebar = true
                            }
                        }
                    } else if viewModel.showSidebar && !viewModel.sidebarPinned {
                        scheduleSidebarAutoHide()
                    }
                }
                Spacer()
            }
            .zIndex(10)

            if viewModel.showSidebar {
                HStack(spacing: 0) {
                    sidebarView
                    Divider()
                    Spacer(minLength: 0)
                }
                .background(
                    HStack(spacing: 0) {
                        Color(nsColor: .windowBackgroundColor).opacity(0.96)
                            .frame(width: 230)
                        Spacer(minLength: 0)
                    }
                )
                .shadow(color: .black.opacity(0.28), radius: 12, x: 4, y: 0)
                .transition(.move(edge: .leading).combined(with: .opacity))
                .onHover { hovering in
                    if hovering {
                        sidebarHideTask?.cancel()
                    } else if !viewModel.sidebarPinned {
                        scheduleSidebarAutoHide()
                    }
                }
                .zIndex(20)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: viewModel.showSidebar)
        .animation(.easeInOut(duration: 0.16), value: viewModel.rightPanelMode)
    }

    private func scheduleSidebarAutoHide() {
        sidebarHideTask?.cancel()
        sidebarHideTask = Task {
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            if !viewModel.sidebarPinned {
                withAnimation(.easeInOut(duration: 0.16)) {
                    viewModel.showSidebar = false
                }
            }
        }
    }

    // MARK: - Left Sidebar

    private var sidebarView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L("圖庫瀏覽", "Library"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    sidebarHideTask?.cancel()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.sidebarPinned.toggle()
                        if viewModel.sidebarPinned {
                            viewModel.showSidebar = true
                        }
                    }
                } label: {
                    Image(systemName: viewModel.sidebarPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11))
                        .foregroundStyle(viewModel.sidebarPinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(viewModel.sidebarPinned ? L("取消釘選（恢復自動隱藏）", "Unpin Sidebar (Auto-Hide)") : L("釘選左側面板", "Pin Sidebar Open"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(L("搜尋檔名或說明...", "Search filename or caption..."), text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !viewModel.searchQuery.isEmpty {
                    Text("\(viewModel.filteredPhotos.count)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L("清除搜尋", "Clear Search"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 0.75)
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            List {
                if !viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section(L("搜尋結果 (\(viewModel.filteredPhotos.count))", "Search Results (\(viewModel.filteredPhotos.count))")) {
                        if viewModel.filteredPhotos.isEmpty {
                            Text(L("找不到符合的檔案", "No matching files"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(viewModel.filteredPhotos.prefix(80)) { photo in
                                Button {
                                    viewModel.selectSinglePhoto(photo.id)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "photo")
                                            .font(.system(size: 10))
                                            .foregroundStyle(viewModel.primaryPhotoID == photo.id ? Color.accentColor : .secondary)
                                        Text(photo.fileName)
                                            .font(.system(size: 11.5))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)
                                .fontWeight(viewModel.primaryPhotoID == photo.id ? .semibold : .regular)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        viewModel.selectDateScope(nil)
                    } label: {
                        HStack {
                            Label(L("全部 (所有日期)", "All Dates"), systemImage: "photo.on.rectangle")
                            Spacer()
                            Text("\(viewModel.activePhotoCount)")
                                .foregroundStyle(.secondary)
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .buttonStyle(.plain)
                    .fontWeight(!viewModel.viewingTrash && viewModel.selectedDateFolder == nil ? .semibold : .regular)

                    ForEach(viewModel.dateFolders, id: \.self) { dateStr in
                        Button {
                            viewModel.selectDateScope(dateStr)
                        } label: {
                            HStack {
                                Label(dateStr, systemImage: "calendar")
                                Spacer()
                                Text("\(viewModel.datePhotoCounts[dateStr, default: 0])")
                                    .foregroundStyle(.secondary)
                                    .font(.caption.monospacedDigit())
                            }
                        }
                        .buttonStyle(.plain)
                        .fontWeight(!viewModel.viewingTrash && viewModel.selectedDateFolder == dateStr ? .semibold : .regular)
                    }
                } header: {
                    HStack {
                        Text(L("拍攝日期", "Capture Date"))
                        Spacer()
                        Text(viewModel.activeScopeLabel)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section(L("垃圾桶", "Trash")) {
                    Button {
                        viewModel.enterTrashView()
                    } label: {
                        HStack {
                            Label(
                                L("垃圾桶", "Trash"),
                                systemImage: viewModel.trashedPhotos.isEmpty ? "trash" : "trash.fill"
                            )
                            Spacer()
                            if !viewModel.trashedPhotos.isEmpty {
                                Text(String(format: "%d (%.1f MB)", viewModel.trashedPhotos.count, viewModel.trashedSizeMB))
                                    .foregroundStyle(.secondary)
                                    .font(.caption.monospacedDigit())
                            } else {
                                Text("0")
                                    .foregroundStyle(.secondary)
                                    .font(.caption.monospacedDigit())
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .fontWeight(viewModel.viewingTrash ? .semibold : .regular)

                    if viewModel.viewingTrash || !viewModel.trashedPhotos.isEmpty {
                        HStack(spacing: 6) {
                            if viewModel.viewingTrash && !viewModel.selectedPhotoIDs.isEmpty {
                                Button(L("復原所選", "Restore Selected")) {
                                    viewModel.restoreFromTrash()
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                            if !viewModel.trashedPhotos.isEmpty {
                                Button(L("清空垃圾桶", "Empty Trash"), role: .destructive) {
                                    viewModel.showEmptyTrashAlert = true
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                Section(L("相似照片與智慧篩選", "Similar Photos")) {
                    HStack(spacing: 6) {
                        Button {
                            viewModel.findSimilarPhotos()
                        } label: {
                            Label(
                                viewModel.isSearchingSimilar ? L("搜尋中...", "Searching...") : L("找相似", "Find Similar"),
                                systemImage: "sparkles.rectangle.stack"
                            )
                            .font(.caption)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(viewModel.primaryPhoto == nil || viewModel.isSearchingSimilar)

                        if viewModel.similarPhotoIDs != nil {
                            Button {
                                viewModel.clearSimilarFilter()
                            } label: {
                                Label(L("清除相似篩選", "Clear"), systemImage: "xmark.circle.fill")
                                    .font(.caption)
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }

                Section {
                    Text("VividStudio \(AppInfo.displayVersion)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.sidebar)
        }
        .frame(minWidth: 210, idealWidth: 230, maxWidth: 260)
    }

    // MARK: - Center Canvas & Filmstrip

    private var centerWorkspace: some View {
        VStack(spacing: 0) {
            if (viewModel.activeAITool != .none && viewModel.activeAITool != .healingBrush) || viewModel.hasStagedAIEdits {
                ActiveAIToolStrip(viewModel: viewModel)
                Divider()
            }

            if let progress = viewModel.importProgress {
                HStack(spacing: 12) {
                    ProgressView(
                        value: Double(progress.processedFiles),
                        total: Double(max(1, progress.totalFiles))
                    ) {
                        HStack(spacing: 6) {
                            Text("匯入中：\(progress.currentFileName) (\(progress.processedFiles)/\(progress.totalFiles))")
                                .font(.caption)
                            if let eta = progress.estimatedRemainingSeconds, eta >= 0.5 {
                                Text("· \(Self.formatImportETA(eta))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button("取消") {
                        viewModel.cancelImport()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }

            // Main Viewer
            ZStack {
                (viewModel.hdrPreviewEnabled
                    ? Color.black
                    : Color(red: 0.14, green: 0.14, blue: 0.15))

                if viewModel.showReferenceSplit {
                    HSplitView {
                        referencePane
                        activePhotoPane
                    }
                } else {
                    activePhotoPane
                }
            }
            .overlay(alignment: .topTrailing) {
                AIProgressCapsuleView(viewModel: viewModel)
                    .padding(.top, 12)
                    .padding(.trailing, 14)
            }
            .overlay(alignment: .bottom) {
                ToastHUDView(message: viewModel.toastMessage, icon: viewModel.toastIcon)
                    .padding(.bottom, 18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // EXIF & Status Bar / 3-Column Caption & Metadata Panel (right above filmstrip)
            if let photo = viewModel.primaryPhoto {
                let fileSizeText = viewModel.fileSizeText(for: photo)
                if viewModel.showCaptionEditor {
                    ExpandedCaptionMetadataPanel(
                        photo: photo,
                        fileSizeText: fileSizeText,
                        caption: Binding(
                            get: { viewModel.primaryPhoto?.caption ?? "" },
                            set: { viewModel.updatePrimaryCaption($0) }
                        ),
                        editSummary: viewModel.editSummaryItems(for: photo.edits),
                        onCollapse: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                viewModel.showCaptionEditor = false
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    HStack(spacing: 8) {
                        Text(photo.fileName)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(2)

                        HStack(spacing: 2) {
                            ForEach(1...5, id: \.self) { star in
                                Button {
                                    viewModel.setRating(photo.rating == star ? 0 : star)
                                } label: {
                                    Image(systemName: star <= photo.rating ? "star.fill" : "star")
                                        .font(.system(size: 10))
                                        .foregroundStyle(star <= photo.rating ? .yellow : .secondary)
                                }
                                .buttonStyle(.plain)
                                .help(L("設定 \(star) 星等", "Set \(star)-star rating"))
                            }
                        }
                        .fixedSize()
                        .layoutPriority(2)

                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text(photo.cameraModel ?? "Canon EOS R5")
                            .fontWeight(.medium)
                            .lineLimit(1)
                        if let lens = photo.lensModel {
                            Text(lens)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if let focal = photo.focalLength {
                            Text(String(format: "%.0fmm", focal))
                                .fixedSize()
                        }
                        if let shutter = photo.shutterSpeed {
                            Text(shutter)
                                .fixedSize()
                        }
                        if let aperture = photo.aperture {
                            Text(String(format: "f/%.1f", aperture))
                                .fixedSize()
                        }
                        if let iso = photo.iso {
                            Text("ISO \(iso)")
                                .fixedSize()
                        }

                        if photo.width > 0 && photo.height > 0 {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text("\(photo.width)×\(photo.height)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }

                        if let fileSizeText {
                            Text(fileSizeText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }

                        if let score = viewModel.faceQualityScores[photo.id] {
                            let pct = Int((score * 100).rounded())
                            Text(String(format: "%@ %d%%", L("對焦", "Focus"), pct))
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background((score >= 0.7 ? Color.green : Color.orange).opacity(0.85), in: Capsule())
                                .fixedSize()
                                .help(L("ANE 人臉對焦品質評分", "ANE Face Focus Quality Score"))
                        } else {
                            Button(L("對焦評分", "Focus Score")) {
                                viewModel.evaluatePrimaryFaceFocusQuality()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()
                            .help(L("使用 Apple Neural Engine 評估人臉對焦品質", "Evaluate Face Focus Quality with Apple Neural Engine"))
                        }

                        let trimmedCaption = photo.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedCaption.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(trimmedCaption.replacingOccurrences(of: "\n", with: " "))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 6)

                        if let msg = viewModel.statusMessage {
                            Text(msg)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if let bgStatus = viewModel.backgroundPreAnalyzeStatus {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(bgStatus)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                        }

                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                viewModel.showCaptionEditor.toggle()
                            }
                        } label: {
                            Image(systemName: !trimmedCaption.isEmpty ? "text.bubble.fill" : "text.bubble")
                                .font(.system(size: 12))
                                .foregroundStyle(!trimmedCaption.isEmpty ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L("編輯照片說明（雙擊照片可開關）", "Edit Photo Caption (Double-click photo to toggle)"))
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.bar)
                }
            }

            // Bottom Filmstrip Collapse Bar & Filmstrip
            EdgeCollapseBar(
                edge: .bottom,
                isExpanded: $viewModel.showFilmstrip,
                tooltip: viewModel.showFilmstrip ? L("收合下方膠片列", "Collapse Filmstrip") : L("展開下方膠片列", "Expand Filmstrip")
            )

            if viewModel.showFilmstrip {
                filmstripView
            }
        }
        .frame(minWidth: 460)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { _, newWidth in
            if newWidth > 0 {
                centerWorkspaceWidth = newWidth
            }
        }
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
                    isRotatingGeometry: viewModel.isRotatingGeometry,
                    originalAspectRatio: {
                        guard let p = viewModel.primaryPhoto, p.width > 0, p.height > 0 else { return 1.5 }
                        let turns = ((p.edits.quarterTurns % 2) + 2) % 2
                        return turns == 1
                            ? CGFloat(p.height) / CGFloat(p.width)
                            : CGFloat(p.width) / CGFloat(p.height)
                    }(),
                    cropRect: Binding(
                        get: { viewModel.primaryPhoto?.edits.cropRect },
                        set: { newRect in
                            viewModel.updatePrimaryEdits { $0.cropRect = newRect }
                        }
                    ),
                    cropAspectRatio: viewModel.primaryPhoto?.edits.cropAspectRatio ?? .free,
                    activeAITool: viewModel.activeAITool,
                    activeMaskOverlay: viewModel.activeMaskOverlayCIImage,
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
                    },
                    onDoubleClickPhoto: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            viewModel.showCaptionEditor.toggle()
                        }
                    },
                    onDisplayedPhotoWidthChanged: { width in
                        if width > 10, abs(viewModel.displayedPhotoWidth - width) > 1 {
                            viewModel.displayedPhotoWidth = width
                        }
                    },
                    rotationDegrees: viewModel.primaryPhoto?.edits.rotationDegrees ?? 0.0,
                    isPickingFocusPoint: viewModel.isPickingFocusPoint,
                    focusPoint: viewModel.primaryPhoto.map { CGPoint(x: $0.edits.lensBlur.focusX, y: $0.edits.lensBlur.focusY) },
                    onPickFocusPoint: { viewModel.pickFocusPoint(at: $0) },
                    isSelectingSAMObject: viewModel.isSelectingSAMObject,
                    onSAMSelectPoint: { pt in
                        viewModel.selectSAMObject(points: [(point: pt, label: 1)], box: nil)
                    },
                    onSAMSelectBox: { rect in
                        viewModel.selectSAMObject(points: [], box: rect)
                    },
                    onCancelSAMSelection: {
                        viewModel.isSelectingSAMObject = false
                    },
                    healingStrokes: viewModel.primaryPhoto?.edits.healingStrokes ?? [],
                    healingBrushMode: viewModel.healingBrushMode,
                    healingBrushSize: viewModel.healingBrushSize,
                    photoPixelWidth: CGFloat(viewModel.primaryPhoto?.width ?? 0),
                    healingBrushFeather: viewModel.healingBrushFeather,
                    healingBrushOpacity: viewModel.healingBrushOpacity,
                    selectedHealingStrokeID: viewModel.selectedHealingStrokeID,
                    customHealingSourcePoint: viewModel.customHealingSourcePoint,
                    onAddHealingStroke: { stroke in
                        viewModel.addHealingStroke(stroke)
                    },
                    onUpdateHealingStrokeSource: { id, offset in
                        viewModel.updateHealingStrokeSourceOffset(id: id, newOffset: offset)
                    },
                    onSelectHealingStroke: { id in
                        viewModel.selectedHealingStrokeID = id
                    },
                    onDeleteHealingStroke: { id in
                        viewModel.deleteHealingStroke(id: id)
                    },
                    onSetCustomHealingSource: { pt in
                        viewModel.customHealingSourcePoint = pt
                    },
                    showHealingBrushCenterPreview: viewModel.showHealingBrushCenterPreview,
                    isSD15HealingAvailable: viewModel.isSD15InpaintAvailable,
                    healingSD15Steps: viewModel.healingSD15Steps,
                    isQwenHealingAvailable: viewModel.isQwenImageAvailable,
                    healingQwenSteps: viewModel.healingQwenSteps,
                    isSAMClickHealActive: viewModel.isSAMClickHealActive,
                    onSAMClickHeal: { pt in viewModel.handleSAMClickHeal(at: pt) },
                    onSAMSmartBrush: { pts in viewModel.handleSAMSmartBrush(points: pts) },
                    samSelectionOverlayImage: viewModel.samSelectionPhotoID == viewModel.primaryPhotoID ? viewModel.samSelectionOverlayImage : nil,
                    sam3SelectionBox: viewModel.samSelectionPhotoID == viewModel.primaryPhotoID ? viewModel.samSelectionBox : nil,
                    showHealingMaskOverlay: viewModel.showHealingMaskOverlay,
                    showSD15ROIBox: viewModel.isAdjustingSD15ROI,
                    pendingSD15Strokes: viewModel.pendingSD15StrokesForPrimaryPhoto,
                    activeSD15StrokeID: viewModel.sd15ActiveJob?.stroke.id,
                    onUpdateSD15ROIScale: { scale, reroll in
                        viewModel.updateSelectedSD15ROIScale(scale, reroll: reroll)
                    }
                )
                .contextMenu {
                    Button {
                        viewModel.showExportSheet = true
                    } label: {
                        Label(L("輸出目前照片...", "Export Current Photo..."), systemImage: "square.and.arrow.up")
                    }
                }
            } else if viewModel.photos.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("插入記憶卡或選擇資料夾匯入 Canon R5 RAW")
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.primaryPhoto != nil {
                ProgressView()
            }

            if viewModel.isProcessingSD15Healing {
                VStack {
                    Spacer()
                    SD15QueueStatusToast(viewModel: viewModel)
                        .padding(.bottom, 14)
                }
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
        let thumbnailsDir = viewModel.libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("thumbnails", isDirectory: true)
        return ZStack {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(viewModel.filteredPhotos) { photo in
                            let categories = viewModel.photoEditCategories(photo)
                            FilmstripCell(
                                photo: photo,
                                thumbnailURL: thumbnailsDir.appendingPathComponent("\(photo.id.uuidString).jpg"),
                                isSelected: viewModel.selectedPhotoIDs.contains(photo.id),
                                isPrimary: viewModel.primaryPhotoID == photo.id,
                                isReference: viewModel.referencePhotoID == photo.id,
                                hasToneColorStyle: categories.toneColorStyle,
                                hasGeometryCrop: categories.geometryCrop,
                                hasMLEnhance: categories.mlEnhanced,
                                hasHealing: categories.healed,
                                focusScore: viewModel.faceQualityScores[photo.id]
                            )
                            .id(photo.id)
                            .overlay {
                                FilmstripClickOverlay(
                                    onPlainClick: {
                                        viewModel.selectSinglePhoto(photo.id)
                                    },
                                    onShiftClick: {
                                        viewModel.selectRange(to: photo.id)
                                    },
                                    onToggleClick: {
                                        viewModel.toggleSelection(photo.id)
                                    }
                                )
                            }
                            .contextMenu {
                                if viewModel.viewingTrash {
                                    Button(L("復原照片", "Restore Photo")) {
                                        viewModel.restoreFromTrash(targetID: photo.id)
                                    }
                                    if !viewModel.trashedPhotos.isEmpty {
                                        Divider()
                                        Button(L("清空垃圾桶...", "Empty Trash..."), role: .destructive) {
                                            viewModel.showEmptyTrashAlert = true
                                        }
                                    }
                                } else {
                                    Button(L("匯出所選照片...", "Export Selected...")) {
                                        if !viewModel.selectedPhotoIDs.contains(photo.id) {
                                            viewModel.selectSinglePhoto(photo.id)
                                        }
                                        viewModel.showExportSheet = true
                                    }
                                    Divider()
                                    Button(L("快速匯出 HDR JPEG...", "Quick Export HDR JPEG...")) {
                                        if !viewModel.selectedPhotoIDs.contains(photo.id) {
                                            viewModel.selectSinglePhoto(photo.id)
                                        }
                                        viewModel.quickExport(format: .hdrJPEG)
                                    }
                                    Button(L("快速匯出 SDR JPEG...", "Quick Export SDR JPEG...")) {
                                        if !viewModel.selectedPhotoIDs.contains(photo.id) {
                                            viewModel.selectSinglePhoto(photo.id)
                                        }
                                        viewModel.quickExport(format: .sdrJPEG)
                                    }
                                    Divider()
                                    Button(L("移至垃圾桶 (⌫)", "Move to Trash (⌫)"), role: .destructive) {
                                        viewModel.moveToTrash(targetID: photo.id)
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
                .onChange(of: viewModel.primaryPhotoID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeInOut(duration: 0.16)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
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
        .onHover { hovering in
            viewModel.isPointerOverFilmstrip = hovering
        }
        .onDisappear {
            viewModel.isPointerOverFilmstrip = false
        }
    }

    @ViewBuilder
    private var rightHealingBrushPanel: some View {
        let strokes = viewModel.primaryPhoto?.edits.healingStrokes ?? []

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label(L("修復筆刷", "Healing Brush"), systemImage: "bandage.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.teal)
                if !strokes.isEmpty {
                    Text("\(strokes.count)")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.teal.opacity(0.2), in: Capsule())
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.setHealingBrushActive(false)
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L("完成並關閉修復筆刷面板", "Close Healing Brush Panel"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(L("顯示筆刷疊加層 (Overlay)", "Show Brush Overlay"), isOn: $viewModel.showHealingMaskOverlay)
                        .controlSize(.mini)
                        .font(.caption)

                    let generativeMode = viewModel.activeGenerativeHealingMode
                    let brushModeBinding = Binding<HealingBrushMode>(
                        get: {
                            viewModel.healingBrushMode.isGenerative ? generativeMode : viewModel.healingBrushMode
                        },
                        set: { newMode in
                            viewModel.healingBrushMode = newMode.isGenerative ? viewModel.activeGenerativeHealingMode : newMode
                        }
                    )
                    Picker("", selection: brushModeBinding) {
                        Text(L("無縫", "Heal")).tag(HealingBrushMode.heal)
                        Text(L("仿製", "Clone")).tag(HealingBrushMode.clone)
                        Text(L("生成式", "Generative")).tag(generativeMode)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.mini)

                    if viewModel.healingBrushMode.isGenerative && SAM3ServerClient.isAvailable {
                        Button {
                            viewModel.isSAMClickHealActive.toggle()
                        } label: {
                            HStack(spacing: 5) {
                                if viewModel.isSAMClickRunning {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: viewModel.isSAMClickHealActive ? "wand.and.stars.inverse" : "wand.and.stars")
                                        .font(.caption2)
                                }
                                Text(viewModel.isSAMClickHealActive
                                     ? L("SAM 3 智慧筆刷中（塗抹物件自動框選）", "SAM 3 Smart Brush (Paint object)")
                                     : L("✨ SAM 3 智慧選取筆刷", "✨ SAM 3 Smart Object Brush"))
                                    .font(.caption2.weight(.medium))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .tint(viewModel.isSAMClickHealActive ? .cyan : .secondary)
                        .disabled(viewModel.isSAMClickRunning)

                        if let prefillMsg = viewModel.idlePrefillStatus {
                            Text(prefillMsg)
                                .font(.system(size: 9.5))
                                .foregroundStyle(viewModel.idlePrefilledPhotoID == viewModel.primaryPhotoID ? .green : .secondary)
                                .lineLimit(1)
                        }
                    }

                    if viewModel.healingBrushMode == .qwenGenerative {
                        let hwProfile = QwenImageInpaintingEngine.appleSiliconProfile()
                        if !viewModel.isQwenImageAvailable {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    Image(systemName: "sparkles")
                                        .font(.caption2)
                                        .foregroundStyle(.purple)
                                    Text(L("尚未安裝 Qwen-Image Apple Silicon 引擎", "Qwen-Image MLX runtime not installed"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.purple)
                                }
                                Text(hwProfile.summary)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                Text(L("原生支援中文／英文自然語言修圖指令，使用 Apple Silicon MLX 量化與分段記憶體釋放。", "Native Chinese & English edit instructions via Apple Silicon MLX with quantization and stage-wise cache clearing."))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                Button(L("下載 Qwen-Image 推論引擎", "Download Qwen-Image Runtime")) {
                                    viewModel.downloadQwenImageRuntime()
                                }
                                .controlSize(.mini)
                                .buttonStyle(.borderedProminent)
                                .tint(.purple)
                            }
                            .padding(8)
                            .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    Image(systemName: "cpu")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.purple)
                                    Text(QwenImageInpaintingEngine.activeBackendDisplayName)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Text(L("修圖指令（支援中文與英文）", "Edit Prompt (Chinese & English)"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(QwenPromptPreset.all) { preset in
                                            let active = (viewModel.healingQwenPrompt == preset.prompt)
                                            Button(preset.label) {
                                                viewModel.healingQwenPrompt = preset.prompt
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 10, weight: active ? .bold : .medium))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .foregroundStyle(active ? Color.primary : Color.secondary)
                                            .background(
                                                Capsule().fill(active ? Color.purple.opacity(0.32) : Color.secondary.opacity(0.12))
                                            )
                                            .overlay(
                                                Capsule().strokeBorder(active ? Color.purple : Color.secondary.opacity(0.22), lineWidth: 0.8)
                                            )
                                        }
                                    }
                                }

                                TextField(
                                    L("輸入中英文修圖指令（按 Enter 立即生成）", "Enter Chinese or English prompt (Return to apply)"),
                                    text: $viewModel.healingQwenPrompt
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.caption2)
                                .onSubmit {
                                    if strokes.contains(where: { $0.mode == .qwenGenerative }) {
                                        viewModel.rerollSelectedQwenStroke()
                                    }
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(L("參考框範圍 (ROI)", "Context ROI"))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(String(format: "%.1f×", viewModel.healingQwenROIScale))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.purple)
                                        if abs(viewModel.healingQwenROIScale - 2.4) > 0.05 {
                                            Button(L("預設", "Reset")) {
                                                viewModel.updateSelectedSD15ROIScale(2.4, reroll: true)
                                            }
                                            .buttonStyle(.borderless)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        }
                                    }
                                    Slider(
                                        value: Binding(
                                            get: { viewModel.healingQwenROIScale },
                                            set: { viewModel.updateSelectedSD15ROIScale($0, reroll: false) }
                                        ),
                                        in: 1.5...4.0,
                                        step: 0.1,
                                        onEditingChanged: { editing in
                                            viewModel.isAdjustingSD15ROI = editing
                                            if !editing, strokes.contains(where: { $0.mode == .qwenGenerative }) {
                                                viewModel.updateSelectedSD15ROIScale(viewModel.healingQwenROIScale, reroll: true)
                                            }
                                        }
                                    )
                                    .controlSize(.mini)
                                    .tint(.purple)
                                }

                                HStack(spacing: 4) {
                                    Text(L("量化", "Quant"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Picker("", selection: $viewModel.healingQwenQuantBits) {
                                        Text("4-bit").tag(4)
                                        Text("8-bit").tag(8)
                                    }
                                    .controlSize(.mini)
                                    .frame(width: 58)

                                    Text(L("步數", "Steps"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Picker("", selection: $viewModel.healingQwenSteps) {
                                        Text("4").tag(4)
                                        Text("6").tag(6)
                                        Text("8").tag(8)
                                        Text("12").tag(12)
                                    }
                                    .controlSize(.mini)
                                    .frame(width: 48)
                                }

                                HStack(spacing: 4) {
                                    Toggle(L("超分擴圖", "AI Upscale"), isOn: $viewModel.useSeedVR2Upscale)
                                        .toggleStyle(.checkbox)
                                        .controlSize(.mini)
                                        .font(.caption2)
                                        .help(L("預設關閉以避免失焦背景被過度銳化；修補合焦高解析度主體時可勾選啟用 AI 超分", "Off by default to avoid over-sharpening bokeh backgrounds; enable for sharp high-res details"))
                                    Spacer()
                                    Button {
                                        viewModel.rerollSelectedQwenStroke()
                                    } label: {
                                        Label(L("換一張", "Re-roll"), systemImage: "dice")
                                            .font(.caption2)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                    .disabled(!strokes.contains(where: { $0.mode == .qwenGenerative }))

                                    Button {
                                        viewModel.showQwenDebugSheet = true
                                    } label: {
                                        Image(systemName: "ladybug")
                                            .font(.caption2)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                    .disabled(viewModel.qwenDebugSnapshot == nil)
                                    .help(L("開啟 Qwen-Image Debug 檢視", "Open Qwen-Image Debug Inspector"))
                                }

                                if viewModel.isProcessingSD15Healing && viewModel.sd15ActiveJob?.stroke.mode == .qwenGenerative {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.purple)
                                        Text("Qwen 生成中" + (viewModel.sd15JobQueue.isEmpty ? "" : " (+\(viewModel.sd15JobQueue.count) 佇列)"))
                                            .font(.caption2)
                                            .foregroundStyle(.purple)
                                        Spacer()
                                        Button(L("取消", "Cancel")) {
                                            viewModel.cancelSD15Queue()
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(Color.purple.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }
                    } else if viewModel.healingBrushMode == .flux2Generative {
                        if !viewModel.isSD15InpaintAvailable {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.cyan)
                                    Text(L("找不到 mflux FLUX.2-klein-4B 引擎", "mflux FLUX.2-klein-4B not found"))
                                        .font(.caption2)
                                        .foregroundStyle(.cyan)
                                }
                                Text(L("請確認已安裝 mflux（內建 flux2-klein-4b，支援 4-bit 4 步極速生成與中英文指令）。", "Install mflux for FLUX.2-klein-4B 4-step MMDiT editing."))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.cyan)
                                    Text("FLUX.2-klein-4B · 4-bit MMDiT · 中英文")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(QwenPromptPreset.all) { preset in
                                            let active = (viewModel.healingSD15Prompt == preset.prompt)
                                            Button(preset.label) {
                                                viewModel.healingSD15Prompt = preset.prompt
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 10, weight: active ? .bold : .medium))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .foregroundStyle(active ? Color.primary : Color.secondary)
                                            .background(
                                                Capsule().fill(active ? Color.cyan.opacity(0.30) : Color.secondary.opacity(0.12))
                                            )
                                            .overlay(
                                                Capsule().strokeBorder(active ? Color.cyan : Color.secondary.opacity(0.22), lineWidth: 0.8)
                                            )
                                        }
                                    }
                                }

                                TextField(
                                    L("輸入中英文指令（留空移除物件，按 Enter 生成）", "Chinese/English prompt (empty = remove, Return to apply)"),
                                    text: $viewModel.healingSD15Prompt
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.caption2)
                                .onSubmit {
                                    if strokes.contains(where: { $0.mode == .flux2Generative }) {
                                        viewModel.rerollSelectedSD15Stroke()
                                    }
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(L("參考框範圍 (ROI)", "Context ROI"))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(String(format: "%.1f×", viewModel.healingSD15ROIScale))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.cyan)
                                        if abs(viewModel.healingSD15ROIScale - 2.4) > 0.05 {
                                            Button(L("預設", "Reset")) {
                                                viewModel.updateSelectedSD15ROIScale(2.4, reroll: true)
                                            }
                                            .buttonStyle(.borderless)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        }
                                    }
                                    Slider(
                                        value: Binding(
                                            get: { viewModel.healingSD15ROIScale },
                                            set: { viewModel.updateSelectedSD15ROIScale($0, reroll: false) }
                                        ),
                                        in: 1.5...4.0,
                                        step: 0.1,
                                        onEditingChanged: { editing in
                                            viewModel.isAdjustingSD15ROI = editing
                                            if !editing, strokes.contains(where: { $0.mode == .flux2Generative }) {
                                                viewModel.updateSelectedSD15ROIScale(viewModel.healingSD15ROIScale, reroll: true)
                                            }
                                        }
                                    )
                                    .controlSize(.mini)
                                    .tint(.cyan)
                                }

                                HStack(spacing: 4) {
                                    Toggle(L("超分擴圖", "AI Upscale"), isOn: $viewModel.useSeedVR2Upscale)
                                        .toggleStyle(.checkbox)
                                        .controlSize(.mini)
                                        .font(.caption2)
                                        .help(L("預設關閉以避免失焦背景被過度銳化；修補合焦高解析度主體時可勾選啟用 AI 超分", "Off by default to avoid over-sharpening bokeh backgrounds; enable for sharp high-res details"))

                                    Spacer(minLength: 2)

                                    Picker("", selection: $viewModel.healingSD15Steps) {
                                        Text("4步").tag(4)
                                        Text("6步").tag(6)
                                        Text("8步").tag(8)
                                    }
                                    .controlSize(.mini)
                                    .frame(width: 50)

                                    Button {
                                        viewModel.rerollSelectedSD15Stroke()
                                    } label: {
                                        Image(systemName: "dice")
                                            .font(.caption2)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                    .disabled(!strokes.contains(where: { $0.mode == .flux2Generative }))
                                    .help(L("換一張", "Re-roll"))

                                    Button {
                                        viewModel.showSD15DebugSheet = true
                                    } label: {
                                        Image(systemName: "ladybug")
                                            .font(.caption2)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                    .disabled(viewModel.flux2DebugSnapshot == nil)
                                    .help(L("開啟 FLUX.2 Debug 檢視", "Open FLUX.2 Debug Inspector"))
                                }

                                if viewModel.isProcessingSD15Healing && viewModel.sd15ActiveJob?.stroke.mode == .flux2Generative {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.cyan)
                                        Text("FLUX.2 生成中" + (viewModel.sd15JobQueue.isEmpty ? "" : " (+\(viewModel.sd15JobQueue.count) 佇列)"))
                                            .font(.caption2)
                                            .foregroundStyle(.cyan)
                                        Spacer()
                                        Button(L("取消", "Cancel")) {
                                            viewModel.cancelSD15Queue()
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(Color.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(L("大小", "Size"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(viewModel.healingBrushSize))pt · 原圖 \(viewModel.currentHealingBrushPhotoPixels)px")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(viewModel.healingBrushSize) },
                                set: { viewModel.healingBrushSize = CGFloat($0) }
                            ),
                            in: 4...160,
                            step: 1
                        )
                        .controlSize(.mini)
                        .onChange(of: viewModel.healingBrushSize) { _, _ in
                            viewModel.flashHealingBrushPreview()
                        }

                        if !viewModel.healingBrushMode.isGenerative {
                            HStack {
                                Text(L("羽化", "Feather"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(viewModel.healingBrushFeather * 100))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $viewModel.healingBrushFeather, in: 0.0...1.0, step: 0.05)
                                .controlSize(.mini)
                                .onChange(of: viewModel.healingBrushFeather) { _, _ in
                                    viewModel.flashHealingBrushPreview()
                                }

                            HStack {
                                Text(L("不透明度", "Opacity"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(viewModel.healingBrushOpacity * 100))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $viewModel.healingBrushOpacity, in: 0.1...1.0, step: 0.05)
                                .controlSize(.mini)
                        }
                    }

                    Divider()

                    if strokes.isEmpty {
                        Text(L("尚無修復筆刷圖層（直接於照片上塗抹即可新增）", "No healing layers on this photo"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(L("此照片修復圖層", "Photo Healing Layers"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(Array(strokes.enumerated()), id: \.element.id) { index, stroke in
                            let isSelected = (viewModel.selectedHealingStrokeID == stroke.id)
                            let badgeColor: Color = {
                                switch stroke.mode {
                                case .heal: return .teal
                                case .clone: return .green
                                case .flux2Generative: return .cyan
                                case .qwenGenerative: return .purple
                                }
                            }()
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(badgeColor)
                                    .frame(width: 7, height: 7)
                                Text("#\(index + 1) \(stroke.mode.rawValue)")
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(stroke.isVisible ? .primary : .tertiary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Button {
                                    viewModel.toggleHealingStrokeVisibility(id: stroke.id)
                                } label: {
                                    Image(systemName: stroke.isVisible ? "eye" : "eye.slash")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(stroke.isVisible ? .secondary : .tertiary)
                                }
                                .buttonStyle(.plain)
                                .help(stroke.isVisible ? L("隱藏此圖層", "Hide Layer") : L("顯示此圖層", "Show Layer"))

                                if stroke.mode == .flux2Generative && viewModel.isSD15InpaintAvailable {
                                    Button {
                                        viewModel.rerollSD15Stroke(id: stroke.id)
                                    } label: {
                                        Image(systemName: "dice")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.cyan)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L("重新生成此 FLUX.2 圖層", "Re-roll FLUX.2 Layer"))
                                } else if stroke.mode == .qwenGenerative && viewModel.isQwenImageAvailable {
                                    Button {
                                        viewModel.rerollQwenStroke(id: stroke.id)
                                    } label: {
                                        Image(systemName: "dice")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.purple)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L("重新生成此 Qwen 圖層", "Re-roll Qwen Layer"))
                                }

                                Button {
                                    viewModel.deleteHealingStroke(id: stroke.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(L("刪除此圖層", "Delete Layer"))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(isSelected ? badgeColor.opacity(0.16) : Color.clear)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                viewModel.selectedHealingStrokeID = stroke.id
                                viewModel.showHealingMaskOverlay = true
                                if stroke.mode == .flux2Generative {
                                    viewModel.healingSD15Steps = stroke.steps
                                    viewModel.healingSD15ROIScale = stroke.roiScale
                                    viewModel.healingSD15Prompt = stroke.prompt
                                } else if stroke.mode == .qwenGenerative {
                                    viewModel.healingQwenSteps = stroke.steps
                                    viewModel.healingQwenROIScale = stroke.roiScale
                                    viewModel.healingQwenPrompt = stroke.prompt
                                }
                            }
                        }

                        HStack(spacing: 6) {
                            Button(L("復原一筆", "Undo")) {
                                viewModel.undoLastHealingStroke()
                            }
                            .controlSize(.mini)
                            Button(L("清除全部", "Clear All"), role: .destructive) {
                                viewModel.clearAllHealingStrokes()
                            }
                            .controlSize(.mini)
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private func thumbnailURL(for photo: PhotoAsset) -> URL {
        viewModel.libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("thumbnails", isDirectory: true)
            .appendingPathComponent("\(photo.id.uuidString).jpg")
    }

    private static func formatImportETA(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 {
            return "預估剩餘 \(total) 秒"
        }
        let mins = total / 60
        let secs = total % 60
        return secs > 0 ? "預估剩餘 \(mins) 分 \(secs) 秒" : "預估剩餘 \(mins) 分"
    }
}

// MARK: - Floating Active AI Tool Strip (triggered from top "AI 工具" menu)

struct ActiveAIToolStrip: View {
    @Bindable var viewModel: LibraryViewModel
    @State private var showHealingLegend: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            if viewModel.activeAITool != .none {
                HStack(spacing: 4) {
                    Image(systemName: iconForTool(viewModel.activeAITool))
                        .foregroundStyle(Color.accentColor)
                    Text(viewModel.activeAITool.rawValue)
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
            }

            switch viewModel.activeAITool {
            case .inpaint:
                HStack(spacing: 8) {
                    Picker("", selection: $viewModel.selectedInpaintTier) {
                        ForEach(InpaintTier.allCases) { tier in
                            Text(tier.rawValue).tag(tier)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 168)
                    .controlSize(.mini)

                    if viewModel.selectedInpaintTier == .generative {
                        TextField("提示詞（選填）", text: $viewModel.inpaintPrompt)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.mini)
                            .frame(width: 130)

                        Button {
                            viewModel.rerollInpaintSeed()
                        } label: {
                            Label("換一張", systemImage: "dice")
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }

                    Text("筆刷 \(Int(viewModel.aiMaskBrushSize))px")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.aiMaskBrushSize) },
                            set: { viewModel.aiMaskBrushSize = CGFloat($0) }
                        ),
                        in: 8...80,
                        step: 2
                    )
                    .frame(width: 80)
                    .controlSize(.mini)

                    Button("NPU 偵測人物") { viewModel.detectPersonWithNPU() }
                        .controlSize(.mini)
                    Button("清除遮罩") {
                        viewModel.aiMaskStrokes.removeAll()
                        viewModel.aiMaskBox = nil
                    }
                    .controlSize(.mini)
                    Button {
                        viewModel.applyAIInpaint()
                    } label: {
                        HStack(spacing: 4) {
                            if !viewModel.isGenerativeInpaintAvailable {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                            Text("預覽移除")
                        }
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                    .opacity(viewModel.isGenerativeInpaintAvailable ? 1.0 : 0.6)
                    .disabled(
                        !viewModel.isGenerativeInpaintAvailable
                            || (viewModel.aiMaskStrokes.isEmpty && viewModel.aiMaskBox == nil)
                            || viewModel.isRunningAITask
                    )
                    .help(
                        viewModel.isGenerativeInpaintAvailable
                            ? "使用本機生成式模型移除選取區域"
                            : "無法啟動：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py) 與 LaMa/RealisticVision 模型。目前僅 ANE 主體遮罩與 Core ML 景深/超解析可直接執行。"
                    )
                }

            case .denoise:
                HStack(spacing: 8) {
                    Text("強度 \(Int(viewModel.aiDenoiseStrength * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $viewModel.aiDenoiseStrength, in: 0.0...1.0, step: 0.05)
                        .frame(width: 110)
                        .controlSize(.mini)
                        .onChange(of: viewModel.aiDenoiseStrength) { _, _ in
                            viewModel.applyAIDenoise()
                        }
                    Button("預覽降噪") { viewModel.applyAIDenoise() }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isRunningAITask || viewModel.primaryPhoto == nil)
                }

            case .outpaint:
                Button {
                    viewModel.applyAIOutpaint()
                } label: {
                    HStack(spacing: 4) {
                        if !viewModel.isGenerativeOutpaintAvailable {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        Text("預覽 AI 擴圖 (+12%)")
                    }
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .opacity(viewModel.isGenerativeOutpaintAvailable ? 1.0 : 0.6)
                .disabled(!viewModel.isGenerativeOutpaintAvailable || viewModel.isRunningAITask || viewModel.primaryPhoto == nil)
                .help(
                    viewModel.isGenerativeOutpaintAvailable
                        ? "使用 LaMa 生成式模型擴展畫面邊界"
                        : "無法啟動：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py) 與 LaMa/RealisticVision 模型。目前僅 ANE 主體遮罩與 Core ML 景深/超解析可直接執行。"
                )

            case .colorMatch:
                HStack(spacing: 8) {
                    Menu {
                        ForEach(viewModel.filteredPhotos.filter { $0.id != viewModel.primaryPhotoID }) { candidate in
                            Button(candidate.fileName) {
                                viewModel.setAsReference(candidate.id)
                            }
                        }
                    } label: {
                        Text(viewModel.referencePhoto.map { "參考：\($0.fileName)" } ?? "選擇參考照片...")
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .frame(maxWidth: 150)

                    Text("強度 \(Int(viewModel.colorMatchStrength * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $viewModel.colorMatchStrength, in: 0.0...1.0, step: 0.05)
                        .frame(width: 85)
                        .controlSize(.mini)
                        .onChange(of: viewModel.colorMatchStrength) { _, _ in
                            if viewModel.hasStagedAIEdits, viewModel.referencePhoto != nil {
                                viewModel.applyColorMatch()
                            }
                        }
                    Toggle("保留亮度", isOn: $viewModel.colorMatchPreserveLuminance)
                        .controlSize(.mini)
                        .font(.caption2)
                        .onChange(of: viewModel.colorMatchPreserveLuminance) { _, _ in
                            if viewModel.hasStagedAIEdits, viewModel.referencePhoto != nil {
                                viewModel.applyColorMatch()
                            }
                        }
                    Button(viewModel.isMeasuringColorMatch ? "分析中..." : "預覽匹配") {
                        viewModel.applyColorMatch()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .disabled(
                        viewModel.referencePhoto == nil
                            || viewModel.referencePhotoID == viewModel.primaryPhotoID
                            || viewModel.primaryPhoto == nil
                            || viewModel.isMeasuringColorMatch
                    )
                }

            case .healingBrush:
                HStack(spacing: 8) {
                    Picker("", selection: $viewModel.healingBrushMode) {
                        ForEach(HealingBrushMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 224)
                    .controlSize(.mini)
                    .help(L("無縫修復：CoreML LaMa 自動補全；仿製圖章：綠色圈取樣；SD 1.5 生成：CoreML Diffusion 局部重繪", "Heal: LaMa; Clone: sample source; SD 1.5: CoreML Diffusion inpaint"))

                    if viewModel.healingBrushMode == .flux2Generative && viewModel.isSD15InpaintAvailable {
                        Picker("", selection: $viewModel.healingSD15Steps) {
                            Text("4 步").tag(4)
                            Text("6 步").tag(6)
                            Text("8 步").tag(8)
                        }
                        .controlSize(.mini)
                        .frame(width: 60)

                        Button {
                            viewModel.rerollSelectedSD15Stroke()
                        } label: {
                            Label("換一張", systemImage: "dice")
                                .font(.caption2)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                        .disabled(!(viewModel.primaryPhoto?.edits.healingStrokes.contains(where: { $0.mode == .flux2Generative }) ?? false))
                    }

                    Text("大小 \(Int(viewModel.healingBrushSize))pt (\(viewModel.currentHealingBrushPhotoPixels)px)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.healingBrushSize) },
                            set: { viewModel.healingBrushSize = CGFloat($0) }
                        ),
                        in: 4...160,
                        step: 1
                    )
                    .frame(width: 72)
                    .controlSize(.mini)
                    .help(L("調整修復筆刷直徑（快捷鍵 [ / ]）", "Adjust healing brush diameter ([ / ])"))
                    .onChange(of: viewModel.healingBrushSize) { _, _ in
                        viewModel.flashHealingBrushPreview()
                    }

                    Text("羽化 \(Int(viewModel.healingBrushFeather * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $viewModel.healingBrushFeather, in: 0.0...1.0, step: 0.05)
                        .frame(width: 56)
                        .controlSize(.mini)
                        .help(L("調整柔邊羽化比例（外虛線與內實線之間的漸層寬度）", "Adjust edge feather falloff"))
                        .onChange(of: viewModel.healingBrushFeather) { _, _ in
                            viewModel.flashHealingBrushPreview()
                        }

                    Text("不透明 \(Int(viewModel.healingBrushOpacity * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $viewModel.healingBrushOpacity, in: 0.1...1.0, step: 0.05)
                        .frame(width: 56)
                        .controlSize(.mini)
                        .help(L("調整修補強度不透明度", "Adjust healing patch opacity"))

                    Button("復原一筆") { viewModel.undoLastHealingStroke() }
                        .controlSize(.mini)
                        .disabled(viewModel.primaryPhoto?.edits.healingStrokes.isEmpty ?? true)
                        .help(L("移除最後一筆修復筆劃", "Remove last healing stroke"))
                    Button("清除全部") { viewModel.clearAllHealingStrokes() }
                        .controlSize(.mini)
                        .disabled(viewModel.primaryPhoto?.edits.healingStrokes.isEmpty ?? true)
                        .help(L("清除此照片所有修復筆劃", "Clear all healing strokes"))

                    Button {
                        showHealingLegend.toggle()
                    } label: {
                        Label(L("圖示說明", "Legend"), systemImage: "questionmark.circle")
                            .font(.caption2)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help(L("查看修復筆刷圖示與操作說明", "View healing brush icon legend & shortcuts"))
                    .popover(isPresented: $showHealingLegend, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L("修復筆刷圖示與操作說明", "Healing Brush Legend"))
                                .font(.headline)

                            HStack(spacing: 10) {
                                FeatherBrushPreviewCircle(diameter: 24, feather: 0.5)
                                    .frame(width: 28, height: 28)
                                Text(L("雙同心圓筆刷：內實線為 100% 修復核心，外虛線為羽化衰減外緣", "Dual-ring cursor: inner solid core (100%), outer dashed feather edge"))
                                    .font(.caption)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: "bandage.fill")
                                    .foregroundStyle(.teal)
                                    .frame(width: 28)
                                Text(L("無縫修復：使用 CoreML LaMa 自動生成自然背景（不需手動指定來源）", "Heal: CoreML LaMa seamless synthesis"))
                                    .font(.caption)
                            }
                            HStack(spacing: 10) {
                                Circle()
                                    .strokeBorder(Color.green, lineWidth: 2)
                                    .background(Circle().fill(Color.green.opacity(0.18)))
                                    .frame(width: 20, height: 20)
                                    .frame(width: 28)
                                Text(L("仿製圖章：綠色圈為取樣來源（可拖曳微調，⌥+點擊自訂取樣點）", "Clone: green circle is sample source (drag to adjust, ⌥+click to set)"))
                                    .font(.caption)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: "wand.and.stars")
                                    .foregroundStyle(.orange)
                                    .frame(width: 28)
                                Text(L("SD 1.5 生成：CoreML 9 通道 Diffusion 局部重繪，支援「換一張」重骰隨機種子（需先下載模型）", "SD 1.5: CoreML 9-channel Diffusion inpaint with seed re-roll (requires download)"))
                                    .font(.caption)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: "hand.point.up.left.fill")
                                    .foregroundStyle(.primary)
                                    .frame(width: 28)
                                Text(L("手指游標：移到既有筆劃範圍內可點選、拖曳來源圈或按 × 刪除", "Pointing hand: hover existing stroke to select, drag source, or delete (×)"))
                                    .font(.caption)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: "keyboard")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28)
                                Text(L("快捷鍵：[ / ] 調整筆刷大小 · \\ 切換原圖對比", "Shortcuts: [ / ] brush size · \\ Before/After"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(14)
                        .frame(width: 390)
                    }
                }

            case .none:
                EmptyView()
            }

            Spacer(minLength: 4)

            if viewModel.hasStagedAIEdits {
                Text(viewModel.stagedAIActionLabels.joined(separator: " + "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("確認套用") { viewModel.commitStagedAIEdits() }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                Button("取消") { viewModel.cancelStagedAIEdits() }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
            }

            Button {
                viewModel.activeAITool = .none
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("關閉 AI 工具列")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.regularMaterial)
    }

    private func iconForTool(_ mode: AIToolMode) -> String {
        switch mode {
        case .none: return "sparkles"
        case .inpaint: return "eraser"
        case .denoise: return "sparkles"
        case .outpaint: return "arrow.up.left.and.arrow.down.right"
        case .colorMatch: return "eyedropper.halffull"
        case .healingBrush: return "bandage"
        }
    }
}

struct MLModelProgressModalOverlay: View {
    let title: String
    let detail: String?
    let progress: Double?
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "cpu.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    Text(title)
                        .font(.headline)
                        .lineLimit(2)
                }

                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let progress {
                    let clamped = min(max(progress, 0.0), 1.0)
                    VStack(spacing: 4) {
                        ProgressView(value: clamped, total: 1.0)
                            .progressViewStyle(.linear)
                        Text("\(Int((clamped * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                Text("請稍候，正在使用 Apple Silicon 模型運算...")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("取消") {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(24)
            .frame(width: 380)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.28), radius: 20, x: 0, y: 8)
        }
        .transition(.opacity)
    }
}

struct AIProgressCapsuleView: View {
    @Bindable var viewModel: LibraryViewModel

    private var activeLabel: String? {
        if viewModel.isRunningAITask {
            return viewModel.aiTaskLabel ?? L("AI 運算中...", "Running AI...")
        }
        if viewModel.isGeneratingMask {
            return L("NPU 遮罩分割中...", "Segmenting Mask...")
        }
        if viewModel.isIndexingSimilar {
            return L("ANE 相似特徵索引中...", "Indexing Similar Photos...")
        }
        return nil
    }

    private var activeProgress: Double? {
        if viewModel.isRunningAITask {
            return viewModel.aiProgress
        }
        if viewModel.isIndexingSimilar {
            return viewModel.similarSearchProgress
        }
        return nil
    }

    var body: some View {
        if let label = activeLabel {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if let progress = activeProgress {
                    Text("\(Int(progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
            .allowsHitTesting(false)
        }
    }
}

struct ToastHUDView: View {
    let message: String?
    let icon: String?

    var body: some View {
        Group {
            if let message, !message.isEmpty {
                HStack(spacing: 7) {
                    if let icon, !icon.isEmpty {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    Text(message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.28), radius: 10, x: 0, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: message)
        .allowsHitTesting(false)
    }
}

struct FilmstripCell: View {
    let photo: PhotoAsset
    let thumbnailURL: URL
    let isSelected: Bool
    let isPrimary: Bool
    let isReference: Bool
    let hasToneColorStyle: Bool
    let hasGeometryCrop: Bool
    var hasMLEnhance: Bool = false
    var hasHealing: Bool = false
    var focusScore: Double? = nil

    @State private var loadedImage: NSImage? = nil

    var body: some View {
        let displayImage = loadedImage ?? ThumbnailMemoryCache.shared.cachedImage(for: thumbnailURL)
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if let nsImage = displayImage {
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
            .overlay(alignment: .topLeading) {
                if hasToneColorStyle || hasGeometryCrop || hasMLEnhance || hasHealing {
                    HStack(spacing: 3) {
                        if hasHealing {
                            Image(systemName: "bandage.fill")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 2.5)
                                .background(Color.teal.opacity(0.92), in: Capsule())
                                .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
                                .help(L("已套用修復筆刷", "Healing Brush Applied"))
                                .accessibilityLabel(L("已套用修復筆刷", "Healing Brush Applied"))
                        }
                        if hasMLEnhance {
                            HStack(spacing: 2) {
                                Image(systemName: "brain")
                                    .font(.system(size: 8, weight: .bold))
                                Text("ML")
                                    .font(.system(size: 7.5, weight: .heavy))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.92), in: Capsule())
                            .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
                            .help(L("已套用 ML 修圖", "ML Enhance Applied"))
                            .accessibilityLabel(L("已套用 ML 修圖", "ML Enhance Applied"))
                        }
                        if hasToneColorStyle {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 2.5)
                                .background(Color.orange.opacity(0.92), in: Capsule())
                                .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
                                .help(L("已調整風格／光影／色彩", "Tone, Color, or Style Adjusted"))
                                .accessibilityLabel(L("已調整風格／光影／色彩", "Tone, Color, or Style Adjusted"))
                        }
                        if hasGeometryCrop {
                            Image(systemName: "crop.rotate")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 2.5)
                                .background(Color.cyan.opacity(0.92), in: Capsule())
                                .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
                                .help(L("已調整裁切／空間校正", "Crop or Geometry Adjusted"))
                                .accessibilityLabel(L("已調整裁切／空間校正", "Crop or Geometry Adjusted"))
                        }
                    }
                    .padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let score = focusScore {
                    let pct = Int((score * 100).rounded())
                    Text(String(format: "%@ %d%%", L("對焦", "Focus"), pct))
                        .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 2)
                        .background((score >= 0.7 ? Color.green : Color.orange).opacity(0.9), in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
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
        .task(id: thumbnailURL) {
            if let cached = ThumbnailMemoryCache.shared.cachedImage(for: thumbnailURL) {
                if loadedImage !== cached {
                    loadedImage = cached
                }
                return
            }
            loadedImage = nil
            let decoded = await ThumbnailMemoryCache.shared.loadImage(for: thumbnailURL, maxPixelSize: 320)
            guard !Task.isCancelled else { return }
            loadedImage = decoded
        }
    }
}

struct ToolbarStarFilterView: View {
    @Bindable var viewModel: LibraryViewModel

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0...5, id: \.self) { star in
                let isSelected = viewModel.minimumRating == star
                Button {
                    viewModel.minimumRating = star
                } label: {
                    Text(star == 0 ? L("全部", "All") : "★\(star)+")
                        .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.accentColor : Color.clear, in: Capsule())
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
            }

            Divider()
                .frame(height: 11)
                .padding(.horizontal, 2)

            Text("\(viewModel.activeScopeLabel) · \(viewModel.filteredPhotos.count)/\(viewModel.viewingTrash ? viewModel.trashedPhotos.count : viewModel.activePhotoCount)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.trailing, 2)
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75), in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.6)
        )
        .help(L("依星等篩選照片（範圍：\(viewModel.activeScopeLabel)，顯示 \(viewModel.filteredPhotos.count) / \(viewModel.viewingTrash ? viewModel.trashedPhotos.count : viewModel.activePhotoCount) 張）", "Filter photos by star rating (scope: \(viewModel.activeScopeLabel), showing \(viewModel.filteredPhotos.count) / \(viewModel.viewingTrash ? viewModel.trashedPhotos.count : viewModel.activePhotoCount))"))
    }
}

struct ToolbarPerfMonitorView: View {
    private let monitor = SystemPerformanceMonitor.shared

    private var cpuFraction: Double {
        min(1.0, max(0.0, monitor.cpuPercent / 100.0))
    }

    private var gpuFraction: Double {
        min(1.0, max(0.0, monitor.gpuPercent / 100.0))
    }

    private var npuFraction: Double {
        if monitor.npuActive { return 1.0 }
        if monitor.npuPercent > 1.0 { return min(1.0, max(0.45, monitor.npuPercent / 100.0)) }
        return 0.06
    }

    private var totalMemoryGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)
    }

    private var memFraction: Double {
        let physical = Double(ProcessInfo.processInfo.physicalMemory)
        guard physical > 0 else { return 0.0 }
        return min(1.0, max(0.0, (monitor.memoryMB * 1024.0 * 1024.0) / physical))
    }

    private var memPercent: Double {
        memFraction * 100.0
    }

    private var cpuColor: Color {
        if monitor.cpuPercent > 75 { return .red }
        if monitor.cpuPercent >= 40 { return .orange }
        return .green
    }

    private var gpuColor: Color {
        if monitor.gpuPercent > 75 { return .red }
        if monitor.gpuPercent >= 40 { return .orange }
        return .cyan
    }

    private var npuColor: Color {
        (monitor.npuActive || monitor.npuPercent > 1.0) ? .purple : Color.purple.opacity(0.55)
    }

    private var memColor: Color {
        if memPercent > 75 { return .red }
        if memPercent >= 40 { return .orange }
        return .mint
    }

    var body: some View {
        HStack(spacing: 7) {
            metricBar(label: "CPU", fraction: cpuFraction, color: cpuColor)
            metricBar(label: "GPU", fraction: gpuFraction, color: gpuColor)
            metricBar(label: "NPU", fraction: npuFraction, color: npuColor)
            metricBar(label: "MEM", fraction: memFraction, color: memColor, suffix: String(format: "%.0f%%", memPercent))

            Divider()
                .frame(height: 11)

            Text(String(format: "%.0fms", monitor.lastRenderMs))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75), in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.6)
        )
        .help(
            String(
                format: "CPU %.1f%% · GPU (%@) %.0f%% (%.0f MB VRAM) · NPU %@ · Memory %.0f MB / %.0f GB (%.1f%%) · Render %.1f ms",
                monitor.cpuPercent,
                monitor.gpuName,
                monitor.gpuPercent,
                monitor.gpuAllocatedMB,
                monitor.npuStatus,
                monitor.memoryMB,
                totalMemoryGB,
                memPercent,
                monitor.lastRenderMs
            )
        )
    }

    @ViewBuilder
    private func metricBar(label: String, fraction: Double, color: Color, suffix: String? = nil) -> some View {
        let clamped = min(1.0, max(0.0, fraction))
        let barWidth: CGFloat = 34
        let barHeight: CGFloat = 6

        HStack(spacing: 3.5) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: barWidth, height: barHeight)

                Capsule()
                    .fill(color)
                    .frame(width: max(2.5, barWidth * CGFloat(clamped)), height: barHeight)
            }
            .animation(.easeOut(duration: 0.25), value: clamped)

            if let suffix {
                Text(suffix)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(color)
            }
        }
    }
}

struct ExpandedCaptionMetadataPanel: View {
    let photo: PhotoAsset
    let fileSizeText: String?
    @Binding var caption: String
    let editSummary: [String]
    let onCollapse: () -> Void

    private static let captureDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private var fileFormatLabel: String {
        let ext = (photo.fileName as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "RAW" : ext
    }

    private var exposureLine: String {
        var parts: [String] = []
        if let focal = photo.focalLength {
            parts.append(String(format: "%.0fmm", focal))
        }
        if let aperture = photo.aperture {
            parts.append(String(format: "f/%.1f", aperture))
        }
        if let shutter = photo.shutterSpeed {
            parts.append(shutter)
        }
        if let iso = photo.iso {
            parts.append("ISO \(iso)")
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private var dimensionsLabel: String {
        (photo.width > 0 && photo.height > 0) ? "\(photo.width)×\(photo.height)" : "—"
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            GeometryReader { geo in
                let totalW = max(360, geo.size.width - 24 - 18) // horizontal padding + 2 dividers/spacings
                let leftW = totalW * 0.27
                let midW = totalW * 0.46
                let rightW = totalW * 0.27

                HStack(alignment: .top, spacing: 8) {
                    // Left Column (27%): Metadata
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(Self.captureDateFormatter.string(from: photo.captureDate))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(fileFormatLabel)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                                .foregroundStyle(Color.accentColor)
                            if let fileSizeText {
                                Text(fileSizeText)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }

                        Text([photo.cameraModel ?? "Canon EOS R5", photo.lensModel].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 4) {
                            Text(exposureLine)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.9))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(dimensionsLabel)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: leftW, alignment: .leading)

                    Divider()

                    // Middle Column (46%): 3-line Photo Caption Editor
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $caption)
                            .font(.system(size: 12))
                            .scrollContentBackground(.hidden)
                            .padding(.leading, 6)
                            .padding(.trailing, 22)
                            .padding(.vertical, 4)

                        if caption.isEmpty {
                            Text(L("輸入照片說明（匯出時將寫入 IPTC / EXIF Metadata）...", "Enter photo caption (embedded into IPTC / EXIF metadata on export)..."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 11)
                                .padding(.trailing, 24)
                                .padding(.vertical, 5)
                                .allowsHitTesting(false)
                        }

                        HStack {
                            Spacer()
                            Button(action: onCollapse) {
                                Image(systemName: "chevron.down.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .padding(5)
                            .help(L("收合回單條精簡版（雙擊照片亦可切換）", "Collapse to compact bar (or double-click photo)"))
                        }
                    }
                    .frame(width: midW, height: 64)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                    )

                    Divider()

                    // Right Column (27%): Edit Parameters Summary
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("編輯參數", "Edit Parameters"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)

                        if editSummary.isEmpty {
                            Text(L("尚未編輯", "No Edits"))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                        } else {
                            ScrollView(.vertical, showsIndicators: false) {
                                Text(editSummary.joined(separator: " · "))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(width: rightW, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .frame(height: 78)
            .background(.bar)
        }
    }
}

struct PhotoCaptionEditorBar: View {
    @Binding var text: String
    let width: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)

            if text.isEmpty {
                Text(L("輸入照片說明（匯出時將寫入 IPTC / EXIF Metadata）...", "Enter photo caption (embedded into IPTC / EXIF metadata on export)..."))
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: 58)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
        )
    }
}

struct DebugMonitorPanel: View {
    var compact: Bool = false
    private let monitor = SystemPerformanceMonitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 6) {
            HStack {
                Text("CPU (App)")
                    .font(compact ? .system(size: 9) : .caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f %%", monitor.cpuPercent))
                    .font((compact ? Font.system(size: 9) : .caption2).monospacedDigit().bold())
            }
            ProgressView(value: min(1.0, monitor.cpuPercent / 100.0))
                .controlSize(.mini)

            HStack {
                Text("GPU (\(monitor.gpuName))")
                    .font(compact ? .system(size: 9) : .caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(String(format: "%.0f %% • %.0f MB", monitor.gpuPercent, monitor.gpuAllocatedMB))
                    .font((compact ? Font.system(size: 9) : .caption2).monospacedDigit().bold())
            }
            ProgressView(value: min(1.0, monitor.gpuPercent / 100.0))
                .tint(.green)
                .controlSize(.mini)

            HStack {
                Text("NPU (ANE)")
                    .font(compact ? .system(size: 9) : .caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f %% • %@", monitor.npuPercent, monitor.npuStatus))
                    .font((compact ? Font.system(size: 9) : .caption2).monospacedDigit().bold())
                    .lineLimit(1)
            }
            ProgressView(value: min(1.0, monitor.npuPercent / 100.0))
                .tint(.purple)
                .controlSize(.mini)

            if !compact {
                Divider()
            }

            HStack {
                Text("記憶體 / 渲染")
                    .font(compact ? .system(size: 9) : .caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f MB • %.1f ms", monitor.memoryMB, monitor.lastRenderMs))
                    .font((compact ? Font.system(size: 9) : .caption2).monospacedDigit())
            }
        }
        .padding(compact ? 5 : 8)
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

/// Unified left-click handler for filmstrip cells:
/// - Plain click -> select single photo (sets anchor)
/// - Shift+Click -> range select from anchor to clicked photo
/// - Cmd+Click / Ctrl+Click -> toggle individual selection without opening context menu
/// Right-click passes through untouched so SwiftUI's `.contextMenu` opens cleanly.
struct FilmstripClickOverlay: NSViewRepresentable {
    var onPlainClick: () -> Void
    var onShiftClick: () -> Void
    var onToggleClick: () -> Void

    func makeNSView(context: Context) -> FilmstripClickNSView {
        let view = FilmstripClickNSView()
        view.onPlainClick = onPlainClick
        view.onShiftClick = onShiftClick
        view.onToggleClick = onToggleClick
        return view
    }

    func updateNSView(_ nsView: FilmstripClickNSView, context: Context) {
        nsView.onPlainClick = onPlainClick
        nsView.onShiftClick = onShiftClick
        nsView.onToggleClick = onToggleClick
    }
}

final class FilmstripClickNSView: NSView {
    var onPlainClick: (() -> Void)?
    var onShiftClick: (() -> Void)?
    var onToggleClick: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown else {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift) {
            onShiftClick?()
        } else if flags.contains(.command) || flags.contains(.control) {
            onToggleClick?()
        } else {
            onPlainClick?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        nil
    }
}

private struct InspectorResizeHandle: View {
    @Binding var width: Double
    let minWidth: Double
    let maxWidth: Double

    @State private var isHovering: Bool = false
    @State private var isDragging: Bool = false
    @State private var dragStartWidth: Double? = nil

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(isDragging ? Color.accentColor : (isHovering ? Color.primary.opacity(0.28) : Color(nsColor: .separatorColor).opacity(0.65)))
                .frame(width: isDragging || isHovering ? 2 : 1)
        }
        .frame(width: 5)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering != isHovering {
                isHovering = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
        }
        .onDisappear {
            if isHovering {
                isHovering = false
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = min(maxWidth, max(minWidth, width))
                        isDragging = true
                    }
                    let start = dragStartWidth ?? width
                    let proposed = start - Double(value.translation.width)
                    width = min(maxWidth, max(minWidth, proposed.rounded()))
                }
                .onEnded { _ in
                    dragStartWidth = nil
                    isDragging = false
                }
        )
        .help("拖曳調整右側工具列寬度（會自動記住）")
    }
}

private struct MLEnhanceLiveProgressOverlay: View {
    let state: MLEnhanceProgressState
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "brain")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    Text("ML 修圖 4 層引擎運算中")
                        .font(.headline)
                    Spacer()
                    Text(String(format: "%.0f%%", state.progress * 100.0))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }

                ProgressView(value: state.progress, total: 1.0)
                    .progressViewStyle(.linear)

                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    let elapsed = max(0.0, context.date.timeIntervalSince(state.startTime))
                    let eta: Double? = state.progress > 0.08 && state.progress < 0.99
                        ? elapsed * (1.0 - state.progress) / state.progress
                        : nil
                    HStack {
                        Text(state.currentPhase)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(
                            eta != nil
                                ? String(format: "已耗時 %.1fs · 預估剩餘 %.1fs", elapsed, eta!)
                                : String(format: "已耗時 %.1fs", elapsed)
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(state.steps) { step in
                        HStack(spacing: 8) {
                            stepIcon(for: step.status)
                                .frame(width: 14)
                            Text(step.title)
                                .font(.caption)
                            Spacer()
                            Text(step.status.label)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))

                HStack {
                    Spacer()
                    Button("取消", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                }
            }
            .padding(18)
            .frame(width: 440)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        }
    }

    @ViewBuilder
    private func stepIcon(for status: MLEnhanceStepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        case .running:
            ProgressView().controlSize(.mini)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .skipped:
            Image(systemName: "forward.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct SD15QueueStatusToast: View {
    @Bindable var viewModel: LibraryViewModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            let elapsed = viewModel.sd15StartedAt.map { max(0.0, ctx.date.timeIntervalSince($0)) } ?? 0.0
            let clamped = min(1.0, max(0.0, viewModel.sd15Progress))
            let isReroll = viewModel.sd15ActiveJob?.isReroll == true
            let isQwen = viewModel.sd15ActiveJob?.stroke.mode == .qwenGenerative
            let accent: Color = isQwen ? .purple : .cyan
            let engineLabel = isQwen ? "Qwen-2.1" : "FLUX.2-klein-4B"
            let queuedCount = viewModel.sd15JobQueue.count

            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                    .tint(accent)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(isReroll ? "✨ \(engineLabel) 重新生成中..." : "✨ \(engineLabel) 生成修復中...")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                        Text("\(Int((clamped * 100).rounded()))%")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                        Text(String(format: "%.1fs", elapsed))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if queuedCount > 0 {
                            Text("佇列 +\(queuedCount)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.75), in: Capsule())
                        }
                    }

                    ProgressView(value: clamped, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(.orange)
                        .frame(width: 250)

                    if !viewModel.sd15StatusDetail.isEmpty {
                        Text("▶ \(viewModel.sd15StatusDetail)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }

                Button("取消") {
                    viewModel.cancelSD15Queue()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
        }
    }
}

private struct Flux2DebugInspectorSheet: View {
    let snapshot: Flux2DebugSnapshot
    @Environment(\.dismiss) private var dismiss

    private func debugTile(title: String, subtitle: String, cgImage: CGImage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(4)
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1.0, contentMode: .fit)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            Text("\(cgImage.width) × \(cgImage.height) px")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("FLUX.2-klein-4B (MMDiT + SeedVR2) Debug 檢視", systemImage: "ladybug.fill")
                    .font(.headline)
                    .foregroundStyle(.cyan)
                Spacer()
                Button("關閉") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 14) {
                    Text("原始 ROI：\(Int(snapshot.roiPixelSize.width))×\(Int(snapshot.roiPixelSize.height)) px")
                    Text("最終補丁：\(Int(snapshot.outputPixelSize.width))×\(Int(snapshot.outputPixelSize.height)) px")
                    Text("量化：\(snapshot.quantBits)-bit")
                    Text("Steps：\(snapshot.steps)")
                    Text("超分：\(snapshot.upscalerUsed)")
                    Text(String(format: "耗時：%.2fs", snapshot.elapsedSeconds))
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)

                Text("邊界對齊：\(snapshot.borderMatchSummary)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text("Prompt：\(snapshot.prompt)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))

            let columns = [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10)
            ]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    debugTile(
                        title: "1. 切出來的原圖（無修圖基底 ROI）",
                        subtitle: "套用相同裁切／旋轉後的無調色原圖",
                        cgImage: snapshot.roiInput
                    )
                    debugTile(
                        title: "2. 筆刷遮罩（Mask）",
                        subtitle: "白色為重繪區域、黑色保留原圖",
                        cgImage: snapshot.maskImage
                    )
                    debugTile(
                        title: "3. AI 生成 + 無縫對色",
                        subtitle: "FLUX.2 (\(snapshot.steps) steps) · \(snapshot.upscalerUsed)",
                        cgImage: snapshot.colorMatchedOutput
                    )
                    debugTile(
                        title: "4. 套用目前風格後結果（\(snapshot.appliedStyleSummary)）",
                        subtitle: "將目前曝光、色彩、風格／智慧／ML 疊回後的最終畫面",
                        cgImage: snapshot.finalStyledComposite ?? snapshot.finalComposited
                    )
                }
            }
        }
        .padding(16)
        .frame(minWidth: 780, idealWidth: 860, minHeight: 680, idealHeight: 740)
    }
}

private struct QwenDebugInspectorSheet: View {
    let snapshot: QwenDebugSnapshot
    @Environment(\.dismiss) private var dismiss

    private func debugTile(title: String, subtitle: String, cgImage: CGImage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(4)
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1.0, contentMode: .fit)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            Text("\(cgImage.width) × \(cgImage.height) px")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Qwen-Image-Edit (Apple Silicon MLX) Debug 檢視", systemImage: "ladybug.fill")
                    .font(.headline)
                    .foregroundStyle(.purple)
                Spacer()
                Button("關閉") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 14) {
                    Text("原始 ROI：\(Int(snapshot.roiPixelSize.width))×\(Int(snapshot.roiPixelSize.height)) px")
                    Text("工作解析度：\(snapshot.workResolution)px")
                    Text("最終補丁：\(Int(snapshot.outputPixelSize.width))×\(Int(snapshot.outputPixelSize.height)) px")
                    Text("量化：\(snapshot.quantBits)-bit")
                    Text("Steps：\(snapshot.steps)")
                    Text("ESRGAN：\(snapshot.usedESRGAN ? "已啟用" : "未啟用")")
                    Text(String(format: "耗時：%.2fs", snapshot.elapsedSeconds))
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)

                Text("Apple Silicon 設定：\(snapshot.hardwareProfileSummary) · \(snapshot.borderMatchSummary)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text("Prompt：\(snapshot.prompt)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))

            let columns = [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10)
            ]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    debugTile(
                        title: "1. 原始 ROI 裁切",
                        subtitle: "依筆刷與參考框自原圖裁切（原解析度）",
                        cgImage: snapshot.roiInput
                    )
                    debugTile(
                        title: "2. Qwen-Image-Edit 原始輸出",
                        subtitle: "Apple Silicon MLX (\(snapshot.quantBits)-bit · \(snapshot.steps) steps)",
                        cgImage: snapshot.qwenRawOutput
                    )
                    debugTile(
                        title: "3. 邊界對齊 + ESRGAN 4× → 回原 ROI",
                        subtitle: "背景色調對齊 + 超分縮放回原框尺寸",
                        cgImage: snapshot.colorMatchedOutput
                    )
                    debugTile(
                        title: "4. 最終羽化貼回結果",
                        subtitle: "原 ROI 解析度 1:1 羽化融合回原圖",
                        cgImage: snapshot.finalComposited
                    )
                }
            }
        }
        .padding(16)
        .frame(minWidth: 780, idealWidth: 860, minHeight: 680, idealHeight: 740)
    }
}
