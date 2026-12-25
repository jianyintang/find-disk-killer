import Foundation
import FindDiskKillerCore

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case brazilianPortuguese = "pt-BR"
    case russian = "ru"

    var id: String { rawValue }

    var localeIdentifier: String {
        switch self {
        case .system: L10n.preferredLanguage.localeIdentifier
        default: rawValue
        }
    }

    var localizedName: String {
        switch self {
        case .system: L10n.text("跟随系统")
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .english: "English"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .german: "Deutsch"
        case .french: "Français"
        case .spanish: "Español"
        case .brazilianPortuguese: "Português (Brasil)"
        case .russian: "Русский"
        }
    }
}

extension SampleRange {
    var localizedTitle: String { L10n.text(rawValue) }
}

extension HistoryRetention {
    var localizedTitle: String {
        switch self {
        case .sevenDays: L10n.text("7 天")
        case .thirtyDays: L10n.text("30 天")
        case .oneYear: L10n.text("1 年")
        }
    }

    var localizedAnalysisTitle: String {
        switch self {
        case .sevenDays: L10n.text("近 7 天分析")
        case .thirtyDays: L10n.text("近 30 天分析")
        case .oneYear: L10n.text("近 1 年分析")
        }
    }
}

extension ProcessActivity {
    var localizedDisplayName: String {
        let marker = "（可能关联）"
        guard name.hasSuffix(marker) else { return name }
        return String(name.dropLast(marker.count)) + L10n.text(marker)
    }
}

enum L10n {
    static var selectedLanguage: AppLanguage {
        let rawValue = UserDefaults.standard.string(forKey: "appLanguage") ?? AppLanguage.system.rawValue
        return AppLanguage(rawValue: rawValue) ?? .system
    }

    static var preferredLanguage: AppLanguage {
        preferredLanguage(from: Locale.preferredLanguages)
    }

    static func preferredLanguage(from identifiers: [String]) -> AppLanguage {
        for identifier in identifiers {
            let tags = identifier.lowercased().split { $0 == "-" || $0 == "_" }
            guard let code = tags.first else { continue }
            switch code {
            case "zh":
                if tags.contains("hans") { return .simplifiedChinese }
                return tags.contains(where: { ["hant", "hk", "mo", "tw"].contains($0) })
                    ? .traditionalChinese : .simplifiedChinese
            case "pt": return .brazilianPortuguese
            default:
                if let language = AppLanguage(rawValue: String(code)), language != .system {
                    return language
                }
            }
        }
        return .english
    }

    static var effectiveLanguage: AppLanguage {
        let language = selectedLanguage
        return language == .system ? preferredLanguage : language
    }

    static var locale: Locale {
        Locale(identifier: effectiveLanguage.localeIdentifier)
    }

    static func text(_ key: String) -> String {
        text(key, language: effectiveLanguage)
    }

