# PhotoStudio

**PhotoStudio** is a native macOS 15+ (Apple Silicon M1/M4) RAW photo management, color-grading, and HDR Gain Map studio built specifically for **Canon EOS R5 (`.CR3`)** workflows and personalized color science.

Built with **Swift 6**, **SwiftUI**, **Metal (`MTKView`)**, **Core Image (`CIRAWFilter`)**, **Core ML**, and **SQLite**, PhotoStudio delivers Lightroom-class responsiveness without Electron, bloated catalogs, or destructive edits.

---

## Key Features

### 1. Date-Organized Library & Fast Hash-Map Import
- **Automatic Date Hierarchy**: Organizes imported `.CR3`, `.CR2`, `.DNG`, `.JPG`, `.HEIF`, `.PNG`, and `.TIFF` files into `~/Pictures/PhotoStudio/YYYY/YYYY-MM-DD/`.
- **Memory Card & Volume Detection**: Automatically surfaces mounted camera cards and external volumes in the import sheet.
- **O(1) Hash-Map Duplicate Detection & Parallel Import (`PhotoImporter.swift`)**:
  - Skips ImageIO completely on already-imported `(fileName, fileSize)` files via O(1) catalog hash maps (`byNameAndSize`, `byDateSecond ±1s`, `byLowerName`, `byDimensions`).
  - Computes 64-bit perceptual thumbnail `dHash` lazily only on colliding buckets, performs O(N) intra-batch deduplication (retaining the largest file), and runs file copy + thumbnail + dHash with bounded concurrency.
- **Optional Auto-Apply Vic Style on Import**: Defaults to clean neutral imports (`autoApplyVicStyle = false`) with an optional toggle to compute scene-adaptive `EditParameters` on import.

