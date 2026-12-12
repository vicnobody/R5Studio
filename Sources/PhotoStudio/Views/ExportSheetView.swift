import AppKit
import SwiftUI

struct ExportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: LibraryViewModel

    @State private var format: ExportFormat = .hdrJPEG
    @State private var sizeChoice: SizeChoice = .large
    @State private var customLongEdge: Int = 3000
    @State private var jpegQuality: Double = 0.92
    @State private var superResScale: SuperResScale = .none
    @State private var destinationURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Desktop", isDirectory: true)

    enum SizeChoice: String, CaseIterable, Identifiable {
        case large = "大圖 (原尺寸)"
        case medium = "中圖 (4096px)"
        case small = "小圖 (2048px)"
        case custom = "自訂長邊"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("匯出 \(viewModel.selectedPhotoIDs.count) 張照片")
                .font(.title3.bold())

            Form {
                Picker("輸出格式", selection: $format) {
                    ForEach(ExportFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }

                Picker("尺寸預設", selection: $sizeChoice) {
                    ForEach(SizeChoice.allCases) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }

                HStack(spacing: 8) {
                    Picker("AI 超解析度放大", selection: $superResScale) {
                        ForEach(SuperResScale.allCases) { scale in
                            Text(scale.label).tag(scale)
                        }
                    }
                    .disabled(!viewModel.isSuperResModelAvailable)
                    .opacity(viewModel.isSuperResModelAvailable ? 1.0 : 0.6)

                    if !viewModel.isSuperResModelAvailable {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help("尚未下載 Real-ESRGAN x4 Core ML 模型（請至 輔助說明 → AI 模型與開源授權 下載），目前無法啟用 AI 超解析度放大")
                    }
                }
                .onAppear {
                    if !viewModel.isSuperResModelAvailable {
                        superResScale = .none
                    }
                }

                if sizeChoice == .custom {
                    HStack {
                        Text("長邊像素 (px)")
                        Spacer()
                        TextField("px", value: $customLongEdge, format: .number)
                            .frame(width: 90)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                if format.supportsQualitySlider {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("JPEG 壓縮畫質")
                            Spacer()
                            Text("\(Int(jpegQuality * 100))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $jpegQuality, in: 0.1...1.0, step: 0.02)
                    }
                }

                HStack {
                    Text("輸出資料夾")
                    Spacer()
                    Text(destinationURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Button("選擇...") {
                        pickDestinationFolder()
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                if format == .hdrJPEG {
                    Label("將寫入相容 Apple / Ultra HDR 的 Gain Map", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("開始匯出") {
                    let preset: ExportSizePreset = switch sizeChoice {
                    case .large: .large
                    case .medium: .medium
                    case .small: .small
                    case .custom: .custom(customLongEdge)
                    }
                    let options = ExportOptions(
                        format: format,
                        sizePreset: preset,
                        jpegQuality: jpegQuality,
                        superResScale: superResScale,
                        destinationDirectory: destinationURL
                    )
                    viewModel.exportSelected(options: options)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func pickDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationURL
        if panel.runModal() == .OK, let url = panel.url {
            destinationURL = url
        }
    }
}
