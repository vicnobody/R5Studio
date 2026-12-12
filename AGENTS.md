# AGENTS.md — PhotoStudio Engineering Log & Architecture Guide

This document is the technical reference for AI agents and contributors working on **PhotoStudio** (`/Users/hsucw/.gemini/antigravity/scratch/PhotoStudio`).

---

## 1. Module & File Ownership Map

`Package.swift` defines three targets on `macOS(.v15)` (`swift-tools-version: 6.0`):

- **`PhotoStudioCore`** (`Sources/PhotoStudio/`):
  - `Models/Models.swift` — Core data models (`PhotoAsset`, `EditParameters`, `EditSyncOptions`, `MasterLook`, `HistoryNode`, `ExportOptions`, `InpaintTier`, `SuperResScale`, `AppInfo` v0.7.0) with selective batch sync (`EditParameters.applying(_:options:)`) and backward-compatible `Codable` decoding.
  - `Services/CatalogStore.swift` — Actor-isolated SQLite (`sqlite3`) catalog, branching history graph persistence, caption storage, and `.r5studio/metadata/<photoID>.json` sidecar writer.
  - `Services/LibraryMaintenance.swift` — `LibraryCleanupReport`, `cleanupOrphanedArtifacts(in:)`, and library-wide duplicate scan/resolution.
  - `Services/PhotoImporter.swift` — Volume/card scanning, O(1) hash-map `(fileName, fileSize)` / `byDateSecond` / `byLowerName` / `byDimensions` metadata indexing, lazy thumbnail `dHash` on collision buckets only, O(N) intra-batch dedupe, and bounded-concurrency parallel `importCandidates`.
  - `Services/ImagePipeline.swift` — `CIRAWFilter` decoding, 2560px `RGBA16F` GPU proxy cache (`renderProxyCIImage`, `prefetchProxy`), Core Image tone/color/hue/curve/lens-distortion/look graph, HDR-preserving `Black & White` & styles, SDR/HDR 64-bin histogram, and HDR Gain Map / SDR / PNG / 16-bit TIFF export with IPTC/TIFF caption embedding and 2x/4x Super-Res upscaling (`SuperResScale`).
  - `Services/AdaptiveStyleEngine.swift` — Per-image exposure/tone/color analysis separating linear RAW vs. developed SDR inputs for adaptive `MasterLook` presets and dynamic `AI 建議`.
  - `Services/AutoGeometryEngine.swift` — Automatic horizon straightening and vertical perspective analysis for one-click geometry correction.
  - `Services/LensProfileEngine.swift` — Built-in Canon RF/EF lens distortion & vignette profile matcher (e.g., `RF24-70mm F2.8 L IS USM`).
  - `Services/ToneCurveSpline.swift` — Fritsch–Carlson monotone cubic Hermite (PCHIP) spline evaluator and 256-entry LUT builder for Lightroom/Photoshop-style RGB tone curves.
  - `Services/AppLocalization.swift` — Live `繁體中文` (`.zhHant`, default) / `English` (`.english`) localization manager (`AppLanguageManager`, `L(_:_:)`).
  - `Services/ColorMatchEngine.swift` — Reference-photo color matching via Monge–Kantorovich Linear (MKL) color transfer in perceptual BT.709 YCbCr, applied as a single `CIColorMatrix` GPU pass.
  - `Services/VicLUTEngine.swift` — Native Swift Core ML (`MLModel`, `computeUnits = .all`) weight predictor (`VicIA3DLUT.mlpackage`) + `vic_basis_luts.bin` blender for `CIColorCubeWithColorSpace`.
  - `Services/AppleSiliconAIEngine.swift` — Apple Vision NPU person detection (`VNDetectHumanRectanglesRequest`) + serialized (`runnerSemaphore`) `r5_ai_runner.py` bridge for SAM, 3-tier Inpainting (`InpaintTier`), SCUNet, and AdaIN with Core Image fallbacks.
  - `Services/VisionMaskService.swift` — On-device Apple Vision subject/sky/person/salient mask generation (`VNGenerateForegroundInstanceMaskRequest`, `VNGeneratePersonSegmentationRequest`) for local adjustments.
  - `Services/DepthBlurEngine.swift` — Depth-aware HDR-preserving bokeh/lens blur engine (`LensBlurConfig`).
  - `Services/ModelRegistry.swift` & `Services/ModelDownloader.swift` — Local AI model catalog (license, hardware, storage) and resumable Hugging Face / model downloader.
  - `Services/MLXModelLifecycle.swift` — Actor managing mutual exclusion and 60s idle unloading for large MLX / Core ML models (`qwen2.5-vl-7b`, `flux-fill`, `sd-inpaint`).
  - `Services/SimilarPhotoIndexer.swift` — Apple Vision ANE `VNGenerateImageFeaturePrintRequest` embedding indexer & similarity ranker backed by `CatalogStore` `feature_print` column.
  - `Services/SystemPerformanceMonitor.swift` — CPU %, IOKit Metal GPU %, memory footprint, and render timing telemetry.
  - `ViewModels/LibraryViewModel.swift` — `@MainActor` `@Observable` state, preview/before CIImage rendering, filmstrip thumbnail cache, selective batch copy/paste/sync (`syncOptions`), history jump (`jumpToHistoryNode`), staged AI edits (`commitStagedAIEdits` / `cancelStagedAIEdits`), periodic maintenance loop.
  - `Views/MetalPhotoView.swift` — `NSViewRepresentable` wrapping `MTKView` for 120Hz zero-copy `CIRenderDestination` rendering with EDR HDR.
  - `Views/ZoomablePhotoCanvas.swift` — Single and synchronized side-by-side Before/After canvas, cursor-centered zoom, clamped pan, crop box, guided upright lines, AI mask overlay.
  - `Views/DualScreenViews.swift` — Secondary display Loupe / Grid / Compare views for dual-monitor editing workflows.
  - `Views/ContentView.swift` — Main 3-pane workspace, top toolbar with Undo/Redo + `clock.arrow.circlepath` History dropdown menu, Left Sidebar (Library, AI Tools, Cache Maintenance), bottom filmstrip.
  - `Views/DevelopInspectorView.swift` — Right Sidebar (Histogram, Levels, RGB Tone Curve, Master Looks, `SelectiveSyncPopover` for Paste/Sync, collapsible sliders, Lens & Geometry controls, History Graph).
  - `Views/HistogramAndCurveView.swift` — 64-bin SDR/HDR RGB histogram and interactive 4-channel PCHIP tone curve editor.
  - `Views/ImportSheetView.swift` — Card/folder import modal with `autoApplyVicStyle` toggle (default OFF).
  - `Views/ExportSheetView.swift` — Export modal for HDR Gain Map JPEG, SDR JPEG, PNG, and 16-bit TIFF.
