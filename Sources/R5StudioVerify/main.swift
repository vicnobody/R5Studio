import CoreImage
import Foundation
import ImageIO
import R5StudioCore

@main
struct VerifyMain {
    static func main() async throws {
        print("1. Testing CatalogStore...")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("R5StudioVerify_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let catalog = try CatalogStore(libraryRoot: tempRoot)
        var edits = EditParameters()
        edits.exposure = 1.25
        edits.contrast = 0.2
        edits.perspectiveVertical = 0.15

        let asset = PhotoAsset(
            relativePath: "2026/2026-12-10/IMG_0001.CR3",
            fileName: "IMG_0001.CR3",
            captureDate: Date(timeIntervalSince1970: 1_765_368_000),
            rating: 4,
            cameraModel: "Canon EOS R5",
            lensModel: "RF24-70mm F2.8 L IS USM",
            iso: 400,
            shutterSpeed: "1/500s",
            aperture: 2.8,
            focalLength: 50.0,
            width: 8192,
            height: 5464,
            edits: edits
        )

        try await catalog.upsertPhoto(asset)
        try await catalog.updateRating(id: asset.id, rating: 5)
        let loaded = try await catalog.loadAllPhotos()
        assert(loaded.count == 1, "Expected 1 photo")
        assert(loaded[0].rating == 5, "Expected rating 5")
        assert(loaded[0].edits.exposure == 1.25, "Expected exposure 1.25")
        print("   CatalogStore OK")

        print("2. Testing ImagePipeline (HDR Gain Map JPEG, SDR JPEG, PNG, 16-bit TIFF)...")
        print("   Metal device: \(String(describing: ImagePipeline.shared.metalDevice?.name))")
        let sourceURL = tempRoot.appendingPathComponent("test_source.png")
        let ciInput = CIImage(color: CIColor(red: 1.8, green: 0.9, blue: 0.4, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        do {
            try ImagePipeline.shared.context.writePNGRepresentation(
                of: ciInput,
                to: sourceURL,
                format: .RGBA16,
                colorSpace: cs,
                options: [:]
            )
            print("   Created test_source.png")
        } catch {
            print("   FAILED creating test_source.png: \(error)")
            exit(1)
        }

        var exportEdits = EditParameters()
        exportEdits.exposure = 0.2
        exportEdits.rotationDegrees = 1.5
        exportEdits.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        let exportAsset = PhotoAsset(
            relativePath: "test_source.tiff",
            fileName: "test_source.tiff",
            captureDate: Date(),
            width: 640,
            height: 480,
            edits: exportEdits
        )

        let hdrURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .hdrJPEG, sizePreset: .small, jpegQuality: 0.9, destinationDirectory: tempRoot)
        )
        let cgSource = CGImageSourceCreateWithURL(hdrURL as CFURL, nil)!
        let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(cgSource, 0, kCGImageAuxiliaryDataTypeHDRGainMap)
        assert(aux != nil, "HDR Gain Map auxiliary data missing!")
        print("   HDR Gain Map JPEG OK (\(hdrURL.lastPathComponent))")

        let sdrURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .sdrJPEG, sizePreset: .small, jpegQuality: 0.85, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: sdrURL.path))
        print("   SDR JPEG OK")

