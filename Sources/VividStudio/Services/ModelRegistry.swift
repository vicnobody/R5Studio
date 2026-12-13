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
            id: "vic-ia3dlut",
            name: "Vic AI 3D LUT",
            category: "Color & Style",
            repoID: "VicIA3DLUT (Local)",
            downloadURL: nil,
            fileName: "vic_ia3dlut/VicIA3DLUT.mlpackage",
            sizeDescription: "~12 MB",
            hardware: "Core ML (ANE + GPU)",
            license: "Custom / Local",
            description: "Image-adaptive 3D LUT weight predictor blending 5 learned basis 33^3 LUTs for personalized Vic color grading."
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
            description: "Segment Anything 2.1 Tiny for interactive point-and-box object segmentation and precision local mask refinement."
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
            description: "Monocular relative depth estimator producing crisp 0..1 depth maps for realistic multi-band optical bokeh and focus plane control."
        ),
        AIModelSpec(
            id: "fastvit-t8",
            name: "FastViT-T8",
            category: "Smart Tagging & Search",
            repoID: "apple/coreml-FastViT-T8",
            downloadURL: URL(string: "https://huggingface.co/api/models/apple/coreml-FastViT-T8/tree/main/FastViTT8F16.mlpackage?recursive=true"),
            repoDirectoryPath: "FastViTT8F16.mlpackage",
            fileName: "FastViTT8.mlpackage",
            sizeDescription: "~8 MB",
            hardware: "Core ML (ANE)",
            license: "Apple Sample Code License",
            description: "Ultra-fast hybrid vision transformer for instant scene classification, library auto-tagging, and similarity indexing."
        ),
        AIModelSpec(
            id: "migan-512-places2",
            name: "MI-GAN 512 Places2",
            category: "Object Removal",
            repoID: "mlx-community/MI-GAN-512-places2-fp16",
            downloadURL: URL(string: "https://huggingface.co/mlx-community/MI-GAN-512-places2-fp16/resolve/main/model.safetensors"),
            fileName: "MI-GAN-512-places2-fp16.safetensors",
            sizeDescription: "~38 MB",
            hardware: "MLX (Apple GPU)",
            license: "MIT",
            description: "Lightweight fp16 generative inpainting model for fast blemish, wire, and small distraction removal."
        ),
        AIModelSpec(
            id: "lama-fp32",
            name: "LaMa Inpainting",
            category: "Object Removal",
            repoID: "mlx-community/LaMa-fp32",
            downloadURL: URL(string: "https://huggingface.co/mlx-community/LaMa-fp32/resolve/main/model.safetensors"),
            fileName: "LaMa-fp32.safetensors",
            sizeDescription: "~205 MB",
            hardware: "MLX (Apple GPU)",
            license: "Apache 2.0",
            description: "Large Mask Inpainting using Fast Fourier Convolutions for clean structural reconstruction across large removed regions."
        ),
        AIModelSpec(
            id: "realistic-vision-inpaint",
            name: "Realistic Vision Inpaint",
            category: "Generative Fill",
            repoID: "jc-builds/realistic-vision-inpaint-coreml",
            downloadURL: URL(string: "https://huggingface.co/jc-builds/realistic-vision-inpaint-coreml/resolve/main/realistic-vision-inpaint-coreml.zip"),
            fileName: "RealisticVisionInpaint",
            sizeDescription: "~1.9 GB",
            hardware: "Core ML (ANE + GPU)",
            license: "CreativeML Open RAIL-M",
            description: "Diffusion-based photorealistic inpainting and outpainting model for complex background synthesis."
        ),
        AIModelSpec(
            id: "nafnet-denoise",
            name: "NAFNet RAW Denoise",
            category: "Denoise & Restoration",
            repoID: "megvii-research/NAFNet (Local / SCUNet)",
            downloadURL: nil,
            fileName: "NAFNet.mlpackage",
            sizeDescription: "~115 MB",
            hardware: "Core ML / Sidecar (GPU)",
            license: "MIT",
            description: "Nonlinear Activation Free Network for detail-preserving high-ISO RAW noise reduction without plastic smoothing."
        ),
        AIModelSpec(
            id: "qwen2.5-vl-7b-4bit",
            name: "Qwen2.5-VL 7B (4-bit)",
            category: "Vision-Language AI",
            repoID: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit",
            downloadURL: URL(string: "https://huggingface.co/api/models/mlx-community/Qwen2.5-VL-7B-Instruct-4bit/tree/main?recursive=true"),
            repoDirectoryPath: "",
            fileName: "Qwen2.5-VL-7B-Instruct-4bit",
            sizeDescription: "~4.8 GB",
            hardware: "MLX (Unified Memory GPU)",
            license: "Apache 2.0",
            description: "Multimodal vision-language assistant for natural-language photo search, semantic critique, and metadata captioning."
        ),
        AIModelSpec(
            id: "realesrgan-x4-coreml",
            name: "Real-ESRGAN x4",
            category: "Super Resolution",
            repoID: "singletonstudio/Real-ESRGAN-x4-CoreML",
            downloadURL: URL(string: "https://huggingface.co/api/models/singletonstudio/Real-ESRGAN-x4-CoreML/tree/main/RealESRGAN_x4.mlpackage?recursive=true"),
            repoDirectoryPath: "RealESRGAN_x4.mlpackage",
            fileName: "RealESRGANx4.mlpackage",
            sizeDescription: "~67 MB",
            hardware: "Core ML (ANE + GPU)",
            license: "BSD 3-Clause",
            description: "4x neural upscaler for recovering crisp micro-detail and clean edges on heavy crops and archival images."
        )
    ]
}
