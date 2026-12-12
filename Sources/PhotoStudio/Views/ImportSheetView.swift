import AppKit
import ImageIO
import SwiftUI

private final class ImportThumbnailCache: @unchecked Sendable {
    static let shared = ImportThumbnailCache()
    private let cache: NSCache<NSURL, NSImage> = {
        let c = NSCache<NSURL, NSImage>()
        c.countLimit = 2500
        return c
    }()
    private let prefetchQueue = DispatchQueue(label: "com.r5studio.import.thumb-prefetch", qos: .userInitiated, attributes: .concurrent)

    func prefetchAll(urls: [URL], maxPixelSize: Int = 320) {
        let missing = urls.filter { cache.object(forKey: $0 as NSURL) == nil }
        guard !missing.isEmpty else { return }
        prefetchQueue.async {
            let workers = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount))
            DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
                var i = workerIdx
                while i < missing.count {
                    _ = self.thumbnail(for: missing[i], maxPixelSize: maxPixelSize)
                    i += workers
                }
            }
        }
    }

    func thumbnail(for url: URL, maxPixelSize: Int = 320) -> NSImage? {
        let key = url as NSURL
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key)
        return image
    }
}

struct ImportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: LibraryViewModel

    @State private var skipExisting: Bool = true
    @State private var hideExisting: Bool = false
    @State private var autoApplyVicStyle: Bool = false
    @State private var extensionFilter: ImportExtensionFilter = .cr3Only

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

    private var estimatedImportTimeText: String? {
        let selected = viewModel.importCandidates.filter { $0.isSelected && !(skipExisting && $0.alreadyExists) }
        guard !selected.isEmpty else { return nil }
        let totalMB = Double(selected.reduce(UInt64(0)) { $0 + $1.fileSize }) / (1024.0 * 1024.0)
        // Estimate ~120 MB/s copy + ~0.18s per-file EXIF/thumbnail overhead across concurrent workers
        let seconds = max(1, Int((totalMB / 120.0 + Double(selected.count) * 0.18).rounded()))
        if seconds < 60 {
            return "預估匯入時間：約 \(seconds) 秒"
        }
        let mins = seconds / 60
        let secs = seconds % 60
        return secs > 0 ? "預估匯入時間：約 \(mins) 分 \(secs) 秒" : "預估匯入時間：約 \(mins) 分"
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
                Picker("格式過濾", selection: $extensionFilter) {
                    ForEach(ImportExtensionFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 200)
                .disabled(viewModel.isScanningImport)

                Button("重新偵測") {
                    viewModel.rescanImport(extensionFilter: extensionFilter)
                }
                .controlSize(.small)
                .disabled(viewModel.isScanningImport || viewModel.importSourceURL == nil)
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
                    description: Text(extensionFilter == .cr3Only
                        ? "目前僅載入 .CR3 檔案，可切換上方「格式過濾」檢視所有 RAW 或全部支援格式"
                        : "支援 Canon CR3 / CR2 / DNG / JPG / HEIF / PNG / TIFF")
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
                VStack(alignment: .leading, spacing: 2) {
                    Text("已勾選 \(selectedCount) 張準備匯入至 ~/Pictures/PhotoStudio")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let etaText = estimatedImportTimeText {
                        Text(etaText)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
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
        .onAppear {
            if viewModel.importExtensionFilter != extensionFilter {
                viewModel.rescanImport(extensionFilter: extensionFilter)
            } else if !viewModel.importCandidates.isEmpty {
                ImportThumbnailCache.shared.prefetchAll(urls: viewModel.importCandidates.map(\.sourceURL))
            }
        }
        .onChange(of: extensionFilter) { _, newValue in
            viewModel.rescanImport(extensionFilter: newValue)
        }
        .onChange(of: viewModel.importCandidates.count) { _, _ in
            if !viewModel.importCandidates.isEmpty {
                ImportThumbnailCache.shared.prefetchAll(urls: viewModel.importCandidates.map(\.sourceURL))
            }
        }
    }
}

struct ImportCandidateCell: View {
    @Binding var candidate: ImportCandidate
    let skipExisting: Bool

    @State private var thumbnail: NSImage?
    @State private var didLoadThumbnail: Bool = false

    var body: some View {
        let isDimmed = candidate.alreadyExists && skipExisting

        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else if didLoadThumbnail {
                        Rectangle()
                            .fill(Color.gray.opacity(0.2))
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(.secondary)
                            }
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
                    let isIntraBatch = candidate.duplicateMatch == .intraBatchDuplicate
                    let isPerceptual = candidate.duplicateMatch == .thumbnailPerceptual
                    let badgeText = isIntraBatch ? "資料夾重複" : (isPerceptual ? "畫面重複" : "資料庫已存在")
                    let badgeColor: Color = isIntraBatch ? .blue : (isPerceptual ? .orange : .green)
                    let helpText = isIntraBatch
                        ? "同一匯入資料夾內有重複檔案（保留較大檔）"
                        : (isPerceptual ? "透過縮圖畫面比對偵測為資料庫重複照片" : "資料庫中已存在相同檔案")
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.85))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .help(helpText)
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
            let img = await Task.detached(priority: .userInitiated) {
                ImportThumbnailCache.shared.thumbnail(for: url, maxPixelSize: 320)
            }.value
            self.thumbnail = img
            self.didLoadThumbnail = true
        }
    }
}
