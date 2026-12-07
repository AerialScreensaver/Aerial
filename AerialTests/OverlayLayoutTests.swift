//
//  OverlayLayoutTests.swift
//  AerialTests
//
//  Tests for OverlayLayout mutation methods — pure value type operations.
//

import Testing
import Foundation
@testable import Aerial

@Suite("Overlay Layout Mutations")
struct OverlayLayoutTests {

    private func makeInstance(
        kind: OverlayKind = .clock,
        position: OverlayPosition = .bottomLeft
    ) -> OverlayInstance {
        OverlayInstance(
            id: UUID(),
            kind: kind,
            position: position,
            fontName: "Helvetica",
            fontSize: 20,
            typeSettings: [:]
        )
    }

    // MARK: - addInstance

    @Test("addInstance adds to correct position stack")
    func addInstance() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .topRight)
        layout.addInstance(instance)

        #expect(layout.instances(at: .topRight).count == 1)
        #expect(layout.instances(at: .topRight).first?.id == instance.id)
        #expect(layout.instances(at: .bottomLeft).isEmpty)
    }

    @Test("addInstance creates stack if new position")
    func addInstanceNewPosition() {
        var layout = OverlayLayout.empty
        let i1 = makeInstance(position: .topLeft)
        let i2 = makeInstance(position: .center)
        layout.addInstance(i1)
        layout.addInstance(i2)

        #expect(layout.stacks.count == 2)
    }

    @Test("addInstance appends to existing stack")
    func addInstanceAppendsToStack() {
        var layout = OverlayLayout.empty
        let i1 = makeInstance(position: .bottomLeft)
        let i2 = makeInstance(position: .bottomLeft)
        layout.addInstance(i1)
        layout.addInstance(i2)

        let stack = layout.instances(at: .bottomLeft)
        #expect(stack.count == 2)
        #expect(stack[0].id == i1.id)
        #expect(stack[1].id == i2.id)
    }

    // MARK: - removeInstance

    @Test("removeInstance removes from stack")
    func removeInstance() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .topCenter)
        layout.addInstance(instance)

        let removed = layout.removeInstance(id: instance.id)
        #expect(removed?.id == instance.id)
        #expect(layout.instances(at: .topCenter).isEmpty)
    }

    @Test("removeInstance removes empty stack from dict")
    func removeInstanceCleansUpEmptyStack() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .topLeft)
        layout.addInstance(instance)
        layout.removeInstance(id: instance.id)

        #expect(layout.stacks[.topLeft] == nil)
    }

    @Test("removeInstance returns nil for unknown ID")
    func removeInstanceUnknown() {
        var layout = OverlayLayout.empty
        let removed = layout.removeInstance(id: UUID())
        #expect(removed == nil)
    }

    // MARK: - moveInstance

    @Test("moveInstance: source loses entry, target gains it")
    func moveInstance() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .topLeft)
        layout.addInstance(instance)

        layout.moveInstance(id: instance.id, to: .bottomRight, at: 0)

        #expect(layout.instances(at: .topLeft).isEmpty)
        #expect(layout.instances(at: .bottomRight).count == 1)
        #expect(layout.instances(at: .bottomRight).first?.position == .bottomRight)
    }

    // MARK: - insertInstance

    @Test("insertInstance respects clamped index")
    func insertInstanceClamped() {
        var layout = OverlayLayout.empty
        let i1 = makeInstance(position: .bottomCenter)
        let i2 = makeInstance(position: .bottomCenter)
        layout.addInstance(i1)

        // Insert at index 100 — should clamp to end
        layout.insertInstance(i2, at: 100)
        let stack = layout.instances(at: .bottomCenter)
        #expect(stack.count == 2)
        #expect(stack[1].id == i2.id)
    }

    @Test("insertInstance at 0 prepends")
    func insertInstanceAtZero() {
        var layout = OverlayLayout.empty
        let i1 = makeInstance(position: .topRight)
        let i2 = makeInstance(position: .topRight)
        layout.addInstance(i1)
        layout.insertInstance(i2, at: 0)

        let stack = layout.instances(at: .topRight)
        #expect(stack[0].id == i2.id)
        #expect(stack[1].id == i1.id)
    }

    @Test("insertInstance creates stack if needed")
    func insertInstanceCreatesStack() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .center)
        layout.insertInstance(instance, at: 0)

        #expect(layout.instances(at: .center).count == 1)
    }

    // MARK: - updateInstance

    @Test("updateInstance replaces in-place")
    func updateInstanceInPlace() {
        var layout = OverlayLayout.empty
        var instance = makeInstance(position: .bottomLeft)
        layout.addInstance(instance)

        instance.fontSize = 99
        layout.updateInstance(instance)

        #expect(layout.instances(at: .bottomLeft).first?.fontSize == 99)
    }

    @Test("updateInstance handles position change")
    func updateInstancePositionChange() {
        var layout = OverlayLayout.empty
        var instance = makeInstance(position: .topLeft)
        layout.addInstance(instance)

        instance.position = .bottomRight
        layout.updateInstance(instance)

        #expect(layout.instances(at: .topLeft).isEmpty)
        #expect(layout.instances(at: .bottomRight).count == 1)
    }

    // MARK: - allInstances

    @Test("allInstances returns flattened list")
    func allInstances() {
        var layout = OverlayLayout.empty
        let i1 = makeInstance(position: .topLeft)
        let i2 = makeInstance(position: .bottomRight)
        let i3 = makeInstance(position: .topLeft)
        layout.addInstance(i1)
        layout.addInstance(i2)
        layout.addInstance(i3)

        let all = layout.allInstances
        #expect(all.count == 3)
        let ids = Set(all.map { $0.id })
        #expect(ids.contains(i1.id))
        #expect(ids.contains(i2.id))
        #expect(ids.contains(i3.id))
    }

    // MARK: - instance(withID:)

    @Test("instance(withID:) finds by UUID")
    func instanceByID() {
        var layout = OverlayLayout.empty
        let instance = makeInstance(position: .center)
        layout.addInstance(instance)

        #expect(layout.instance(withID: instance.id)?.id == instance.id)
    }

    @Test("instance(withID:) returns nil for unknown")
    func instanceByIDUnknown() {
        let layout = OverlayLayout.empty
        #expect(layout.instance(withID: UUID()) == nil)
    }
}

