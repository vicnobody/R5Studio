import AppKit
import R5StudioCore
import SwiftUI

@main
struct R5StudioApp: App {
    @State private var viewModel = LibraryViewModel()
    @State private var showKeyboardShortcuts = false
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
                .sheet(isPresented: $showKeyboardShortcuts) {
                    KeyboardShortcutsSheet()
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

            CommandMenu(L("AI 工具", "AI Tools")) {
                Button(aiMenuTitle(.inpaint, L("AI 去人物 / 移除", "AI Object Removal"))) {
                    toggleAITool(.inpaint)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(aiMenuTitle(.denoise, L("AI 降噪", "AI Denoise"))) {
                    toggleAITool(.denoise)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(aiMenuTitle(.outpaint, L("AI 擴圖", "AI Outpaint"))) {
                    toggleAITool(.outpaint)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(aiMenuTitle(.styleTransfer, L("AI 風格轉換", "AI Style Transfer"))) {
                    toggleAITool(.styleTransfer)
                }
                .disabled(viewModel.primaryPhoto == nil)

                Button(aiMenuTitle(.colorMatch, L("參考色彩匹配", "Reference Color Match"))) {
                    toggleAITool(.colorMatch)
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
                Button(L("快捷鍵總覽...", "Keyboard Shortcuts...")) {
                    showKeyboardShortcuts = true
                }
                .keyboardShortcut("/", modifiers: [.command, .shift])
            }
        }

        Settings {
            AppSettingsView()
        }
    }

    private func toggleAITool(_ mode: AIToolMode) {
        viewModel.activeAITool = (viewModel.activeAITool == mode) ? .none : mode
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
        ("關於 R5Studio", "About R5Studio"),
        ("設定…", "Settings…"),
        ("偏好設定…", "Preferences…"),
        ("服務", "Services"),
        ("隱藏 R5Studio", "Hide R5Studio"),
        ("隱藏其他", "Hide Others"),
        ("顯示全部", "Show All"),
        ("結束 R5Studio", "Quit R5Studio"),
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
        ("R5Studio 輔助說明", "R5Studio Help"),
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
                    L("R5Studio 快捷鍵總覽", "R5Studio Keyboard Shortcuts"),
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

struct AppSettingsView: View {
    @Bindable private var languageManager = AppLanguageManager.shared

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

            Section(L("關於", "About")) {
                HStack {
                    Text("R5Studio")
                        .fontWeight(.medium)
                    Spacer()
                    Text(AppInfo.displayVersion)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 220)
        .onChange(of: languageManager.language) { _, newLanguage in
            AppMenuLocalizer.scheduleApply(for: newLanguage)
        }
    }
}