- **`PhotoStudio`** (`Sources/PhotoStudioApp/PhotoStudioApp.swift`) — `@main` SwiftUI app entry point (`NSApplication.shared.setActivationPolicy(.regular)`).
- **`PhotoStudioVerify`** (`Sources/PhotoStudioVerify/main.swift`) — End-to-end headless verification CLI.

---

## 2. Key Engineering Lessons Learned

### A. Perceptual vs. Linear Working Space for Tone Curves & Histograms
- `CIRAWFilter` outputs **linear** scene-referred `CIImage` data. Applying `CIColorCube` tone curves or computing 64-bin RGB histograms directly in linear space compresses shadows and skews midtones.
- Always convert to perceptual sRGB (`linearToSRGB` / `sRGB` working space) before evaluating tone curves and histograms, then convert back when composing HDR/EDR pipelines.
- Note on `CIHighlightShadowAdjust`: `highlightAmount = 1.0 - edits.highlights * 0.85`, so **positive** `edits.highlights` recovers highlights (e.g., Lightroom `Highlights2012 = -52` maps to `edits.highlights = +0.52`).

### B. `CIRAWFilter.scaleFactor`, 2560px GPU Proxy & Zero-Copy `MTKView`
- Decoding full 45MP `.CR3` frames and converting `CIImage -> CGImage -> NSImage -> SwiftUI Image` on every slider tick causes GPU->CPU readback stalls.
- **Solution**:
  1. Decode `CIRAWFilter` at `2560px` (`scaleFactor`) for interactive editing and wrap the base `CIImage` with `.insertingIntermediate(cache: true)`.
  2. Render `CIImage` directly into `MTKView.currentDrawable.texture` via `CIRenderDestination(width:height:pixelFormat:commandBuffer:mtlTextureProvider:)` (`colorPixelFormat = .rgba16Float`, `framebufferOnly = false`, `wantsExtendedDynamicRangeContent = true`).
  3. Cache `beforeCIImage` / `beforePreviewImage` at the exact same resolution as `previewCIImage` so toggling Before/After never flashes or falls back to a 960px thumbnail.

