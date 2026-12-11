# R5Studio

**R5Studio** is a native macOS 15+ (Apple Silicon M1/M4) RAW photo management, color-grading, and HDR Gain Map studio built specifically for **Canon EOS R5 (`.CR3`)** workflows and personalized color science.

Built with **Swift 6**, **SwiftUI**, **Metal (`MTKView`)**, **Core Image (`CIRAWFilter`)**, **Core ML**, and **SQLite**, R5Studio delivers Lightroom-class responsiveness without Electron, bloated catalogs, or destructive edits.

---

## Key Features

### 1. Date-Organized Library & Smart Import
- **Automatic Date Hierarchy**: Organizes imported `.CR3`, `.CR2`, `.DNG`, `.JPG`, `.HEIF`, `.PNG`, and `.TIFF` files into `~/Pictures/R5Studio/YYYY/YYYY-MM-DD/`.
- **Memory Card & Volume Detection**: Automatically surfaces mounted camera cards and external volumes in the import sheet.
- **Selective Import & Duplicate Detection**: Scans candidates against the SQLite catalog and auto-deselects already-imported files.
- **Auto-Apply Vic Style on Import**: Optionally computes scene-adaptive `EditParameters` (`computeVicAutoStyle`) at import time so every photo opens pre-graded for its lighting condition.