        let pngURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .png8, sizePreset: .large, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: pngURL.path))
        print("   PNG 8-bit OK")

        let tiffURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .tiff16, sizePreset: .large, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: tiffURL.path))
        print("   TIFF 16-bit OK")

        print("3. Testing PhotoImporter duplicate detection...")
        let cardDir = tempRoot.appendingPathComponent("MockCard", isDirectory: true)
        let libDir = tempRoot.appendingPathComponent("MockLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)
        let sampleFile = cardDir.appendingPathComponent("IMG_9999.png")
        try FileManager.default.copyItem(at: pngURL, to: sampleFile)

        let firstScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        assert(firstScan.count == 1 && !firstScan[0].alreadyExists && firstScan[0].isSelected)

        let mockCatalog = try CatalogStore(libraryRoot: libDir)
        _ = try await PhotoImporter.importCandidates(firstScan, into: mockCatalog)

        let secondScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        assert(secondScan.count == 1 && secondScan[0].alreadyExists && !secondScan[0].isSelected)
        print("   Duplicate detection OK (auto-unselected existing file)")

        print("4. Testing Auto Tone, RGB Histogram, Master Looks & RGB Curve LUT...")
        let autoEdits = ImagePipeline.shared.computeAutoTone(from: pngURL, baseEdits: EditParameters())
        let hist = ImagePipeline.shared.computeHistogram(from: pngURL, edits: autoEdits)
        assert(hist.red.count == 64 && hist.green.count == 64 && hist.blue.count == 64, "Expected 64 RGB histogram bins")
        let leftHalf = hist.green[0..<32].reduce(0, +)
        let rightHalf = hist.green[32..<64].reduce(0, +)
        print("   Histogram green leftHalf=\(leftHalf), rightHalf=\(rightHalf)")

        for look in MasterLook.allCases {
            let lookEdits = ImagePipeline.shared.applyMasterLook(look, to: EditParameters())
            let lookImg = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: lookEdits, maxLongEdge: 320, hdrPreview: false)
            assert(lookImg != nil, "Look \(look.rawValue) failed to render")
        }

        var curveEdits = ImagePipeline.shared.applyMasterLook(.leicaClassic, to: EditParameters())
        curveEdits.levelsBlack = 0.05
        curveEdits.levelsGamma = 1.1
        curveEdits.curveRed = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.25, y: 0.22),
            CurvePoint(x: 0.5, y: 0.53),
            CurvePoint(x: 0.75, y: 0.80),
            CurvePoint(x: 1.0, y: 1.0)
        ]
        let rendered = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: curveEdits, maxLongEdge: 640)
        assert(rendered != nil, "Expected rendered preview image")
        print("   Auto Tone, RGB Histogram, Master Looks & RGB Curve LUT OK")

        print("5. Testing Real AI Inpainting, Denoise & Outpainting...")
        var aiEdits = EditParameters()
        aiEdits.aiDenoiseStrength = 0.6
        aiEdits.aiInpaintRegions = [NormalizedRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2)]
        aiEdits.aiInpaintStrokes = [[[0.1, 0.1], [0.2, 0.2]]]
        aiEdits.aiOutpaintPadding = 0.12
        let aiImg = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: aiEdits, maxLongEdge: 640, hdrPreview: false)
        assert(aiImg != nil && aiImg!.size.width > 0, "Expected AI-processed image")
        print("   Real AI Inpainting, Denoise & Outpainting OK")

        print("6. Testing Persistent Branching History Graph...")
        let rootNode = HistoryNode(photoID: asset.id, parentID: nil, label: "原圖", edits: EditParameters())
        var branchAEdits = EditParameters(); branchAEdits.exposure = 0.5
        let branchANode = HistoryNode(photoID: asset.id, parentID: rootNode.id, label: "曝光 +0.5", edits: branchAEdits)
        var branchBEdits = EditParameters(); branchBEdits.exposure = -0.3
        let branchBNode = HistoryNode(photoID: asset.id, parentID: rootNode.id, label: "曝光 -0.3 (分支)", edits: branchBEdits)

        try await catalog.insertHistoryNode(rootNode)
        try await catalog.insertHistoryNode(branchANode)
        try await catalog.insertHistoryNode(branchBNode)
        try await catalog.updateHistoryState(photoID: asset.id, currentNodeID: branchBNode.id, activeTipNodeID: branchBNode.id)

        // Reopen CatalogStore to confirm persistence after app restart
        let reopenedCatalog = try CatalogStore(libraryRoot: tempRoot)
        let loadedGraph = try await reopenedCatalog.loadHistoryGraph(for: asset.id)
        assert(loadedGraph != nil && loadedGraph!.nodes.count == 3, "Expected 3 persisted history nodes")
        assert(loadedGraph!.currentNodeID == branchBNode.id && loadedGraph!.activeTipNodeID == branchBNode.id)
        print("   Persistent Branching History Graph OK")

        print("7. Testing Managed Metadata Sidecars & Orphaned Artifact Cleanup...")
        let metaDir = await reopenedCatalog.metadataDirectory
        let thumbsDir = await reopenedCatalog.thumbnailsDirectory
        let proxiesDir = await reopenedCatalog.proxiesDirectory
        let tempDir = await reopenedCatalog.tempDirectory

        let validSidecar = metaDir.appendingPathComponent("\(asset.id.uuidString).json")
        assert(FileManager.default.fileExists(atPath: validSidecar.path), "Expected metadata sidecar for valid asset")

        let validThumb = thumbsDir.appendingPathComponent("\(asset.id.uuidString).jpg")
        try Data("valid-thumb".utf8).write(to: validThumb)

        let orphanID = UUID()
        let orphanThumb = thumbsDir.appendingPathComponent("\(orphanID.uuidString).jpg")
        let orphanProxy = proxiesDir.appendingPathComponent("\(orphanID.uuidString)_2560.jpg")
        let orphanMeta = metaDir.appendingPathComponent("\(orphanID.uuidString).json")
        let staleTemp = tempDir.appendingPathComponent("stale_render.tmp")
        try Data("orphan-thumb".utf8).write(to: orphanThumb)
        try Data("orphan-proxy".utf8).write(to: orphanProxy)
        try Data("orphan-meta".utf8).write(to: orphanMeta)
        try Data("stale-temp".utf8).write(to: staleTemp)

        let cleanupReport = await LibraryMaintenance.cleanupOrphanedArtifacts(in: reopenedCatalog)
        assert(cleanupReport.removedFiles == 4, "Expected 4 orphaned/temp files removed, got \(cleanupReport.removedFiles)")
        assert(cleanupReport.reclaimedBytes > 0, "Expected positive reclaimedBytes")
        assert(!FileManager.default.fileExists(atPath: orphanThumb.path), "Orphan thumb should be removed")
        assert(!FileManager.default.fileExists(atPath: orphanProxy.path), "Orphan proxy should be removed")
        assert(!FileManager.default.fileExists(atPath: orphanMeta.path), "Orphan metadata should be removed")
        assert(!FileManager.default.fileExists(atPath: staleTemp.path), "Stale temp should be removed")
        assert(FileManager.default.fileExists(atPath: validSidecar.path), "Valid sidecar must be preserved")
        assert(FileManager.default.fileExists(atPath: validThumb.path), "Valid thumb must be preserved")
        print("   Managed Metadata Sidecars & Orphan Cleanup OK (removed=\(cleanupReport.removedFiles), reclaimed=\(cleanupReport.reclaimedBytes)B)")

        print("ALL VERIFICATION CHECKS PASSED!")
    }
}
