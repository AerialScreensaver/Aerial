//
//  WeatherLanguage.swift
//  Aerial
//
//  The `lang` value for OpenWeather requests. Pure, unit tested.
//  (Mapping from the Magic Window Air fork, 2026-11.)
//

import Foundation

enum WeatherLanguage {
    /// OpenWeather's `lang` codes, keyed by standard language id. Several
    /// differ from the standard (Korean is "kr", Czech "cz", Albanian "al"),
    /// so neither a stored override ("ko", "zh_CN", "pt_BR") nor a system
    /// language can be sent as is.
    static let openWeatherCodes: [String: String] = {
        var codes = Dictionary(uniqueKeysWithValues: [
            "af", "ar", "az", "bg", "ca", "da", "de", "el", "en", "eu", "fa", "fi", "fr", "gl",
            "he", "hi", "hr", "hu", "id", "it", "ja", "la", "lt", "mk", "no", "nl", "pl", "pt",
            "ro", "ru", "sv", "sk", "sl", "es", "sr", "th", "tr", "uk", "vi", "zu"
        ].map { ($0, $0) })
        codes["sq"] = "al"
        codes["cs"] = "cz"
        codes["ko"] = "kr"
        codes["pt-BR"] = "pt_br"
        codes["zh-Hans"] = "zh_cn"
        codes["zh-Hant"] = "zh_tw"
        return codes
    }()

    /// The `lang` value: the language override when one is set
    /// (`PrefsAdvanced.ciOverrideLanguage`, "" = none), otherwise the best
    /// match for the system languages, otherwise English.
    static func openWeatherCode(override stored: String, preferences: [String]) -> String {
        let override = normalized(stored)
        let wanted = override.isEmpty ? preferences : [override]
        let available = Array(openWeatherCodes.keys)
        for preference in wanted {
            if let match = Bundle.preferredLocalizations(from: available, forPreferences: [preference]).first,
               sameLanguage(match, preference),
               let code = openWeatherCodes[match] {
                return code
            }
        }
        // An override OpenWeather may still know under a code we do not map.
        return override.isEmpty ? "en" : stored
    }

    /// The picker stores "zh_CN", "zh_TW" and "pt_BR"; matching wants the
    /// script for Chinese and BCP 47 separators.
    static func normalized(_ stored: String) -> String {
        switch stored {
        case "zh_CN": return "zh-Hans"
        case "zh_TW": return "zh-Hant"
        case "pt": return "pt-PT"   // or the matcher may hand back pt-BR
        default: return stored.replacingOccurrences(of: "_", with: "-")
        }
    }

    /// `Bundle.preferredLocalizations` returns a fallback when nothing fits,
    /// so a match only counts when it is the language that was asked for.
    /// Bokmål, Nynorsk and plain Norwegian count as one: OpenWeather offers
    /// a single Norwegian.
    static func sameLanguage(_ lhs: String, _ rhs: String) -> Bool {
        func code(_ identifier: String) -> String? {
            let code = Locale(identifier: identifier).language.languageCode?.identifier
            return ["nb", "nn", "no"].contains(code ?? "") ? "no" : code
        }
        return code(lhs) != nil && code(lhs) == code(rhs)
    }
}