### 2. Zero-Copy Metal `MTKView` & 2560px `RGBA16F` GPU Proxy
- **Zero-Copy Display (`MetalPhotoView.swift`)**: Renders `CIImage` graphs directly into `CAMetalLayer` `MTLTexture` drawables via `CIRenderDestination` (`colorPixelFormat = .rgba16Float`) with **no `CGImage`/`NSImage` CPU readbacks** during interactive editing.
- **2560px GPU Proxy Cache**: Decodes `CIRAWFilter` proxies at `2560px` (`insertingIntermediate(cache: true)`) and prefetches adjacent photos (`index - 1`, `index + 1`), pulling full-resolution 45MP RAW data only on `1:1+` zoom or export.
- **Native EDR HDR Preview**: Enables `wantsExtendedDynamicRangeContent = true` on macOS XDR/HDR displays.
- **Interactive Canvas (`ZoomablePhotoCanvas.swift`)**:
  - Cursor-centered zoom (scroll wheel / click / keyboard) and clamped pan.
  - Side-by-side **Before / After** comparison (`\` shortcut or toolbar toggle) with synchronized zoom and pan at matching resolution (zero flash or blurry reload).
  - Interactive crop box and Lightroom-style guided upright reference lines.

### 3. Color, Tone & Personalized AI Looks
- **Live RGB Histogram, Levels & 4-Channel RGB Tone Curve**: Real-time perceptual RGB histogram, Black/Gamma/White levels, and Master/R/G/B `CIColorCube` tone curves.
- **Apple Photos-Style Collapsible Sliders**: Exposure, Contrast, Highlights, Shadows, Whites, Blacks, Temperature/Tint, Vibrance, Saturation, Clarity, Sharpness, and Vignette.
- **Master Looks**:
  - **Vic 風格 (`MasterLook.vicStyle`)**: Scene-adaptive preset derived from 48 matched `(CR3, Lightroom JPG)` pairs, classifying Outdoor Daylight (`EV100 >= 10.5`), Indoor/Event (`6.0 <= EV100 < 10.5`), and Low-Light/Night (`EV100 < 6.0` or `ISO >= 3200`).
  - **Vic AI 3D LUT (`MasterLook.vicNeuralLUT`)**: Personalized Core ML `IA-3DLUT` model (`VicIA3DLUT.mlpackage`, `504 KB` FP16) trained on 140 matched `(CR3, Lightroom JPG)` pairs (`+4.81 dB` hold-out validation PSNR gain), running in `~0.51 ms` on Apple M4 (`computeUnits = .all`) via `CIColorCubeWithColorSpace` with zero Python at runtime.
  - Additional film & camera looks: Natural, Leica Classic, Sony Clear, Fuji Positive, and High-Dynamic HDR.
- **Library Workflow**: 1–5 star rating & filtering, batch copy/paste/sync edits across selected photos, and a **persistent SQLite branching History Graph** (`Cmd+Z` / `Cmd+Shift+Z`).

### 4. Apple Silicon Local AI Tools (Staged & Stackable)
- **Staged AI Pipeline**: AI adjustments (`AI Remove / Inpaint`, `AI Denoise`, `AI Outpaint`, `AI Style Transfer`) preview live and stack non-destructively until you click **Confirm** (commit to History Graph) or **Cancel**.
- **Local Open-Source Sidecar (`r5_ai_runner.py`)**:
  - **SAM Segmentation**: `SlimSAM-uniform-50` (MPS FP16 + SDPA) + Apple Vision NPU human bounding-box detection.
  - **Generative Inpainting & Outpainting**: `big-lama.pt` with padded ROI cropping (preserving unmasked 45MP pixels) and Core Image fallback.
  - **AI Denoise**: `SCUNet` (MPS FP16 overlapping `384px` tiles) with `CINoiseReduction` fallback.
  - **AI Style Transfer**: `AdaIN` (MPS FP16 bounded `768px`).

### 5. Non-Destructive Metadata & Orphan Cache Cleanup
- **`.r5studio/` Managed Directory**: Stores `catalog.sqlite`, non-destructive per-photo JSON metadata sidecars (`.r5studio/metadata/<photoID>.json`), thumbnails, proxies, and temp files without ever modifying original `.CR3` files.
- **Automatic & Manual Maintenance (`LibraryMaintenance.swift`)**: Runs at startup and every 30 minutes (plus a manual **Clean Orphan Cache** button in the sidebar) to purge orphaned thumbnails/proxies/metadata not present in `catalog.sqlite` and clear `.r5studio/temp`.

### 6. Flexible Export & Performance Telemetry
- **Export Formats (`ExportSheetView.swift`)**:
  - **HDR JPEG** with `kCGImageAuxiliaryDataTypeHDRGainMap` Gain Map
  - **SDR JPEG** (configurable quality)
  - **PNG** (8-bit / 16-bit)
  - **16-bit TIFF** (lossless)
- **Built-in Performance Monitor (`SystemPerformanceMonitor.swift`)**: Displays CPU %, IOKit Metal GPU %, ANE/NPU availability, app memory footprint, and render latency (ms).

---

## Requirements
- **macOS 15.0+** on **Apple Silicon** (M1 / M2 / M3 / M4)
- **Xcode / Swift 6.0+** (`swift --version`)
- *(Optional, for local Python AI sidecar tools)* Python environment at `~/Library/Application Support/R5Studio/Models/.venv/bin/python` with `r5_ai_runner.py` and weights, plus `~/Library/Application Support/R5Studio/Models/vic_ia3dlut/` (`VicIA3DLUT.mlpackage` and `vic_basis_luts.bin`) for `Vic AI 3D LUT`.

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
This compiles the release binary, generates `Resources/AppIcon.icns`, creates `R5Studio.app`, and updates `~/Desktop/R5Studio.app` via `ln -sfn`. Launch with:
```bash
open R5Studio.app
```

### Run Verification Suite (`R5StudioVerify`)
```bash
swift run --disable-sandbox R5StudioVerify
```
`R5StudioVerify` tests:
1. `CatalogStore` SQLite CRUD & edit persistence
2. `ImagePipeline` exports (HDR Gain Map JPEG, SDR JPEG, PNG, 16-bit TIFF)
3. `PhotoImporter` duplicate detection
4. Auto Tone (`Vic 風格`), 64-bin RGB Histogram, Master Looks & RGB Curve LUT
5. AI Inpainting, Denoise & Outpainting pipeline
6. Persistent Branching History Graph across catalog reopen
7. Managed metadata sidecars & `LibraryMaintenance.cleanupOrphanedArtifacts`
