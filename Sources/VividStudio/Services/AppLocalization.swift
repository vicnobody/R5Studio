import Foundation
import Observation

public enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case zhHant = "zh-Hant"
    case english = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhHant: return "繁體中文"
        case .english: return "English"
        }
    }
}

@MainActor
@Observable
public final class AppLanguageManager {
    public static let shared = AppLanguageManager()

    private static let storageKey = "VividStudio.AppLanguage"

    public var language: AppLanguage {
        didSet {
            if language != oldValue {
                UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
            }
        }
    }

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Self.storageKey),
           let stored = AppLanguage(rawValue: raw) {
            self.language = stored
        } else {
            self.language = .zhHant
        }
    }

    public func text(_ zh: String, _ en: String) -> String {
        switch language {
        case .zhHant: return zh
        case .english: return en
        }
    }
}

@MainActor
public func L(_ zh: String, _ en: String) -> String {
    AppLanguageManager.shared.text(zh, en)
}

public extension MasterLook {
    func localizedTitle(for language: AppLanguage) -> String {
        switch language {
        case .zhHant:
            return rawValue
        case .english:
            switch self {
            case .appleNative: return "Apple"
            case .vicStyle: return "Vic Style"
            case .vicNeuralLUT: return "Vic AI 3D LUT"
            case .natural: return "Natural"
            case .leicaClassic: return "Leica Classic"
            case .sonyCrisp: return "Sony Crisp"
            case .fujiChrome: return "Fuji Chrome"
            case .dramaticHDR: return "Dramatic HDR"
            case .blackAndWhite: return "Black & White"
            }
        }
    }

    @MainActor
    var localizedTitle: String {
        localizedTitle(for: AppLanguageManager.shared.language)
    }
}
