import AppKit
import VividStudioCore
import SwiftUI

@main
struct VividStudioApp: App {
    @State private var viewModel = LibraryViewModel()
    @State private var showKeyboardShortcuts = false
    @State private var showAIFeaturesGuide = false
    @State private var showModelRegistry = false
    private let languageManager = AppLanguageManager.shared

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        AppMenuLocalizer.scheduleApply(for: AppLanguageManager.shared.language)
    }

    var body: some Scene {
        let _ = languageManager.language

        WindowGroup {
            ContentView(viewModel: viewModel)
                .frame(minWidth: 1120, minHeight: 720)
                .onAppear {
                    AppMenuLocalizer.scheduleApply(for: languageManager.language)
                }
                .onChange(of: languageManager.language) { _, newLanguage in
                    AppMenuLocalizer.scheduleApply(for: newLanguage)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    Flux2InpaintingEngine.shared.shutdownResidentWorker()
                }
                .sheet(isPresented: $showKeyboardShortcuts) {
                    KeyboardShortcutsSheet()
                }
                .sheet(isPresented: $showAIFeaturesGuide) {
                    AIFeaturesGuideSheet {
                        showAIFeaturesGuide = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            showModelRegistry = true
                        }
                    }
                }
                .sheet(isPresented: $showModelRegistry) {
                    ModelRegistrySheetView()
                }
        }
        .windowStyle(.automatic)
        .commands {
            CommandGroup(after: .newItem) {
                Button(L("從資料夾匯入...", "Import from Folder...")) {
                    viewModel.pickAndPrepareImportFolder()
                }
                .keyboardShortcut("i", modifiers: .command)

                Menu(L("從記憶卡匯入", "Import from Memory Card")) {
                    if viewModel.detectedCards.isEmpty {
                        Text(L("未偵測到記憶卡", "No Memory Cards Detected"))
                    } else {
                        ForEach(viewModel.detectedCards, id: \.self) { cardURL in
                            Button(L("匯入 \(cardURL.lastPathComponent)", "Import \(cardURL.lastPathComponent)")) {
                                viewModel.prepareImport(from: cardURL)
                            }
                        }
                    }
                    Divider()
                    Button(L("重新掃描記憶卡", "Rescan Memory Cards")) {
                        viewModel.refreshMountedCards()
                    }
                }

                Divider()

                Button(viewModel.isScanningDuplicates
                    ? L("偵測重複照片中...", "Scanning for Duplicates...")
                    : L("偵測重複照片...", "Detect Duplicate Photos...")) {
                    viewModel.scanForLibraryDuplicates()
                }
                .disabled(viewModel.isScanningDuplicates || viewModel.catalog == nil)

                Divider()

                Button(L("匯出所選照片...", "Export Selected Photos...")) {
                    viewModel.showExportSheet = true
                }
                .disabled(viewModel.selectedPhotoIDs.isEmpty)
            }

            CommandGroup(after: .sidebar) {
                Divider()

                Toggle(L("雙螢幕模式", "Dual-Screen Mode"), isOn: $viewModel.isDualScreenMode)
                    .keyboardShortcut("d", modifiers: [.command, .option])

                Button(L("交換雙螢幕", "Swap Screens")) {
                    viewModel.swapDualScreens()
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!viewModel.isDualScreenMode)

                Divider()

                Toggle(L("顯示左側邊欄", "Show Sidebar"), isOn: $viewModel.showSidebar)
                    .keyboardShortcut("l", modifiers: [.command, .option])

                Toggle(L("顯示右側編輯面板", "Show Inspector"), isOn: $viewModel.showInspector)
                    .keyboardShortcut("i", modifiers: [.command, .option])

                Toggle(L("顯示下方膠片列", "Show Filmstrip"), isOn: $viewModel.showFilmstrip)
                    .keyboardShortcut("f", modifiers: [.command, .option])

                Toggle(L("顯示直方圖", "Show Histogram"), isOn: $viewModel.showHistogram)

                Toggle(L("顯示 xPU 效能監控", "Show xPU Performance"), isOn: $viewModel.debugModeEnabled)

                Menu(L("編輯面板顯示", "Inspector Panels")) {
                    Toggle(L("風格", "Looks & AI"), isOn: $viewModel.showPanelLooks)
                    Toggle(L("光影", "Light"), isOn: $viewModel.showPanelLight)
                    Toggle(L("色彩", "Color"), isOn: $viewModel.showPanelColor)
                    Toggle(L("色階曲線", "Tone Curve & Levels"), isOn: $viewModel.showPanelCurveLevels)
                    Toggle(L("細節", "Detail"), isOn: $viewModel.showPanelDetail)
                    Toggle(L("HDR", "HDR"), isOn: $viewModel.showPanelHDR)
                    Toggle(L("鏡頭景深", "Lens Blur"), isOn: $viewModel.showPanelLensBlur)
                    Toggle(L("空間裁切", "Geometry & Crop"), isOn: $viewModel.showPanelGeometry)
                    Divider()
                    Button(L("全部顯示", "Show All Panels")) {
                        viewModel.showAllInspectorPanels()
                    }
                }

                Divider()

                Button(L("放大預覽", "Zoom In")) {
                    viewModel.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(viewModel.primaryPhoto == nil)

                Button(L("縮小預覽", "Zoom Out")) {
                    viewModel.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(viewModel.primaryPhoto == nil)

                Button(L("重設縮放 (100%)", "Actual Size (100%)")) {
                    viewModel.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(viewModel.primaryPhoto == nil)

                Divider()

                Button(L("原圖對比 (Before / After)", "Before / After")) {
                    viewModel.toggleBeforeAfter()
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(L("自動曝光與色彩", "Auto Tone")) {
                    viewModel.applyAutoTone()
                }
                .keyboardShortcut("u", modifiers: .command)
                .disabled(viewModel.primaryPhoto == nil)

                Button(L("裁切工具", "Crop Tool")) {
                    viewModel.isCropping.toggle()
                    viewModel.schedulePreviewRender()
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(L("空間參考線", "Spatial Guides")) {
                    viewModel.showSpatialGuides.toggle()
                }

                Button(L("參考照片對照", "Reference Split")) {
                    viewModel.showReferenceSplit.toggle()
                }

                Divider()

                Button(L("全選目前篩選照片", "Select All Filtered Photos")) {
                    viewModel.selectAllFiltered()
                }
                .disabled(viewModel.filteredPhotos.isEmpty)

                Divider()

                Menu(L("介面語言 (Language)", "Language")) {
                    ForEach(AppLanguage.allCases) { lang in
                        Button(languageManager.language == lang ? "✓ \(lang.displayName)" : lang.displayName) {
                            languageManager.language = lang
                        }
                    }
                }
            }

            CommandMenu(L("模型與智慧工具", "Smart & ML Tools")) {
                Button(
                    aiMenuTitle(
                        .inpaint,
                        viewModel.isGenerativeInpaintAvailable
                            ? L("AI 去人物 / 移除", "AI Object Removal")
                            : L("AI 去人物 / 移除 (需本機推論環境)", "AI Object Removal (Requires Local ML Runner)")
                    )
                ) {
                    toggleAITool(.inpaint)
                }
                .disabled(viewModel.primaryPhoto == nil || !viewModel.isGenerativeInpaintAvailable)

                Button(aiMenuTitle(.denoise, L("GPU 降噪", "GPU Denoise"))) {
                    toggleAITool(.denoise)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(
                    aiMenuTitle(
                        .outpaint,
                        viewModel.isGenerativeOutpaintAvailable
                            ? L("AI 擴圖", "AI Outpaint")
                            : L("AI 擴圖 (需本機推論環境)", "AI Outpaint (Requires Local ML Runner)")
                    )
                ) {
                    toggleAITool(.outpaint)
                }
                .disabled(viewModel.primaryPhoto == nil || !viewModel.isGenerativeOutpaintAvailable)

                Button(aiMenuTitle(.colorMatch, L("參考色彩匹配", "Reference Color Match"))) {
                    toggleAITool(.colorMatch)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(aiMenuTitle(.healingBrush, L("修復筆刷 (J)", "Healing Brush (J)"))) {
                    toggleAITool(.healingBrush)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Divider()

                Button(L("縮小筆刷 ([)", "Decrease Brush Size ([)")) {
                    viewModel.adjustActiveBrushSize(delta: -6)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(viewModel.activeAITool != .healingBrush && viewModel.activeAITool != .inpaint)

                Button(L("放大筆刷 (])", "Increase Brush Size (])")) {
                    viewModel.adjustActiveBrushSize(delta: 6)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(viewModel.activeAITool != .healingBrush && viewModel.activeAITool != .inpaint)

                Divider()

                Button(
                    viewModel.isSAMSelectionAvailable
                        ? L("SAM 2.1 點選物件遮罩", "SAM 2.1 Object Selection")
                        : L("SAM 2.1 點選物件遮罩 (需下載完整模型)", "SAM 2.1 Object Selection (Requires Full Model)")
                ) {
                    viewModel.toggleSAMObjectSelection()
                }
                .disabled(viewModel.primaryPhoto == nil || !viewModel.isSAMSelectionAvailable || viewModel.isGeneratingMask)

                Button(L("一鍵主體遮罩", "Subject Mask")) {
                    viewModel.createVisionMask(kind: .subject)
                }
                .disabled(viewModel.primaryPhoto == nil || viewModel.isGeneratingMask)

                Button(L("一鍵人像遮罩", "Person Mask")) {
                    viewModel.createVisionMask(kind: .person)
                }
                .disabled(viewModel.primaryPhoto == nil || viewModel.isGeneratingMask)

                Button(L("一鍵天空遮罩", "Sky Mask")) {
                    viewModel.createVisionMask(kind: .sky)
                }
                .disabled(viewModel.primaryPhoto == nil || viewModel.isGeneratingMask)

                Button(L("人臉對焦品質評分", "Face Focus Quality Score")) {
                    viewModel.evaluatePrimaryFaceFocusQuality()
                }
                .disabled(viewModel.primaryPhoto == nil)

                Divider()

                Button(L("確認套用暫存 AI 效果", "Apply Staged AI Edits")) {
                    viewModel.commitStagedAIEdits()
                }
                .disabled(!viewModel.hasStagedAIEdits)

                Button(L("取消暫存 AI 效果", "Cancel Staged AI Edits")) {
                    viewModel.cancelStagedAIEdits()
                }
                .disabled(!viewModel.hasStagedAIEdits && viewModel.aiMaskStrokes.isEmpty && viewModel.aiMaskBox == nil)

                Button(L("清除此照片 AI 效果", "Clear AI Edits for Photo")) {
                    viewModel.resetAIEdits()
                }
                .disabled(viewModel.primaryPhoto == nil)
            }

            CommandGroup(replacing: .help) {
                Button(L("AI 功能使用指南...", "AI Features Guide...")) {
                    showAIFeaturesGuide = true
                }

                Button(L("快捷鍵總覽...", "Keyboard Shortcuts...")) {
                    showKeyboardShortcuts = true
                }
                .keyboardShortcut("/", modifiers: [.command, .shift])

                Divider()

                Button(L("AI 模型與開源授權...", "AI Models & Open-Source Licenses...")) {
                    showModelRegistry = true
                }
            }
        }

        Settings {
            AppSettingsView(viewModel: viewModel)
        }
    }

    private func toggleAITool(_ mode: AIToolMode) {
        if mode == .healingBrush {
            viewModel.toggleHealingBrushTool()
            return
        }
        let next: AIToolMode = (viewModel.activeAITool == mode) ? .none : mode
        viewModel.activeAITool = next
    }

    private func aiMenuTitle(_ mode: AIToolMode, _ title: String) -> String {
        viewModel.activeAITool == mode ? "✓ \(title)" : title
    }
}

@MainActor
enum AppMenuLocalizer {
    private static let topLevelPairs: [(zh: String, en: String)] = [
        ("檔案", "File"),
        ("編輯", "Edit"),
        ("檢視", "View"),
        ("視窗", "Window"),
        ("輔助說明", "Help"),
    ]

    private static let itemPairs: [(zh: String, en: String)] = [
        // App menu
        ("關於 VividStudio", "About VividStudio"),
        ("設定…", "Settings…"),
        ("偏好設定…", "Preferences…"),
        ("服務", "Services"),
        ("隱藏 VividStudio", "Hide VividStudio"),
        ("隱藏其他", "Hide Others"),
        ("顯示全部", "Show All"),
        ("結束 VividStudio", "Quit VividStudio"),
        // File menu
        ("新增視窗", "New Window"),
        ("新增標籤頁", "New Tab"),
        ("關閉", "Close"),
        ("關閉視窗", "Close Window"),
        ("全部關閉", "Close All"),
        // Edit menu
        ("復原", "Undo"),
        ("重做", "Redo"),
        ("剪下", "Cut"),
        ("拷貝", "Copy"),
        ("貼上", "Paste"),
        ("貼上並符合樣式", "Paste and Match Style"),
        ("刪除", "Delete"),
        ("全選", "Select All"),
        ("尋找", "Find"),
        ("拼字和文法", "Spelling and Grammar"),
        ("替代", "Substitutions"),
        ("轉換", "Transformations"),
        ("語音", "Speech"),
        ("開始聽寫…", "Start Dictation…"),
        ("表情符號與符號", "Emoji & Symbols"),
        // View menu
        ("顯示工具列", "Show Toolbar"),
        ("隱藏工具列", "Hide Toolbar"),
        ("自訂工具列…", "Customize Toolbar…"),
        ("顯示標籤頁列", "Show Tab Bar"),
        ("隱藏標籤頁列", "Hide Tab Bar"),
        ("顯示所有標籤頁", "Show All Tabs"),
        ("進入全螢幕", "Enter Full Screen"),
        ("離開全螢幕", "Exit Full Screen"),
        // Window menu
        ("縮到最小", "Minimize"),
        ("縮放", "Zoom"),
        ("填滿", "Fill"),
        ("置中", "Center"),
        ("移動與調整大小", "Move & Resize"),
        ("全螢幕並排顯示", "Full Screen Tile"),
        ("從組合中移除視窗", "Remove Window from Set"),
        ("將視窗移至螢幕左側", "Move Window to Left Side of Screen"),
        ("將視窗移至螢幕右側", "Move Window to Right Side of Screen"),
        ("將視窗並排顯示於螢幕左側", "Tile Window to Left of Screen"),
        ("將視窗並排顯示於螢幕右側", "Tile Window to Right of Screen"),
        ("取代並排顯示的視窗", "Replace Tiled Window"),
        ("顯示上一個標籤頁", "Show Previous Tab"),
        ("顯示下一個標籤頁", "Show Next Tab"),
        ("將標籤頁移至新視窗", "Move Tab to New Window"),
        ("合併所有視窗", "Merge All Windows"),
        ("將此程式所有視窗移至最前", "Bring All to Front"),
        // Help menu
        ("VividStudio 輔助說明", "VividStudio Help"),
    ]

    static func scheduleApply(for language: AppLanguage) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                apply(for: language)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            MainActor.assumeIsolated {
                apply(for: language)
            }
        }
    }

    static func apply(for language: AppLanguage) {
        guard let mainMenu = NSApplication.shared.mainMenu else { return }

        var helpSubmenu: NSMenu?

        for item in mainMenu.items {
            let currentTitle = item.submenu?.title ?? item.title
            let isHelpMenu = (item.submenu === NSApplication.shared.helpMenu)
                || currentTitle == "Help"
                || currentTitle == "輔助說明"
                || item.title == "Help"
                || item.title == "輔助說明"

            if isHelpMenu {
                let localizedHelp = (language == .zhHant) ? "輔助說明" : "Help"
                item.title = localizedHelp
                item.submenu?.title = localizedHelp
                helpSubmenu = item.submenu
            } else if let localized = localizedTitle(for: currentTitle, in: topLevelPairs, language: language)
                        ?? localizedTitle(for: item.title, in: topLevelPairs, language: language) {
                item.title = localized
                item.submenu?.title = localized
            }

            if let submenu = item.submenu {
                localizeSubmenu(submenu, for: language)
            }
        }

        if helpSubmenu == nil {
            let localizedHelp = (language == .zhHant) ? "輔助說明" : "Help"
            let helpItem = NSMenuItem(title: localizedHelp, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: localizedHelp)
            helpItem.submenu = submenu
            mainMenu.addItem(helpItem)
            helpSubmenu = submenu
        }

        if let helpSubmenu {
            NSApplication.shared.helpMenu = helpSubmenu
        }
    }

    private static func localizeSubmenu(_ menu: NSMenu, for language: AppLanguage) {
        for item in menu.items {
            if item.isSeparatorItem { continue }

            let title = item.title
            if let localized = localizedTitle(for: title, in: itemPairs, language: language) {
                item.title = localized
                if let child = item.submenu {
                    child.title = localized
                }
            } else if title == "Settings..." {
                item.title = (language == .zhHant) ? "設定…" : "Settings…"
            } else if title == "Preferences..." {
                item.title = (language == .zhHant) ? "偏好設定…" : "Preferences…"
            } else if title.hasPrefix("Undo ") && language == .zhHant {
                item.title = "復原 " + title.dropFirst("Undo ".count)
            } else if title.hasPrefix("復原 ") && language == .english {
                item.title = "Undo " + title.dropFirst("復原 ".count)
            } else if title.hasPrefix("Redo ") && language == .zhHant {
                item.title = "重做 " + title.dropFirst("Redo ".count)
            } else if title.hasPrefix("重做 ") && language == .english {
                item.title = "Redo " + title.dropFirst("重做 ".count)
            }

            if let child = item.submenu {
                localizeSubmenu(child, for: language)
            }
        }
    }

    private static func localizedTitle(
        for title: String,
        in pairs: [(zh: String, en: String)],
        language: AppLanguage
    ) -> String? {
        for pair in pairs {
            if title == pair.zh || title == pair.en {
                return (language == .zhHant) ? pair.zh : pair.en
            }
        }
        return nil
    }
}

struct KeyboardShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let languageManager = AppLanguageManager.shared

    private struct ShortcutItem: Identifiable {
        let id = UUID()
        let keys: String
        let zhTitle: String
        let enTitle: String
    }

    private struct ShortcutSection: Identifiable {
        let id = UUID()
        let zhHeader: String
        let enHeader: String
        let items: [ShortcutItem]
    }

    private let sections: [ShortcutSection] = [
        ShortcutSection(
            zhHeader: "瀏覽與多選",
            enHeader: "Navigation & Selection",
            items: [
                ShortcutItem(keys: "← / →", zhTitle: "上一張 / 下一張照片", enTitle: "Previous / Next Photo"),
                ShortcutItem(keys: "⌘A", zhTitle: "全選目前篩選照片", enTitle: "Select All Filtered Photos"),
                ShortcutItem(keys: "Shift + Click", zhTitle: "範圍連續多選照片", enTitle: "Range Multi-Select Photos"),
                ShortcutItem(keys: "Ctrl + Click", zhTitle: "切換單張多選 / 右鍵選單", enTitle: "Toggle Selection / Context Menu"),
            ]
        ),
        ShortcutSection(
            zhHeader: "縮放與檢視",
            enHeader: "Zoom & View",
            items: [
                ShortcutItem(keys: "Ctrl + / - / 0", zhTitle: "放大 / 縮小 / 重設縮放", enTitle: "Zoom In / Zoom Out / Reset Zoom"),
                ShortcutItem(keys: "\\", zhTitle: "原圖對比 (Before / After)", enTitle: "Before / After Comparison"),
                ShortcutItem(keys: "⌘⌥D", zhTitle: "切換雙螢幕模式", enTitle: "Toggle Dual-Screen Mode"),
                ShortcutItem(keys: "⌘⌥S", zhTitle: "交換雙螢幕內容", enTitle: "Swap Dual Screens"),
            ]
        ),
        ShortcutSection(
            zhHeader: "編輯、評等與檔案",
            enHeader: "Editing, Ratings & Files",
            items: [
                ShortcutItem(keys: "R", zhTitle: "開啟 / 關閉裁切工具", enTitle: "Toggle Crop Tool"),
                ShortcutItem(keys: "1 – 5", zhTitle: "設定 1 至 5 星評等", enTitle: "Set 1–5 Star Rating"),
                ShortcutItem(keys: "⌘I", zhTitle: "從資料夾匯入照片", enTitle: "Import from Folder"),
                ShortcutItem(keys: "⌘E", zhTitle: "匯出所選照片", enTitle: "Export Selected Photos"),
            ]
        ),
    ]

    var body: some View {
        let _ = languageManager.language

        VStack(spacing: 0) {
            HStack {
                Label(
                    L("VividStudio 快捷鍵總覽", "VividStudio Keyboard Shortcuts"),
                    systemImage: "keyboard"
                )
                .font(.title3.weight(.semibold))
                Spacer()
                Button(L("完成", "Done")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L(section.zhHeader, section.enHeader))
                                .font(.headline)
                                .foregroundStyle(.secondary)

                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                    HStack {
                                        Text(L(item.zhTitle, item.enTitle))
                                            .font(.body)
                                        Spacer()
                                        Text(item.keys)
                                            .font(.system(.callout, design: .monospaced).weight(.medium))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)

                                    if index < section.items.count - 1 {
                                        Divider()
                                            .padding(.leading, 12)
                                    }
                                }
                            }
                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 480, height: 470)
    }
}

private struct AIFeatureGuideItem: Identifiable {
    let id = UUID()
    let icon: String
    let zhTitle: String
    let enTitle: String
    let zhLocation: String
    let enLocation: String
    let zhSteps: [String]
    let enSteps: [String]
}

struct AIFeaturesGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var languageManager = AppLanguageManager.shared
    var onOpenModelRegistry: () -> Void

    private let items: [AIFeatureGuideItem] = [
        AIFeatureGuideItem(
            icon: "wand.and.stars",
            zhTitle: "1. AI 自動調色 & 3D LUT",
            enTitle: "1. AI Auto Tone & 3D LUT",
            zhLocation: "右側調整欄 → 「風格」區塊",
            enLocation: "Right Inspector → \"Style\" section",
            zhSteps: [
                "點選「自動」讓 AI 分析影像直方圖並自動平衡曝光、對比與白平衡。",
                "系統會自動偵測 HDR / SDR 動態範圍並保護高光，避免過曝。",
                "亦可直接點選內建 3D LUT 膠片／風格預設，再微調下方光影滑桿。"
            ],
            enSteps: [
                "Click \"Auto\" to analyze the image histogram and balance exposure, contrast, and white balance.",
                "HDR/SDR dynamic range is detected automatically with highlight roll-off to prevent clipping.",
                "Pick any built-in 3D LUT preset, then fine-tune using the tone and color sliders below."
            ]
        ),
        AIFeatureGuideItem(
            icon: "person.crop.rectangle",
            zhTitle: "2. 一鍵智慧遮罩（主體 / 人像 / 天空）",
            enTitle: "2. One-Click Smart Masks (Subject / Person / Sky)",
            zhLocation: "右側「編輯對象」列（+主體 / +）或上方「AI 工具」選單",
            enLocation: "Right Inspector \"Edit Target\" bar (+Subject / +) or top \"AI Tools\" menu",
            zhSteps: [
                "點選「+主體」或「+」選擇「主體 / 人像 / 天空」建立局部遮罩圖層。",
                "選取該遮罩後，直接拖曳光影、色彩、細節滑桿即可只對該區域調色。",
                "可於遮罩列調整「羽化」、切換「反轉遮罩」，或開啟「顯示遮罩」檢視範圍。"
            ],
            enSteps: [
                "Click \"+Subject\" or \"+\" to create a Subject, Person, or Sky mask layer.",
                "With the mask selected, drag any Light, Color, or Detail slider to adjust that region locally.",
                "Use the mask bar to adjust Feather, toggle Invert, or enable Show Mask Overlay."
            ]
        ),
        AIFeatureGuideItem(
            icon: "camera.aperture",
            zhTitle: "3. 鏡頭景深模擬 & 點選對焦",
            enTitle: "3. Lens Depth Simulation & Tap-to-Focus",
            zhLocation: "右側調整欄 → 「鏡頭景深」區塊",
            enLocation: "Right Inspector → \"Lens Depth\" section",
            zhSteps: [
                "開啟「啟用」並調整光圈／景深強度，模擬淺景深散景效果。",
                "點選「點選對焦」後，直接在照片畫面上點擊任一點設定對焦平面與散景。"
            ],
            enSteps: [
                "Turn on \"Enable\" and adjust blur/aperture intensity to simulate shallow depth-of-field bokeh.",
                "Click \"Tap to Focus\", then click anywhere on the photo canvas to set the focus plane."
            ]
        ),
        AIFeatureGuideItem(
            icon: "sparkles.rectangle.stack",
            zhTitle: "4. GPU 降噪 / AI 去人物 / 擴圖 / 參考色彩匹配",
            enTitle: "4. GPU Denoise / AI Remove / Outpaint / Color Match",
            zhLocation: "上方選單「模型與智慧工具」",
            enLocation: "Top menu bar → \"Smart & ML Tools\"",
            zhSteps: [
                "從「模型與智慧工具」選單選擇「GPU 降噪」、「AI 去人物 / 移除」、「AI 擴圖」或「參考照片色彩匹配」。",
                "依畫面上方工具列提示操作（如塗抹欲移除區域或選擇參考照片），可先暫存並疊加多項效果。",
                "確認預覽滿意後，點擊畫面上方工具列的「確認套用」寫入編輯紀錄。"
            ],
            enSteps: [
                "Choose GPU Denoise, AI Remove/Inpaint, AI Outpaint, or Reference Color Match from \"Smart & ML Tools\".",
                "Follow the top canvas toolbar (e.g., brush over objects or pick a reference photo) to stage one or more effects.",
                "When satisfied with the preview, click \"Apply\" in the top toolbar to commit."
            ]
        ),
        AIFeatureGuideItem(
            icon: "photo.stack",
            zhTitle: "5. 找相似照片 & 連拍人臉對焦評分",
            enTitle: "5. Find Similar Photos & Burst Face Focus Scoring",
            zhLocation: "左側欄「找相似」按鈕；上方選單「AI 工具 → 人臉對焦品質評分」",
            enLocation: "Left Sidebar \"Find Similar\"; Top menu \"AI Tools → Face Focus Quality Score\"",
            zhSteps: [
                "將滑鼠移至視窗左緣開啟左側欄，選取照片後點擊「找相似」快速篩出構圖與色調相近的照片。",
                "於「AI 工具」執行「人臉對焦品質評分」，系統會自動評估連拍中人眼／人臉銳利度並標示推薦張數。"
            ],
            enSteps: [
                "Hover at the left edge to open the sidebar, select a photo, and click \"Find Similar\" to surface visually similar shots.",
                "Run \"Face Focus Quality Score\" from \"AI Tools\" to rank sharpness across burst portraits."
            ]
        ),
        AIFeatureGuideItem(
            icon: "arrow.up.left.and.arrow.down.right",
            zhTitle: "6. AI 超解析度匯出（2x / 4x）",
            enTitle: "6. AI Super-Resolution Export (2x / 4x)",
            zhLocation: "匯出視窗（⌘E）→ 超解析度倍率",
            enLocation: "Export Sheet (⌘E) → Super-Resolution Scale",
            zhSteps: [
                "按下 ⌘E（或選單「檔案 → 匯出...」）開啟匯出視窗。",
                "在解析度設定中選擇「2x」或「4x」AI 超解析度放大，即可輸出高畫質大圖。"
            ],
            enSteps: [
                "Press ⌘E (or \"File → Export...\") to open the Export sheet.",
                "Select \"2x\" or \"4x\" under AI Super-Resolution to upscale cleanly during export."
            ]
        ),
        AIFeatureGuideItem(
            icon: "arrow.down.circle",
            zhTitle: "7. 選用模型下載與授權管理",
            enTitle: "7. Optional AI Model Downloads & Licenses",
            zhLocation: "上方選單「輔助說明 → AI 模型與開源授權...」",
            enLocation: "Top menu → \"Help → AI Models & Open-Source Licenses...\"",
            zhSteps: [
                "進階 AI 功能（如高階超解析、去人物／擴圖等）使用的 CoreML / ONNX 模型可按需下載。",
                "隨時開啟「AI 模型與開源授權...」查看下載進度、儲存路徑與各模型開源授權條款。"
            ],
            enSteps: [
                "Optional CoreML / ONNX models for advanced AI tools can be downloaded on demand.",
                "Open \"AI Models & Open-Source Licenses...\" anytime to manage downloads, storage location, and licenses."
            ]
        ),
    ]

    var body: some View {
        let _ = languageManager.language

        VStack(spacing: 0) {
            HStack {
                Label(
                    L("VividStudio AI 功能使用指南", "VividStudio AI Features Guide"),
                    systemImage: "sparkles"
                )
                .font(.title3.weight(.semibold))
                Spacer()
                Button(L("AI 模型管理...", "AI Models...")) {
                    onOpenModelRegistry()
                }
                .controlSize(.small)

                Button(L("完成", "Done")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: item.icon)
                                    .foregroundStyle(.tint)
                                    .frame(width: 18)
                                Text(L(item.zhTitle, item.enTitle))
                                    .font(.headline)
                            }

                            Text(L("位置：\(item.zhLocation)", "Where: \(item.enLocation)"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 26)

                            VStack(alignment: .leading, spacing: 4) {
                                let steps = languageManager.language == .zhHant ? item.zhSteps : item.enSteps
                                ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text("\(idx + 1).")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(step)
                                            .font(.callout)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.leading, 26)
                            .padding(.top, 2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 620, height: 580)
    }
}

struct AppSettingsView: View {
    @Bindable var viewModel: LibraryViewModel
    @Bindable private var languageManager = AppLanguageManager.shared
    @AppStorage(ImagePipeline.cacheLimitUserDefaultsKey) private var cacheLimitGB: Double = 2.0
    @State private var learnedSamples: Int = VicPreferenceLearner.shared.totalSamples

    private let cacheLimitOptions: [Double] = [0.5, 1.0, 2.0, 4.0, 8.0, 16.0]

    var body: some View {
        Form {
            Section(L("語言 / Language", "Language / 語言")) {
                Picker(L("介面語言", "Interface Language"), selection: $languageManager.language) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.segmented)

                Text(L("切換語言後將立即套用至主介面與上方選單。", "Changes apply immediately to the interface and top menus."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("AI 生成常駐引擎（二選一）", "Resident AI Generative Engine")) {
                Picker(L("常駐記憶體引擎", "Resident Engine"), selection: $viewModel.residentGenerativeEngine) {
                    ForEach(ResidentGenerativeEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text(L("常駐狀態", "Resident Status"))
                    Spacer()
                    Text(viewModel.residentEngineStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(L("開啟 App 時僅自動預載所選引擎並常駐於記憶體中（直到關閉 App 才釋放），另一引擎不會自動預載以節省記憶體。預設為 FLUX.2-klein-4B。", "Only the selected engine is preloaded and kept resident in memory until the app quits; the other engine is not preloaded to save RAM. Defaults to FLUX.2-klein-4B."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("圖庫快取與維護", "Library Cache & Maintenance")) {
                Picker(L("快取空間上限", "Cache Limit"), selection: $cacheLimitGB) {
                    ForEach(cacheLimitOptions, id: \.self) { gb in
                        Text(cacheLimitLabel(for: gb)).tag(gb)
                    }
                }

                HStack {
                    Text(L("目前 .r5studio 快取用量", "Current .r5studio Cache Usage"))
                    Spacer()
                    Text(String(format: "%.1f MB", viewModel.libraryCacheMB))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    if let summary = viewModel.lastCleanupSummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    Button(viewModel.isCleaningLibrary
                        ? L("清理中...", "Cleaning...")
                        : L("清理孤立快取", "Clean Orphaned Cache")) {
                        viewModel.runLibraryCleanup(silent: false)
                    }
                    .disabled(viewModel.isCleaningLibrary || viewModel.catalog == nil)
                }

                Text(L("超過上限時將自動依最近最少使用 (LRU) 原則清理舊的預覽快取。", "When exceeded, older preview cache files are automatically evicted using LRU."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("個人化 AI 風格學習", "Personalized AI Style Learning")) {
                HStack {
                    Text(L("已從 \(learnedSamples) 張照片的微調中學習", "Learned from \(learnedSamples) photo adjustment(s)"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("重設學習偏好", "Reset Learned Preferences")) {
                        VicPreferenceLearner.shared.reset()
                        learnedSamples = VicPreferenceLearner.shared.totalSamples
                    }
                    .disabled(learnedSamples == 0)
                }

                Text(L("Vic 風格與 AI 建議會依照您每張照片的後續微調，在亮景、室內、低光場景中逐步學習您的偏好。", "Vic Style and AI Suggestions gradually adapt to your follow-up slider tweaks across bright, indoor, and low-light scenes."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("關於", "About")) {
                HStack {
                    Text("VividStudio")
                        .fontWeight(.medium)
                    Spacer()
                    Text(AppInfo.displayVersion)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 550)
        .onAppear {
            learnedSamples = VicPreferenceLearner.shared.totalSamples
            viewModel.refreshResidentEngineStatus()
        }
        .onChange(of: languageManager.language) { _, newLanguage in
            AppMenuLocalizer.scheduleApply(for: newLanguage)
        }
        .onChange(of: cacheLimitGB) { _, newValue in
            viewModel.updateCacheLimitGB(newValue)
        }
    }

    private func cacheLimitLabel(for gb: Double) -> String {
        if gb == 0.5 {
            return "0.5 GB"
        } else if gb == 2.0 {
            return L("2 GB (預設)", "2 GB (Default)")
        } else {
            return String(format: "%.0f GB", gb)
        }
    }
}

struct ModelRegistrySheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var downloader = ModelDownloader.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("AI 模型與開源授權", "AI Models & Open-Source Licenses"))
                        .font(.title2.bold())
                    Text(ModelRegistry.modelsDirectory.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(L("打開模型資料夾", "Reveal Folder")) {
                    let dir = ModelRegistry.modelsDirectory
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([dir])
                }
                .controlSize(.small)

                Button(L("關閉", "Close")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(ModelRegistry.allModels) { spec in
                        modelRow(spec)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 660, height: 540)
    }

    @ViewBuilder
    private func modelRow(_ spec: AIModelSpec) -> some View {
        let isDownloading = downloader.isDownloading.contains(spec.id)
        let isInstalled = downloader.isInstalled(spec)
        let progress = downloader.downloadProgress[spec.id] ?? 0.0
        let hardwareTag = hardwareBadgeLabel(spec.hardware)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(spec.name)
                    .font(.headline)

                Text(spec.category)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14), in: Capsule())

                Text(hardwareTag)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(hardwareTag.contains("ANE") ? Color.accentColor : Color.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (hardwareTag.contains("ANE") ? Color.accentColor : Color.orange).opacity(0.14),
                        in: Capsule()
                    )

                Text(spec.sizeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                statusAndActionView(
                    spec: spec,
                    isDownloading: isDownloading,
                    isInstalled: isInstalled,
                    progress: progress
                )
            }

            Text(spec.description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Label(spec.license, systemImage: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Text("•")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Text(spec.repoID)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if isDownloading {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }

            if let err = downloader.errors[spec.id], !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.7)
        )
    }

    @ViewBuilder
    private func statusAndActionView(
        spec: AIModelSpec,
        isDownloading: Bool,
        isInstalled: Bool,
        progress: Double
    ) -> some View {
        if spec.isBuiltIn {
            Text(L("內建", "Built-in"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.14), in: Capsule())
        } else if isDownloading {
            HStack(spacing: 6) {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(L("取消", "Cancel")) {
                    downloader.cancel(spec.id)
                }
                .controlSize(.small)
            }
        } else if isInstalled {
            HStack(spacing: 6) {
                Text(L("已安裝", "Installed"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.14), in: Capsule())

                Button(L("刪除", "Delete"), role: .destructive) {
                    downloader.remove(spec)
                }
                .controlSize(.small)
            }
        } else {
            Button(L("下載", "Download")) {
                downloader.download(spec)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    private func hardwareBadgeLabel(_ hardware: String) -> String {
        let hasANE = hardware.localizedCaseInsensitiveContains("ANE")
            || hardware.localizedCaseInsensitiveContains("Neural Engine")
        let hasGPU = hardware.localizedCaseInsensitiveContains("GPU")
        if hasANE && hasGPU { return "ANE / GPU" }
        if hasANE { return "ANE" }
        if hasGPU { return "GPU" }
        return hardware
    }
}
