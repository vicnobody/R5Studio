import Foundation

public enum AppInfo {
    public static let version = "0.4.1"
    public static let build = "2026.12.11.3"
    public static var displayVersion: String { "v\(version) (\(build))" }
}

public struct HistoryNode: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let photoID: UUID
    public let parentID: UUID?
    public let label: String
    public let edits: EditParameters
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        photoID: UUID,
        parentID: UUID?,
        label: String,
        edits: EditParameters,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.photoID = photoID
        self.parentID = parentID
        self.label = label
        self.edits = edits
        self.timestamp = timestamp
    }
}

public struct PhotoHistoryGraph: Codable, Equatable, Sendable {
    public var nodes: [HistoryNode]
    public var currentNodeID: UUID
    public var activeTipNodeID: UUID

    public init(nodes: [HistoryNode], currentNodeID: UUID, activeTipNodeID: UUID) {
        self.nodes = nodes
        self.currentNodeID = currentNodeID
        self.activeTipNodeID = activeTipNodeID
    }
}

public struct NormalizedRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = max(0, min(1, x))
        self.y = max(0, min(1, y))
        self.width = max(0.05, min(1 - self.x, width))
        self.height = max(0.05, min(1 - self.y, height))
    }
}

public enum CropAspectRatio: String, Codable, CaseIterable, Identifiable, Sendable {
    case free = "Free"
    case original = "Original (3:2)"
    case ratio16x9 = "16:9"
    case ratio4x5 = "4:5"
    case ratio1x1 = "1:1"

    public var id: String { rawValue }

    public var numericRatio: Double? {
        switch self {
        case .free: return nil
        case .original: return 3.0 / 2.0
        case .ratio16x9: return 16.0 / 9.0
        case .ratio4x5: return 4.0 / 5.0
        case .ratio1x1: return 1.0
        }
    }
}

public struct CurvePoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = max(0, min(1, x))
        self.y = max(0, min(1, y))
    }

    public static let defaultPoints: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 0.25, y: 0.25),
        CurvePoint(x: 0.5, y: 0.5),
        CurvePoint(x: 0.75, y: 0.75),
        CurvePoint(x: 1.0, y: 1.0)
    ]
}

public enum MasterLook: String, CaseIterable, Identifiable, Codable, Sendable {
    case vicStyle = "Vic 風格"
    case vicNeuralLUT = "Vic AI 3D LUT"
    case natural = "自然現實"
    case leicaClassic = "Leica 經典"
    case sonyCrisp = "Sony 通透"
    case fujiChrome = "富士正片"
    case dramaticHDR = "高動態 HDR"

    public var id: String { rawValue }
}

public struct EditParameters: Codable, Equatable, Sendable {
    // Tone & Color
    public var exposure: Double = 0.0          // EV: -4.0 ... +4.0
    public var contrast: Double = 0.0          // -1.0 ... +1.0
    public var highlights: Double = 0.0        // -1.0 ... +1.0
    public var shadows: Double = 0.0           // -1.0 ... +1.0
    public var whites: Double = 0.0            // -1.0 ... +1.0
    public var blacks: Double = 0.0            // -1.0 ... +1.0
    public var temperatureShift: Double = 0.0  // -2000 ... +2000 K
    public var tintShift: Double = 0.0         // -150 ... +150
    public var vibrance: Double = 0.0          // -1.0 ... +1.0
    public var saturation: Double = 0.0        // -1.0 ... +1.0

    // Levels (色階) & RGB Tone Curves (曲線) & Detail
    public var levelsBlack: Double = 0.0       // 0.0 ... 0.5
    public var levelsGamma: Double = 1.0       // 0.4 ... 2.2
    public var levelsWhite: Double = 1.0       // 0.5 ... 1.0
    public var curvePoints: [CurvePoint] = CurvePoint.defaultPoints
    public var curveRed: [CurvePoint] = CurvePoint.defaultPoints
    public var curveGreen: [CurvePoint] = CurvePoint.defaultPoints
    public var curveBlue: [CurvePoint] = CurvePoint.defaultPoints
    public var clarity: Double = 0.0           // -1.0 ... +1.0
    public var sharpness: Double = 0.35        // 0.0 ... +1.0 (default subtle RAW sharpen)
    public var selectedLook: MasterLook? = nil

    // HDR Rendering
    public var hdrHeadroom: Double = 2.5       // 1.0 ... 4.0 stops

