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
    public var minimumRating: Int = 0
    public var selectedDateFolder: String? = nil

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
    public var showInspector: Bool = true
    public var showFilmstrip: Bool = true
    public var showSpatialGuides: Bool = false
    public var isCropping: Bool = false
    public var showBeforeAfter: Bool = false
    public var zoomScale: CGFloat = 1.0
    public var panOffset: CGSize = .zero

    // AI On-Demand Tool State (Staged & Stackable)
    public var activeAITool: AIToolMode = .none
    public var aiMaskBrushSize: CGFloat = 28
    public var aiMaskStrokes: [[CGPoint]] = []   // Normalized [0...1] in unscaled image coordinates
    public var aiMaskBox: CGRect? = nil          // Normalized [0...1] in unscaled image coordinates
    public var aiDenoiseStrength: Double = 0.5
    public var selectedAIStyleLook: MasterLook = .vicStyle
    public var stagedAIEdits: EditParameters? = nil
    public var stagedAIActionLabels: [String] = []
    public var isRunningAITask: Bool = false
    public var aiProgress: Double? = nil
    public var aiTaskLabel: String? = nil

    public var hasStagedAIEdits: Bool { stagedAIEdits != nil }

    // Debug Performance Monitor
    public var debugModeEnabled: Bool = false {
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

    // Batch Grading Clipboard
    public var copiedEdits: EditParameters?

    // Import & Export State
    public var detectedCards: [URL] = []
    public var isScanningImport: Bool = false
    public var importSourceURL: URL?
    public var importCandidates: [ImportCandidate] = []
    public var showImportSheet: Bool = false
    public var isImporting: Bool = false
    public var importProgress: ImportProgress?
    public var isExporting: Bool = false
    public var statusMessage: String?

    // Library Maintenance & Cache
    public var libraryCacheMB: Double = 0.0
    public var lastCleanupSummary: String? = nil
    public var isCleaningLibrary: Bool = false

    private struct BeforePreviewKey: Equatable {
        let photoID: UUID
        let longEdge: Int?
        let hdrPreview: Bool
    }

    private var previewRenderTask: Task<Void, Never>?
    private var highResRenderTask: Task<Void, Never>?
    private var beforeHighResRenderTask: Task<Void, Never>?
    private var beforePreviewKey: BeforePreviewKey?
    private var histogramTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var saveEditsTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?

    public init() {}

    public func bootstrap() async {
        do {
            let store = try CatalogStore(libraryRoot: libraryRoot)
            self.catalog = store
            self.photos = try await store.loadAllPhotos()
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

    public func refreshMountedCards() {
        detectedCards = PhotoImporter.detectMountedCards()
    }

    // MARK: - Computed Properties

    public var dateFolders: [String] {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let unique = Set(photos.map { formatter.string(from: $0.captureDate) })
        return unique.sorted(by: <)
    }

    public var filteredPhotos: [PhotoAsset] {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")

        return photos.filter { photo in
            if photo.rating < minimumRating { return false }
            if let dateFilter = selectedDateFolder,
               formatter.string(from: photo.captureDate) != dateFilter {
                return false
            }
            return true
        }
    }

    public var primaryPhoto: PhotoAsset? {
        guard let id = primaryPhotoID else { return nil }
        return photos.first(where: { $0.id == id })
    }

    public var selectedPhotos: [PhotoAsset] {
        photos.filter { selectedPhotoIDs.contains($0.id) }
    }

    // MARK: - Selection

    public func selectSinglePhoto(_ id: UUID) {
        selectedPhotoIDs = [id]
        primaryPhotoID = id
        zoomScale = 1.0
        panOffset = .zero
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
        loadHistoryGraphIfNeeded(for: id)
        schedulePreviewRender()
        prefetchAdjacentPhotos(around: id)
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
                primaryPhotoID = selectedPhotoIDs.first
            }
        } else {
            selectedPhotoIDs.insert(id)
            primaryPhotoID = id
        }
        schedulePreviewRender()
    }

    public func selectAllFiltered() {
        let ids = filteredPhotos.map(\.id)
        selectedPhotoIDs = Set(ids)
        if primaryPhotoID == nil || !selectedPhotoIDs.contains(primaryPhotoID!) {
            primaryPhotoID = ids.first
        }
        schedulePreviewRender()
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

        for idx in photos.indices where targetIDs.contains(photos[idx].id) {
            photos[idx].rating = clamped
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
              let idx = photos.firstIndex(where: { $0.id == id }) else { return }

        let previous = photos[idx].edits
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
            graph.nodes[curIdx] = updated
            savedNode = updated
        } else {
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
            savedNode = newNode
        }

        lastEditLabel = label
        lastEditTimestamp = now
        historyGraphs[id] = graph

        photos[idx].edits = next
        schedulePreviewRender()
        debouncedSaveEdits(id: id, edits: next, node: savedNode, currentID: graph.currentNodeID, tipID: graph.activeTipNodeID)
    }

    public func undo() {
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let current = graph.nodes.first(where: { $0.id == graph.currentNodeID }),
              let parentID = current.parentID,
              let parentNode = graph.nodes.first(where: { $0.id == parentID }),
              let idx = photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = parentID
        historyGraphs[id] = graph
        photos[idx].edits = parentNode.edits
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: parentNode.edits, currentID: parentID, tipID: graph.activeTipNodeID)
    }

    public func redo() {
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let nextNode = nextRedoNode(in: graph),
              let idx = photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = nextNode.id
        historyGraphs[id] = graph
        photos[idx].edits = nextNode.edits
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: nextNode.edits, currentID: nextNode.id, tipID: graph.activeTipNodeID)
    }

    public func jumpToHistoryNode(_ node: HistoryNode) {
        let id = node.photoID
        guard var graph = historyGraphs[id],
              let idx = photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = node.id
        // If jumping to a node not on the current activeTip lineage, update activeTip to deepest descendant of this node
        if nextRedoNode(in: graph) == nil && graph.activeTipNodeID != node.id {
            graph.activeTipNodeID = deepestDescendantID(from: node.id, in: graph.nodes)
        }
        historyGraphs[id] = graph
        photos[idx].edits = node.edits
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: node.edits, currentID: node.id, tipID: graph.activeTipNodeID)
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
            guard !Task.isCancelled, let catalog else { return }
            try? await catalog.updateEdits(id: id, edits: edits)
            try? await catalog.insertHistoryNode(node)
            try? await catalog.updateHistoryState(photoID: id, currentNodeID: currentID, activeTipNodeID: tipID)
        }
    }

    public func copyEditsFromPrimary() {
        guard let primary = primaryPhoto else { return }
        copiedEdits = primary.edits
        statusMessage = "已複製「\(primary.fileName)」的調色與校正參數"
    }

    public func pasteEditsToSelected() {
        guard let sourceEdits = copiedEdits else { return }
        applyEditsToSelected(sourceEdits)
        statusMessage = "已將參數套用至 \(selectedPhotoIDs.count) 張照片"
    }

    public func syncPrimaryEditsToSelected() {
        guard let primary = primaryPhoto else { return }
        applyEditsToSelected(primary.edits)
        statusMessage = "已將「\(primary.fileName)」的參數批次同步至 \(selectedPhotoIDs.count) 張照片"
    }

    public func resetPrimaryEdits() {
        updatePrimaryEdits(label: "重設全部") { edits in
            edits = EditParameters()
        }
    }

    public func resetLookAndTone() {
        updatePrimaryEdits(label: "重設風格與色調") { edits in
            edits = ImagePipeline.shared.resetToneAndColor(preservingGeometryFrom: edits)
        }
        statusMessage = "已重設風格與色調"
    }

    // MARK: - Per-Section Reset & Auto

    public func resetLight() {
        updatePrimaryEdits(label: "重設光影") { e in
            e.exposure = 0; e.contrast = 0; e.highlights = 0
            e.shadows = 0; e.whites = 0; e.blacks = 0
        }
    }

    public func autoLight() {
        guard let asset = primaryPhoto, let catalog else { return }
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoTone(from: url, baseEdits: base)
            }.value
            self.updatePrimaryEdits(label: "自動光影") { e in
                e.exposure = auto.exposure
                e.contrast = auto.contrast
                e.highlights = auto.highlights
                e.shadows = auto.shadows
                e.whites = auto.whites
                e.blacks = auto.blacks
            }
        }
    }

    public func resetColor() {
        updatePrimaryEdits(label: "重設色彩") { e in
            e.temperatureShift = 0; e.tintShift = 0
            e.vibrance = 0; e.saturation = 0
        }
    }

    public func autoColor() {
        updatePrimaryEdits(label: "自動色彩") { e in
            e.temperatureShift = 0
            e.tintShift = 0
            e.vibrance = 0.16
            e.saturation = 0.04
        }
    }

    public func resetLevelsAndCurve() {
        updatePrimaryEdits(label: "重設色階與曲線") { e in
            e.levelsBlack = 0; e.levelsGamma = 1.0; e.levelsWhite = 1.0
            e.curvePoints = CurvePoint.defaultPoints
            e.curveRed = CurvePoint.defaultPoints
            e.curveGreen = CurvePoint.defaultPoints
            e.curveBlue = CurvePoint.defaultPoints
        }
    }

    public func autoLevels() {
        guard let asset = primaryPhoto, let catalog else { return }
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoLevels(from: url, baseEdits: base)
            }.value
            self.updatePrimaryEdits(label: "自動色階") { e in
                e.levelsBlack = auto.levelsBlack
                e.levelsGamma = auto.levelsGamma
                e.levelsWhite = auto.levelsWhite
            }
        }
    }

    public func resetDetail() {
        updatePrimaryEdits(label: "重設細節") { e in
            e.clarity = 0; e.sharpness = 0.35
        }
    }

    public func autoDetail() {
        updatePrimaryEdits(label: "自動細節") { e in
            e.clarity = 0.14; e.sharpness = 0.45
        }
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

    public func applyAutoTone() {
        guard let asset = primaryPhoto, let catalog else { return }
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let autoEdits = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoTone(from: url, baseEdits: base)
            }.value
            self.updatePrimaryEdits(label: "自動曝光") { edits in
                edits = autoEdits
            }
            self.statusMessage = "已套用自動曝光調整"
        }
    }

    public func applyMasterLook(_ look: MasterLook) {
        guard let asset = primaryPhoto else { return }
        if look == .vicStyle, let catalog {
            Task {
                let url = await catalog.fileURL(for: asset)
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
                let vicEdits = await Task.detached(priority: .userInitiated) {
                    ImagePipeline.shared.computeVicAutoStyle(from: url, metadata: meta, baseEdits: base)
                }.value
                self.updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
                    edits = vicEdits
                }
                self.statusMessage = "已套用場景自動 Vic 風格"
            }
            return
        }
        let next = ImagePipeline.shared.applyMasterLook(look, to: asset.edits)
        updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
            edits = next
        }
        statusMessage = "已套用色調風格：\(look.rawValue)"
    }

    private func applyEditsToSelected(_ edits: EditParameters) {
        let targets = selectedPhotoIDs
        guard !targets.isEmpty else { return }

        for idx in photos.indices where targets.contains(photos[idx].id) {
            photos[idx].edits = edits
        }
        schedulePreviewRender()

        Task {
            guard let catalog else { return }
            for id in targets {
                try? await catalog.updateEdits(id: id, edits: edits)
            }
        }
    }

    // MARK: - Preview Rendering

    public func setBeforeAfter(_ enabled: Bool) {
        guard showBeforeAfter != enabled else { return }
        showBeforeAfter = enabled
        if enabled {
            ensureBeforePreviewRendered()
        }
        scheduleHistogramRender()
    }

    public func toggleBeforeAfter() {
        setBeforeAfter(!showBeforeAfter)
    }

    public func schedulePreviewRender() {
        previewRenderTask?.cancel()
        highResRenderTask?.cancel()
        histogramTask?.cancel()

        guard let asset = primaryPhoto, let catalog else {
            previewCIImage = nil
            beforeCIImage = nil
            previewImage = nil
            beforePreviewImage = nil
            beforePreviewKey = nil
            histogram = .empty
            return
        }

        let hdr = hdrPreviewEnabled
        let longEdge = currentHighResLongEdge()
        let key = BeforePreviewKey(photoID: asset.id, longEdge: longEdge, hdrPreview: hdr)
        let needsBeforeRender = (beforePreviewKey != key || beforeCIImage == nil)

        previewRenderTask = Task {
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled else { return }
            isRenderingPreview = true

            let url = await catalog.fileURL(for: asset)
            var edits = stagedAIEdits ?? asset.edits
            if isCropping {
                edits.cropRect = nil
            }

            let start = CFAbsoluteTimeGetCurrent()
            let renderedCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr)
                }
            }.value
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

            guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
            self.previewCIImage = renderedCI
            self.isRenderingPreview = false
            SystemPerformanceMonitor.shared.lastRenderMs = elapsedMs

            if needsBeforeRender {
                ensureBeforePreviewRendered()
            }
        }

        scheduleHistogramRender()
    }

    private func scheduleHistogramRender() {
        histogramTask?.cancel()
        guard let asset = primaryPhoto, let catalog else {
            histogram = .empty
            return
        }

        let isBefore = showBeforeAfter
        let effectiveEdits = stagedAIEdits ?? asset.edits
        // Throttled RGB Histogram so sliders stay 60fps
        histogramTask = Task {
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let url = await catalog.fileURL(for: asset)
            let edits = isBefore ? EditParameters() : effectiveEdits
            let hist = await Task.detached(priority: .utility) {
                ImagePipeline.shared.computeHistogram(from: url, edits: edits)
            }.value
            guard !Task.isCancelled else { return }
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

        beforeHighResRenderTask?.cancel()
        beforeHighResRenderTask = Task {
            let url = await catalog.fileURL(for: asset)
            let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr)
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
                        return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr)
                    } else {
                        return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr)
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
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr)
                }
            }.value

            guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
            if let sharpCI {
                self.previewCIImage = sharpCI
            }

            if !showBeforeAfter && needsBeforeRender {
                let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                    if let edge = longEdge {
                        return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr)
                    } else {
                        return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr)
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

    public func executeSelectedImport(skipExisting: Bool, autoApplyVicStyle: Bool = true) {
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
        guard primaryPhoto != nil else { return }
        let look = selectedAIStyleLook
        stageAIEdits(categoryPrefix: "AI 風格", label: "AI 風格：\(look.rawValue)") { e in
            e = ImagePipeline.shared.applyMasterLook(look, to: e)
        }
        statusMessage = "已暫存 AI 風格預覽：\(look.rawValue)"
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
            e.selectedLook = nil
        }
        statusMessage = "已清除此照片的 AI 效果"
    }

    public func exportSelected(options: ExportOptions) {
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
