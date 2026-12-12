import CoreImage
import Foundation
import ImageIO
import Metal
import R5StudioCore

@main
struct VerifyMain {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            print("   FAILED: \(message)")
            exit(1)
        }
    }

    /// Deterministic pseudo-random RGBA samples around a given mean with channel correlation.
    static func syntheticRGBA(count: Int, mean: [Float], spread: [Float], seed: UInt64) -> [Float] {
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 33) % 10_000) / 10_000.0 - 0.5
        }
        var out = [Float]()
        out.reserveCapacity(count * 4)
        for _ in 0..<count {
            let shared = next()
            for c in 0..<3 {
                out.append(mean[c] + spread[c] * (0.7 * shared + 0.3 * next()))
            }
            out.append(1)
        }
        return out
    }

    static func verifyColorMatch(tempRoot: URL) async throws {
        // a) Pure math: MKL maps source mean/covariance onto target (no GPU required)
        let srcRGBA = syntheticRGBA(count: 4096, mean: [0.35, 0.45, 0.60], spread: [0.20, 0.25, 0.30], seed: 1)
        let tgtRGBA = syntheticRGBA(count: 4096, mean: [0.62, 0.48, 0.30], spread: [0.30, 0.18, 0.12], seed: 2)
        guard let src = ColorMatchEngine.stats(fromRGBA: srcRGBA),
              let tgt = ColorMatchEngine.stats(fromRGBA: tgtRGBA) else {
            check(false, "Could not compute color stats")
            return
        }

        let full = ColorMatchEngine.transform(source: src, target: tgt, strength: 1.0, preserveLuminance: false)
        var mapped = [Float]()
        mapped.reserveCapacity(srcRGBA.count)
        for i in 0..<(srcRGBA.count / 4) {
            let out = full.apply([Double(srcRGBA[i * 4]), Double(srcRGBA[i * 4 + 1]), Double(srcRGBA[i * 4 + 2])])
            mapped.append(contentsOf: out.map(Float.init))
            mapped.append(1)
        }
        guard let mappedStats = ColorMatchEngine.stats(fromRGBA: mapped) else {
            check(false, "Could not compute mapped stats")
            return
        }
        let meanErr = zip(mappedStats.mean, tgt.mean).map { abs($0 - $1) }.max() ?? 1
        let covErr = zip(mappedStats.covariance, tgt.covariance).map { abs($0 - $1) }.max() ?? 1
        print(String(format: "   MKL mean error=%.5f, covariance error=%.6f", meanErr, covErr))
        check(meanErr < 0.01, "Matched mean should equal target mean (err \(meanErr))")
        check(covErr < 0.002, "Matched covariance should equal target covariance (err \(covErr))")

        let none = ColorMatchEngine.transform(source: src, target: tgt, strength: 0.0, preserveLuminance: false)
        check(none == .identity, "Zero strength must be identity")

        let selfMatch = ColorMatchEngine.transform(source: src, target: src, strength: 1.0, preserveLuminance: false)
        let selfErr = zip(selfMatch.matrix, ColorMatchEngine.AffineTransform.identity.matrix).map { abs($0 - $1) }.max() ?? 1
        check(selfErr < 1e-4, "Self-match should be ~identity (err \(selfErr))")

        let lumaKeep = ColorMatchEngine.transform(source: src, target: tgt, strength: 1.0, preserveLuminance: true)
        let probe: [Double] = [0.3, 0.5, 0.7]
        let probeOut = lumaKeep.apply(probe)
        let luma: ([Double]) -> Double = { 0.2126 * $0[0] + 0.7152 * $0[1] + 0.0722 * $0[2] }
        check(abs(luma(probe) - luma(probeOut)) < 1e-6, "Preserve-luminance must keep BT.709 luma")
        print("   MKL math OK (exact stats transfer, identity, luminance preservation)")

        // b) Edits backward compatibility: pre-v0.5 JSON without aiColorMatch must still decode
        var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EditParameters())) as! [String: Any]
        legacyJSON.removeValue(forKey: "aiColorMatch")
        let legacy = try JSONDecoder().decode(EditParameters.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        check(legacy.aiColorMatch == nil, "Legacy edits should decode with aiColorMatch == nil")

        var matchEdits = EditParameters()
        let refID = UUID()
        matchEdits.aiColorMatch = ColorMatchSettings(referencePhotoID: refID, referenceName: "REF.CR3", target: tgt, strength: 0.75)
        matchEdits.aiColorMatchSourceId = refID
        let roundTrip = try JSONDecoder().decode(EditParameters.self, from: JSONEncoder().encode(matchEdits))
        check(roundTrip == matchEdits, "ColorMatchSettings must round-trip through JSON")
        print("   Codable backward compatibility OK")

        // c) GPU render: a cool photo matched to a warm reference must get warmer
        guard ImagePipeline.shared.metalDevice != nil else {
            print("   (No Metal device: skipping GPU color match render check)")
            return
        }
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        func writeGradient(_ name: String, _ a: CIColor, _ b: CIColor) throws -> URL {
            let url = tempRoot.appendingPathComponent(name)
            let gradient = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 640, y: 480),
                "inputColor0": a,
                "inputColor1": b
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
            try ImagePipeline.shared.context.writePNGRepresentation(of: gradient, to: url, format: .RGBA16, colorSpace: cs, options: [:])
            return url
        }
        let coolURL = try writeGradient("cool.png", CIColor(red: 0.05, green: 0.12, blue: 0.30), CIColor(red: 0.35, green: 0.55, blue: 0.85))
        let warmURL = try writeGradient("warm.png", CIColor(red: 0.30, green: 0.12, blue: 0.04), CIColor(red: 0.90, green: 0.65, blue: 0.35))

        guard let target = ImagePipeline.shared.measureColorMatchTarget(from: warmURL, edits: EditParameters()),
              let before = ImagePipeline.shared.measureColorMatchTarget(from: coolURL, edits: EditParameters()) else {
            check(false, "Failed to measure reference / source photos")
            return
        }
        var gpuEdits = EditParameters()
        gpuEdits.aiColorMatch = ColorMatchSettings(referencePhotoID: UUID(), referenceName: "warm.png", target: target, strength: 1.0)
        guard let after = ImagePipeline.shared.measureColorMatchTarget(from: coolURL, edits: gpuEdits) else {
            check(false, "Failed to measure matched render")
            return
        }
        let warmthBefore = before.mean[0] - before.mean[2]
        let warmthAfter = after.mean[0] - after.mean[2]
        let warmthTarget = target.mean[0] - target.mean[2]
        print(String(format: "   R-B warmth: before=%.3f after=%.3f reference=%.3f", warmthBefore, warmthAfter, warmthTarget))
        check(warmthAfter > warmthBefore + 0.2, "Matched render should be noticeably warmer")
        check(abs(warmthAfter - warmthTarget) < 0.08, "Matched render warmth should approach the reference")

        let matchedExport = PhotoAsset(relativePath: "cool.png", fileName: "cool.png", captureDate: Date(), width: 640, height: 480, edits: gpuEdits)
        let exported = try ImagePipeline.shared.export(
            asset: matchedExport,
            sourceURL: coolURL,
            options: ExportOptions(format: .hdrJPEG, sizePreset: .large, destinationDirectory: tempRoot)
        )
        check(FileManager.default.fileExists(atPath: exported.path), "Color-matched HDR export missing")
        print("   GPU color match render & HDR export OK")
    }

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

        print("8. Testing Reference Color Match (MKL transfer)...")
        try await verifyColorMatch(tempRoot: tempRoot)

        print("9. Testing Highlights/Shadows Direction, SDR/HDR Histogram & AdaptiveStyleEngine...")
        try verifyHighlightsShadowsHistogramAndAdaptiveStyle(tempRoot: tempRoot)

        print("10. Testing Fast Two-Tier Duplicate Detection (Metadata + Perceptual Thumbnail dHash)...")
        try await verifyFastDuplicateDetection(tempRoot: tempRoot)

        print("11. Testing GPU Render Timing & Fast Interactive Pipeline...")
        try verifyFastGPURenderPipeline(tempRoot: tempRoot)

        print("12. Testing HDR Preservation Under Styles, Dynamic AI 建議 & Import Default...")
        try await verifyHDRStylesDynamicAIAndImportDefault(tempRoot: tempRoot)

        print("13. Testing LR/PS ToneCurveSpline (PCHIP) & Intra-Batch / Library Deduplication...")
        try await verifyToneCurveSplineAndDeduplication(tempRoot: tempRoot)

        print("14. Testing Black & White Monochrome/HDR Style & AppLanguage Localization...")
        try await verifyBlackAndWhiteAndLocalization(tempRoot: tempRoot)

        print("15. Testing Edit Categories, Rotation Auto-Scale Crop & AutoGeometryEngine...")
        try verifyEditCategoriesRotationCropAndAutoGeometry(tempRoot: tempRoot)

        print("16. Testing LensProfileEngine Radial Distortion & Caption Persistence/Export...")
        try await verifyLensProfileDistortionAndCaptionExport(tempRoot: tempRoot)

        print("17. Testing Hue Rotation, HDR Preservation & EditParameters Backward Compatibility...")
        try verifyHueRotationAndBackwardCompat(tempRoot: tempRoot)

        print("18. Testing v0.6.0 Selective Batch Sync & Fast O(1) Hash-Map Import...")
        try await verifySelectiveSyncAndFastHashMapImport(tempRoot: tempRoot)

        print("ALL VERIFICATION CHECKS PASSED!")
    }

    static func measureMeanLuma(url: URL, edits: EditParameters) -> Double {
        guard let ci = ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil")
            return 0
        }
        let extent = ci.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        let pixelCount = w * h
        var buf = [Float](repeating: 0, count: pixelCount * 4)
        ImagePipeline.shared.context.render(
            ci,
            toBitmap: &buf,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil
        )
        func linToSRGB(_ v: Double) -> Double {
            if v <= 0 { return 0 }
            if v <= 0.0031308 { return v * 12.92 }
            return 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        var sum = 0.0
        for i in 0..<pixelCount {
            let b = i * 4
            let r = linToSRGB(Double(max(0, buf[b])))
            let g = linToSRGB(Double(max(0, buf[b + 1])))
            let bl = linToSRGB(Double(max(0, buf[b + 2])))
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * bl
        }
        return sum / Double(max(1, pixelCount))
    }

    static func verifyHighlightsShadowsHistogramAndAdaptiveStyle(tempRoot: URL) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let rampURL = tempRoot.appendingPathComponent("tone_ramp.jpg")
        let ramp = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 0),
            "inputColor0": CIColor(red: 0.06, green: 0.06, blue: 0.06),
            "inputColor1": CIColor(red: 0.94, green: 0.94, blue: 0.94)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 128))
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: ramp,
            to: rampURL,
            colorSpace: cs,
            options: [:]
        )

        // 9a. Highlights & Shadows direction
        // Highlights: < 0 (LEFT) = brighter, > 0 (RIGHT) = darker
        // Shadows:    < 0 (LEFT) = brighter, > 0 (RIGHT) = darker
        let baseLuma = measureMeanLuma(url: rampURL, edits: EditParameters())

        var hLeft = EditParameters(); hLeft.highlights = -0.6
        var hRight = EditParameters(); hRight.highlights = 0.6
        let hLeftLuma = measureMeanLuma(url: rampURL, edits: hLeft)
        let hRightLuma = measureMeanLuma(url: rampURL, edits: hRight)
        print(String(format: "   Highlights luma: left(-0.6)=%.4f, base(0)=%.4f, right(+0.6)=%.4f", hLeftLuma, baseLuma, hRightLuma))
        check(hLeftLuma > baseLuma + 0.01, "Negative highlights (left) must be brighter than 0")
        check(hRightLuma < baseLuma - 0.01, "Positive highlights (right) must be darker than 0")

        var sLeft = EditParameters(); sLeft.shadows = -0.6
        var sRight = EditParameters(); sRight.shadows = 0.6
        let sLeftLuma = measureMeanLuma(url: rampURL, edits: sLeft)
        let sRightLuma = measureMeanLuma(url: rampURL, edits: sRight)
        print(String(format: "   Shadows luma:    left(-0.6)=%.4f, base(0)=%.4f, right(+0.6)=%.4f", sLeftLuma, baseLuma, sRightLuma))
        check(sLeftLuma > baseLuma + 0.01, "Negative shadows (left) must be brighter than 0")
        check(sRightLuma < baseLuma - 0.005, "Positive shadows (right) must be darker than 0")

        // 9b. SDR vs HDR Histogram metadata
        let sdrHist = ImagePipeline.shared.computeHistogram(from: rampURL, edits: EditParameters())
        check(sdrHist.red.count == 64 && sdrHist.sdrCutoffBin == 48, "Expected 64 bins with sdrCutoffBin == 48")
        check(abs(sdrHist.sdrFraction - 0.75) < 0.001, "Expected sdrFraction == 0.75")
        check(!sdrHist.hasHDRContent, "Pure SDR JPEG at 0 EV should have hasHDRContent == false")

        var hdrBoostEdits = EditParameters(); hdrBoostEdits.exposure = 1.6
        let hdrHist = ImagePipeline.shared.computeHistogram(from: rampURL, edits: hdrBoostEdits)
        let hdrZoneSum = hdrHist.green[hdrHist.sdrCutoffBin..<64].reduce(0, +)
        print(String(format: "   Histogram HDR: hasHDR=%@, peak=+%.2f EV, hdrZoneSum=%.3f", String(hdrHist.hasHDRContent), hdrHist.peakHeadroomStops, hdrZoneSum))
        check(hdrHist.hasHDRContent, "Exposure-boosted image should report hasHDRContent == true")
        check(hdrHist.peakHeadroomStops > 0.5, "Expected peakHeadroomStops > 0.5 EV")
        check(hdrZoneSum > 0.05, "Expected non-zero pixel distribution in HDR bins 48..<64")

        // 9c. AdaptiveStyleEngine: SDR JPG vs linear RAW
        let jpgRec = ImagePipeline.shared.recommendAIStyleBaseline(from: rampURL)
        check(jpgRec.stats.sourceKind == .developedSDR, "JPG should be detected as .developedSDR")
        let (jpgVicEdits, jpgSummary) = ImagePipeline.shared.applyAdaptiveMasterLook(
            .vicStyle,
            from: rampURL,
            metadata: nil,
            currentEdits: EditParameters()
        )
        print(String(format: "   Adaptive Vic on JPG: exp=%+.2f, hi=%+.2f, sh=%+.2f | %@", jpgVicEdits.exposure, jpgVicEdits.highlights, jpgVicEdits.shadows, jpgSummary))
        check(!jpgSummary.isEmpty, "Adaptive look summary should be non-empty")
        check(jpgVicEdits.exposure < 0.5 && abs(jpgVicEdits.exposure) < 0.90, "JPG must not receive blind +1.15 EV RAW boost (got \(jpgVicEdits.exposure))")

        // Compare RAW vs JPG recommendation on identical dim linear stats
        let darkRawStats = ImageAnalysisStats.fallback(sourceKind: .linearRAW) // medianLuma = 0.24
        let darkRawRec = AdaptiveStyleEngine.recommendBaseline(stats: darkRawStats, metadata: nil)
        let (rawVicEdits, _) = AdaptiveStyleEngine.applyLook(.vicStyle, recommendation: darkRawRec, currentEdits: EditParameters())
        let balancedJpgStats = ImageAnalysisStats.fallback(sourceKind: .developedSDR) // medianLuma = 0.46
        let balancedJpgRec = AdaptiveStyleEngine.recommendBaseline(stats: balancedJpgStats, metadata: nil)
        let (sdrVicEdits, _) = AdaptiveStyleEngine.applyLook(.vicStyle, recommendation: balancedJpgRec, currentEdits: EditParameters())
        print(String(format: "   Adaptive Vic compare: RAW exp=%+.2f vs balanced JPG exp=%+.2f", rawVicEdits.exposure, sdrVicEdits.exposure))
        check(rawVicEdits.exposure > sdrVicEdits.exposure + 0.4, "Linear RAW should receive stronger exposure lift than already-developed JPG")
        check(abs(sdrVicEdits.exposure) < 0.25, "Balanced JPG should stay near 0 EV (got \(sdrVicEdits.exposure))")
    }

    static func verifyFastDuplicateDetection(tempRoot: URL) async throws {
        let cardDir = tempRoot.appendingPathComponent("FastDupCard", isDirectory: true)
        let libDir = tempRoot.appendingPathComponent("FastDupLib", isDirectory: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!

        // Image A: rich left-to-right bright gradient + top-left radial highlight (strong horizontal dHash)
        let gradA = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 512, y: 384),
            "inputColor0": CIColor(red: 0.05, green: 0.08, blue: 0.15),
            "inputColor1": CIColor(red: 0.95, green: 0.85, blue: 0.65)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let spotA = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 120, y: 280),
            "inputRadius0": 20.0,
            "inputRadius1": 180.0,
            "inputColor0": CIColor(red: 0.98, green: 0.92, blue: 0.70, alpha: 0.85),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let imgA = spotA.composited(over: gradA)

        // Image B: reversed dark-to-light right-to-left + high-frequency checkerboard (visually distinct)
        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 256, y: 192),
            "inputColor0": CIColor(red: 0.92, green: 0.25, blue: 0.15),
            "inputColor1": CIColor(red: 0.08, green: 0.15, blue: 0.45),
            "inputWidth": 72.0,
            "inputSharpness": 0.9
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let gradB = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 512, y: 384),
            "inputPoint1": CIVector(x: 0, y: 0),
            "inputColor0": CIColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 0.7),
            "inputColor1": CIColor(red: 0.92, green: 0.95, blue: 0.98, alpha: 0.2)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let imgB = gradB.composited(over: checker)

        let origAURL = cardDir.appendingPathComponent("IMG_A_0001.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgA,
            to: origAURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
        )

        // Initial scan & import into library
        let initialScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        check(initialScan.count == 1 && !initialScan[0].alreadyExists && initialScan[0].duplicateMatch == .none,
              "Initial scan should treat IMG_A_0001.jpg as new")

        let dupCatalog = try CatalogStore(libraryRoot: libDir)
        let imported = try await PhotoImporter.importCandidates(initialScan, into: dupCatalog, autoApplyVicStyle: false)
        check(imported.count == 1, "Expected 1 imported asset")

        let fps = try await dupCatalog.loadFingerprints()
        check(fps.count == 1 && (fps[0].fileSize ?? 0) > 0 && fps[0].thumbDHash != nil,
              "CatalogStore should persist file_size and thumb_dhash on import")

        // Create:
        // 1) Renamed re-encoded visual duplicate (different filename + different file size -> forces Tier 2 dHash)
        let renamedVisualURL = cardDir.appendingPathComponent("RENAMED_VISUAL_COPY.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgA,
            to: renamedVisualURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.65]
        )
        // 2) Visually distinct photo (must NOT false-positive)
        let distinctURL = cardDir.appendingPathComponent("IMG_B_DISTINCT.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgB,
            to: distinctURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.90]
        )

        guard let hashA = PhotoImporter.computeThumbnailDHash(from: origAURL),
              let hashRenamed = PhotoImporter.computeThumbnailDHash(from: renamedVisualURL),
              let hashB = PhotoImporter.computeThumbnailDHash(from: distinctURL) else {
            check(false, "Failed to compute thumbnail dHash for test images")
            return
        }
        let distSame = PhotoImporter.hammingDistance(hashA, hashRenamed)
        let distDiff = PhotoImporter.hammingDistance(hashA, hashB)
        print("   dHash Hamming distances: visualCopy=\(distSame), distinct=\(distDiff) (threshold=\(PhotoImporter.maxDHashHammingDistance))")
        check(distSame <= PhotoImporter.maxDHashHammingDistance, "Re-encoded visual copy dHash distance should be <= \(PhotoImporter.maxDHashHammingDistance) (got \(distSame))")
        check(distDiff > PhotoImporter.maxDHashHammingDistance, "Distinct photo dHash distance should be > \(PhotoImporter.maxDHashHammingDistance) (got \(distDiff))")

        let scanStart = CFAbsoluteTimeGetCurrent()
        let secondScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        let scanMs = (CFAbsoluteTimeGetCurrent() - scanStart) * 1000.0
        check(secondScan.count == 3, "Expected 3 candidates in second scan, got \(secondScan.count)")

        let byName = Dictionary(uniqueKeysWithValues: secondScan.map { ($0.fileName, $0) })
        guard let cExact = byName["IMG_A_0001.jpg"],
              let cVisual = byName["RENAMED_VISUAL_COPY.jpg"],
              let cDistinct = byName["IMG_B_DISTINCT.jpg"] else {
            check(false, "Missing expected candidates in second scan")
            return
        }

        check(cExact.alreadyExists && !cExact.isSelected && cExact.duplicateMatch == .exactMetadata,
              "Same-name duplicate should match .exactMetadata (got \(cExact.duplicateMatch))")
        check(cVisual.alreadyExists && !cVisual.isSelected && cVisual.duplicateMatch == .thumbnailPerceptual,
              "Renamed re-encoded visual copy should match .thumbnailPerceptual (got \(cVisual.duplicateMatch))")
        check(!cDistinct.alreadyExists && cDistinct.isSelected && cDistinct.duplicateMatch == .none,
              "Visually distinct photo must NOT false-positive (got \(cDistinct.duplicateMatch))")
        print(String(format: "   Fast duplicate detection OK (exact + renamed visual dHash + distinct non-match in %.1f ms)", scanMs))
    }

    static func verifyFastGPURenderPipeline(tempRoot: URL) throws {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let testURL = tempRoot.appendingPathComponent("gpu_bench_1600.jpg")
        let grad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 1600, y: 1200),
            "inputColor0": CIColor(red: 0.12, green: 0.18, blue: 0.28),
            "inputColor1": CIColor(red: 0.88, green: 0.72, blue: 0.52)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 1600, height: 1200))
        try ImagePipeline.shared.context.writeJPEGRepresentation(of: grad, to: testURL, colorSpace: cs, options: [:])

        // Warm up 2560px GPU proxy intermediate
        ImagePipeline.shared.prefetchProxy(url: testURL, maxLongEdge: 2560, hdrEnabled: true)

        // Rapid interactive slider ticks (should derive 1600px from cached intermediate without disk re-decode)
        let ticks = 12
        let t0 = CFAbsoluteTimeGetCurrent()
        var lastCI: CIImage?
        for i in 0..<ticks {
            var e = EditParameters()
            e.exposure = -0.5 + Double(i) * 0.1
            e.contrast = 0.15
            e.highlights = 0.2
            e.shadows = -0.2
            e.vibrance = 0.18
            lastCI = ImagePipeline.shared.renderProxyCIImage(from: testURL, edits: e, maxLongEdge: 1600, hdrEnabled: true)
            check(lastCI != nil && !lastCI!.extent.isEmpty, "Interactive renderProxyCIImage returned nil/empty")
        }
        let avgGraphMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) / Double(ticks)
        print(String(format: "   Interactive CIImage graph build avg: %.2f ms/frame (%d ticks)", avgGraphMs, ticks))
        check(avgGraphMs < 50.0, "Interactive CIImage graph build too slow: \(avgGraphMs) ms")

        // Verify actual Metal .rgba16Float texture bake (interactive non-mipmapped path)
        guard let device = ImagePipeline.shared.metalDevice,
              let queue = device.makeCommandQueue(),
              let ci = lastCI else {
            print("   (No Metal device: skipping GPU texture bake timing check)")
            return
        }

        let w = Int(ci.extent.width)
        let h = Int(ci.extent.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            check(false, "Failed to allocate .rgba16Float private MTLTexture")
            return
        }

        // Warm-up bake + timed interactive bake
        var bakeTimesMs: [Double] = []
        for i in 0..<4 {
            var e = EditParameters()
            e.exposure = Double(i) * 0.15
            e.contrast = 0.12
            guard let frameCI = ImagePipeline.shared.renderProxyCIImage(from: testURL, edits: e, maxLongEdge: 1600, hdrEnabled: true),
                  let cb = queue.makeCommandBuffer() else {
                check(false, "Failed to prepare GPU bake")
                return
            }
            let dest = CIRenderDestination(
                width: w,
                height: h,
                pixelFormat: .rgba16Float,
                commandBuffer: cb,
                mtlTextureProvider: { tex }
            )
            dest.colorSpace = ImagePipeline.shared.workingColorSpace
            let bStart = CFAbsoluteTimeGetCurrent()
            try ImagePipeline.shared.context.startTask(
                toRender: frameCI,
                from: CGRect(x: 0, y: 0, width: w, height: h),
                to: dest,
                at: .zero
            )
            cb.commit()
            cb.waitUntilCompleted()
            let bMs = (CFAbsoluteTimeGetCurrent() - bStart) * 1000.0
            if i > 0 { bakeTimesMs.append(bMs) }
        }
        let avgBakeMs = bakeTimesMs.reduce(0, +) / Double(max(1, bakeTimesMs.count))
        print(String(format: "   Metal .rgba16Float 1600x1200 interactive bake avg: %.2f ms (target < 100 ms)", avgBakeMs))
        check(avgBakeMs < 100.0, "GPU interactive bake too slow: \(avgBakeMs) ms")
    }

    static func verifyHDRStylesDynamicAIAndImportDefault(tempRoot: URL) async throws {
        // 12a. HDR Preservation Under Styles (Vic 風格, Leica 經典, AI 建議)
        let hdrDir = tempRoot.appendingPathComponent("HDRStyleCheck", isDirectory: true)
        try FileManager.default.createDirectory(at: hdrDir, withIntermediateDirectories: true)

        // Generate an HDR Gain Map JPEG with genuine linear specular headroom (> 1.0, peak ~3.0)
        let baseGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 320, y: 0),
            "inputColor0": CIColor(red: 0.04, green: 0.04, blue: 0.05),
            "inputColor1": CIColor(red: 0.95, green: 0.88, blue: 0.78)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 200))
        let hdrLinear = baseGrad.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])

        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!

        let hdrSourceURL = hdrDir.appendingPathComponent("hdr_specular_source.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrSourceURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        let baseHDRHist = ImagePipeline.shared.computeHistogram(from: hdrSourceURL, edits: EditParameters())
        print(String(format: "   HDR baseline: hasHDR=%@, peak=+%.2f EV", String(baseHDRHist.hasHDRContent), baseHDRHist.peakHeadroomStops))
        check(baseHDRHist.hasHDRContent && baseHDRHist.peakHeadroomStops > 0.3,
              "HDR source baseline must have peakHeadroomStops > 0.3 (got \(baseHDRHist.peakHeadroomStops))")

        let (vicEdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.vicStyle, from: hdrSourceURL, currentEdits: EditParameters())
        let (leicaEdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.leicaClassic, from: hdrSourceURL, currentEdits: EditParameters())
        let (aiRecEdits, _) = ImagePipeline.shared.computeAIRecommendedEdits(from: hdrSourceURL, currentEdits: EditParameters())

        let styleCases: [(String, EditParameters)] = [
            ("Vic 風格", vicEdits),
            ("Leica 經典", leicaEdits),
            ("AI 建議", aiRecEdits)
        ]
        for (name, styledEdits) in styleCases {
            let h = ImagePipeline.shared.computeHistogram(from: hdrSourceURL, edits: styledEdits)
            print(String(format: "   HDR under %@: hasHDR=%@, peak=+%.2f EV", name, String(h.hasHDRContent), h.peakHeadroomStops))
            check(h.hasHDRContent && h.peakHeadroomStops > 0.0,
                  "HDR headroom must be preserved under \(name) (hasHDR=\(h.hasHDRContent), peak=\(h.peakHeadroomStops))")
        }

        // 12b. Dynamic AI 建議: Dark/Cool vs Bright/Warm images must produce measurably different edits
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func writeTestJPG(_ name: String, _ c0: CIColor, _ c1: CIColor) throws -> URL {
            let url = hdrDir.appendingPathComponent(name)
            let img = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 256, y: 192),
                "inputColor0": c0,
                "inputColor1": c1
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 192))
            try ImagePipeline.shared.context.writeJPEGRepresentation(of: img, to: url, colorSpace: srgb, options: [:])
            return url
        }

        let darkCoolURL = try writeTestJPG(
            "dark_cool.jpg",
            CIColor(red: 0.03, green: 0.06, blue: 0.14),
            CIColor(red: 0.14, green: 0.20, blue: 0.34)
        )
        let brightWarmURL = try writeTestJPG(
            "bright_warm.jpg",
            CIColor(red: 0.72, green: 0.56, blue: 0.36),
            CIColor(red: 0.96, green: 0.84, blue: 0.60)
        )

        let darkAI = ImagePipeline.shared.computeAIRecommendedEdits(from: darkCoolURL, currentEdits: EditParameters())
        let brightAI = ImagePipeline.shared.computeAIRecommendedEdits(from: brightWarmURL, currentEdits: EditParameters())
        print(String(format: "   AI 建議 Dark/Cool:   exp=%+.2f, temp=%+.0fK | %@", darkAI.edits.exposure, darkAI.edits.temperatureShift, darkAI.summary))
        print(String(format: "   AI 建議 Bright/Warm: exp=%+.2f, temp=%+.0fK | %@", brightAI.edits.exposure, brightAI.edits.temperatureShift, brightAI.summary))
        check(darkAI.edits.selectedLook == nil && brightAI.edits.selectedLook == nil,
              "AI 建議 must leave selectedLook == nil")
        check(darkAI.edits.exposure > brightAI.edits.exposure + 0.3,
              "Dark image must receive higher AI exposure than bright image (dark=\(darkAI.edits.exposure), bright=\(brightAI.edits.exposure))")
        check(darkAI.edits.temperatureShift > brightAI.edits.temperatureShift + 100.0,
              "Cool image must receive warmer AI temp shift than warm image (cool=\(darkAI.edits.temperatureShift), warm=\(brightAI.edits.temperatureShift))")
        check(!darkAI.summary.isEmpty && !brightAI.summary.isEmpty && darkAI.summary != brightAI.summary,
              "AI 建議 summaries must be non-empty and image-specific")

        // 12c. Import Default: PhotoImporter.importCandidates default must NOT apply Vic style
        let importSrcDir = tempRoot.appendingPathComponent("ImportDefaultSrc", isDirectory: true)
        let importLibDir = tempRoot.appendingPathComponent("ImportDefaultLib", isDirectory: true)
        try FileManager.default.createDirectory(at: importSrcDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: darkCoolURL, to: importSrcDir.appendingPathComponent("DEFAULT_CHECK.jpg"))

        let scan = PhotoImporter.scanImportCandidates(from: importSrcDir, libraryRoot: importLibDir)
        check(scan.count == 1, "Expected 1 candidate for import default check")
        let defaultCatalog = try CatalogStore(libraryRoot: importLibDir)
        let importedDefault = try await PhotoImporter.importCandidates(scan, into: defaultCatalog)
        check(importedDefault.count == 1, "Expected 1 imported photo")
        check(importedDefault[0].edits.selectedLook == nil,
              "Default import must NOT apply Vic style (got selectedLook=\(String(describing: importedDefault[0].edits.selectedLook)))")
        check(importedDefault[0].edits == EditParameters(),
              "Default import edits must equal clean EditParameters()")
        print("   Import default OK (selectedLook == nil, clean EditParameters)")
    }

    static func verifyToneCurveSplineAndDeduplication(tempRoot: URL) async throws {
        // 13a. ToneCurveSpline (Fritsch–Carlson PCHIP)
        let defaultPts = CurvePoint.defaultPoints
        var maxDiagErr = 0.0
        for i in 0...100 {
            let x = Double(i) / 100.0
            let y = ToneCurveSpline.evaluate(defaultPts, at: x)
            maxDiagErr = max(maxDiagErr, abs(y - x))
        }
        print(String(format: "   ToneCurveSpline diagonal maxErr=%.2e", maxDiagErr))
        check(maxDiagErr < 1e-6, "Default diagonal max error must be < 1e-6 (got \(maxDiagErr))")

        let sCurve: [CurvePoint] = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.25, y: 0.20),
            CurvePoint(x: 0.50, y: 0.50),
            CurvePoint(x: 0.75, y: 0.80),
            CurvePoint(x: 1.0, y: 1.0)
        ]
        var prevY = -1.0
        for i in 0...100 {
            let x = Double(i) / 100.0
            let y = ToneCurveSpline.evaluate(sCurve, at: x)
            check(y > prevY, "S-curve must be strictly monotonic at x=\(x) (prev=\(prevY), y=\(y))")
            prevY = y
        }
        let eps = 1e-4
        for interiorX in [0.25, 0.50, 0.75] {
            let slope = (ToneCurveSpline.evaluate(sCurve, at: interiorX + eps) -
                         ToneCurveSpline.evaluate(sCurve, at: interiorX - eps)) / (2.0 * eps)
            check(slope > 0.5, "S-curve interior slope at x=\(interiorX) must be smooth and non-zero (got \(slope))")
        }
        let lut = ToneCurveSpline.buildLUT(sCurve, count: 256)
        check(lut.count == 256 && abs(Double(lut[128]) - ToneCurveSpline.evaluate(sCurve, at: 128.0 / 255.0)) < 1e-5,
              "ToneCurveSpline.buildLUT must match evaluate")
        print("   ToneCurveSpline OK (exact diagonal, strictly monotonic S-curve with smooth interior slopes)")

        // 13b. Intra-Batch Subfolder Deduplication (parent larger vs sub smaller -> keep larger, no _1.png)
        let batchSrcDir = tempRoot.appendingPathComponent("IntraBatchSrc", isDirectory: true)
        let batchSubDir = batchSrcDir.appendingPathComponent("sub", isDirectory: true)
        let batchLibDir = tempRoot.appendingPathComponent("IntraBatchLib", isDirectory: true)
        try FileManager.default.createDirectory(at: batchSubDir, withIntermediateDirectories: true)

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let largeImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 640, y: 480),
            "inputColor0": CIColor(red: 0.10, green: 0.20, blue: 0.40),
            "inputColor1": CIColor(red: 0.90, green: 0.75, blue: 0.55)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        let smallImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 160, y: 120),
            "inputColor0": CIColor(red: 0.10, green: 0.20, blue: 0.40),
            "inputColor1": CIColor(red: 0.90, green: 0.75, blue: 0.55)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 160, height: 120))

        let parentFile = batchSrcDir.appendingPathComponent("IMG_0001.png")
        let subFile = batchSubDir.appendingPathComponent("IMG_0001.png")
        try ImagePipeline.shared.context.writePNGRepresentation(of: largeImg, to: parentFile, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: smallImg, to: subFile, format: .RGBA8, colorSpace: cs, options: [:])

        let parentSize = (try FileManager.default.attributesOfItem(atPath: parentFile.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let subSize = (try FileManager.default.attributesOfItem(atPath: subFile.path)[.size] as? NSNumber)?.uint64Value ?? 0
        check(parentSize > subSize && subSize > 0, "Expected parent IMG_0001.png (\(parentSize)B) > sub/IMG_0001.png (\(subSize)B)")

        let batchScan = PhotoImporter.scanImportCandidates(from: batchSrcDir, libraryRoot: batchLibDir)
        check(batchScan.count == 2, "Expected 2 scanned candidates, got \(batchScan.count)")
        let selectedInBatch = batchScan.filter { $0.isSelected }
        check(selectedInBatch.count == 1, "Expected ONLY 1 selected candidate in intra-batch dedupe, got \(selectedInBatch.count)")
        check(selectedInBatch[0].sourceURL.standardizedFileURL == parentFile.standardizedFileURL,
              "Selected candidate must be the larger parent file")
        let deselectedInBatch = batchScan.filter { !$0.isSelected }
        check(deselectedInBatch.count == 1 && deselectedInBatch[0].alreadyExists && deselectedInBatch[0].duplicateMatch == .intraBatchDuplicate,
              "Smaller subfolder duplicate must be marked alreadyExists + .intraBatchDuplicate")

        let batchCatalog = try CatalogStore(libraryRoot: batchLibDir)
        let batchImported = try await PhotoImporter.importCandidates(batchScan, into: batchCatalog)
        check(batchImported.count == 1, "Expected 1 imported photo, got \(batchImported.count)")
        check(batchImported[0].fileName == "IMG_0001.png", "Imported filename must be IMG_0001.png (got \(batchImported[0].fileName))")
        let libFiles = PhotoImporter.scanImageFiles(in: batchLibDir)
        check(libFiles.count == 1 && !libFiles.contains { $0.lastPathComponent.contains("_1.") },
              "Library must contain 1 file and NO _1.png (got \(libFiles.map(\.lastPathComponent)))")
        print("   Intra-batch subfolder deduplication OK (kept larger \(parentSize)B, skipped smaller \(subSize)B, no _1.png)")

        // 13c. Library-Wide Duplicate Detection & Resolution
        let libDupRoot = tempRoot.appendingPathComponent("LibraryDupTest", isDirectory: true)
        let dayRelDir = "2026/2026-12-10"
        let dayDir = libDupRoot.appendingPathComponent(dayRelDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let origURL = dayDir.appendingPathComponent("IMG_0002.png")
        let dupURL = dayDir.appendingPathComponent("IMG_0002_1.png")
        let otherURL = dayDir.appendingPathComponent("IMG_0003.png")

        let distinctImg = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 160, y: 120),
            "inputColor0": CIColor(red: 0.90, green: 0.20, blue: 0.15),
            "inputColor1": CIColor(red: 0.10, green: 0.15, blue: 0.50),
            "inputWidth": 48.0,
            "inputSharpness": 0.95
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240))

        try ImagePipeline.shared.context.writePNGRepresentation(of: largeImg, to: origURL, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: smallImg, to: dupURL, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: distinctImg, to: otherURL, format: .RGBA8, colorSpace: cs, options: [:])

        let libDupCatalog = try CatalogStore(libraryRoot: libDupRoot)
        let captureDate = Date(timeIntervalSince1970: 1_765_368_000)
        let origAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0002.png",
            fileName: "IMG_0002.png",
            captureDate: captureDate,
            width: 640,
            height: 480
        )
        let dupAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0002_1.png",
            fileName: "IMG_0002_1.png",
            captureDate: captureDate,
            width: 160,
            height: 120
        )
        let otherAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0003.png",
            fileName: "IMG_0003.png",
            captureDate: captureDate.addingTimeInterval(30),
            width: 320,
            height: 240
        )
        try await libDupCatalog.upsertPhoto(origAsset)
        try await libDupCatalog.upsertPhoto(dupAsset)
        try await libDupCatalog.upsertPhoto(otherAsset)

        let dupReport = await LibraryMaintenance.scanLibraryDuplicates(in: libDupCatalog)
        check(dupReport.groups.count == 1, "Expected 1 duplicate group (IMG_0002 + IMG_0002_1, not IMG_0003), got \(dupReport.groups.count)")
        check(dupReport.groups[0].kept.id == origAsset.id, "Expected larger IMG_0002.png to be kept")
        check(dupReport.groups[0].duplicates.count == 1 && dupReport.groups[0].duplicates[0].asset.id == dupAsset.id,
              "Expected smaller IMG_0002_1.png to be flagged as duplicate")

        let resolution = await LibraryMaintenance.resolveDuplicates(dupReport, in: libDupCatalog)
        check(resolution.removedCount == 1 && resolution.reclaimedBytes > 0,
              "Expected 1 duplicate removed with positive reclaimedBytes (got removed=\(resolution.removedCount), bytes=\(resolution.reclaimedBytes))")
        check(!FileManager.default.fileExists(atPath: dupURL.path), "IMG_0002_1.png should be removed from disk")
        check(FileManager.default.fileExists(atPath: origURL.path), "Larger IMG_0002.png must remain on disk")
        check(FileManager.default.fileExists(atPath: otherURL.path), "Distinct IMG_0003.png must remain on disk")
        let remaining = try await libDupCatalog.loadAllPhotos()
        check(remaining.count == 2 && remaining.contains { $0.id == origAsset.id } && remaining.contains { $0.id == otherAsset.id },
              "Catalog must retain IMG_0002.png and IMG_0003.png after resolution (got \(remaining.map(\.fileName)))")
        print("   Library duplicate scan & resolution OK (removed=1, reclaimed=\(resolution.reclaimedBytes)B, kept larger + distinct)")
    }

    static func verifyBlackAndWhiteAndLocalization(tempRoot: URL) async throws {
        let bwDir = tempRoot.appendingPathComponent("BWAndLocalization", isDirectory: true)
        try FileManager.default.createDirectory(at: bwDir, withIntermediateDirectories: true)

        func measureMaxChromaDiff(ci: CIImage) -> (maxRG: Float, maxGB: Float, maxLinear: Float) {
            let extent = ci.extent.integral
            let w = Int(extent.width)
            let h = Int(extent.height)
            let pixelCount = w * h
            var buf = [Float](repeating: 0, count: pixelCount * 4)
            ImagePipeline.shared.context.render(
                ci,
                toBitmap: &buf,
                rowBytes: w * 4 * MemoryLayout<Float>.size,
                bounds: extent,
                format: .RGBAf,
                colorSpace: nil
            )
            var maxRG: Float = 0
            var maxGB: Float = 0
            var maxLin: Float = 0
            for i in 0..<pixelCount {
                let r = buf[i * 4]
                let g = buf[i * 4 + 1]
                let b = buf[i * 4 + 2]
                maxRG = max(maxRG, abs(r - g))
                maxGB = max(maxGB, abs(g - b))
                maxLin = max(maxLin, max(r, max(g, b)))
            }
            return (maxRG, maxGB, maxLin)
        }

        // 14a. MasterLook.blackAndWhite on a strongly colorful SDR image
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let colorfulImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 192),
            "inputColor0": CIColor(red: 0.95, green: 0.12, blue: 0.18),
            "inputColor1": CIColor(red: 0.08, green: 0.65, blue: 0.95)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 192))
        let colorURL = bwDir.appendingPathComponent("colorful_sdr.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: colorfulImg,
            to: colorURL,
            colorSpace: srgb,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95]
        )

        let presetBW = ImagePipeline.shared.applyMasterLook(.blackAndWhite, to: EditParameters())
        check(presetBW.selectedLook == .blackAndWhite, "Preset B&W must set selectedLook == .blackAndWhite")
        let (adaptiveBW, bwSummary) = ImagePipeline.shared.applyAdaptiveMasterLook(.blackAndWhite, from: colorURL, currentEdits: EditParameters())
        check(adaptiveBW.selectedLook == .blackAndWhite, "Adaptive B&W must set selectedLook == .blackAndWhite")
        check(!bwSummary.isEmpty, "Adaptive B&W summary must be non-empty")

        guard let bwCI = ImagePipeline.shared.renderCIImage(from: colorURL, edits: adaptiveBW, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil for B&W colorful SDR")
            return
        }
        let sdrDiff = measureMaxChromaDiff(ci: bwCI)
        print(String(format: "   B&W SDR monochrome: max|R-G|=%.5f, max|G-B|=%.5f", sdrDiff.maxRG, sdrDiff.maxGB))
        check(sdrDiff.maxRG < 0.02 && sdrDiff.maxGB < 0.02,
              "B&W SDR render must be true monochrome (max|R-G|=\(sdrDiff.maxRG), max|G-B|=\(sdrDiff.maxGB))")

        // 14b. MasterLook.blackAndWhite on a colorful HDR Gain Map input (must preserve HDR headroom AND stay monochrome)
        let hdrGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 320, y: 0),
            "inputColor0": CIColor(red: 0.05, green: 0.15, blue: 0.45),
            "inputColor1": CIColor(red: 0.98, green: 0.72, blue: 0.25)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 200))
        let hdrLinear = hdrGrad.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])
        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!
        let hdrColorURL = bwDir.appendingPathComponent("colorful_hdr_gainmap.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrColorURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        let (bwHDREdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.blackAndWhite, from: hdrColorURL, currentEdits: EditParameters())
        check(bwHDREdits.selectedLook == .blackAndWhite, "Adaptive HDR B&W must set selectedLook == .blackAndWhite")
        let bwHDRHist = ImagePipeline.shared.computeHistogram(from: hdrColorURL, edits: bwHDREdits)
        guard let bwHDRCI = ImagePipeline.shared.renderCIImage(from: hdrColorURL, edits: bwHDREdits, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil for B&W HDR")
            return
        }
        let hdrDiff = measureMaxChromaDiff(ci: bwHDRCI)
        print(String(format: "   B&W HDR monochrome: hasHDR=%@, peak=+%.2f EV, maxLin=%.2f, max|R-G|=%.5f, max|G-B|=%.5f",
                     String(bwHDRHist.hasHDRContent), bwHDRHist.peakHeadroomStops, hdrDiff.maxLinear, hdrDiff.maxRG, hdrDiff.maxGB))
        check(bwHDRHist.hasHDRContent && bwHDRHist.peakHeadroomStops > 0.0,
              "B&W must preserve hasHDRContent == true on HDR input (hasHDR=\(bwHDRHist.hasHDRContent), peak=\(bwHDRHist.peakHeadroomStops))")
        check(hdrDiff.maxRG < 0.02 && hdrDiff.maxGB < 0.02,
              "B&W HDR highlights must stay pure monochrome without color tinting (max|R-G|=\(hdrDiff.maxRG), max|G-B|=\(hdrDiff.maxGB))")

        // 14c. AppLanguage default (.zhHant) & L(_:_:) localization toggle
        await MainActor.run {
            let manager = AppLanguageManager.shared
            check(manager.language == .zhHant, "AppLanguage must default to .zhHant (got \(manager.language))")
            check(L("繁體中文", "English") == "繁體中文", "L() must return Traditional Chinese when language == .zhHant")
            check(MasterLook.blackAndWhite.localizedTitle == "黑白", "MasterLook.blackAndWhite.localizedTitle must be 黑白 in .zhHant")

            manager.language = .english
            check(L("繁體中文", "English") == "English", "L() must return English when language == .english")
            check(MasterLook.blackAndWhite.localizedTitle == "Black & White", "MasterLook.blackAndWhite.localizedTitle must be Black & White in .english")

            manager.language = .zhHant
            check(L("繁體中文", "English") == "繁體中文", "L() must return Traditional Chinese after switching back")
            UserDefaults.standard.removeObject(forKey: "R5Studio.AppLanguage")
        }
        print("   AppLanguage & L(_:_:) OK (default .zhHant, live toggle to .english and back)")
    }

    static func verifyEditCategoriesRotationCropAndAutoGeometry(tempRoot: URL) throws {
        let geomDir = tempRoot.appendingPathComponent("GeometryAndCategories", isDirectory: true)
        try FileManager.default.createDirectory(at: geomDir, withIntermediateDirectories: true)

        // 15a. EditParameters two-category edit indicators
        let clean = EditParameters()
        check(!clean.hasToneColorOrStyleEdits && !clean.hasGeometryOrCropEdits,
              "Default EditParameters must have both edit categories false")

        var toneOnly = EditParameters()
        toneOnly.exposure = 0.4
        check(toneOnly.hasToneColorOrStyleEdits && !toneOnly.hasGeometryOrCropEdits,
              "Exposure edit must set hasToneColorOrStyleEdits=true and hasGeometryOrCropEdits=false")

        var styleOnly = EditParameters()
        styleOnly.selectedLook = .leicaClassic
        check(styleOnly.hasToneColorOrStyleEdits && !styleOnly.hasGeometryOrCropEdits,
              "MasterLook edit must set hasToneColorOrStyleEdits=true and hasGeometryOrCropEdits=false")

        var geomOnly = EditParameters()
        geomOnly.rotationDegrees = 3.5
        check(!geomOnly.hasToneColorOrStyleEdits && geomOnly.hasGeometryOrCropEdits,
              "Rotation edit must set hasGeometryOrCropEdits=true and hasToneColorOrStyleEdits=false")

        var cropOnly = EditParameters()
        cropOnly.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        check(!cropOnly.hasToneColorOrStyleEdits && cropOnly.hasGeometryOrCropEdits,
              "Crop edit must set hasGeometryOrCropEdits=true and hasToneColorOrStyleEdits=false")

        var both = EditParameters()
        both.vibrance = 0.25
        both.perspectiveVertical = -0.15
        check(both.hasToneColorOrStyleEdits && both.hasGeometryOrCropEdits,
              "Combined edits must set both edit categories true")
        print("   EditParameters categories OK (clean, tone/style-only, geometry/crop-only, both)")

        // 15b. Rotation auto-scale inscribed crop: zero black corners & preserved aspect ratio
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let solidW = 360
        let solidH = 240
        let solidCI = CIImage(color: CIColor(red: 0.8, green: 0.7, blue: 0.6, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: solidW, height: solidH))
        let solidURL = geomDir.appendingPathComponent("solid_bright.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: solidCI,
            to: solidURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var rotEdits = EditParameters()
        rotEdits.rotationDegrees = 12.0
        guard let rotCI = ImagePipeline.shared.renderCIImage(
            from: solidURL,
            edits: rotEdits,
            maxLongEdge: 360,
            hdrEnabled: false
        ) else {
            check(false, "renderCIImage returned nil for 12° rotated image")
            return
        }

        let rotExt = rotCI.extent.integral
        let rw = Int(rotExt.width)
        let rh = Int(rotExt.height)
        let inputAspect = Double(solidW) / Double(solidH)
        let outputAspect = Double(rw) / Double(max(1, rh))
        check(abs(outputAspect - inputAspect) < 0.02,
              "Rotated output aspect ratio must match input (expected \(inputAspect), got \(outputAspect) for \(rw)x\(rh))")

        var rgba = [UInt8](repeating: 0, count: rw * rh * 4)
        ImagePipeline.shared.context.render(
            rotCI,
            toBitmap: &rgba,
            rowBytes: rw * 4,
            bounds: rotExt,
            format: .RGBA8,
            colorSpace: srgb
        )
        func cornerLuma(x: Int, y: Int) -> Double {
            let idx = (y * rw + x) * 4
            let r = Double(rgba[idx]) / 255.0
            let g = Double(rgba[idx + 1]) / 255.0
            let b = Double(rgba[idx + 2]) / 255.0
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let corners = [
            ("TL", cornerLuma(x: 2, y: 2)),
            ("TR", cornerLuma(x: rw - 3, y: 2)),
            ("BL", cornerLuma(x: 2, y: rh - 3)),
            ("BR", cornerLuma(x: rw - 3, y: rh - 3))
        ]
        let minCornerLuma = corners.map(\.1).min() ?? 0
        print(String(format: "   Rotation 12° auto-crop: %dx%d (aspect=%.3f), minCornerLuma=%.3f", rw, rh, outputAspect, minCornerLuma))
        for (name, luma) in corners {
            check(luma > 0.5, "Rotated 12° corner \(name) must have non-black luminance > 0.5 (got \(luma))")
        }

        // 15c. AutoGeometryEngine on synthetic image with crisp +6° tilted horizontal lines
        // Create horizontal stripes tilted +6° CCW (sloping upward to the right in y-up / visual coords),
        // so corrective rotation must be POSITIVE (clockwise) to level them back to 0°.
        let synthW = 512
        let synthH = 340
        let tiltDeg = 6.0
        guard let synthCtx = CGContext(
            data: nil,
            width: synthW,
            height: synthH,
            bitsPerComponent: 8,
            bytesPerRow: synthW * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            check(false, "Failed to create CGContext for synthetic tilted lines")
            return
        }
        synthCtx.setFillColor(red: 0.85, green: 0.88, blue: 0.92, alpha: 1.0)
        synthCtx.fill(CGRect(x: 0, y: 0, width: synthW, height: synthH))

        synthCtx.saveGState()
        synthCtx.translateBy(x: CGFloat(synthW) / 2.0, y: CGFloat(synthH) / 2.0)
        // In CGContext (y-up), positive rotation angle rotates CCW -> lines slope upward to the right
        synthCtx.rotate(by: CGFloat(tiltDeg) * .pi / 180.0)
        // Draw crisp dark horizon band + several parallel horizontal architectural lines
        synthCtx.setFillColor(red: 0.15, green: 0.22, blue: 0.30, alpha: 1.0)
        synthCtx.fill(CGRect(x: -400, y: -250, width: 800, height: 250))
        synthCtx.setStrokeColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
        synthCtx.setLineWidth(4.0)
        for yOff in stride(from: -100.0, through: 100.0, by: 40.0) {
            synthCtx.move(to: CGPoint(x: -360, y: yOff))
            synthCtx.addLine(to: CGPoint(x: 360, y: yOff))
        }
        synthCtx.strokePath()
        synthCtx.restoreGState()

        guard let tiltedCG = synthCtx.makeImage() else {
            check(false, "Failed to make synthetic tilted CGImage")
            return
        }
        let tiltedCI = CIImage(cgImage: tiltedCG)
        let autoResult = AutoGeometryEngine.analyze(image: tiltedCI, context: ImagePipeline.shared.context)
        print(String(format: "   AutoGeometryEngine (+6° CCW tilted): rot=%+.2f°, perspV=%+.2f, summary=%@",
                     autoResult.rotationDegrees, autoResult.perspectiveVertical, autoResult.summary))
        check(autoResult.rotationDegrees > 2.0 && autoResult.rotationDegrees < 10.0,
              "AutoGeometryEngine must detect positive clockwise corrective rotation (~+6°) for +6° CCW tilted lines (got \(autoResult.rotationDegrees)°)")
    }

    static func verifyLensProfileDistortionAndCaptionExport(tempRoot: URL) async throws {
        let dir = tempRoot.appendingPathComponent("LensAndCaptionVerify", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 16a. LensProfileEngine profile matching
        guard let matched = LensProfileEngine.matchProfile(
            lensModel: "RF24-70mm F2.8 L IS USM",
            focalLength: 24.0
        ) else {
            check(false, "LensProfileEngine.matchProfile must match RF24-70mm F2.8 L IS USM at 24mm")
            return
        }
        check(matched.distortionCorrection > 0.01 && matched.vignetteCorrection > 0.05 && !matched.summary.isEmpty,
              "Matched RF 24-70mm profile must provide non-zero distortion/vignette and summary (got \(matched))")
        print("   LensProfileEngine match OK: \(matched.summary)")

        // 16b. Radial distortion warp: zero black corners (minCornerLuma > 0.4) & visible pixel shift
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let gridW = 320
        let gridH = 240
        let checkerCI = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: Double(gridW) / 2.0, y: Double(gridH) / 2.0),
            "inputColor0": CIColor(red: 0.95, green: 0.92, blue: 0.88),
            "inputColor1": CIColor(red: 0.58, green: 0.62, blue: 0.68),
            "inputWidth": 28.0,
            "inputSharpness": 0.95
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: gridW, height: gridH))
        let checkerURL = dir.appendingPathComponent("lens_grid.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: checkerCI,
            to: checkerURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var baseEdits = EditParameters()
        baseEdits.lensCorrectionEnabled = false
        baseEdits.lensDistortion = 0.0

        var distEdits = baseEdits
        distEdits.lensDistortion = 0.25

        guard let baseCI = ImagePipeline.shared.renderCIImage(
            from: checkerURL,
            edits: baseEdits,
            maxLongEdge: 320,
            hdrEnabled: false
        ),
        let warpedCI = ImagePipeline.shared.renderCIImage(
            from: checkerURL,
            edits: distEdits,
            maxLongEdge: 320,
            hdrEnabled: false
        ) else {
            check(false, "renderCIImage returned nil for lens distortion verification")
            return
        }

        let ext = warpedCI.extent.integral
        let rw = Int(ext.width)
        let rh = Int(ext.height)
        var baseRGBA = [UInt8](repeating: 0, count: rw * rh * 4)
        var warpedRGBA = [UInt8](repeating: 0, count: rw * rh * 4)
        ImagePipeline.shared.context.render(
            baseCI,
            toBitmap: &baseRGBA,
            rowBytes: rw * 4,
            bounds: ext,
            format: .RGBA8,
            colorSpace: srgb
        )
        ImagePipeline.shared.context.render(
            warpedCI,
            toBitmap: &warpedRGBA,
            rowBytes: rw * 4,
            bounds: ext,
            format: .RGBA8,
            colorSpace: srgb
        )

        func pixelLuma(_ buf: [UInt8], x: Int, y: Int) -> Double {
            let idx = (y * rw + x) * 4
            let r = Double(buf[idx]) / 255.0
            let g = Double(buf[idx + 1]) / 255.0
            let b = Double(buf[idx + 2]) / 255.0
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let cornerLumas = [
            pixelLuma(warpedRGBA, x: 2, y: 2),
            pixelLuma(warpedRGBA, x: rw - 3, y: 2),
            pixelLuma(warpedRGBA, x: 2, y: rh - 3),
            pixelLuma(warpedRGBA, x: rw - 3, y: rh - 3)
        ]
        let minCornerLuma = cornerLumas.min() ?? 0.0

        var sumDiff = 0.0
        let totalChannels = rw * rh * 3
        for i in 0..<(rw * rh) {
            let off = i * 4
            sumDiff += abs(Double(warpedRGBA[off]) - Double(baseRGBA[off])) / 255.0
            sumDiff += abs(Double(warpedRGBA[off + 1]) - Double(baseRGBA[off + 1])) / 255.0
            sumDiff += abs(Double(warpedRGBA[off + 2]) - Double(baseRGBA[off + 2])) / 255.0
        }
        let meanPixelDiff = sumDiff / Double(max(1, totalChannels))
        print(String(format: "   Radial distortion (0.25): minCornerLuma=%.3f, meanPixelDiff=%.4f", minCornerLuma, meanPixelDiff))
        check(minCornerLuma > 0.4, "Radial distortion must produce non-black corners (minCornerLuma=\(minCornerLuma))")
        check(meanPixelDiff > 0.015, "Radial distortion must visibly shift pixel geometry (meanPixelDiff=\(meanPixelDiff))")

        // 16c. PhotoAsset.caption persistence across catalog reload & JPEG IPTC/TIFF metadata embedding
        let capLibRoot = dir.appendingPathComponent("CaptionLib", isDirectory: true)
        try FileManager.default.createDirectory(at: capLibRoot, withIntermediateDirectories: true)
        let capPhotoURL = capLibRoot.appendingPathComponent("caption_test.png")
        try FileManager.default.copyItem(at: checkerURL, to: capPhotoURL)

        let capCatalog = try CatalogStore(libraryRoot: capLibRoot)
        let capAsset = PhotoAsset(
            relativePath: "caption_test.png",
            fileName: "caption_test.png",
            captureDate: Date(),
            lensModel: "RF24-70mm F2.8 L IS USM",
            focalLength: 24.0,
            width: gridW,
            height: gridH
        )
        try await capCatalog.upsertPhoto(capAsset)

        let expectedCaption = "Canon EOS R5 台北夜景測試 — RF 24-70mm F2.8L"
        try await capCatalog.updateCaption(id: capAsset.id, caption: expectedCaption)

        // Reload catalog from disk to verify SQLite persistence
        let reloadedCatalog = try CatalogStore(libraryRoot: capLibRoot)
        let reloadedPhotos = try await reloadedCatalog.loadAllPhotos()
        guard let reloadedAsset = reloadedPhotos.first(where: { $0.id == capAsset.id }) else {
            check(false, "Reloaded catalog missing caption test asset")
            return
        }
        check(reloadedAsset.caption == expectedCaption,
              "Reloaded caption mismatch (expected '\(expectedCaption)', got '\(reloadedAsset.caption)')")

        let exportDir = dir.appendingPathComponent("CaptionExports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let exportedJPEG = try ImagePipeline.shared.export(
            asset: reloadedAsset,
            sourceURL: capPhotoURL,
            options: ExportOptions(
                format: .sdrJPEG,
                sizePreset: .small,
                jpegQuality: 0.9,
                destinationDirectory: exportDir
            )
        )
        guard let imgSrc = CGImageSourceCreateWithURL(exportedJPEG as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(imgSrc, 0, nil) as? [CFString: Any] else {
            check(false, "Failed to read metadata properties from exported JPEG")
            return
        }
        let iptcCaption = (props[kCGImagePropertyIPTCDictionary] as? [CFString: Any])?[kCGImagePropertyIPTCCaptionAbstract] as? String
        let tiffDesc = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFImageDescription] as? String
        print("   Caption export OK: IPTC='\(iptcCaption ?? "nil")', TIFF='\(tiffDesc ?? "nil")'")
        check(iptcCaption == expectedCaption,
              "Exported JPEG kCGImagePropertyIPTCCaptionAbstract mismatch (got '\(iptcCaption ?? "nil")')")
        check(tiffDesc == expectedCaption,
              "Exported JPEG kCGImagePropertyTIFFImageDescription mismatch (got '\(tiffDesc ?? "nil")')")
    }

    static func verifyHueRotationAndBackwardCompat(tempRoot: URL) throws {
        // 17a. Backward-compatible EditParameters decoding when "hueRotation" is missing from JSON
        var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EditParameters())) as! [String: Any]
        legacyJSON.removeValue(forKey: "hueRotation")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try JSONDecoder().decode(EditParameters.self, from: legacyData)
        check(decodedLegacy.hueRotation == 0.0,
              "Legacy EditParameters JSON without hueRotation must decode with hueRotation == 0.0 (got \(decodedLegacy.hueRotation))")

        var roundTripEdits = EditParameters()
        roundTripEdits.hueRotation = -45.0
        let decodedRT = try JSONDecoder().decode(EditParameters.self, from: JSONEncoder().encode(roundTripEdits))
        check(abs(decodedRT.hueRotation - (-45.0)) < 1e-6,
              "hueRotation must round-trip through Codable (got \(decodedRT.hueRotation))")
        print("   Backward-compatible hueRotation JSON decoding OK")

        // 17b. hasToneColorOrStyleEdits flag
        let cleanEdits = EditParameters()
        check(!cleanEdits.hasToneColorOrStyleEdits, "Default EditParameters must have hasToneColorOrStyleEdits == false")
        var hueOnlyEdits = EditParameters()
        hueOnlyEdits.hueRotation = 30.0
        check(hueOnlyEdits.hasToneColorOrStyleEdits,
              "hasToneColorOrStyleEdits must be true when only hueRotation = 30.0 is set")
        let resetEdits = ImagePipeline.shared.resetToneAndColor(preservingGeometryFrom: hueOnlyEdits)
        check(resetEdits.hueRotation == 0.0,
              "resetToneAndColor must reset hueRotation to 0.0 (got \(resetEdits.hueRotation))")
        print("   hasToneColorOrStyleEdits & resetToneAndColor OK")

        // 17c. Hue rotation = 120° on saturated red shifts color cleanly toward green/blue
        let dir = tempRoot.appendingPathComponent("HueRotationVerify", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let redImg = CIImage(color: CIColor(red: 0.90, green: 0.15, blue: 0.12))
            .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128))
        let redURL = dir.appendingPathComponent("saturated_red.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: redImg,
            to: redURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var baseEdits = EditParameters()
        baseEdits.sharpness = 0.0
        baseEdits.lensCorrectionEnabled = false

        var rot120Edits = baseEdits
        rot120Edits.hueRotation = 120.0

        guard let baseCI = ImagePipeline.shared.renderCIImage(from: redURL, edits: baseEdits, maxLongEdge: 128, hdrEnabled: false),
              let rotCI = ImagePipeline.shared.renderCIImage(from: redURL, edits: rot120Edits, maxLongEdge: 128, hdrEnabled: false) else {
            check(false, "renderCIImage returned nil for hue rotation verification")
            return
        }

        func sampleCenterRGB(_ ci: CIImage) -> (r: Double, g: Double, b: Double) {
            let ext = ci.extent.integral
            let cx = Int(ext.midX)
            let cy = Int(ext.midY)
            var rgba = [UInt8](repeating: 0, count: 4)
            ImagePipeline.shared.context.render(
                ci,
                toBitmap: &rgba,
                rowBytes: 4,
                bounds: CGRect(x: cx, y: cy, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: srgb
            )
            return (Double(rgba[0]) / 255.0, Double(rgba[1]) / 255.0, Double(rgba[2]) / 255.0)
        }

        let baseRGB = sampleCenterRGB(baseCI)
        let rotRGB = sampleCenterRGB(rotCI)
        print(String(format: "   Hue +120° on red: base=(%.2f, %.2f, %.2f) -> rotated=(%.2f, %.2f, %.2f)",
                     baseRGB.r, baseRGB.g, baseRGB.b, rotRGB.r, rotRGB.g, rotRGB.b))
        check(baseRGB.r > baseRGB.g + 0.3 && baseRGB.r > baseRGB.b + 0.3,
              "Baseline red image must be predominantly red")
        check((rotRGB.g > rotRGB.r + 0.15 || rotRGB.b > rotRGB.r + 0.15),
              "hueRotation = 120° on saturated red must shift dominant channel to green/blue (got r=\(rotRGB.r), g=\(rotRGB.g), b=\(rotRGB.b))")

        // 17d. Hue rotation = 120° preserves HDR headroom (hasHDRContent == true) on an HDR input
        let hdrBase = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 0),
            "inputColor0": CIColor(red: 0.20, green: 0.05, blue: 0.05),
            "inputColor1": CIColor(red: 0.95, green: 0.35, blue: 0.25)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 160))
        let hdrLinear = hdrBase.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])
        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!
        let hdrURL = dir.appendingPathComponent("hdr_hue_source.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        var hdrHueEdits = EditParameters()
        hdrHueEdits.hueRotation = 120.0
        let hdrHueHist = ImagePipeline.shared.computeHistogram(from: hdrURL, edits: hdrHueEdits)
        print(String(format: "   HDR +120° hue rotation: hasHDR=%@, peak=+%.2f EV",
                     String(hdrHueHist.hasHDRContent), hdrHueHist.peakHeadroomStops))
        check(hdrHueHist.hasHDRContent && hdrHueHist.peakHeadroomStops > 0.2,
              "hueRotation = 120° must preserve HDR headroom (hasHDR=\(hdrHueHist.hasHDRContent), peak=\(hdrHueHist.peakHeadroomStops))")
    }

    static func verifySelectiveSyncAndFastHashMapImport(tempRoot: URL) async throws {
        // 18a. Version check
        check(AppInfo.version == "0.6.0", "AppInfo.version must be 0.6.0 (got \(AppInfo.version))")

        // 18b. EditSyncOptions.defaultLightAndColor & EditParameters.applying(_:options:)
        let defaultOpts = EditSyncOptions.defaultLightAndColor
        check(defaultOpts.light && defaultOpts.color && defaultOpts.styleAndLook,
              "defaultLightAndColor must enable light, color, and styleAndLook")
        check(!defaultOpts.levelsAndCurves && !defaultOpts.detailAndHDR && !defaultOpts.geometryAndCrop && !defaultOpts.aiEdits,
              "defaultLightAndColor must disable levelsAndCurves, detailAndHDR, geometryAndCrop, and aiEdits")

        var source = EditParameters()
        source.exposure = 0.85
        source.highlights = 0.40
        source.temperatureShift = 650.0
        source.hueRotation = 22.0
        source.selectedLook = .leicaClassic
        source.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        source.rotationDegrees = -4.5
        source.perspectiveVertical = 0.20
        source.aiDenoiseStrength = 0.75

        var target = EditParameters()
        let targetCrop = NormalizedRect(x: 0.15, y: 0.20, width: 0.70, height: 0.60)
        target.cropRect = targetCrop
        target.rotationDegrees = 3.25
        target.perspectiveVertical = -0.12
        target.aiDenoiseStrength = 0.30

        let merged = target.applying(source, options: .defaultLightAndColor)
        check(abs(merged.exposure - 0.85) < 1e-6, "Selective sync must copy exposure")
        check(abs(merged.highlights - 0.40) < 1e-6, "Selective sync must copy highlights")
        check(abs(merged.temperatureShift - 650.0) < 1e-6, "Selective sync must copy temperatureShift")
        check(abs(merged.hueRotation - 22.0) < 1e-6, "Selective sync must copy hueRotation")
        check(merged.selectedLook == .leicaClassic, "Selective sync must copy selectedLook")
        check(merged.cropRect == targetCrop, "Selective sync (.defaultLightAndColor) must preserve target cropRect")
        check(abs(merged.rotationDegrees - 3.25) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target rotationDegrees")
        check(abs(merged.perspectiveVertical - (-0.12)) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target perspectiveVertical")
        check(abs(merged.aiDenoiseStrength - 0.30) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target aiDenoiseStrength")

        let mergedAll = target.applying(source, options: .all)
        check(mergedAll.cropRect == source.cropRect && abs(mergedAll.rotationDegrees - (-4.5)) < 1e-6,
              "EditSyncOptions.all must copy cropRect and rotationDegrees")
        print("   Selective Batch Sync OK (copies Light/Color/Style, preserves target cropRect & rotationDegrees)")

        // 18c. Fast O(1) Hash-Map Import Scan on a 20-file batch
        let batchSrc = tempRoot.appendingPathComponent("FastHashMapBatchSrc", isDirectory: true)
        let batchLib = tempRoot.appendingPathComponent("FastHashMapBatchLib", isDirectory: true)
        try FileManager.default.createDirectory(at: batchSrc, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: batchLib, withIntermediateDirectories: true)

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let baseDate = Date(timeIntervalSince1970: 1_765_400_000)
        for i in 0..<20 {
            let w = 160 + i * 8
            let h = 120 + (i % 5) * 6
            let r = Double((i * 37) % 100) / 100.0
            let g = Double((i * 53 + 20) % 100) / 100.0
            let b = Double((i * 71 + 40) % 100) / 100.0
            let flip = (i % 2 == 0)
            let grad = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: flip ? 0 : Double(w), y: 0),
                "inputPoint1": CIVector(x: flip ? Double(w) : 0, y: Double(h)),
                "inputColor0": CIColor(red: r * 0.4, green: g * 0.4, blue: b * 0.4),
                "inputColor1": CIColor(red: 0.5 + r * 0.5, green: 0.5 + g * 0.5, blue: 0.5 + b * 0.5)
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            let spot = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: Double((i * 41) % w), y: Double((i * 29) % h)),
                "inputRadius0": 8.0,
                "inputRadius1": 45.0,
                "inputColor0": CIColor(red: 1.0 - r * 0.5, green: 1.0 - g * 0.5, blue: 0.9, alpha: 0.9),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            let combined = spot.composited(over: grad)
            let fileURL = batchSrc.appendingPathComponent(String(format: "BATCH_%02d.jpg", i))
            try ImagePipeline.shared.context.writeJPEGRepresentation(
                of: combined,
                to: fileURL,
                colorSpace: srgb,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85]
            )
            let fileDate = baseDate.addingTimeInterval(Double(i * 15))
            try FileManager.default.setAttributes(
                [.creationDate: fileDate, .modificationDate: fileDate],
                ofItemAtPath: fileURL.path
            )
        }

        let catalog = try CatalogStore(libraryRoot: batchLib)
        let firstScan = PhotoImporter.scanImportCandidates(from: batchSrc, libraryRoot: batchLib)
        check(firstScan.count == 20, "Expected 20 candidates in initial batch scan, got \(firstScan.count)")
        check(firstScan.allSatisfy { !$0.alreadyExists && $0.isSelected },
              "All 20 initial batch files should be new and selected")

        // Import first 10 files via parallel importCandidates
        let firstTen = Array(firstScan.prefix(10))
        let importedTen = try await PhotoImporter.importCandidates(firstTen, into: catalog)
        check(importedTen.count == 10, "Expected 10 imported assets in first half, got \(importedTen.count)")

        // Re-scan all 20 files: first 10 must hit O(1) (fileName, fileSize) exactMetadata skip-ImageIO path
        let rescanStart = CFAbsoluteTimeGetCurrent()
        let secondScan = PhotoImporter.scanImportCandidates(from: batchSrc, libraryRoot: batchLib)
        let rescanMs = (CFAbsoluteTimeGetCurrent() - rescanStart) * 1000.0
        check(secondScan.count == 20, "Expected 20 candidates in rescan, got \(secondScan.count)")

        let skippedExact = secondScan.filter { $0.alreadyExists && !$0.isSelected && $0.duplicateMatch == .exactMetadata }
        let remainingNew = secondScan.filter { !$0.alreadyExists && $0.isSelected && $0.duplicateMatch == .none }
        print(String(format: "   Fast 20-file hash-map rescan: %.1f ms (skippedExact=%d, remainingNew=%d)", rescanMs, skippedExact.count, remainingNew.count))
        check(skippedExact.count == 10, "Expected 10 existing files skipped as .exactMetadata, got \(skippedExact.count)")
        check(remainingNew.count == 10, "Expected 10 new files selected, got \(remainingNew.count)")
        check(rescanMs < 2000.0, "20-file hash-map rescan should be fast (< 2000 ms, got \(rescanMs) ms)")

        // Import remaining 10 files via parallel importCandidates
        let importedRest = try await PhotoImporter.importCandidates(secondScan, into: catalog)
        check(importedRest.count == 10, "Expected 10 remaining assets imported, got \(importedRest.count)")
        let totalInCatalog = try await catalog.loadAllPhotos()
        check(totalInCatalog.count == 20, "Catalog should contain all 20 assets after second import (got \(totalInCatalog.count))")
        print("   Fast O(1) hash-map scan & parallel 20-file batch import OK")
    }
}