    // Lens & Spatial Geometry
    public var lensCorrectionEnabled: Bool = true
    public var lensDistortion: Double = 0.0        // -0.5 ... +0.5
    public var lensVignette: Double = 0.0          // -1.0 ... +1.0
    public var perspectiveVertical: Double = 0.0   // -1.0 ... +1.0
    public var perspectiveHorizontal: Double = 0.0 // -1.0 ... +1.0
    public var rotationDegrees: Double = 0.0       // -45 ... +45
    public var quarterTurns: Int = 0               // 0, 1, 2, 3
    public var cropRect: NormalizedRect? = nil
    public var cropAspectRatio: CropAspectRatio = .free

    // AI Edits (applied only when user runs an AI tool)
    public var aiDenoiseStrength: Double = 0.0 // 0.0 ... 1.0
    public var aiInpaintRegions: [NormalizedRect] = []
    public var aiInpaintStrokes: [[[Double]]] = [] // Array of strokes, each stroke is [[x, y], ...] normalized
    public var aiInpaintBrushNormalized: Double = 0.025
    public var aiOutpaintPadding: Double = 0.0 // 0.0 ... 0.20

    // Future Apple Silicon Core ML / AI Hooks
    public var aiColorMatchSourceId: UUID? = nil

    public init() {}

    public var isDefault: Bool {
        self == EditParameters()
    }
}

public struct PhotoAsset: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var relativePath: String
    public var fileName: String
    public var captureDate: Date
    public var importDate: Date
    public var rating: Int
    public var cameraModel: String?
    public var lensModel: String?
    public var iso: Int?
    public var shutterSpeed: String?
    public var aperture: Double?
    public var focalLength: Double?
    public var width: Int
    public var height: Int
    public var edits: EditParameters

    public init(
        id: UUID = UUID(),
        relativePath: String,
        fileName: String,
        captureDate: Date,
        importDate: Date = Date(),
        rating: Int = 0,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        iso: Int? = nil,
        shutterSpeed: String? = nil,
        aperture: Double? = nil,
        focalLength: Double? = nil,
        width: Int = 0,
        height: Int = 0,
        edits: EditParameters = EditParameters()
    ) {
        self.id = id
        self.relativePath = relativePath
        self.fileName = fileName
        self.captureDate = captureDate
        self.importDate = importDate
        self.rating = min(5, max(0, rating))
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.iso = iso
        self.shutterSpeed = shutterSpeed
        self.aperture = aperture
        self.focalLength = focalLength
        self.width = width
        self.height = height
        self.edits = edits
    }
}

public enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case hdrJPEG = "HDR JPEG (Gain Map)"
    case sdrJPEG = "SDR JPEG"
    case png8 = "PNG (8-bit)"
    case tiff16 = "TIFF (16-bit)"
    case png16 = "PNG (16-bit)"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .hdrJPEG, .sdrJPEG: return "jpg"
        case .png8, .png16: return "png"
        case .tiff16: return "tiff"
        }
    }

    public var supportsQualitySlider: Bool {
        self == .hdrJPEG || self == .sdrJPEG
    }
}

public enum ExportSizePreset: Hashable, Identifiable, Sendable {
    case large
    case medium
    case small
    case custom(Int)

    public var id: String {
        switch self {
        case .large: return "large"
        case .medium: return "medium"
        case .small: return "small"
        case .custom(let px): return "custom_\(px)"
        }
    }

    public var label: String {
        switch self {
        case .large: return "大圖 (原尺寸)"
        case .medium: return "中圖 (長邊 4096px)"
        case .small: return "小圖 (長邊 2048px)"
        case .custom(let px): return "自訂 (長邊 \(px)px)"
        }
    }

    public var maxLongEdge: Int? {
        switch self {
        case .large: return nil
        case .medium: return 4096
        case .small: return 2048
        case .custom(let px): return max(256, px)
        }
    }
}

public struct ExportOptions: Sendable {
    public var format: ExportFormat = .hdrJPEG
    public var sizePreset: ExportSizePreset = .large
    public var jpegQuality: Double = 0.92
    public var destinationDirectory: URL

    public init(
        format: ExportFormat = .hdrJPEG,
        sizePreset: ExportSizePreset = .large,
        jpegQuality: Double = 0.92,
        destinationDirectory: URL
    ) {
        self.format = format
        self.sizePreset = sizePreset
        self.jpegQuality = min(1.0, max(0.1, jpegQuality))
        self.destinationDirectory = destinationDirectory
    }
}