### C. Filmstrip `ThumbnailMemoryCache` & SwiftUI `ScrollPosition`
- Avoid triggering full-grid reloads or losing scroll position when rating/filtering photos; cache filmstrip thumbnails in memory (`NSCache`) and bind SwiftUI `ScrollPosition` stably by `PhotoAsset.id`.

### D. Never Invoke Python Sidecars During Interactive `MasterLook` Rendering
- Calling `r5_ai_runner.py` (AdaIN or SCUNet) synchronously inside `ImagePipeline.renderCIImage` during `MasterLook` or slider previews freezes the UI.
- **Rule**: All `MasterLook` presets (`Vic 風格`, `Vic AI 3D LUT`, `Natural`, `Leica`, `Sony`, `Fuji`, `HDR`) MUST execute 100% in Metal Core Image / Core ML (`< 10–20 ms`). Python `r5_ai_runner.py` is only invoked when the user explicitly triggers an AI tool action, serialized via `runnerSemaphore` with OOM-safe caps (`inpaint --max-dim 512` ROI-cropped, `denoise --tile-size 384` MPS FP16, `style --max-dim 768` MPS FP16).

### E. `Vic-IA-3DLUT` Core ML Training & Tensor Layout
- Trained on 140 matched `(CIRAWFilter neutral CR3, Lightroom JPG)` pairs from `/Volumes/photo/2026` (`13.97 dB -> 18.78 dB` hold-out validation PSNR, `+4.81 dB` gain).
- Model files live at `~/Library/Application Support/PhotoStudio/Models/vic_ia3dlut/`:
  - `VicIA3DLUT.mlpackage` (`504 KB` FP16): input `image` `[1, 3, 256, 256]` Float32 `[0..1]` NCHW sRGB -> output `weights` `[1, 5]` Float32 softmax.
  - `vic_basis_luts.bin` (`2,156,220` bytes): Float32 C-order `[5, 33, 33, 33, 3]` in `[0..1]` RGB.
- When building `CIColorCubeWithColorSpace` `cubeData` (`33*33*33*4` Float32 RGBA), iterate **B outermost, G middle, R innermost**: `cubeIdx = (b * 33 * 33 + g * 33 + r) * 4`.

### F. Standalone `R5AIApps` Testbed
- Four standalone macOS SwiftUI comparison apps live under `/Users/hsucw/.gemini/antigravity/scratch/R5AIApps/` (`R5AI-Inpaint`, `R5AI-Denoise`, `R5AI-Style`, `R5AI-Outpaint`) for isolated A/B testing of AI models vs Core Image baselines. Keep them independent of `PhotoStudio`.

---

## 3. Conventions & Release Checklist

1. **Swift 6 Concurrency**: Respect `@MainActor` isolation on `LibraryViewModel` and `actor` isolation on `CatalogStore`. Keep heavy `CIRAWFilter` / `CoreML` work off `MainActor`.
2. **SwiftPM in Sandboxed Terminals**: Always pass `--disable-sandbox` to `swift build` / `swift run` when running inside sandboxed agent shells.
3. **Version Bumps**: Before any release, update `AppInfo.version` / `AppInfo.build` in `Sources/PhotoStudio/Models/Models.swift` **and** `CFBundleShortVersionString` / `CFBundleVersion` in `build_app.sh`.
4. **Pre-Release Verification**:
   - Run `swift run --disable-sandbox PhotoStudioVerify` and confirm `ALL VERIFICATION CHECKS PASSED!`.
   - Run `./build_app.sh` and confirm `PhotoStudio.app` and `~/Desktop/PhotoStudio.app` update cleanly.
