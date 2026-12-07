//
//  LocationOverlayProvider.swift
//  Aerial
//
//  Provider for location overlay type.
//

import SwiftUI

struct LocationOverlayProvider: OverlayTypeProvider {
    static let kind: OverlayKind = .location

    static func makeView(instance: OverlayInstance, state: OverlayState) -> AnyView {
        AnyView(LocationOverlayContent(instance: instance, state: state))
    }

    static func makeSettingsView(instance: Binding<OverlayInstance>) -> AnyView {
        AnyView(LocationSettingsContent(instance: instance))
    }
}

/// Per-overlay visibility of the shared location text. Pure, unit tested.
enum LocationOverlayText {
    /// Whether this overlay is set to "10 seconds".
    static func fades(_ instance: OverlayInstance) -> Bool {
        instance.typeSettings["time"]?.asString == "tenSeconds"
    }

    /// Whether one location overlay shows now: always in the editor's
    /// preview; otherwise while there is text, unless this overlay fades
    /// after ten seconds and they have passed.
    static func isShown(isPreview: Bool, visible: Bool, fadedOut: Bool, fades: Bool) -> Bool {
        isPreview || (visible && !(fades && fadedOut))
    }
}

private struct LocationOverlayContent: View {
    let instance: OverlayInstance
    @ObservedObject var state: OverlayState

    var body: some View {
        let text = state.locationText ?? (state.isPreview ? String(localized: "San Francisco, California") : String(localized: "Location"))

        if LocationOverlayText.isShown(isPreview: state.isPreview, visible: state.locationVisible,
                                       fadedOut: state.locationFadedOut,
                                       fades: LocationOverlayText.fades(instance)) {
            Text(text)
                .font(overlayFont(for: instance))
        }
    }
}

private struct LocationSettingsContent: View {
    @Binding var instance: OverlayInstance

    private var time: String {
        instance.typeSettings["time"]?.asString ?? "always"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Display", selection: Binding(
                get: { time },
                set: { instance.typeSettings["time"] = .string($0) }
            )) {
                Text("Always").tag("always")
                Text("10 seconds").tag("tenSeconds")
            }
        }
    }
}
