import AppKit
import CoreImage
import Foundation
import Observation

public struct EditHistoryEntry: Identifiable, Sendable {
    public let id = UUID()
    public let photoID: UUID
    public let label: String
    public let edits: EditParameters
    public let timestamp: Date
}

public enum AIToolMode: String, CaseIterable, Identifiable, Sendable {
    case none = "未啟用"
    case denoise = "AI 降噪"
    case inpaint = "AI 去人物 / 移除"
    case outpaint = "AI 擴圖"
    case styleTransfer = "AI 風格轉換"
    case colorMatch = "參考照片色彩匹配"

    public var id: String { rawValue }
}

public final class ThumbnailMemoryCache: @unchecked Sendable {
    public static let shared = ThumbnailMemoryCache()
    private let cache = NSCache<NSString, NSImage>()
    private init() { cache.countLimit = 400 }

    public func image(for url: URL) -> NSImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if let loaded = NSImage(contentsOf: url) {
            cache.setObject(loaded, forKey: key)
            return loaded
        }
        return nil
    }
}

@MainActor
@Observable
public final class LibraryViewModel {
    public var catalog: CatalogStore?
    public var libraryRoot: URL = CatalogStore.defaultLibraryRoot
    public var photos: [PhotoAsset] = []
    public var selectedPhotoIDs: Set<UUID> = []
    public var primaryPhotoID: UUID?
    public var referencePhotoID: UUID?
    public var showReferenceSplit: Bool = false

    // Filters
    public var minimumRating: Int = 0 {
        didSet {
            if oldValue != minimumRating {
                rebuildPhotoCollections()
            }
        }
    }
    public var selectedDateFolder: String? = nil {
        didSet {
            if oldValue != selectedDateFolder {
                rebuildPhotoCollections()
            }
        }
    }

    // Cached filter/sidebar collections (avoid re-evaluating filmstrip & DateFormatter on every slider tick)
    public private(set) var dateFolders: [String] = []
    public private(set) var filteredPhotos: [PhotoAsset] = []
    private var activePrimaryPhoto: PhotoAsset?
    public var activeStyleButtonID: String = "none"

    // Preview & Rendering
    public var previewCIImage: CIImage?
    public var beforeCIImage: CIImage?
    public var previewImage: NSImage?
    public var beforePreviewImage: NSImage?
    public var referenceImage: NSImage?
    public var histogram: HistogramData = .empty
    public var hdrPreviewEnabled: Bool = true
    public var isRenderingPreview: Bool = false

    public var displayedPreviewImage: NSImage? {
        showBeforeAfter ? (beforePreviewImage ?? previewImage) : previewImage
    }

    // Panels, Spatial Guides, Crop & Zoom
    public var showSidebar: Bool = false
    public var sidebarPinned: Bool = false
    public var showInspector: Bool = true
    public var showFilmstrip: Bool = true
    public var isPointerOverFilmstrip: Bool = false
    public var showCaptionEditor: Bool = false
    public var displayedPhotoWidth: CGFloat = 600
    public var isDualScreenMode: Bool = false
    public var showSpatialGuides: Bool = false
    public var isComputingAutoGeometry: Bool = false
    public var isCropping: Bool = false
    public var showBeforeAfter: Bool = false
    public var zoomScale: CGFloat = 1.0
    public var panOffset: CGSize = .zero

    // Translucent HUD Toast
    public var toastMessage: String? = nil
    public var toastIcon: String? = nil

    private var selectionAnchorID: UUID?

    // AI On-Demand Tool State (Staged & Stackable)
    public var activeAITool: AIToolMode = .none
    public var aiMaskBrushSize: CGFloat = 28
    public var aiMaskStrokes: [[CGPoint]] = []   // Normalized [0...1] in unscaled image coordinates
    public var aiMaskBox: CGRect? = nil          // Normalized [0...1] in unscaled image coordinates
    public var aiDenoiseStrength: Double = 0.5
    public var selectedAIStyleLook: MasterLook = .vicStyle
    public var colorMatchStrength: Double = 0.8
    public var colorMatchPreserveLuminance: Bool = false
    public var isMeasuringColorMatch: Bool = false
    private var colorMatchTargetCache: (photoID: UUID, edits: EditParameters, stats: ColorMatchStats)?
    public var stagedAIEdits: EditParameters? = nil
    public var stagedAIActionLabels: [String] = []
    public var isRunningAITask: Bool = false
    public var aiProgress: Double? = nil
    public var aiTaskLabel: String? = nil

    public var hasStagedAIEdits: Bool { stagedAIEdits != nil }

    // Debug Performance Monitor (enabled by default)
    public var debugModeEnabled: Bool = true {
        didSet {
            if debugModeEnabled {
                SystemPerformanceMonitor.shared.startMonitoring()
            } else {
                SystemPerformanceMonitor.shared.stopMonitoring()
            }
        }
    }

    // Branching Persistent History Graph per Photo
    public var historyGraphs: [UUID: PhotoHistoryGraph] = [:]
    private var lastEditTimestamp: Date = .distantPast
    private var lastEditLabel: String = ""

    // Batch Grading Clipboard & Selective Sync
    public var copiedEdits: EditParameters?
    public var syncOptions: EditSyncOptions = .defaultLightAndColor

    // Import & Export State
    public var detectedCards: [URL] = []
    public var isScanningImport: Bool = false
    public var importSourceURL: URL?
    public var importCandidates: [ImportCandidate] = []
    public var showImportSheet: Bool = false
    public var showExportSheet: Bool = false
    public var isImporting: Bool = false
    public var importProgress: ImportProgress?
    public var isExporting: Bool = false
    public var statusMessage: String?

    // Library Maintenance & Cache
    public var libraryCacheMB: Double = 0.0
    public var lastCleanupSummary: String? = nil
    public var isCleaningLibrary: Bool = false

    // Library Duplicate Detection
    public var duplicateScanReport: DuplicateScanReport? = nil
    public var showDuplicateAlert: Bool = false
    public var isScanningDuplicates: Bool = false

    private struct BeforePreviewKey: Equatable {
        let photoID: UUID
        let longEdge: Int?
        let hdrPreview: Bool
    }

    private static let folderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    @ObservationIgnored private var photoIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var photoURLCache: [UUID: URL] = [:]
    @ObservationIgnored private var fileSizeTextCache: [UUID: String] = [:]
    @ObservationIgnored private var dirtyPrimaryEditsPhotoID: UUID?
    @ObservationIgnored private var pendingCoalescedHistoryNode: (photoID: UUID, node: HistoryNode)?

    @ObservationIgnored private var previewRenderTask: Task<Void, Never>?
    @ObservationIgnored private var isPreviewLoopRunning: Bool = false
    @ObservationIgnored private var previewRenderDirty: Bool = false
    @ObservationIgnored private var previewRenderInteractive: Bool = false
    @ObservationIgnored private var settleHighResTask: Task<Void, Never>?
    @ObservationIgnored private var highResRenderTask: Task<Void, Never>?
    @ObservationIgnored private var beforeHighResRenderTask: Task<Void, Never>?
    @ObservationIgnored private var beforePreviewKey: BeforePreviewKey?
    @ObservationIgnored private var histogramTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var saveEditsTask: Task<Void, Never>?
    @ObservationIgnored private var saveCaptionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCaptionSave: (id: UUID, caption: String)?
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored private var styleActionGeneration: Int = 0

    public init() {
        if debugModeEnabled {
            SystemPerformanceMonitor.shared.startMonitoring()
        }
    }

    public func bootstrap() async {
        if debugModeEnabled {
            SystemPerformanceMonitor.shared.startMonitoring()
        }
        do {
            let store = try CatalogStore(libraryRoot: libraryRoot)
            self.catalog = store
            self.photos = try await store.loadAllPhotos()
            self.photoURLCache.removeAll()
            self.fileSizeTextCache.removeAll()
            self.rebuildPhotoCollections()
            if let first = filteredPhotos.first {
                selectSinglePhoto(first.id)
            }
            refreshMountedCards()
            runLibraryCleanup(silent: true)
            startPeriodicMaintenance()
        } catch {
            statusMessage = "初始化圖庫失敗：\(error.localizedDescription)"
        }
    }