@Suite("Overlay text rules")
struct OverlayTextRuleTests {

    @Test("A location overlay hides after ten seconds only when it is the one set to fade")
    func locationIsShown() {
        typealias T = LocationOverlayText
        // No text: nothing shows outside the preview.
        #expect(!T.isShown(isPreview: false, visible: false, fadedOut: false, fades: false))
        #expect(T.isShown(isPreview: true, visible: false, fadedOut: true, fades: true))
        // Text, ten seconds not passed: both kinds show.
        #expect(T.isShown(isPreview: false, visible: true, fadedOut: false, fades: true))
        #expect(T.isShown(isPreview: false, visible: true, fadedOut: false, fades: false))
        // Ten seconds passed: "Always" stays, "10 seconds" goes.
        #expect(T.isShown(isPreview: false, visible: true, fadedOut: true, fades: false))
        #expect(!T.isShown(isPreview: false, visible: true, fadedOut: true, fades: true))
    }

    @Test("Hide AM/PM leaves no space where the marker was")
    func hideAmPmTrims() {
        // 17:33:07 UTC.
        let date = Date(timeIntervalSince1970: 17 * 3600 + 33 * 60 + 7)
        let utc = TimeZone(identifier: "UTC")
        func clock(_ format: String, seconds: Bool, hide: Bool, _ locale: String) -> String {
            ClockOverlayText.string(date: date, format: format, showSeconds: seconds, hideAmPm: hide,
                                    locale: Locale(identifier: locale), timeZone: utc)
        }
        #expect(clock("12hours", seconds: false, hide: true, "en_US") == "5:33")
        #expect(clock("12hours", seconds: true, hide: true, "en_US") == "5:33:07")
        #expect(clock("24hours", seconds: false, hide: false, "en_US") == "17:33")
        // The marker is still there when it is not hidden.
        let shown = clock("12hours", seconds: false, hide: false, "en_US")
        #expect(shown.hasPrefix("5:33") && shown.count > 4)
        // Whatever the locale's pattern, no edge whitespace is left.
        for locale in ["en_US", "ko_KR", "ja_JP", "fr_FR", "de_DE"] {
            let text = clock("default", seconds: false, hide: true, locale)
            #expect(text == text.trimmingCharacters(in: .whitespaces), "\(locale)")
        }
    }
}

@Suite("Overlay formatters and numbers")
struct OverlayFormatterTests {

