import Foundation

/// Resolved effective language used for UI rendering (issue #4).
public enum ResolvedLanguage: String, Codable, Hashable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"

    public var lprojCode: String { rawValue }

    private static let zhHansLocale = Locale(identifier: ResolvedLanguage.zhHans.rawValue)
    private static let enLocale = Locale(identifier: ResolvedLanguage.en.rawValue)

    public var locale: Locale {
        switch self {
        case .zhHans: return Self.zhHansLocale
        case .en: return Self.enLocale
        }
    }
}

/// User-configurable interface language preference.
public enum AppLanguage: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    public var id: String { rawValue }

    /// Resolves to the first supported language in `preferredLanguages`, falling back to English.
    public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedLanguage {
        switch self {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            for raw in preferredLanguages {
                let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalized.hasPrefix("zh") {
                    return .zhHans
                }
                if normalized.hasPrefix("en") {
                    return .en
                }
            }
            return .en
        }
    }

    /// Value to write to `UserDefaults.standard` `"AppleLanguages"` (`nil` removes override to follow system).
    public var appleLanguagesOverride: [String]? {
        switch self {
        case .system: return nil
        case .en: return ["en"]
        case .zhHans: return ["zh-Hans"]
        }
    }

    public var displayName: String {
        switch self {
        case .system:
            return CoreL10n.string("System")
        case .zhHans:
            return CoreL10n.string("Simplified Chinese")
        case .en:
            return "English"
        }
    }
}

/// Safe localization helper for `CollabDockCore`.
///
/// Avoids SwiftPM's generated `Bundle.module` (which crashes when `.bundle` lives under
/// `CollabDock.app/Contents/Resources/` rather than the `.app` root) and supports explicit
/// per-call language selection for offscreen snapshot rendering.
public enum CoreL10n {
    private final class BundleToken {}
    private static let bundleName = "CollabDock_CollabDockCore"

    private static let overrideLock = NSLock()
    private nonisolated(unsafe) static var _overrideLanguage: ResolvedLanguage?
    private static let startupSystemLanguage: ResolvedLanguage = AppLanguage.system.resolved()

    public static var overrideLanguage: ResolvedLanguage? {
        get { overrideLock.withLock { _overrideLanguage } }
        set { overrideLock.withLock { _overrideLanguage = newValue } }
    }

    public static var currentLanguage: ResolvedLanguage {
        overrideLanguage ?? startupSystemLanguage
    }

    public static let resourceBundle: Bundle = {
        let candidates: [URL?] = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle(for: BundleToken.self).resourceURL,
            Bundle(for: BundleToken.self).bundleURL,
            Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent(),
            Bundle.main.executableURL?.deletingLastPathComponent()
        ]
        for candidate in candidates.compactMap({ $0 }) {
            let bundleURL = candidate.appendingPathComponent("\(bundleName).bundle")
            if let bundle = Bundle(url: bundleURL) {
                return bundle
            }
        }
        return Bundle.main
    }()

    /// 一次性解析并缓存可用 `.lproj` Bundle（SwiftPM 构建默认无 `.lproj`，缺失同样缓存，避免每次查找都触发文件系统查询）。
    private static let resolvedLprojBundles: [ResolvedLanguage: Bundle] = {
        var result: [ResolvedLanguage: Bundle] = [:]
        for language in [ResolvedLanguage.zhHans, .en] {
            let foundPath = resourceBundle.path(forResource: language.lprojCode, ofType: "lproj")
                ?? resourceBundle.path(forResource: language.lprojCode.lowercased(), ofType: "lproj")
            if let path = foundPath, let bundle = Bundle(path: path) {
                result[language] = bundle
            }
        }
        return result
    }()

    /// Loads translations from either a compiled `Localizable.loctable` (Xcode builds) or
    /// the raw `Localizable.xcstrings` JSON shipped by SwiftPM CLI builds.
    private static let catalogByLanguage: [ResolvedLanguage: [String: String]] = {
        var rawParsed: [String: [String: String]] = [:]
        if let url = resourceBundle.url(forResource: "Localizable", withExtension: "loctable"),
           let data = try? Data(contentsOf: url),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for (lang, rawMap) in plist {
                if let map = rawMap as? [String: String] {
                    rawParsed[lang] = map
                }
            }
        }
        if rawParsed.isEmpty,
           let url = resourceBundle.url(forResource: "Localizable", withExtension: "xcstrings"),
           let data = try? Data(contentsOf: url),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let strings = root["strings"] as? [String: Any] {
            for (entryKey, rawBody) in strings {
                guard let body = rawBody as? [String: Any],
                      let localizations = body["localizations"] as? [String: Any] else {
                    continue
                }
                for (lang, rawLoc) in localizations {
                    if let loc = rawLoc as? [String: Any],
                       let unit = loc["stringUnit"] as? [String: Any],
                       let value = unit["value"] as? String,
                       !value.isEmpty {
                        rawParsed[lang, default: [:]][entryKey] = value
                    }
                }
            }
        }
        var byLanguage: [ResolvedLanguage: [String: String]] = [:]
        for language in [ResolvedLanguage.zhHans, .en] {
            if let map = rawParsed[language.lprojCode] ?? rawParsed[language.lprojCode.lowercased()] {
                byLanguage[language] = map
            }
        }
        return byLanguage
    }()

    public static func string(_ key: String, language: ResolvedLanguage? = nil) -> String {
        let lang = language ?? currentLanguage
        if let bundle = resolvedLprojBundles[lang] {
            let value = bundle.localizedString(forKey: key, value: "\u{0000}", table: "Localizable")
            if value != "\u{0000}" {
                return value
            }
        }
        if let value = catalogByLanguage[lang]?[key] {
            return value
        }
        return resourceBundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    public static func format(_ key: String, language: ResolvedLanguage? = nil, _ args: CVarArg...) -> String {
        let lang = language ?? currentLanguage
        let template = string(key, language: lang)
        guard !args.isEmpty else { return template }
        return String(format: template, locale: lang.locale, arguments: args)
    }
}
