import AppKit
import SwiftUI

struct ImportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: LibraryViewModel

    @State private var skipExisting: Bool = true
    @State private var hideExisting: Bool = false
    @State private var autoApplyVicStyle: Bool = false

    private let columns = [
        GridItem(.adaptive(minimum: 148, maximum: 170), spacing: 12)
    ]

    private var visibleIndices: [Int] {
        viewModel.importCandidates.indices.filter { idx in
            if hideExisting && viewModel.importCandidates[idx].alreadyExists {
                return false
            }
            return true
        }
    }

    private var selectedCount: Int {
        viewModel.importCandidates.filter { $0.isSelected && !(skipExisting && $0.alreadyExists) }.count
    }

    private var newCount: Int {
        viewModel.importCandidates.filter { !$0.alreadyExists }.count
    }

    private var existingCount: Int {
        viewModel.importCandidates.filter { $0.alreadyExists }.count
    }

    private var thumbnailMatchCount: Int {
        viewModel.importCandidates.filter { $0.duplicateMatch == .thumbnailPerceptual }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("選擇要匯入的照片")
                            .font(.title3.bold())
                        Text("快速比對：Metadata + 縮圖")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    if let source = viewModel.importSourceURL {
                        let visualNote = thumbnailMatchCount > 0 ? "，含畫面相似 \(thumbnailMatchCount) 張" : ""
                        Text("來源：\(source.path)（共 \(viewModel.importCandidates.count) 張：新照片 \(newCount) 張，已存在 \(existingCount) 張\(visualNote)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("重新偵測") {
                    if let src = viewModel.importSourceURL {
                        viewModel.prepareImport(from: src)
                    }
                }
                .controlSize(.small)
                .disabled(viewModel.isScanningImport)
            }
            .padding(16)

            Divider()

            // Action Bar
            HStack(spacing: 12) {
                Toggle("略過資料夾內已存在的照片", isOn: $skipExisting)
                    .controlSize(.small)
                    .onChange(of: skipExisting) { _, newValue in
                        if newValue {
                            for idx in viewModel.importCandidates.indices where viewModel.importCandidates[idx].alreadyExists {
                                viewModel.importCandidates[idx].isSelected = false
                            }
                        }
                    }

                Toggle("隱藏已存在", isOn: $hideExisting)
                    .controlSize(.small)

                Toggle("匯入時自動套用 Vic 風格（依場景自動調整）", isOn: $autoApplyVicStyle)
                    .controlSize(.small)

                Spacer()

                Button("全選新照片") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = !viewModel.importCandidates[idx].alreadyExists
                    }
                }
                .controlSize(.small)

                Button("全選全部") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = true
                    }
                }
                .controlSize(.small)

                Button("全部取消") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = false
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            // Content Grid
            if viewModel.isScanningImport {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在並行掃描照片（快速 Metadata 與縮圖畫面比對）...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.importCandidates.isEmpty {
                ContentUnavailableView(
                    "找不到支援的照片",
                    systemImage: "photo.badge.exclamationmark",
                    description: Text("支援 Canon CR3 / CR2 / DNG / JPG / HEIF / PNG / TIFF")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(visibleIndices, id: \.self) { idx in
                            ImportCandidateCell(
                                candidate: $viewModel.importCandidates[idx],
                                skipExisting: skipExisting
                            )
                        }
                    }
                    .padding(16)
                }
            }

            Divider()

            // Footer
            HStack {
                Text("已勾選 \(selectedCount) 張準備匯入至 ~/Pictures/R5Studio")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("匯入 (\(selectedCount))") {
                    viewModel.executeSelectedImport(skipExisting: skipExisting, autoApplyVicStyle: autoApplyVicStyle)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCount == 0 || viewModel.isScanningImport)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 780, height: 560)
    }
}

struct ImportCandidateCell: View {
    @Binding var candidate: ImportCandidate
    let skipExisting: Bool

    @State private var thumbnail: NSImage?

    var body: some View {
        let isDimmed = candidate.alreadyExists && skipExisting

        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color.gray.opacity(0.2))
                            .overlay {
                                ProgressView().controlSize(.small)
                            }
                    }
                }
                .frame(width: 148, height: 100)
                .clipped()
                .opacity(isDimmed ? 0.45 : 1.0)

                // Checkbox
                Image(systemName: candidate.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(candidate.isSelected ? Color.accentColor : .white)
                    .shadow(radius: 2)
                    .padding(6)

                if candidate.alreadyExists {
                    let isPerceptual = candidate.duplicateMatch == .thumbnailPerceptual
                    Text(isPerceptual ? "畫面重複" : "已存在")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((isPerceptual ? Color.orange : Color.green).opacity(0.85))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .help(isPerceptual ? "透過縮圖畫面比對偵測為重複照片" : "透過檔案與 Metadata 快速比對偵測為已存在")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(candidate.isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.fileName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(candidate.targetRelativeDir)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !(candidate.alreadyExists && skipExisting) {
                candidate.isSelected.toggle()
            }
        }
        .task(id: candidate.sourceURL) {
            let url = candidate.sourceURL
            let img = await Task.detached(priority: .utility) {
                PhotoImporter.loadFastPreviewThumbnail(from: url, maxPixelSize: 280)
            }.value
            self.thumbnail = img
        }
    }
}