    private func startPeriodicMaintenance() {
        maintenanceTask?.cancel()
        maintenanceTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1800))
                guard !Task.isCancelled else { return }
                runLibraryCleanup(silent: true)
            }
        }
    }

    public func runLibraryCleanup(silent: Bool = false) {
        guard let catalog, !isCleaningLibrary else { return }
        isCleaningLibrary = true
        Task {
            let report = await LibraryMaintenance.cleanupOrphanedArtifacts(in: catalog)
            let cacheMB = Double(report.totalCacheBytes) / (1024.0 * 1024.0)
            self.libraryCacheMB = cacheMB
            if report.removedFiles > 0 {
                let reclaimedMB = Double(report.reclaimedBytes) / (1024.0 * 1024.0)
                let summary = String(format: "已清理 %d 個孤立檔案 (釋放 %.1f MB)", report.removedFiles, reclaimedMB)
                self.lastCleanupSummary = summary
                if !silent {
                    self.statusMessage = String(format: "%@，目前快取 %.1f MB", summary, cacheMB)
                }
            } else {
                self.lastCleanupSummary = "無孤立快取檔案"
                if !silent {
                    self.statusMessage = String(format: "圖庫快取已整理（目前 %.1f MB）", cacheMB)
                }
            }
            self.isCleaningLibrary = false
        }
    }

    public func scanForLibraryDuplicates() {
        guard let catalog, !isScanningDuplicates else { return }
        isScanningDuplicates = true
        statusMessage = "正在掃描圖庫中的重複照片..."

        Task {
            let report = await LibraryMaintenance.scanLibraryDuplicates(in: catalog)
            self.isScanningDuplicates = false
            if report.isEmpty {
                self.duplicateScanReport = nil
                self.showDuplicateAlert = false
                self.statusMessage = "圖庫中未發現重複照片"
            } else {
                self.duplicateScanReport = report
                self.showDuplicateAlert = true
                let mb = Double(report.reclaimableBytes) / (1024.0 * 1024.0)
                self.statusMessage = String(
                    format: "偵測到 %d 組共 %d 張重複照片（可釋放 %.1f MB）",
                    report.groups.count,
                    report.duplicateCount,
                    mb
                )
            }
        }
    }

    public func confirmResolveDuplicates() {
        guard let catalog, let report = duplicateScanReport, !isScanningDuplicates else { return }
        showDuplicateAlert = false
        duplicateScanReport = nil
        isScanningDuplicates = true
        statusMessage = "正在自動排除重複照片（保留較大檔）..."

        Task {
            let result = await LibraryMaintenance.resolveDuplicates(report, in: catalog)
            let removedIDs = Set(report.groups.flatMap { $0.duplicates.map(\.asset.id) })
            do {
                self.photos = try await catalog.loadAllPhotos()
            } catch {
                self.photos.removeAll { removedIDs.contains($0.id) }
            }
            for id in removedIDs {
                self.photoURLCache.removeValue(forKey: id)
                self.fileSizeTextCache.removeValue(forKey: id)
                self.historyGraphs.removeValue(forKey: id)
            }
            self.rebuildPhotoCollections()

            let remainingIDs = Set(self.photos.map(\.id))
            self.selectedPhotoIDs = self.selectedPhotoIDs.intersection(remainingIDs)
            if let refID = self.referencePhotoID, !remainingIDs.contains(refID) {
                self.referencePhotoID = nil
                self.referenceImage = nil
                self.showReferenceSplit = false
            }
            if let primaryID = self.primaryPhotoID, !remainingIDs.contains(primaryID) {
                if let fallback = self.filteredPhotos.first ?? self.photos.first {
                    self.selectSinglePhoto(fallback.id)
                } else {
                    self.selectedPhotoIDs.removeAll()
                    self.activatePrimaryPhoto(nil)
                }
            } else if let primaryID = self.primaryPhotoID,
                      let idx = self.photoIndexByID[primaryID],
                      idx < self.photos.count {
                self.activePrimaryPhoto = self.photos[idx]
                self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
            }

            let cacheBytes = await LibraryMaintenance.totalCacheSize(in: catalog)
            self.libraryCacheMB = Double(cacheBytes) / (1024.0 * 1024.0)

            let mb = Double(result.reclaimedBytes) / (1024.0 * 1024.0)
            self.statusMessage = String(
                format: "已自動排除 %d 張重複照片（釋放 %.1f MB，保留較大檔）",
                result.removedCount,
                mb
            )
            self.isScanningDuplicates = false
        }
    }

    public func refreshMountedCards() {
        detectedCards = PhotoImporter.detectMountedCards()
    }

    // MARK: - Computed Properties & Cached Collections

    private func rebuildPhotoCollections() {
        var indexMap: [UUID: Int] = [:]
        indexMap.reserveCapacity(photos.count)
        var uniqueDates = Set<String>()
        var filtered: [PhotoAsset] = []
        filtered.reserveCapacity(photos.count)

        let formatter = Self.folderDateFormatter
        for (idx, photo) in photos.enumerated() {
            indexMap[photo.id] = idx
            let dateStr = formatter.string(from: photo.captureDate)
            uniqueDates.insert(dateStr)

            if photo.rating < minimumRating { continue }
            if let dateFilter = selectedDateFolder, dateStr != dateFilter { continue }
            filtered.append(photo)
        }

        photoIndexByID = indexMap
        dateFolders = uniqueDates.sorted(by: <)
        filteredPhotos = filtered
        if selectionAnchorID == nil, let primaryPhotoID {
            selectionAnchorID = primaryPhotoID
        }
    }

    private func flushPendingPrimaryEdits() {
        if let pending = pendingCoalescedHistoryNode {
            pendingCoalescedHistoryNode = nil
            if var graph = historyGraphs[pending.photoID],
               let curIdx = graph.nodes.firstIndex(where: { $0.id == pending.node.id }) {
                graph.nodes[curIdx] = pending.node
                historyGraphs[pending.photoID] = graph
            }
        }
        if let dirtyID = dirtyPrimaryEditsPhotoID,
           let active = activePrimaryPhoto,
           active.id == dirtyID,
           let idx = photoIndexByID[dirtyID],
           idx < photos.count,
           photos[idx].id == dirtyID {
            dirtyPrimaryEditsPhotoID = nil
            if photos[idx].edits != active.edits {
                photos[idx].edits = active.edits
            }
        } else {
            dirtyPrimaryEditsPhotoID = nil
        }
        if let pendingCaption = pendingCaptionSave {
            pendingCaptionSave = nil
            saveCaptionTask?.cancel()
            if let catalog {
                Task {
                    try? await catalog.updateCaption(id: pendingCaption.id, caption: pendingCaption.caption)
                }
            }
        }
    }

    public var primaryPhoto: PhotoAsset? {
        activePrimaryPhoto
    }

    /// Cached human-readable file size (e.g. "42.8 MB", "820 KB") per photo ID so SwiftUI body avoids repeated disk stat calls.
    public func fileSizeText(for photo: PhotoAsset) -> String? {
        if let cached = fileSizeTextCache[photo.id] {
            return cached.isEmpty ? nil : cached
        }
        let url = photoURLCache[photo.id] ?? libraryRoot.appendingPathComponent(photo.relativePath)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let bytes, bytes > 0 else {
            fileSizeTextCache[photo.id] = ""
            return nil
        }
        let formatted: String
        if bytes >= 1024 * 1024 * 1024 {
            formatted = String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        } else if bytes >= 1024 * 1024 {
            formatted = String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        } else if bytes >= 1024 {
            formatted = String(format: "%.0f KB", Double(bytes) / 1024.0)
        } else {
            formatted = "\(bytes) B"
        }
        fileSizeTextCache[photo.id] = formatted
        return formatted
    }

    public func showToast(_ message: String, icon: String? = nil) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastIcon = icon
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled, let self else { return }
            self.toastMessage = nil
            self.toastIcon = nil
        }
    }

    public func isPhotoEdited(_ photo: PhotoAsset) -> Bool {
        if let active = activePrimaryPhoto, active.id == photo.id {
            return !active.edits.isDefault
        }
        if let idx = photoIndexByID[photo.id], idx < photos.count, photos[idx].id == photo.id {
            return !photos[idx].edits.isDefault
        }
        return !photo.edits.isDefault
    }

    public func photoEditCategories(_ photo: PhotoAsset) -> (toneColorStyle: Bool, geometryCrop: Bool) {
        let edits: EditParameters
        if let active = activePrimaryPhoto, active.id == photo.id {
            edits = active.edits
        } else if let idx = photoIndexByID[photo.id], idx < photos.count, photos[idx].id == photo.id {
            edits = photos[idx].edits
        } else {
            edits = photo.edits
        }
        return (edits.hasToneColorOrStyleEdits, edits.hasGeometryOrCropEdits)
    }

    public func editSummaryItems(for edits: EditParameters) -> [String] {
        var items: [String] = []
        let lang = AppLanguageManager.shared.language

        if let look = edits.selectedLook {
            items.append(L("風格 \(look.localizedTitle(for: lang))", "Look \(look.localizedTitle(for: lang))"))
        }
        if abs(edits.exposure) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("曝光", "Exp"), edits.exposure))
        }
        if abs(edits.contrast) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("對比", "Con"), edits.contrast))
        }
        if abs(edits.highlights) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("亮部", "Hi"), edits.highlights))
        }
        if abs(edits.shadows) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("暗部", "Sh"), edits.shadows))
        }
        if abs(edits.whites) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("白色", "Wh"), edits.whites))
        }
        if abs(edits.blacks) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("黑色", "Bl"), edits.blacks))
        }
        if abs(edits.temperatureShift) > 1.0 {
            items.append(String(format: "%@ %+.0fK", L("色溫", "WB"), edits.temperatureShift))
        }
        if abs(edits.tintShift) > 0.5 {
            items.append(String(format: "%@ %+.0f", L("色調", "Tint"), edits.tintShift))
        }
        if abs(edits.vibrance) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("鮮豔", "Vib"), edits.vibrance))
        }
        if abs(edits.saturation) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("飽和", "Sat"), edits.saturation))
        }
        if abs(edits.hueRotation) > 0.1 {
            items.append(String(format: "%@ %+.0f°", L("色相", "Hue"), edits.hueRotation))
        }
        if abs(edits.clarity) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("清晰", "Clr"), edits.clarity))
        }
        if abs(edits.sharpness - 0.35) > 0.005 {
            items.append(String(format: "%@ %.2f", L("銳利", "Shp"), edits.sharpness))
        }
        if abs(edits.levelsBlack) > 0.005 || abs(edits.levelsGamma - 1.0) > 0.005 || abs(edits.levelsWhite - 1.0) > 0.005 {
            items.append(L("色階已調", "Levels"))
        }
        if edits.curvePoints != CurvePoint.defaultPoints
            || edits.curveRed != CurvePoint.defaultPoints
            || edits.curveGreen != CurvePoint.defaultPoints
            || edits.curveBlue != CurvePoint.defaultPoints {
            items.append(L("曲線已調", "Curve"))
        }
        if abs(edits.hdrHeadroom - 2.5) > 0.05 {
            items.append(String(format: "HDR %.1f", edits.hdrHeadroom))
        }
        if abs(edits.rotationDegrees) > 0.05 {
            items.append(String(format: "%@ %.1f°", L("旋轉", "Rot"), edits.rotationDegrees))
        }
        let turns = ((edits.quarterTurns % 4) + 4) % 4
        if turns != 0 {
            items.append("\(turns * 90)°")
        }
        if abs(edits.perspectiveVertical) > 0.005 || abs(edits.perspectiveHorizontal) > 0.005 {
            items.append(L("透視校正", "Upright"))
        }
        if edits.cropRect != nil {
            items.append(L("裁切", "Crop"))
        }
        if edits.aiDenoiseStrength > 0.01 {
            items.append(String(format: "%@ %d%%", L("AI降噪", "Denoise"), Int((edits.aiDenoiseStrength * 100).rounded())))
        }
        if edits.aiColorMatch != nil {
            items.append(L("色彩匹配", "Color Match"))
        }
        if !edits.aiInpaintStrokes.isEmpty || !edits.aiInpaintRegions.isEmpty {
            items.append(L("AI移除", "Inpaint"))
        }
        if edits.aiOutpaintPadding > 0.005 {
            items.append(L("AI擴圖", "Outpaint"))
        }

        return items
    }

    private func syncActiveStyleButtonID(for edits: EditParameters?) {
        guard let edits else {
            activeStyleButtonID = ""
            return
        }
        if let look = edits.selectedLook {
            activeStyleButtonID = look.rawValue
        } else if edits.isDefault {
            activeStyleButtonID = "none"
        } else {
            activeStyleButtonID = ""
        }
    }

    public func swapDualScreens() {
        let msg = DualScreenWindowController.shared.swapScreens()
        statusMessage = msg
        showToast(msg, icon: "rectangle.2.swap")
    }

    public var referencePhoto: PhotoAsset? {
        guard let id = referencePhotoID else { return nil }
        if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
            return photos[idx]
        }
        return photos.first(where: { $0.id == id })
    }

    public var selectedPhotos: [PhotoAsset] {
        photos.compactMap { photo -> PhotoAsset? in
            guard selectedPhotoIDs.contains(photo.id) else { return nil }
            if let active = activePrimaryPhoto, active.id == photo.id {
                return active
            }
            return photo
        }
    }

    // MARK: - Selection

    private func effectiveResolution(of photo: PhotoAsset) -> (width: Int, height: Int)? {
        guard photo.width > 0, photo.height > 0 else { return nil }
        let isOddTurn = ((photo.edits.quarterTurns % 2) + 2) % 2 == 1
        return isOddTurn ? (photo.height, photo.width) : (photo.width, photo.height)
    }

    private func activatePrimaryPhoto(_ id: UUID?) {
        let changed = (primaryPhotoID != id)
        let prevPhoto = activePrimaryPhoto
        if changed {
            flushPendingPrimaryEdits()
        }
        primaryPhotoID = id
        if let id {
            if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
                activePrimaryPhoto = photos[idx]
            } else {
                activePrimaryPhoto = photos.first(where: { $0.id == id })
            }
        } else {
            activePrimaryPhoto = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        guard changed else {
            schedulePreviewRender()
            return
        }
        let sameResolution: Bool = {
            guard let prev = prevPhoto,
                  let next = activePrimaryPhoto,
                  let prevRes = effectiveResolution(of: prev),
                  let nextRes = effectiveResolution(of: next) else {
                return false
            }
            return prevRes.width == nextRes.width && prevRes.height == nextRes.height
        }()
        if !(sameResolution && zoomScale > 1.01) {
            zoomScale = 1.0
            panOffset = .zero
        }
        isCropping = false
        showBeforeAfter = false
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        beforePreviewImage = nil
        beforeCIImage = nil
        previewCIImage = nil
        beforePreviewKey = nil
        beforeHighResRenderTask?.cancel()
        settleHighResTask?.cancel()
        if let id {
            loadHistoryGraphIfNeeded(for: id)
            schedulePreviewRender()
            prefetchAdjacentPhotos(around: id)
        } else {
            schedulePreviewRender()
        }
    }

    public func selectSinglePhoto(_ id: UUID) {
        selectedPhotoIDs = [id]
        selectionAnchorID = id
        activatePrimaryPhoto(id)
    }

    public func selectRange(to id: UUID) {
        let list = filteredPhotos
        guard let targetIdx = list.firstIndex(where: { $0.id == id }) else {
            selectSinglePhoto(id)
            return
        }
        let anchorID = selectionAnchorID ?? primaryPhotoID ?? id
        guard let anchorIdx = list.firstIndex(where: { $0.id == anchorID }) else {
            selectSinglePhoto(id)
            return
        }
        let lower = min(anchorIdx, targetIdx)
        let upper = max(anchorIdx, targetIdx)
        selectedPhotoIDs = Set(list[lower...upper].map(\.id))
        selectionAnchorID = anchorID
        activatePrimaryPhoto(id)
        statusMessage = "已選取 \(selectedPhotoIDs.count) 張照片"
    }

    public func extendSelectionNext() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if selectionAnchorID == nil {
            selectionAnchorID = primaryPhotoID ?? list[0].id
        }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }) {
            let nextIdx = min(list.count - 1, idx + 1)
            selectRange(to: list[nextIdx].id)
        } else {
            selectSinglePhoto(list[0].id)
        }
    }

    public func extendSelectionPrevious() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if selectionAnchorID == nil {
            selectionAnchorID = primaryPhotoID ?? list.last?.id
        }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }) {
            let prevIdx = max(0, idx - 1)
            selectRange(to: list[prevIdx].id)
        } else if let last = list.last {
            selectSinglePhoto(last.id)
        }
    }

    private func loadHistoryGraphIfNeeded(for photoID: UUID) {
        guard historyGraphs[photoID] == nil, let catalog else { return }
        let currentEdits = photos.first(where: { $0.id == photoID })?.edits ?? EditParameters()
        Task {
            if let loaded = try? await catalog.loadHistoryGraph(for: photoID) {
                self.historyGraphs[photoID] = loaded
                if let node = loaded.nodes.first(where: { $0.id == loaded.currentNodeID }),
                   let idx = self.photos.firstIndex(where: { $0.id == photoID }) {
                    self.photos[idx].edits = node.edits
                    if self.primaryPhotoID == photoID {
                        self.activePrimaryPhoto = self.photos[idx]
                        self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
                    }
                    self.schedulePreviewRender()
                }
            } else {
                let root = HistoryNode(photoID: photoID, parentID: nil, label: "原圖 (Initial)", edits: currentEdits)
                let graph = PhotoHistoryGraph(nodes: [root], currentNodeID: root.id, activeTipNodeID: root.id)
                self.historyGraphs[photoID] = graph
                try? await catalog.insertHistoryNode(root)
                try? await catalog.updateHistoryState(photoID: photoID, currentNodeID: root.id, activeTipNodeID: root.id)
            }
        }
    }

    public func selectNextPhoto() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }),
           idx + 1 < list.count {
            selectSinglePhoto(list[idx + 1].id)
        } else {
            selectSinglePhoto(list[0].id)
        }
    }

    public func selectPreviousPhoto() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }),
           idx - 1 >= 0 {
            selectSinglePhoto(list[idx - 1].id)
        } else if let last = list.last {
            selectSinglePhoto(last.id)
        }
    }

    public func toggleSelection(_ id: UUID) {
        if selectedPhotoIDs.contains(id) {
            selectedPhotoIDs.remove(id)
            if primaryPhotoID == id {
                let fallback = filteredPhotos.first(where: { selectedPhotoIDs.contains($0.id) })?.id ?? selectedPhotoIDs.first
                selectionAnchorID = fallback
                activatePrimaryPhoto(fallback)
            } else if selectionAnchorID == nil {
                selectionAnchorID = primaryPhotoID
            }
        } else {
            selectedPhotoIDs.insert(id)
            selectionAnchorID = id
            activatePrimaryPhoto(id)
        }
        if selectedPhotoIDs.count > 1 {
            statusMessage = "已選取 \(selectedPhotoIDs.count) 張照片"
        }
    }

    // MARK: - Zoom Controls

    public func zoomIn() {
        guard primaryPhoto != nil else { return }
        let next = min(8.0, ((zoomScale * 1.25) * 100).rounded() / 100)
        zoomScale = next
        scheduleHighResZoomRender()
    }

    public func zoomOut() {
        guard primaryPhoto != nil else { return }
        let next = max(1.0, ((zoomScale / 1.25) * 100).rounded() / 100)
        if next <= 1.01 {
            zoomScale = 1.0
            panOffset = .zero
        } else {
            zoomScale = next
        }
        scheduleHighResZoomRender()
    }

    public func resetZoom() {
        guard primaryPhoto != nil else { return }
        zoomScale = 1.0
        panOffset = .zero
        scheduleHighResZoomRender()
    }

    public func panBy(dx: CGFloat, dy: CGFloat) {
        guard primaryPhoto != nil, zoomScale > 1.01 else { return }
        panOffset = CGSize(
            width: panOffset.width + dx,
            height: panOffset.height + dy
        )
    }

    public func updatePrimaryCaption(_ text: String) {
        guard let id = primaryPhotoID,
              var active = activePrimaryPhoto,
              active.id == id else { return }
        guard active.caption != text else { return }
        active.caption = text
        activePrimaryPhoto = active
        if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
            photos[idx].caption = text
        }
        pendingCaptionSave = (id, text)
        saveCaptionTask?.cancel()
        saveCaptionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let catalog = self.catalog else { return }
            if self.pendingCaptionSave?.id == id {
                self.pendingCaptionSave = nil
            }
            try? await catalog.updateCaption(id: id, caption: text)
        }
    }

    public func selectAllFiltered() {
        let ids = filteredPhotos.map(\.id)
        guard !ids.isEmpty else { return }
        selectedPhotoIDs = Set(ids)
        if primaryPhotoID == nil || !selectedPhotoIDs.contains(primaryPhotoID!) {
            let first = ids.first
            selectionAnchorID = first
            activatePrimaryPhoto(first)
        } else {
            if selectionAnchorID == nil {
                selectionAnchorID = primaryPhotoID
            }
            schedulePreviewRender()
        }
        statusMessage = "已全選 \(ids.count) 張照片"
    }

    public func setAsReference(_ id: UUID) {
        referencePhotoID = id
        showReferenceSplit = true
        renderReferencePreview()
    }

    // MARK: - Ratings (1-5 Stars)

    public func setRating(_ rating: Int) {
        let clamped = min(5, max(0, rating))
        let targetIDs = selectedPhotoIDs.isEmpty ? (primaryPhotoID.map { [$0] } ?? []) : Array(selectedPhotoIDs)
        guard !targetIDs.isEmpty else { return }

        flushPendingPrimaryEdits()
        for idx in photos.indices where targetIDs.contains(photos[idx].id) {
            photos[idx].rating = clamped
            if photos[idx].id == primaryPhotoID {
                activePrimaryPhoto?.rating = clamped
            }
        }
        rebuildPhotoCollections()

        if clamped > 0 {
            showToast(L("★ \(clamped) 顆星", "★ \(clamped) Star\(clamped > 1 ? "s" : "")"), icon: "star.fill")
        } else {
            showToast(L("清除星等", "Cleared Rating"), icon: "star.slash")
        }

        Task {
            guard let catalog else { return }
            for id in targetIDs {
                try? await catalog.updateRating(id: id, rating: clamped)
            }
        }
    }

    // MARK: - Branching History Graph, Undo / Redo & Batch Sync

    public var currentHistoryGraph: PhotoHistoryGraph? {
        guard let id = primaryPhotoID else { return nil }
        return historyGraphs[id]
    }

    public var canUndo: Bool {
        guard let graph = currentHistoryGraph,
              let current = graph.nodes.first(where: { $0.id == graph.currentNodeID }) else {
            return false
        }
        return current.parentID != nil
    }

    public var canRedo: Bool {
        guard let graph = currentHistoryGraph else { return false }
        return nextRedoNode(in: graph) != nil
    }

    private func nextRedoNode(in graph: PhotoHistoryGraph) -> HistoryNode? {
        guard graph.currentNodeID != graph.activeTipNodeID else { return nil }
        var cursorID: UUID? = graph.activeTipNodeID
        while let cid = cursorID, let node = graph.nodes.first(where: { $0.id == cid }) {
            if node.parentID == graph.currentNodeID {
                return node
            }
            cursorID = node.parentID
        }
        return nil
    }

    public func updatePrimaryEdits(label: String = "調整參數", _ update: (inout EditParameters) -> Void) {
        guard let id = primaryPhotoID,
              var active = activePrimaryPhoto,
              active.id == id else { return }

        let previous = active.edits
        var next = previous
        update(&next)
        guard next != previous else { return }

        var graph = historyGraphs[id] ?? {
            let root = HistoryNode(photoID: id, parentID: nil, label: "原圖 (Initial)", edits: previous)
            return PhotoHistoryGraph(nodes: [root], currentNodeID: root.id, activeTipNodeID: root.id)
        }()

        let now = Date()
        let shouldCoalesce = (lastEditLabel == label) &&
                             (now.timeIntervalSince(lastEditTimestamp) < 1.2) &&
                             (graph.currentNodeID == graph.activeTipNodeID) &&
                             (graph.nodes.first(where: { $0.id == graph.currentNodeID })?.parentID != nil)

        let savedNode: HistoryNode
        if shouldCoalesce, let curIdx = graph.nodes.firstIndex(where: { $0.id == graph.currentNodeID }) {
            let existing = graph.nodes[curIdx]
            let updated = HistoryNode(
                id: existing.id,
                photoID: id,
                parentID: existing.parentID,
                label: label,
                edits: next,
                timestamp: now
            )
            // Defer historyGraphs mutation until idle settle to avoid triggering toolbar/history re-renders at 60-120Hz
            pendingCoalescedHistoryNode = (id, updated)
            savedNode = updated
        } else {
            flushPendingPrimaryEdits()
            if let fresh = historyGraphs[id] { graph = fresh }
            let newNode = HistoryNode(
                photoID: id,
                parentID: graph.currentNodeID,
                label: label,
                edits: next,
                timestamp: now
            )
            graph.nodes.append(newNode)
            graph.currentNodeID = newNode.id
            graph.activeTipNodeID = newNode.id
            historyGraphs[id] = graph
            savedNode = newNode
        }

        lastEditLabel = label
        lastEditTimestamp = now

        // Update only activePrimaryPhoto during rapid slider drags so filmstrip & sidebar do NOT re-render
        active.edits = next
        activePrimaryPhoto = active
        dirtyPrimaryEditsPhotoID = id
        if next.selectedLook == nil && activeStyleButtonID == "none" && !next.isDefault {
            activeStyleButtonID = ""
        }

        requestPreviewRender(interactive: true)
        debouncedSaveEdits(id: id, edits: next, node: savedNode, currentID: graph.currentNodeID, tipID: graph.activeTipNodeID)
    }

    public func undo() {
        flushPendingPrimaryEdits()
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let current = graph.nodes.first(where: { $0.id == graph.currentNodeID }),
              let parentID = current.parentID,
              let parentNode = graph.nodes.first(where: { $0.id == parentID }),
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = parentID
        historyGraphs[id] = graph
        photos[idx].edits = parentNode.edits
        activePrimaryPhoto = photos[idx]
        syncActiveStyleButtonID(for: parentNode.edits)
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: parentNode.edits, currentID: parentID, tipID: graph.activeTipNodeID)
        showToast(L("復原：\(current.label)", "Undo: \(current.label)"), icon: "arrow.uturn.backward")
    }

    public func redo() {
        flushPendingPrimaryEdits()
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let nextNode = nextRedoNode(in: graph),
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = nextNode.id
        historyGraphs[id] = graph
        photos[idx].edits = nextNode.edits
        activePrimaryPhoto = photos[idx]
        syncActiveStyleButtonID(for: nextNode.edits)
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: nextNode.edits, currentID: nextNode.id, tipID: graph.activeTipNodeID)
        showToast(L("重做：\(nextNode.label)", "Redo: \(nextNode.label)"), icon: "arrow.uturn.forward")
    }

    public func jumpToHistoryNode(_ node: HistoryNode) {
        flushPendingPrimaryEdits()
        let id = node.photoID
        guard var graph = historyGraphs[id],
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = node.id
        // If jumping to a node not on the current activeTip lineage, update activeTip to deepest descendant of this node
        if nextRedoNode(in: graph) == nil && graph.activeTipNodeID != node.id {
            graph.activeTipNodeID = deepestDescendantID(from: node.id, in: graph.nodes)
        }
        historyGraphs[id] = graph
        photos[idx].edits = node.edits
        if primaryPhotoID == id {
            activePrimaryPhoto = photos[idx]
            syncActiveStyleButtonID(for: node.edits)
        }
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: node.edits, currentID: node.id, tipID: graph.activeTipNodeID)
        showToast(L("已跳至：\(node.label)", "Jumped to: \(node.label)"), icon: "clock.arrow.circlepath")
    }

    private func deepestDescendantID(from rootID: UUID, in nodes: [HistoryNode]) -> UUID {
        var current = rootID
        while let child = nodes.last(where: { $0.parentID == current }) {
            current = child.id
        }
        return current
    }

    private func persistHistoryPointer(photoID: UUID, edits: EditParameters, currentID: UUID, tipID: UUID) {
        Task {
            guard let catalog else { return }
            try? await catalog.updateEdits(id: photoID, edits: edits)
            try? await catalog.updateHistoryState(photoID: photoID, currentNodeID: currentID, activeTipNodeID: tipID)
        }
    }

    private func debouncedSaveEdits(id: UUID, edits: EditParameters, node: HistoryNode, currentID: UUID, tipID: UUID) {
        saveEditsTask?.cancel()
        saveEditsTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self.flushPendingPrimaryEdits()
            guard let catalog else { return }
            try? await catalog.updateEdits(id: id, edits: edits)
            try? await catalog.insertHistoryNode(node)
            try? await catalog.updateHistoryState(photoID: id, currentNodeID: currentID, activeTipNodeID: tipID)
        }
    }

    public func copyEditsFromPrimary() {
        guard let primary = primaryPhoto else { return }
        copiedEdits = primary.edits
        statusMessage = "已複製「\(primary.fileName)」的調色與校正參數"
        showToast(L("已複製參數", "Copied Edits"), icon: "doc.on.doc")
    }

    public func pasteEditsToSelected(options: EditSyncOptions? = nil) {
        guard let sourceEdits = copiedEdits else { return }
        let opts = options ?? syncOptions
        guard opts.hasAnySelection else { return }
        applyEditsToSelected(sourceEdits, options: opts)
        statusMessage = L("已將所選參數套用至 \(selectedPhotoIDs.count) 張照片", "Applied selected edits to \(selectedPhotoIDs.count) photos")
        showToast(L("已貼上參數（\(selectedPhotoIDs.count) 張）", "Pasted Edits (\(selectedPhotoIDs.count))"), icon: "doc.on.clipboard")
    }

    public func syncPrimaryEditsToSelected(options: EditSyncOptions? = nil) {
        guard let primary = primaryPhoto else { return }
        let opts = options ?? syncOptions
        guard opts.hasAnySelection else { return }
        applyEditsToSelected(primary.edits, options: opts)
        statusMessage = L("已將「\(primary.fileName)」的所選參數批次同步至 \(selectedPhotoIDs.count) 張照片", "Synced selected edits from \(primary.fileName) to \(selectedPhotoIDs.count) photos")
        showToast(L("已同步參數至 \(selectedPhotoIDs.count) 張照片", "Synced Edits to \(selectedPhotoIDs.count) Photos"), icon: "arrow.triangle.2.circlepath")
    }

    public func resetPrimaryEdits() {
        styleActionGeneration &+= 1
        activeStyleButtonID = "none"
        updatePrimaryEdits(label: "重設全部") { edits in
            edits = EditParameters()
        }
    }

    public func resetLookAndTone() {
        styleActionGeneration &+= 1
        activeStyleButtonID = "none"
        updatePrimaryEdits(label: "重設風格與色調") { edits in
            edits = ImagePipeline.shared.resetToneAndColor(preservingGeometryFrom: edits)
            edits.aiColorMatch = nil
            edits.aiColorMatchSourceId = nil
        }
        statusMessage = L("已重設風格與色調", "Reset look and tone")
        showToast(L("已重設風格與色調", "Reset Look & Tone"), icon: "arrow.counterclockwise")
    }

    // MARK: - Per-Section Reset & Auto

    public func resetLight() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設光影") { e in
            e.exposure = 0; e.contrast = 0; e.highlights = 0
            e.shadows = 0; e.whites = 0; e.blacks = 0
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoLight() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoTone(from: url, baseEdits: base)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "自動光影") { e in
                e.exposure = auto.exposure
                e.contrast = auto.contrast
                e.highlights = auto.highlights
                e.shadows = auto.shadows
                e.whites = auto.whites
                e.blacks = auto.blacks
                e.selectedLook = nil
            }
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
        }
    }

    public func resetColor() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設色彩") { e in
            e.temperatureShift = 0; e.tintShift = 0
            e.vibrance = 0; e.saturation = 0
            e.hueRotation = 0.0
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoColor() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "自動色彩") { e in
            e.temperatureShift = 0
            e.tintShift = 0
            e.vibrance = 0.16
            e.saturation = 0.04
            e.hueRotation = 0.0
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func resetLevelsAndCurve() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設色階與曲線") { e in
            e.levelsBlack = 0; e.levelsGamma = 1.0; e.levelsWhite = 1.0
            e.curvePoints = CurvePoint.defaultPoints
            e.curveRed = CurvePoint.defaultPoints
            e.curveGreen = CurvePoint.defaultPoints
            e.curveBlue = CurvePoint.defaultPoints
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoLevels() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoLevels(from: url, baseEdits: base)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "自動色階") { e in
                e.levelsBlack = auto.levelsBlack
                e.levelsGamma = auto.levelsGamma
                e.levelsWhite = auto.levelsWhite
                e.selectedLook = nil
            }
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
        }
    }

    public func resetDetail() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設細節") { e in
            e.clarity = 0; e.sharpness = 0.35
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoDetail() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "自動細節") { e in
            e.clarity = 0.14; e.sharpness = 0.45
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func resetHDR() {
        updatePrimaryEdits(label: "重設 HDR") { e in
            e.hdrHeadroom = 2.5
        }
    }

    public func resetGeometry() {
        updatePrimaryEdits(label: "重設空間與裁切") { e in
            e.lensCorrectionEnabled = true
            e.lensDistortion = 0; e.lensVignette = 0
            e.perspectiveVertical = 0; e.perspectiveHorizontal = 0
            e.rotationDegrees = 0; e.quarterTurns = 0
            e.cropRect = nil; e.cropAspectRatio = .free
        }
    }

    public func applyAutoGeometry() {
        guard let asset = primaryPhoto, let catalog, !isComputingAutoGeometry else { return }
        let targetID = asset.id
        let lensEnabled = asset.edits.lensCorrectionEnabled
        isComputingAutoGeometry = true
        statusMessage = L("正在分析畫面水平與垂直透視...", "Analyzing horizon & vertical perspective...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoGeometry(from: url, lensCorrectionEnabled: lensEnabled)
            }.value
            self.isComputingAutoGeometry = false
            guard self.primaryPhotoID == targetID else { return }

            self.updatePrimaryEdits(label: "自動空間校正") { edits in
                edits.rotationDegrees = max(-45, min(45, result.rotationDegrees))
                edits.perspectiveVertical = max(-1, min(1, result.perspectiveVertical))
                edits.perspectiveHorizontal = max(-1, min(1, result.perspectiveHorizontal))
            }
            self.statusMessage = result.summary
            self.showToast(result.summary, icon: "wand.and.rays")
        }
    }

    public func applyAIRecommendation() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let base = asset.edits
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        activeStyleButtonID = "aiRecommend"
        statusMessage = L("正在進行 AI 影像分析與參數建議...", "Analyzing image for AI suggestions...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAIRecommendedEdits(
                    from: url,
                    metadata: meta,
                    currentEdits: base
                )
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "AI 建議") { edits in
                edits = result.edits
            }
            self.activeStyleButtonID = "aiRecommend"
            self.statusMessage = result.summary
            self.showToast(L("已套用 AI 建議", "Applied AI Suggestion"), icon: "sparkles")
        }
    }

    public func applyAutoTone() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let autoEdits = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoTone(from: url, baseEdits: base)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "自動曝光") { edits in
                edits = autoEdits
                edits.selectedLook = nil
            }
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
            self.statusMessage = L("已套用自動曝光調整", "Applied Auto Tone")
        }
    }

    public func applyMasterLook(_ look: MasterLook) {
        guard let asset = primaryPhoto else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        activeStyleButtonID = look.rawValue
        guard let catalog else {
            var next = ImagePipeline.shared.applyMasterLook(look, to: asset.edits)
            next.selectedLook = look
            updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
                edits = next
            }
            activeStyleButtonID = look.rawValue
            statusMessage = L("已套用色調風格：\(look.rawValue)", "Applied look: \(look.localizedTitle(for: .english))")
            showToast(L("風格：\(look.rawValue)", "Look: \(look.localizedTitle(for: .english))"), icon: "paintpalette")
            return
        }

        let targetID = asset.id
        let base = asset.edits
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        statusMessage = L("正在分析影像並套用風格：\(look.rawValue)...", "Analyzing image & applying \(look.localizedTitle(for: .english))...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.applyAdaptiveMasterLook(
                    look,
                    from: url,
                    metadata: meta,
                    currentEdits: base
                )
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            var finalEdits = result.edits
            finalEdits.selectedLook = look
            self.updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
                edits = finalEdits
            }
            self.activeStyleButtonID = look.rawValue
            self.statusMessage = result.summary
            self.showToast(L("風格：\(look.rawValue)", "Look: \(look.localizedTitle(for: .english))"), icon: "paintpalette")
        }
    }

    private func applyEditsToSelected(_ sourceEdits: EditParameters, options: EditSyncOptions) {
        flushPendingPrimaryEdits()
        let targets = selectedPhotoIDs
        guard !targets.isEmpty else { return }

        var updatedEntries: [(id: UUID, edits: EditParameters)] = []
        updatedEntries.reserveCapacity(targets.count)

        for idx in photos.indices where targets.contains(photos[idx].id) {
            let merged = photos[idx].edits.applying(sourceEdits, options: options)
            photos[idx].edits = merged
            updatedEntries.append((photos[idx].id, merged))
            if photos[idx].id == primaryPhotoID {
                activePrimaryPhoto = photos[idx]
                syncActiveStyleButtonID(for: merged)
            }
        }
        schedulePreviewRender()

        Task {
            guard let catalog else { return }
            for entry in updatedEntries {
                try? await catalog.updateEdits(id: entry.id, edits: entry.edits)
            }
        }
    }

    // MARK: - Preview Rendering

    public func setBeforeAfter(_ enabled: Bool) {
        guard showBeforeAfter != enabled else { return }
        showBeforeAfter = enabled
        if enabled {
            ensureBeforePreviewRendered()
            showToast(L("對比模式：按住看原圖", "Compare Mode: Hold for Original"), icon: "eye")
        } else {
            showToast(L("關閉對比模式", "Compare Mode Off"), icon: "eye.slash")
        }
        scheduleHistogramRender()
    }

    public func toggleBeforeAfter() {
        setBeforeAfter(!showBeforeAfter)
    }

    public func schedulePreviewRender() {
        requestPreviewRender(interactive: false)
    }

    private func requestPreviewRender(interactive: Bool) {
        highResRenderTask?.cancel()
        settleHighResTask?.cancel()
        histogramTask?.cancel()

        guard primaryPhoto != nil, catalog != nil else {
            previewRenderDirty = false
            previewCIImage = nil
            beforeCIImage = nil
            previewImage = nil
            beforePreviewImage = nil
            beforePreviewKey = nil
            histogram = .empty
            return
        }

        // Latest-wins non-blocking render loop: zero artificial sleep, zero queued backlog
        previewRenderDirty = true
        previewRenderInteractive = interactive

        if !isPreviewLoopRunning {
            isPreviewLoopRunning = true
            previewRenderTask = Task { [weak self] in
                await self?.runPreviewRenderLoop()
            }
        }

        if interactive {
            scheduleSettleHighResRender()
        }
        scheduleHistogramRender()
    }

    private func runPreviewRenderLoop() async {
        while previewRenderDirty {
            previewRenderDirty = false
            let interactive = previewRenderInteractive

            guard let asset = activePrimaryPhoto, let catalog else {
                isPreviewLoopRunning = false
                return
            }

            let targetID = asset.id
            let hdr = hdrPreviewEnabled
            let settledEdge = currentHighResLongEdge()
            let renderEdge: Int? = interactive ? currentInteractiveLongEdge() : settledEdge
            let beforeKey = BeforePreviewKey(photoID: targetID, longEdge: settledEdge, hdrPreview: hdr)
            let needsBeforeRender = !interactive && (beforePreviewKey != beforeKey || beforeCIImage == nil)

            let showSpinner = (previewCIImage == nil)
            if showSpinner {
                isRenderingPreview = true
            }

            let url: URL
            if let cachedURL = photoURLCache[targetID] {
                url = cachedURL
            } else {
                let resolved = await catalog.fileURL(for: asset)
                photoURLCache[targetID] = resolved
                url = resolved
            }

            var edits = stagedAIEdits ?? asset.edits
            if isCropping {
                edits.cropRect = nil
            }

            let lensModel = asset.lensModel
            let focalLength = asset.focalLength
            let start = CFAbsoluteTimeGetCurrent()
            let renderedCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = renderEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                }
            }.value
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

            if self.primaryPhotoID != targetID {
                if showSpinner { self.isRenderingPreview = false }
                continue
            }

            self.previewCIImage = renderedCI
            if showSpinner { self.isRenderingPreview = false }
            SystemPerformanceMonitor.shared.lastRenderMs = elapsedMs

            if needsBeforeRender {
                ensureBeforePreviewRendered()
            }
        }

        isPreviewLoopRunning = false
    }

    private func scheduleSettleHighResRender() {
        settleHighResTask?.cancel()
        settleHighResTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.requestPreviewRender(interactive: false)
        }
    }

    private func currentInteractiveLongEdge() -> Int {
        zoomScale > 1.05 ? 2048 : 1600
    }

    private func scheduleHistogramRender() {
        histogramTask?.cancel()
        guard let asset = primaryPhoto, let catalog else {
            histogram = .empty
            return
        }

        let targetID = asset.id
        let isBefore = showBeforeAfter
        let effectiveEdits = stagedAIEdits ?? asset.edits
        let cachedURL = photoURLCache[targetID]
        // Throttled RGB Histogram so sliders stay 60fps
        histogramTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let url: URL
            if let cachedURL {
                url = cachedURL
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }
            let edits = isBefore ? EditParameters() : effectiveEdits
            let hist = await Task.detached(priority: .utility) {
                ImagePipeline.shared.computeHistogram(from: url, edits: edits)
            }.value
            guard !Task.isCancelled, self.primaryPhotoID == targetID else { return }
            self.histogram = hist
        }
    }

    private func currentHighResLongEdge() -> Int? {
        zoomScale >= 2.2 ? nil : (zoomScale > 1.05 ? 4096 : 2560)
    }

    private func ensureBeforePreviewRendered() {
        guard let asset = primaryPhoto, let catalog else { return }
        let hdr = hdrPreviewEnabled
        let longEdge = currentHighResLongEdge()
        let key = BeforePreviewKey(photoID: asset.id, longEdge: longEdge, hdrPreview: hdr)
        if beforePreviewKey == key, beforeCIImage != nil {
            return
        }

        let lensModel = asset.lensModel
        let focalLength = asset.focalLength
        beforeHighResRenderTask?.cancel()
        beforeHighResRenderTask = Task {
            let url = await catalog.fileURL(for: asset)
            let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                }
            }.value
            guard !Task.isCancelled, let beforeCI, self.primaryPhotoID == asset.id else { return }
            self.beforeCIImage = beforeCI
            self.beforePreviewKey = key
        }
    }

    public func scheduleHighResZoomRender() {
        highResRenderTask?.cancel()
        guard let asset = primaryPhoto, let catalog else { return }

        let hdr = hdrPreviewEnabled
        let longEdge = currentHighResLongEdge()
        let key = BeforePreviewKey(photoID: asset.id, longEdge: longEdge, hdrPreview: hdr)
        let needsBeforeRender = (beforePreviewKey != key || beforeCIImage == nil)
        let lensModel = asset.lensModel
        let focalLength = asset.focalLength

        highResRenderTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }

            let url = await catalog.fileURL(for: asset)
            var edits = stagedAIEdits ?? asset.edits
            if isCropping {
                edits.cropRect = nil
            }

            if showBeforeAfter && needsBeforeRender {
                let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                    if let edge = longEdge {
                        return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    } else {
                        return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    }
                }.value
                guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
                if let beforeCI {
                    self.beforeCIImage = beforeCI
                    self.beforePreviewKey = key
                }
            }

            let sharpCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                }
            }.value

            guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
            if let sharpCI {
                self.previewCIImage = sharpCI
            }

            if !showBeforeAfter && needsBeforeRender {
                let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                    if let edge = longEdge {
                        return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    } else {
                        return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    }
                }.value
                guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
                if let beforeCI {
                    self.beforeCIImage = beforeCI
                    self.beforePreviewKey = key
                }
            }
        }
    }

    private func prefetchAdjacentPhotos(around id: UUID) {
        prefetchTask?.cancel()
        let list = filteredPhotos
        guard let idx = list.firstIndex(where: { $0.id == id }), let catalog else { return }

        var neighbors: [PhotoAsset] = []
        if idx + 1 < list.count { neighbors.append(list[idx + 1]) }
        if idx - 1 >= 0 { neighbors.append(list[idx - 1]) }
        let hdr = hdrPreviewEnabled

        prefetchTask = Task.detached(priority: .utility) {
            for neighbor in neighbors {
                if Task.isCancelled { return }
                let url = await catalog.fileURL(for: neighbor)
                ImagePipeline.shared.prefetchProxy(
                    url: url,
                    maxLongEdge: 2560,
                    hdrEnabled: hdr,
                    lensCorrectionEnabled: neighbor.edits.lensCorrectionEnabled
                )
            }
        }
    }

    private func renderReferencePreview() {
        guard let refID = referencePhotoID,
              let refAsset = photos.first(where: { $0.id == refID }),
              let catalog else {
            referenceImage = nil
            return
        }

        let hdr = hdrPreviewEnabled
        Task {
            let url = await catalog.fileURL(for: refAsset)
            let edits = refAsset.edits
            let rendered = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.renderPreviewNSImage(from: url, edits: edits, maxLongEdge: 1400, hdrPreview: hdr)
            }.value
            self.referenceImage = rendered
        }
    }

    // MARK: - Import & Export

    public func prepareImport(from sourceURL: URL) {
        guard !isScanningImport, !isImporting else { return }
        importSourceURL = sourceURL
        importCandidates = []
        isScanningImport = true
        showImportSheet = true

        let root = libraryRoot
        Task {
            let candidates = await Task.detached(priority: .userInitiated) {
                PhotoImporter.scanImportCandidates(from: sourceURL, libraryRoot: root)
            }.value
            self.importCandidates = candidates
            self.isScanningImport = false
        }
    }

    public func pickAndPrepareImportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            prepareImport(from: url)
        }
    }

    public func quickExport(format: ExportFormat) {
        guard !selectedPhotoIDs.isEmpty else {
            statusMessage = "請先選取要匯出的照片"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "匯出至此資料夾"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            let options = ExportOptions(
                format: format,
                sizePreset: .large,
                jpegQuality: 0.92,
                destinationDirectory: url
            )
            exportSelected(options: options)
        }
    }

    public func executeSelectedImport(skipExisting: Bool, autoApplyVicStyle: Bool = false) {
        guard let catalog, !isImporting else { return }
        let candidates = importCandidates
        showImportSheet = false
        isImporting = true
        statusMessage = autoApplyVicStyle
            ? "正在匯入並自動套用 Vic 風格..."
            : "正在匯入已選取的照片..."

        Task {
            do {
                let imported = try await PhotoImporter.importCandidates(
                    candidates,
                    into: catalog,
                    skipExisting: skipExisting,
                    autoApplyVicStyle: autoApplyVicStyle
                ) { [weak self] progress in
                    Task { @MainActor in
                        self?.importProgress = progress
                    }
                }
                self.photos = try await catalog.loadAllPhotos()
                self.rebuildPhotoCollections()
                if let currentID = self.primaryPhotoID,
                   let idx = self.photoIndexByID[currentID],
                   idx < self.photos.count {
                    self.activePrimaryPhoto = self.photos[idx]
                }
                if self.primaryPhotoID == nil, let first = imported.first ?? self.photos.first {
                    self.selectSinglePhoto(first.id)
                }
                let skippedCount = candidates.filter { $0.isSelected && skipExisting && $0.alreadyExists }.count
                self.statusMessage = "匯入完成：新增 \(imported.count) 張" + (skippedCount > 0 ? "，略過已存在 \(skippedCount) 張" : "")
            } catch {
                self.statusMessage = "匯入失敗：\(error.localizedDescription)"
            }
            self.isImporting = false
            self.importProgress = nil
            self.importCandidates = []
        }
    }

    public func detectPersonWithNPU() {
        guard !isRunningAITask, (previewImage != nil || previewCIImage != nil) else { return }
        isRunningAITask = true
        aiTaskLabel = "NPU 人物偵測中..."
        aiProgress = 0.25
        statusMessage = "正在使用 Apple Neural Engine 偵測人物..."

        let existingNSImage = previewImage
        let ciSource = previewCIImage
        Task {
            let imageForNPU: NSImage?
            if let existingNSImage {
                imageForNPU = existingNSImage
            } else if let ciSource {
                imageForNPU = await Task.detached(priority: .userInitiated) {
                    guard let cg = ImagePipeline.shared.context.createCGImage(
                        ciSource,
                        from: ciSource.extent,
                        format: .RGBA8,
                        colorSpace: ImagePipeline.shared.srgbColorSpace
                    ) else { return nil }
                    return NSImage(cgImage: cg, size: ciSource.extent.size)
                }.value
            } else {
                imageForNPU = nil
            }

            guard let image = imageForNPU else {
                self.isRunningAITask = false
                self.aiProgress = nil
                self.aiTaskLabel = nil
                return
            }

            aiProgress = 0.6
            SystemPerformanceMonitor.shared.npuActive = true
            SystemPerformanceMonitor.shared.npuStatus = "NPU 推論中..."
            let start = CFAbsoluteTimeGetCurrent()
            if let normBox = await AppleSiliconAIEngine.shared.detectPersonBoundingBox(in: image) {
                let npuMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                SystemPerformanceMonitor.shared.npuActive = false
                SystemPerformanceMonitor.shared.markNpuInference(durationMs: npuMs)
                SystemPerformanceMonitor.shared.npuStatus = "上次 \(Int(npuMs)) ms"
                self.aiMaskBox = normBox
                self.aiProgress = 1.0
                self.statusMessage = String(format: "NPU 已標記人物遮罩 (%.0f%% × %.0f%%)", normBox.width * 100, normBox.height * 100)
            } else {
                SystemPerformanceMonitor.shared.npuActive = false
                SystemPerformanceMonitor.shared.npuStatus = "閒置 (未偵測)"
                self.statusMessage = "未偵測到明顯人物，可直接使用筆刷塗抹或 Shift+框選"
            }
            try? await Task.sleep(for: .milliseconds(250))
            self.isRunningAITask = false
            self.aiProgress = nil
            self.aiTaskLabel = nil
        }
    }

    private func stageAIEdits(categoryPrefix: String, label: String, _ mutate: (inout EditParameters) -> Void) {
        guard let asset = primaryPhoto else { return }
        var base = stagedAIEdits ?? asset.edits
        mutate(&base)
        stagedAIEdits = base
        stagedAIActionLabels.removeAll { $0.hasPrefix(categoryPrefix) }
        stagedAIActionLabels.append(label)
        schedulePreviewRender()
    }

    public func commitStagedAIEdits() {
        guard let staged = stagedAIEdits else { return }
        let label = stagedAIActionLabels.isEmpty ? "AI 編輯" : stagedAIActionLabels.joined(separator: " + ")
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        updatePrimaryEdits(label: label) { edits in
            edits = staged
        }
        statusMessage = "已確認套用：\(label)"
    }

    public func cancelStagedAIEdits() {
        guard stagedAIEdits != nil || !aiMaskStrokes.isEmpty || aiMaskBox != nil else { return }
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        schedulePreviewRender()
        statusMessage = "已取消暫存的 AI 效果"
    }

    public func applyAIInpaint() {
        guard !isRunningAITask, (!aiMaskStrokes.isEmpty || aiMaskBox != nil) else { return }
        isRunningAITask = true
        aiTaskLabel = "AI 去人物 / 移除預覽中..."
        aiProgress = 0.2

        let strokesToSave = aiMaskStrokes.map { stroke in
            stroke.map { [Double($0.x), Double($0.y)] }
        }
        let boxToSave = aiMaskBox.map {
            NormalizedRect(x: $0.origin.x, y: $0.origin.y, width: $0.width, height: $0.height)
        }

        Task {
            aiProgress = 0.55
            self.stageAIEdits(categoryPrefix: "AI 去人物", label: "AI 去人物 / 移除") { e in
                e.aiInpaintStrokes.append(contentsOf: strokesToSave)
                if let boxToSave {
                    e.aiInpaintRegions.append(boxToSave)
                }
            }
            self.aiMaskStrokes.removeAll()
            self.aiMaskBox = nil
            self.aiProgress = 1.0
            self.statusMessage = "已暫存 AI 區域移除預覽（可繼續疊加或點「確認套用」）"
            try? await Task.sleep(for: .milliseconds(200))
            self.isRunningAITask = false
            self.aiProgress = nil
            self.aiTaskLabel = nil
        }
    }

    public func applyAIDenoise() {
        guard primaryPhoto != nil else { return }
        let strength = aiDenoiseStrength
        stageAIEdits(categoryPrefix: "AI 降噪", label: "AI 降噪 (\(Int(strength * 100))%)") { e in
            e.aiDenoiseStrength = strength
        }
        statusMessage = "已暫存 AI 降噪預覽 (\(Int(strength * 100))%)"
    }

    public func applyAIOutpaint() {
        guard primaryPhoto != nil else { return }
        stageAIEdits(categoryPrefix: "AI 擴圖", label: "AI 擴圖 (+12%)") { e in
            e.aiOutpaintPadding = 0.12
        }
        statusMessage = "已暫存 AI 擴圖預覽 (+12%)"
    }

    public func applyAIStyleTransfer() {
        guard let asset = primaryPhoto else { return }
        let look = selectedAIStyleLook
        guard let catalog else {
            stageAIEdits(categoryPrefix: "AI 風格", label: "AI 風格：\(look.rawValue)") { e in
                e = ImagePipeline.shared.applyMasterLook(look, to: e)
            }
            statusMessage = "已暫存 AI 風格預覽：\(look.rawValue)"
            return
        }

        let targetID = asset.id
        let base = stagedAIEdits ?? asset.edits
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        statusMessage = "正在分析影像並暫存 AI 風格：\(look.rawValue)..."

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.applyAdaptiveMasterLook(
                    look,
                    from: url,
                    metadata: meta,
                    currentEdits: base
                )
            }.value
            guard self.primaryPhotoID == targetID else { return }
            self.stageAIEdits(categoryPrefix: "AI 風格", label: "AI 風格：\(look.rawValue)") { e in
                e = result.edits
            }
            self.statusMessage = "已暫存 \(result.summary)"
        }
    }

    public func resetAIEdits() {
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        updatePrimaryEdits(label: "清除 AI 效果") { e in
            e.aiDenoiseStrength = 0
            e.aiInpaintRegions.removeAll()
            e.aiInpaintStrokes.removeAll()
            e.aiOutpaintPadding = 0
            e.aiColorMatch = nil
            e.aiColorMatchSourceId = nil
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        statusMessage = L("已清除此照片的 AI 效果", "Cleared AI edits for this photo")
    }

    // MARK: - Reference Color Match (staged)

    /// Sets `referenceID` as the reference photo and stages a color match on the primary photo.
    public func matchPrimaryColors(toReference referenceID: UUID) {
        guard referenceID != primaryPhotoID else {
            statusMessage = "參考照片不能與目前編輯的照片相同"
            return
        }
        if referencePhotoID != referenceID {
            setAsReference(referenceID)
        }
        activeAITool = .colorMatch
        applyColorMatch()
    }

    /// Stages (or re-stages) the reference color match with the current strength / luminance options.
    public func applyColorMatch() {
        guard primaryPhoto != nil, let catalog else { return }
        guard let refAsset = referencePhoto else {
            statusMessage = "請先在縮圖列按右鍵「設為參考照片」"
            return
        }
        guard refAsset.id != primaryPhotoID else {
            statusMessage = "參考照片不能與目前編輯的照片相同"
            return
        }

        let strength = colorMatchStrength
        let preserveLuminance = colorMatchPreserveLuminance

        let stage: (ColorMatchStats) -> Void = { [weak self] target in
            guard let self else { return }
            let settings = ColorMatchSettings(
                referencePhotoID: refAsset.id,
                referenceName: refAsset.fileName,
                target: target,
                strength: strength,
                preserveLuminance: preserveLuminance
            )
            self.stageAIEdits(
                categoryPrefix: "色彩匹配",
                label: "色彩匹配：\(refAsset.fileName) (\(Int(strength * 100))%)"
            ) { e in
                e.aiColorMatch = settings
                e.aiColorMatchSourceId = refAsset.id
            }
            self.statusMessage = "已暫存色彩匹配預覽（參考：\(refAsset.fileName)）"
        }

        if let cached = colorMatchTargetCache, cached.photoID == refAsset.id, cached.edits == refAsset.edits {
            stage(cached.stats)
            return
        }

        guard !isMeasuringColorMatch else { return }
        isMeasuringColorMatch = true
        statusMessage = "正在分析參考照片色彩..."
        Task {
            let url = await catalog.fileURL(for: refAsset)
            let refEdits = refAsset.edits
            let target = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.measureColorMatchTarget(from: url, edits: refEdits)
            }.value
            self.isMeasuringColorMatch = false
            guard let target else {
                self.statusMessage = "無法分析參考照片「\(refAsset.fileName)」"
                return
            }
            self.colorMatchTargetCache = (refAsset.id, refEdits, target)
            stage(target)
        }
    }

    public func exportSelected(options: ExportOptions) {
        flushPendingPrimaryEdits()
        guard let catalog, !isExporting else { return }
        let targets = selectedPhotos
        guard !targets.isEmpty else {
            statusMessage = "請先選取要匯出的照片"
            return
        }

        isExporting = true
        statusMessage = "正在匯出 \(targets.count) 張照片 (\(options.format.rawValue))..."

        Task {
            var successCount = 0
            var failCount = 0

            await withTaskGroup(of: Bool.self) { group in
                for asset in targets {
                    let sourceURL = await catalog.fileURL(for: asset)
                    group.addTask(priority: .userInitiated) {
                        (try? ImagePipeline.shared.export(asset: asset, sourceURL: sourceURL, options: options)) != nil
                    }
                }
                for await ok in group {
                    if ok { successCount += 1 } else { failCount += 1 }
                }
            }
            self.isExporting = false
            self.statusMessage = "匯出完成：成功 \(successCount) 張" + (failCount > 0 ? "，失敗 \(failCount) 張" : "")
        }
    }
}