### 2. 120Hz Zero-Copy Metal `MTKView`, Dual-Screen & 2560px `RGBA16F` GPU Proxy
- **Zero-Copy Display (`MetalPhotoView.swift`)**: Renders `CIImage` graphs directly into `CAMetalLayer` `MTLTexture` drawables via `CIRenderDestination` (`colorPixelFormat = .rgba16Float`) with **no `CGImage`/`NSImage` CPU readbacks** during interactive editing.
- **2560px GPU Proxy Cache**: Decodes `CIRAWFilter` proxies at `2560px` (`insertingIntermediate(cache: true)`) and prefetches adjacent photos (`index - 1`, `index + 1`), pulling full-resolution 45MP RAW data only on `1:1+` zoom or export.
- **Native EDR HDR Preview**: Enables `wantsExtendedDynamicRangeContent = true` on macOS XDR/HDR displays.
- **Interactive Canvas & Dual-Screen Support (`ZoomablePhotoCanvas.swift`, `DualScreenViews.swift`)**:
  - Cursor-centered zoom (scroll wheel / click / keyboard) and clamped pan.
  - Side-by-side **Before / After** comparison (`\` shortcut or toolbar toggle) with synchronized zoom and pan at matching resolution.
  - Secondary display Loupe / Grid / Compare views for dual-monitor editing, plus live `繁體中文` / `English` localization (`AppLocalization.swift`).
  - Interactive crop box, rotation auto-scale inscribed crop, guided upright lines, **Auto Geometry (`AutoGeometryEngine.swift`)**, and **Canon Lens Profile Correction (`LensProfileEngine.swift`)**.

### 3. Color, Tone, Adaptive AI Looks & Selective Sync
- **Live SDR/HDR RGB Histogram, Levels & PCHIP 4-Channel Tone Curve (`ToneCurveSpline.swift`)**: Real-time 64-bin SDR+HDR histogram, Black/Gamma/White levels, and monotone cubic Hermite (PCHIP) Master/R/G/B `CIColorCube` tone curves.
- **Collapsible Sliders**: Exposure, Contrast, Highlights, Shadows, Whites, Blacks, Temperature/Tint, Vibrance, Saturation, Hue Rotation (`±180°`), Clarity, Sharpness, and Lens Distortion/Vignette.
- **Adaptive Master Looks & Dynamic AI 建議 (`AdaptiveStyleEngine.swift`)**:
  - **Vic 風格 (`MasterLook.vicStyle`)**: Scene- and source-adaptive preset (distinguishing linear RAW vs. developed SDR) derived from matched `(CR3, Lightroom JPG)` pairs.
  - **Vic AI 3D LUT (`MasterLook.vicNeuralLUT`)**: Personalized Core ML `IA-3DLUT` model (`VicIA3DLUT.mlpackage`, `504 KB` FP16) trained on 140 matched `(CR3, Lightroom JPG)` pairs (`+4.81 dB` hold-out validation PSNR gain), running in `~0.51 ms` on Apple M4 (`computeUnits = .all`) via `CIColorCubeWithColorSpace` with zero Python at runtime.
  - **HDR-Preserving Black & White (`MasterLook.blackAndWhite`)**, Natural, Leica Classic, Sony Clear, Fuji Positive, High-Dynamic HDR, and dynamic per-photo **AI 建議**.
- **Library Workflow**: 1–5 star rating & filtering, IPTC/TIFF caption editing & export, **Selective Batch Copy/Paste/Sync** (`EditSyncOptions`, defaulting to Light + Color + Style ON and Geometry/Crop/AI OFF so per-photo crops stay intact), and a **persistent SQLite branching History Graph** with a top-toolbar **History Dropdown Menu** (`clock.arrow.circlepath`) beside Undo/Redo (`Cmd+Z` / `Cmd+Shift+Z`).

### 4. Apple Silicon Local AI Tools (Staged & Stackable)
- **Staged AI Pipeline**: AI adjustments (`AI Remove / Inpaint`, `AI Denoise`, `AI Outpaint`, `AI Style Transfer`, `Reference Color Match`) preview live and stack non-destructively until you click **Confirm** (commit to History Graph) or **Cancel**.
- **Reference Color Match (`ColorMatchEngine.swift`)**: Matches the active photo's color grading to any reference photo in the library via Monge–Kantorovich Linear (MKL) color transfer in perceptual BT.709 YCbCr (`CIColorMatrix` GPU pass, HDR-safe, with adjustable strength and luminance preservation).
- **Local Open-Source Sidecar (`r5_ai_runner.py`) & On-Device Vision / Core ML Modules**:
  - **Vision Local Masks (`VisionMaskService.swift`)**: On-device Apple Vision subject, person, and foreground instance segmentation masks.
  - **Depth Lens Blur (`DepthBlurEngine.swift`)**: Depth-aware HDR-preserving bokeh simulation.
  - **Model Management & Memory Lifecycle (`ModelRegistry.swift`, `ModelDownloader.swift`, `MLXModelLifecycle.swift`)**: Central model registry, downloader, mutual exclusion, and 60s idle unloading for large MLX/Core ML models.
  - **Similar Photo Search (`SimilarPhotoIndexer.swift`)**: Zero-download Apple Vision ANE (`VNGenerateImageFeaturePrintRequest`) indexing & visual similarity ranking.
  - **SAM Segmentation**: `SlimSAM-uniform-50` (MPS FP16 + SDPA) + Apple Vision NPU human bounding-box detection.
  - **3-Tier Inpainting & Outpainting**: `.fast` (`極速`), `.fine` (`精細`), and `.generative` (`生成式` with optional prompt & seed re-roll), using crop-and-stitch 10px feathered blending and Core Image fallback.
  - **AI Denoise**: `SCUNet` (MPS FP16 overlapping `384px` tiles) with `CINoiseReduction` fallback.
  - **AI Style Transfer**: `AdaIN` (MPS FP16 bounded `768px`).

### 5. Non-Destructive Metadata & Orphan Cache Cleanup
- **`.r5studio/` Managed Directory**: Stores `catalog.sqlite`, non-destructive per-photo JSON metadata sidecars (`.r5studio/metadata/<photoID>.json`), thumbnails, proxies, and temp files without ever modifying original `.CR3` files.
- **Automatic & Manual Maintenance (`LibraryMaintenance.swift`)**: Runs at startup and every 30 minutes (plus a manual **Clean Orphan Cache** button in the sidebar) to purge orphaned thumbnails/proxies/metadata not present in `catalog.sqlite` and clear `.r5studio/temp`.

### 6. Flexible Export & Performance Telemetry
- **Export Formats & 2x/4x Super-Res (`ExportSheetView.swift`)**:
  - **HDR JPEG** with `kCGImageAuxiliaryDataTypeHDRGainMap` Gain Map
  - **SDR JPEG** (configurable quality)
  - **PNG** (8-bit / 16-bit)
  - **16-bit TIFF** (lossless)
  - **AI Super-Resolution Export (`SuperResScale`)**: Optional `1x` / `2x` / `4x` upscaling via Real-ESRGAN Core ML or HDR-preserving Lanczos + detail sharpening fallback.
- **Built-in Performance Monitor (`SystemPerformanceMonitor.swift`)**: Displays CPU %, IOKit Metal GPU %, ANE/NPU availability, app memory footprint, and render latency (ms).

---

## Requirements
- **macOS 15.0+** on **Apple Silicon** (M1 / M2 / M3 / M4)
- **Xcode / Swift 6.0+** (`swift --version`)
- *(Optional, for local Python AI sidecar tools)* Python environment at `~/Library/Application Support/PhotoStudio/Models/.venv/bin/python` with `r5_ai_runner.py` and weights, plus `~/Library/Application Support/PhotoStudio/Models/vic_ia3dlut/` (`VicIA3DLUT.mlpackage` and `vic_basis_luts.bin`) for `Vic AI 3D LUT`.

---

## Build, Run, Package & Verify

### Build (Debug)
```bash
swift build --disable-sandbox
```

### Build & Package `.app` Bundle + Desktop Shortcut
```bash
./build_app.sh
```
This compiles the release binary, generates `Resources/AppIcon.icns`, creates `PhotoStudio.app`, and updates `~/Desktop/PhotoStudio.app` via `ln -sfn`. Launch with:
```bash
open PhotoStudio.app
```

### Run Verification Suite (`PhotoStudioVerify`)
```bash
swift run --disable-sandbox PhotoStudioVerify
```
`PhotoStudioVerify` runs 21 end-to-end verification suites covering:
- `CatalogStore` SQLite CRUD, edit/caption persistence & branching History Graph across reopen
- `ImagePipeline` exports (HDR Gain Map JPEG, SDR JPEG with IPTC/TIFF captions, PNG, 16-bit TIFF)
- `PhotoImporter` O(1) hash-map duplicate detection, lazy perceptual `dHash`, intra-batch & library-wide deduplication, and parallel batch import
- `AdaptiveStyleEngine`, `AutoGeometryEngine`, `LensProfileEngine`, `ToneCurveSpline` (PCHIP), HDR-preserving styles/B&W/hue rotation, Reference Color Match (MKL), `AppLocalization`, and Selective Batch Sync (`EditSyncOptions`)
- GPU render timing, managed metadata sidecars, and `LibraryMaintenance.cleanupOrphanedArtifacts`