    @Test("A formatter is shared per key and rebuilt once it expires")
    func formatterCache() {
        let store = OverlayFormatters.Store(lifetime: 60, observesSystemChanges: false)
        let start = Date(timeIntervalSince1970: 1_000_000)
        var made = 0
        func formatter(_ key: String, at offset: TimeInterval) -> DateFormatter {
            store.shared(key, now: start.addingTimeInterval(offset)) { made += 1; return DateFormatter() }
        }
        let first = formatter("a", at: 0)
        #expect(formatter("a", at: 30) === first)
        #expect(made == 1)
        // Another key is another formatter.
        #expect(formatter("b", at: 30) !== first)
        #expect(made == 2)
        // Expired: rebuilt, and the new one is then shared.
        let rebuilt = formatter("a", at: 61)
        #expect(rebuilt !== first)
        #expect(formatter("a", at: 62) === rebuilt)
        #expect(made == 3)
        // The clock going backwards never keeps a formatter "from the future".
        #expect(formatter("a", at: 10) !== rebuilt)
        // Cleared: everything is rebuilt.
        store.clear()
        let before = made
        _ = formatter("b", at: 62)
        #expect(made == before + 1)
    }

    @Test("The cached clock gives the same text as a fresh formatter, call after call")
    func cachedClockIsStable() {
        let utc = TimeZone(identifier: "UTC")
        let date = Date(timeIntervalSince1970: 17 * 3600 + 33 * 60 + 7)
        func clock(_ date: Date, hide: Bool) -> String {
            ClockOverlayText.string(date: date, format: "12hours", showSeconds: true, hideAmPm: hide,
                                    locale: Locale(identifier: "en_US"), timeZone: utc)
        }
        #expect(clock(date, hide: true) == "5:33:07")
        #expect(clock(date.addingTimeInterval(1), hide: true) == "5:33:08")
        // Hide AM/PM on and off are different formatters, not one mutated in place.
        #expect(clock(date, hide: false).hasPrefix("5:33:07") && clock(date, hide: false) != "5:33:07")
        #expect(clock(date, hide: true) == "5:33:07")
    }

    @Test("Decimals and percentages follow the region")
    func regionNumbers() {
        let us = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE"), fr = Locale(identifier: "fr_FR")
        #expect(OverlayNumberFormat.decimal(21.5, places: 1, locale: us) == "21.5")
        #expect(OverlayNumberFormat.decimal(21.0, places: 1, locale: us) == "21.0")
        #expect(OverlayNumberFormat.decimal(21.5, places: 1, locale: de) == "21,5")
        #expect(OverlayNumberFormat.decimal(-3.25, places: 1, locale: de) == String(format: "%.1f", -3.25).replacingOccurrences(of: ".", with: ","))
        #expect(OverlayNumberFormat.percent(85, locale: us) == "85%")
        let french = OverlayNumberFormat.percent(85, locale: fr)
        #expect(french != "85%" && french.hasPrefix("85") && french.hasSuffix("%"))
        #expect(OverlayNumberFormat.percent(0, locale: us) == "0%")
        #expect(OverlayNumberFormat.percent(100, locale: us) == "100%")
        // English output is exactly what `String(format:)` and "\(n)%" gave.
        for value in [0, 0.04, 0.05, 1.25, 9.99, 21.5, 1234.5, -3.25] {
            for places in 0...2 {
                #expect(OverlayNumberFormat.decimal(value, places: places, locale: us) == String(format: "%.\(places)f", value))
            }
        }
        for value in [0, 7, 50, 85, 100, 125] {
            #expect(OverlayNumberFormat.percent(value, locale: us) == "\(value)%")
        }
        // No grouping separator, whatever the region uses.
        #expect(OverlayNumberFormat.decimal(1234.5, places: 1, locale: de) == "1234,5")
        // Turkey writes the sign first.
        #expect(OverlayNumberFormat.percent(85, locale: Locale(identifier: "tr_TR")) == "%85")
    }

    @Test("A new weather overlay takes the region's temperature unit")
    func weatherUnitDefault() {
        #expect(OverlayTypeDefaults.systemTemperatureDegree(locale: Locale(identifier: "en_US")) == "fahrenheit")
        #expect(OverlayTypeDefaults.systemTemperatureDegree(locale: Locale(identifier: "fr_FR")) == "celsius")
        #expect(OverlayTypeDefaults.systemTemperatureDegree(locale: Locale(identifier: "en_GB")) == "celsius")
        let degree = OverlayTypeDefaults.defaults(for: .weather).settings["degree"]?.asString
        #expect(degree == OverlayTypeDefaults.systemTemperatureDegree())
    }
}
