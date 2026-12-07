//
//  PrefsAdvanced.swift
//  Aerial
//
//  Created by Guillaume Louel on 23/04/2020.
//  Copyright © 2020 Guillaume Louel. All rights reserved.
//

import Foundation

/// Which overlap workaround the extension applies while diagnostic
/// badges are on (a literal manual override). `variantD`
/// (contents-swap: no AVSampleBufferDisplayLayer in the tree) is the
/// production default; `variantA` (plain AVSBDL sublayer) is the only
/// construction with an EDR/HDR path and is auto-selected off-badges
/// when the video format is HDR. Raw values are historical — 0=random,
/// 2=B and 3=C were retired 2026-07; the failable init plus the
/// `?? .variantD` fallback absorbs stale stored values.
enum OverlapWorkaround: Int {
    case variantA = 1
    case variantD = 4
}

struct PrefsAdvanced {
    // MARK: - Settings Manager

    private static let manager = ScreensaverSettingsManager.shared

    // MARK: - Advanced Settings

    // (muteSound / muteGlobalSound accessors removed 2026-07: audio is
    // now a live WallpaperControlState setting. The struct fields stay
    // in AdvancedSettings for file compatibility — its decoder is
    // non-optional.)

    static var favorOrientation: Bool {
        get { manager.getValue(forKeyPath: \.advanced.favorOrientation) }
        set { manager.setValue(newValue, forKeyPath: \.advanced.favorOrientation) }
    }

    static var debugMode: Bool {
        get { manager.getValue(forKeyPath: \.advanced.debugMode) }
        set { manager.setValue(newValue, forKeyPath: \.advanced.debugMode) }
    }

    static var ciOverrideLanguage: String {
        get { manager.getValue(forKeyPath: \.advanced.ciOverrideLanguage) }
        set { manager.setValue(newValue, forKeyPath: \.advanced.ciOverrideLanguage) }
    }

    static var newDisplayDict: [String: Bool] {
        get { manager.getValue(forKeyPath: \.advanced.newDisplayDict) }
        set { manager.setValue(newValue, forKeyPath: \.advanced.newDisplayDict) }
    }

    static var showDiagnosticBadges: Bool {
        get { manager.getValue(forKeyPath: \.advanced.showDiagnosticBadges) }
        set { manager.setValue(newValue, forKeyPath: \.advanced.showDiagnosticBadges) }
    }

    static var overlapWorkaround: OverlapWorkaround {
        get { OverlapWorkaround(rawValue: manager.getValue(forKeyPath: \.advanced.intOverlapWorkaround)) ?? .variantD }
        set { manager.setValue(newValue.rawValue, forKeyPath: \.advanced.intOverlapWorkaround) }
    }
}

/// Makes the "Language override" setting (Advanced) drive the interface
/// language of this process as well as the video descriptions.
///
/// The localization a process uses is fixed when its bundle first resolves
/// a string, so this must run at the very start of the app and of the
/// wallpaper extension; a change in Settings applies at the next launch.
enum UILanguageOverride {
    /// Records the language this code wrote, so clearing the override
    /// removes only our own value and not a per-app language the user
    /// picked in System Settings.
    private static let markerKey = "AerialUILanguageOverride"
    private static let appleLanguagesKey = "AppleLanguages"

    /// The setting stores feed-style codes ("zh_CN", "pt_BR"); macOS wants
    /// language identifiers ("zh-Hans", "pt-BR").
    static func appleLanguage(for code: String) -> String {
        switch code {
        case "zh_CN": return "zh-Hans"
        case "zh_TW": return "zh-Hant"
        default: return code.replacingOccurrences(of: "_", with: "-")
        }
    }

    /// The override first, then the user's own system languages, so a
    /// language Aerial has no translation for falls back to what the user
    /// normally sees and not straight to English.
    static func languageList(override code: String, systemLanguages: [String]) -> [String] {
        let first = appleLanguage(for: code)
        return [first] + systemLanguages.filter { $0 != first }
    }

    static func applyAtLaunch() {
        let defaults = UserDefaults.standard
        let code = PrefsAdvanced.ciOverrideLanguage
        guard !code.isEmpty else {
            if defaults.object(forKey: markerKey) != nil {
                defaults.removeObject(forKey: appleLanguagesKey)
                defaults.removeObject(forKey: markerKey)
            }
            return
        }
        let system = defaults.persistentDomain(forName: UserDefaults.globalDomain)?[appleLanguagesKey] as? [String] ?? []
        defaults.set(languageList(override: code, systemLanguages: system), forKey: appleLanguagesKey)
        defaults.set(code, forKey: markerKey)
    }
}
