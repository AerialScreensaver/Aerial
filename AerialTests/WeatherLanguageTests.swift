//
//  WeatherLanguageTests.swift
//  AerialTests
//
//  The OpenWeather `lang` code: several differ from the standard language
//  ids the picker stores and the system reports.
//

import Testing
import Foundation
@testable import Aerial

@Suite("Weather language code")
struct WeatherLanguageTests {

    private func code(_ stored: String, _ preferences: [String] = ["en-US"]) -> String {
        WeatherLanguage.openWeatherCode(override: stored, preferences: preferences)
    }

    @Test("Overrides stored by the picker map to OpenWeather's own codes")
    func overrides() {
        #expect(code("ko") == "kr")
        #expect(code("zh_CN") == "zh_cn")
        #expect(code("zh_TW") == "zh_tw")
        #expect(code("pt_BR") == "pt_br")
        #expect(code("pt") == "pt")
        #expect(code("fr") == "fr")
        #expect(code("he") == "he")
        #expect(code("ru") == "ru")
    }

    @Test("An override wins over the system languages")
    func overrideWins() {
        #expect(code("de", ["ko-KR", "en-US"]) == "de")
    }

    @Test("An override OpenWeather has no code for is sent as stored")
    func unknownOverride() {
        #expect(code("tl") == "tl")
    }

    @Test("No override: the system languages decide, with the non-standard codes")
    func systemLanguages() {
        #expect(code("", ["ko-KR", "en-US"]) == "kr")
        #expect(code("", ["cs-CZ"]) == "cz")
        #expect(code("", ["sq-AL"]) == "al")
        #expect(code("", ["zh-Hans-CN"]) == "zh_cn")
        #expect(code("", ["zh-Hant-TW"]) == "zh_tw")
        #expect(code("", ["pt-BR"]) == "pt_br")
        #expect(code("", ["pt-PT"]) == "pt")
        #expect(code("", ["nb-NO"]) == "no")
        #expect(code("", ["fr-CA", "en-US"]) == "fr")
    }

    @Test("A language OpenWeather lacks falls through to the next preference, then English")
    func fallback() {
        #expect(code("", ["tl-PH", "es-ES"]) == "es")
        #expect(code("", ["tl-PH"]) == "en")
        #expect(code("", []) == "en")
    }
}

@Suite("Language override → interface language")
struct UILanguageOverrideTests {
    @Test("feed-style codes become macOS language identifiers")
    func codes() {
        #expect(UILanguageOverride.appleLanguage(for: "zh_CN") == "zh-Hans")
        #expect(UILanguageOverride.appleLanguage(for: "zh_TW") == "zh-Hant")
        #expect(UILanguageOverride.appleLanguage(for: "pt_BR") == "pt-BR")
        #expect(UILanguageOverride.appleLanguage(for: "fr") == "fr")
    }

    @Test("the override comes first, the system languages stay as fallback")
    func list() {
        #expect(UILanguageOverride.languageList(override: "de", systemLanguages: ["fr-FR", "en-US"]) == ["de", "fr-FR", "en-US"])
        #expect(UILanguageOverride.languageList(override: "fr", systemLanguages: ["en-US", "fr"]) == ["fr", "en-US"])
        #expect(UILanguageOverride.languageList(override: "zh_CN", systemLanguages: []) == ["zh-Hans"])
    }
}