    static func text(_ key: String, language: AppLanguage) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return catalogs.text(key, language: resolvedLanguage)
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        let language = effectiveLanguage
        return String(
            format: text(key, language: language),
            locale: Locale(identifier: language.localeIdentifier),
            arguments: arguments
        )
    }

    static func format(_ key: String, arguments: [String]) -> String {
        format(key, arguments: arguments, language: effectiveLanguage)
    }

    static func format(
        _ key: String,
        arguments: [String],
        language: AppLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return String(
            format: text(key, language: resolvedLanguage),
            locale: Locale(identifier: resolvedLanguage.localeIdentifier),
            arguments: arguments.map { $0 as NSString }
        )
    }

    static func date(
        _ value: Date,
        date: Date.FormatStyle.DateStyle,
        time: Date.FormatStyle.TimeStyle,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return value.formatted(
            Date.FormatStyle(date: date, time: time)
                .locale(Locale(identifier: resolvedLanguage.localeIdentifier))
        )
    }

    static func relativeDate(_ value: Date, abbreviated: Bool = false) -> String {
        let locale = Locale(identifier: effectiveLanguage.localeIdentifier)
        if abbreviated {
            return value.formatted(
                Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated)
                    .locale(locale)
            )
        }
        return value.formatted(
            Date.RelativeFormatStyle(presentation: .named)
                .locale(locale)
        )
    }

    static func duration(
        seconds: Double,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        let style = Duration.UnitsFormatStyle(
            allowedUnits: [.hours, .minutes, .seconds],
            width: .abbreviated
        ).locale(Locale(identifier: resolvedLanguage.localeIdentifier))
        return Duration.seconds(seconds).formatted(style)
    }

    static func number(
        _ value: Int,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return value.formatted(
            IntegerFormatStyle<Int>.number.locale(
                Locale(identifier: resolvedLanguage.localeIdentifier)
            )
        )
    }

    static func number(
        _ value: UInt64,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return value.formatted(
            IntegerFormatStyle<UInt64>.number.locale(
                Locale(identifier: resolvedLanguage.localeIdentifier)
            )
        )
    }

    static func coverage(_ fraction: Double) -> String {
        if fraction > 0 && fraction < 0.01 { return "<" + percent(0.01) }
        if fraction > 0.99 && fraction < 1 { return ">" + percent(0.99) }
        return percent(fraction)
    }

    static func percent(
        _ value: Double,
        fractionDigits: Int = 0,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return value.formatted(
            FloatingPointFormatStyle<Double>.Percent.percent
                .precision(.fractionLength(fractionDigits))
                .locale(Locale(identifier: resolvedLanguage.localeIdentifier))
        )
    }

    static func decimal(
        _ value: Double,
        fractionDigits: Int,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        return value.formatted(
            FloatingPointFormatStyle<Double>.number
                .precision(.fractionLength(fractionDigits))
                .locale(Locale(identifier: resolvedLanguage.localeIdentifier))
        )
    }

    static func errorDescription(
        _ error: Error,
        language: AppLanguage = effectiveLanguage
    ) -> String {
        let resolvedLanguage = language == .system ? preferredLanguage : language
        if error is HistoryDatabaseError {
            return text("历史数据库不可用", language: resolvedLanguage)
        }
        if let description = (error as? LocalizedError)?.errorDescription,
           !description.isEmpty {
            return text(description, language: resolvedLanguage)
        }
        let cocoaError = error as NSError
        return format(
            "操作失败（%@，错误代码 %@）",
            arguments: [cocoaError.domain, String(cocoaError.code)],
            language: resolvedLanguage
        )
    }

    private static let catalogs = LocalizationCatalogs(resources: AppResourceBundle.value.resourceURL)
}

/// Xcode preserves the spelling of zh-Hans, zh-Hant and pt-BR. SwiftPM lowercases
/// the directory names. Resolve once using the actual names on disk. A request
/// for one language must never fall through to the host's preferred localization.
struct LocalizationCatalogs {
    private let bundles: [AppLanguage: Bundle]
    private static let missing = "\u{E000}"

    init(resources: URL?) {
        let directories = resources.flatMap {
            try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        } ?? []
        var result: [AppLanguage: Bundle] = [:]
        for directory in directories where directory.pathExtension == "lproj" {
            let name = directory.deletingPathExtension().lastPathComponent
            let tag = name.replacingOccurrences(of: "_", with: "-").lowercased()
            guard let language = AppLanguage.allCases.first(where: { $0.rawValue.lowercased() == tag }),
                  language != .system, result[language] == nil || name == language.rawValue,
                  let bundle = Bundle(url: directory) else { continue }
            result[language] = bundle
        }
        bundles = result
    }

    func translation(_ key: String, language: AppLanguage) -> String? {
        guard let value = bundles[language]?.localizedString(forKey: key, value: Self.missing, table: nil),
              value != Self.missing, !value.isEmpty else { return nil }
        return value
    }

    func text(_ key: String, language: AppLanguage) -> String {
        if let translated = translation(key, language: language) { return translated }
        if language == .simplifiedChinese || language == .english { return key }
        return translation(key, language: .english) ?? key
    }
}

enum AppResourceBundle {
    static var value: Bundle {
        #if SWIFT_PACKAGE
        .module
        #else
        .main
        #endif
    }
}
