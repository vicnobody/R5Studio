import Foundation

public struct AIModelSpec: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let category: String
    public let repoID: String
    public let downloadURL: URL?
    public let repoDirectoryPath: String?
    public let additionalDirectoryPaths: [String]
    public let fileName: String
    public let sizeDescription: String
    public let hardware: String
    public let license: String
    public let description: String

    public var isBuiltIn: Bool {
        downloadURL == nil
    }

    public init(
        id: String,
        name: String,
        category: String,
        repoID: String,
        downloadURL: URL?,
        repoDirectoryPath: String? = nil,
        additionalDirectoryPaths: [String] = [],
        fileName: String,
        sizeDescription: String,
        hardware: String,
        license: String,
        description: String
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.repoID = repoID
        self.downloadURL = downloadURL
        self.repoDirectoryPath = repoDirectoryPath
        self.additionalDirectoryPaths = additionalDirectoryPaths
        self.fileName = fileName
        self.sizeDescription = sizeDescription
        self.hardware = hardware
        self.license = license
        self.description = description
    }
}

public enum ModelRegistry {
    public static var modelsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VividStudio/Models", isDirectory: true)
    }

    public static var legacyModelsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/R5Studio/Models", isDirectory: true)
    }

    /// Resolves an installed model artifact, checking `VividStudio/Models` first and falling back to `R5Studio/Models`.
    public static func resolveModelURL(fileName: String) -> URL? {
        let fm = FileManager.default
        let primary = modelsDirectory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: primary.path) { return primary }
        let legacy = legacyModelsDirectory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: legacy.path) { return legacy }
        return nil
    }

    public static func model(for id: String) -> AIModelSpec? {
        allModels.first { $0.id == id }
    }

    public static let allModels: [AIModelSpec] = [
        AIModelSpec(
            id: "apple-vision-builtins",
            name: "Apple Vision Built-ins",
            category: "Segmentation & Analysis",
            repoID: "Apple Vision (macOS 15 Built-in)",
            downloadURL: nil,
            fileName: "",
            sizeDescription: "Built-in (0 MB)",
            hardware: "Apple Neural Engine",
            license: "Apple macOS SDK",
            description: "Zero-download ANE models for Subject/Person instance masking, attention saliency, horizon detection, and fallback depth estimation."
        ),
        AIModelSpec(
            id: "depth-anything-v2-small",
            name: "Depth Anything V2 Small",
            category: "Depth & Lens Blur",
            repoID: "apple/coreml-depth-anything-v2-small",
            downloadURL: URL(string: "https://huggingface.co/api/models/apple/coreml-depth-anything-v2-small/tree/main/DepthAnythingV2SmallF16.mlpackage?recursive=true"),
            repoDirectoryPath: "DepthAnythingV2SmallF16.mlpackage",
            fileName: "DepthAnythingV2Small.mlpackage",
            sizeDescription: "~50 MB",
            hardware: "Core ML (ANE)",
            license: "Apache 2.0",
            description: "Monocular relative depth estimator used by Smart/ML Enhance and optical lens blur."
        ),
        AIModelSpec(
            id: "coreml-sam2.1-tiny",
            name: "SAM 2.1 Tiny (Core ML)",
            category: "Interactive Masking",
            repoID: "apple/coreml-sam2.1-tiny",
            downloadURL: URL(string: "https://huggingface.co/api/models/apple/coreml-sam2.1-tiny/tree/main/SAM2_1TinyImageEncoderFLOAT16.mlpackage?recursive=true"),
            repoDirectoryPath: "SAM2_1TinyImageEncoderFLOAT16.mlpackage",
            additionalDirectoryPaths: [
                "SAM2_1TinyPromptEncoderFLOAT16.mlpackage",
                "SAM2_1TinyMaskDecoderFLOAT16.mlpackage"
            ],
            fileName: "SAM2.1Tiny.mlpackage",
            sizeDescription: "~170 MB",
            hardware: "Core ML (ANE + GPU)",
            license: "Apache 2.0",
            description: "Segment Anything 2.1 Tiny for interactive point-and-box object segmentation."
        ),
        AIModelSpec(
            id: "lama-coreml",
            name: "LaMa Inpainting (Core ML)",
            category: "Healing Brush",
            repoID: "Carve/LaMa-CoreML",
            downloadURL: nil,
            fileName: "LaMa.mlmodelc",
            sizeDescription: "~200 MB",
            hardware: "Core ML (ANE + GPU)",
            license: "Apache 2.0",
            description: "Seamless structural inpainting engine powering the Healing Brush seamless heal mode."
        ),
        AIModelSpec(
            id: "flux2-klein-4b-mlx",
            name: "FLUX.2-klein-4B (MLX 4-bit)",
            category: "Generative Healing Brush",
            repoID: "black-forest-labs/FLUX.2-klein-4B (mflux)",
            downloadURL: nil,
            fileName: "flux2-klein-4b",
            sizeDescription: "~4.6 GB (4-bit)",
            hardware: "Apple Silicon MLX (GPU)",
            license: "Apache 2.0",
            description: "4-step distilled MMDiT with Qwen3-4B text encoder (Chinese & English) for fast local object removal and generative editing."
        ),
        AIModelSpec(
            id: "seedvr2-3b-mlx",
            name: "SeedVR2-3B (1-Step DiT SR)",
            category: "Super Resolution",
            repoID: "ByteDance-Seed/SeedVR2-3B (mflux)",
            downloadURL: nil,
            fileName: "seedvr2-3b",
            sizeDescription: "~2.2 GB (4-bit)",
            hardware: "Apple Silicon MLX (GPU)",
            license: "Apache 2.0",
            description: "One-step Diffusion Transformer super-resolution for photorealistic ROI detail restoration and export upscaling."
        ),
        AIModelSpec(
            id: "sam3-mlx",
            name: "SAM 3 (Interactive Segmentation)",
            category: "Interactive Masking",
            repoID: "mlx-community/mlx-sam3",
            downloadURL: nil,
            fileName: "sam3",
            sizeDescription: "~1.2 GB",
            hardware: "Apple Silicon MLX / ANE",
            license: "SAM License",
            description: "One-click object and text-prompted segmentation for instant subject selection and removal."
        ),
        AIModelSpec(
            id: "nafnet-denoise",
            name: "NAFNet RAW Denoise",
            category: "ML Enhance Denoise",
            repoID: "megvii-research/NAFNet (Core ML)",
            downloadURL: nil,
            fileName: "NAFNet.mlpackage",
            sizeDescription: "~115 MB",
            hardware: "Core ML (GPU)",
            license: "MIT",
            description: "Nonlinear Activation Free Network used in ML Enhance Stage 1 for detail-preserving RAW noise reduction."
        ),
        AIModelSpec(
            id: "realesrgan-x4-coreml",
            name: "Real-ESRGAN x4",
            category: "Export Super Resolution",
            repoID: "singletonstudio/Real-ESRGAN-x4-CoreML",
            downloadURL: URL(string: "https://huggingface.co/api/models/singletonstudio/Real-ESRGAN-x4-CoreML/tree/main/RealESRGAN_x4.mlpackage?recursive=true"),
            repoDirectoryPath: "RealESRGAN_x4.mlpackage",
            fileName: "RealESRGANx4.mlpackage",
            sizeDescription: "~67 MB",
            hardware: "Core ML (ANE + GPU)",
            license: "BSD 3-Clause",
            description: "4x neural upscaler for 2x/4x high-resolution photo export."
        )
    ]
}
