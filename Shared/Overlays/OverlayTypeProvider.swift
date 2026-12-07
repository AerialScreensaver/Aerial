//
//  OverlayTypeProvider.swift
//  Aerial
//
//  Protocol for extensible overlay types. Each provider supplies
//  its rendering view and settings editor view.
//

import SwiftUI

/// Protocol that each overlay type must implement
protocol OverlayTypeProvider {
    static var kind: OverlayKind { get }

    /// Create the overlay rendering view for the screensaver/preview
    @ViewBuilder static func makeView(instance: OverlayInstance, state: OverlayState) -> AnyView

    /// Create the settings editor view for the overlay editor (Companion only)
    @ViewBuilder static func makeSettingsView(instance: Binding<OverlayInstance>) -> AnyView
}

/// Map weight string to SwiftUI Font.Weight
func fontWeight(from name: String) -> Font.Weight {
    switch name {
    case "ultraLight": return .ultraLight
    case "thin": return .thin
    case "light": return .light
    case "regular": return .regular
    case "medium": return .medium
    case "semibold": return .semibold
    case "bold": return .bold
    case "heavy": return .heavy
    case "black": return .black
    default: return .medium
    }
}

/// Helper to build a font from an OverlayInstance's fontName/fontSize/fontWeight
func overlayFont(for instance: OverlayInstance) -> Font {
    let weight = fontWeight(from: instance.fontWeight)
    if instance.fontName == "system" {
        return .system(size: instance.fontSize, weight: weight)
    }
    return .custom(instance.fontName, size: instance.fontSize).weight(weight)
}

// MARK: - Shared formatters

/// Formatters for overlay text, made once per format and language and then
/// shared: overlays are redrawn every second on every display, and building
/// a formatter is the expensive part of drawing a clock. A cached formatter
/// is never changed after it is made, so everything it is built from must
/// be in its key.
///
/// The cache empties when the system locale or time zone changes. Whether
/// those notifications reach the wallpaper extension is not something we
/// rely on: entries also expire after `lifetime`, so any such change shows
/// within a minute. (Cache from the Magic Window Air fork, 2026-11; the
/// expiry is ours.)
enum OverlayFormatters {
    /// How long a formatter is reused before it is rebuilt.
    static let lifetime: TimeInterval = 60

    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (formatter: Formatter, madeAt: Date)] = [:]
        private var observers: [NSObjectProtocol] = []
        private let lifetime: TimeInterval

        init(lifetime: TimeInterval = OverlayFormatters.lifetime, observesSystemChanges: Bool = true) {
            self.lifetime = lifetime
            guard observesSystemChanges else { return }
            for name in [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange] {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: nil
                ) { [weak self] _ in self?.clear() })
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func clear() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
        }

        func shared<F: Formatter>(_ key: String, now: Date = Date(), make: () -> F) -> F {
            lock.lock()
            defer { lock.unlock() }
            if let entry = entries[key], let cached = entry.formatter as? F,
               now.timeIntervalSince(entry.madeAt) < lifetime, now >= entry.madeAt {
                return cached
            }
            let made = make()
            entries[key] = (made, now)
            return made
        }
    }

    private static let store = Store()

    /// Drops every cached formatter (also done on a locale or time zone change).
    static func clear() { store.clear() }

    static func shared<F: Formatter>(_ key: String, make: () -> F) -> F {
        store.shared(key, make: make)
    }

    /// A date formatter with a fixed pattern ("E", "HH") in `locale`.
    static func date(format: String, locale: Locale) -> DateFormatter {
        shared("date|\(format)|\(locale.identifier)") {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.dateFormat = format
            return formatter
        }
    }
}

/// The language overlay text is formatted in: the Advanced language
/// override when set, else the user's first language.
func overlayDisplayLocale() -> Locale {
    if !PrefsAdvanced.ciOverrideLanguage.isEmpty {
        return Locale(identifier: PrefsAdvanced.ciOverrideLanguage)
    }
    return Locale(identifier: Locale.preferredLanguages.first ?? "en")
}

// MARK: - Numbers

/// Numbers shown in overlays, written the way the user's region writes
/// them: "21,5°" in Germany, "85 %" in France, "%85" in Turkey. English
/// output is unchanged. (From the Magic Window Air fork, 2026-11.)
enum OverlayNumberFormat {
    /// A decimal with a fixed number of places, like `%.1f`, using the
    /// region's decimal separator. Rounding is identical to
    /// `String(format:)` and no grouping separator is added.
    static func decimal(_ value: Double, places: Int, locale: Locale = .current) -> String {
        // Passing the locale to `String(format:)` would also add grouping
        // separators ("1,234.5"), so only the separator is swapped.
        let plain = String(format: "%.\(max(0, places))f", value)
        guard let separator = locale.decimalSeparator, separator != "." else { return plain }
        return plain.replacingOccurrences(of: ".", with: separator)
    }

    /// A whole-number percentage with the region's sign placement and spacing.
    static func percent(_ value: Int, locale: Locale = .current) -> String {
        (Double(value) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }
}
