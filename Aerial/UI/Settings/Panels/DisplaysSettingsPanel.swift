//
//  DisplaysSettingsPanel.swift
//  Aerial Companion
//
//  Created by Guillaume Louel on 13/02/2026.
//

import SwiftUI

struct DisplaysSettingsPanel: View {
    @State private var displayMode: DisplayMode = .allDisplays
    @State private var singleDisplayOverrideEnabled: Bool = false
    @State private var singleDisplayOverride: SingleDisplayOverride = .play
    /// Settings › Overlays "Use separate overlay layout per screen" —
    /// gates the "Use overlays from" sub-row. Re-read on every appear
    /// (panels are rebuilt on each sidebar switch).
    @State private var overlayPerScreen: Bool = false
    @State private var singleDisplayOverlayScreenUUID: String = ""
    @State private var singleDisplayOverlayScreenName: String = ""
    @State private var viewingMode: ViewingMode = .independent
    @State private var aspectMode: AspectMode = .fill
    @State private var horizontalMargin: Double = 0
    @State private var verticalMargin: Double = 0
    @State private var displayMarginsAdvanced: Bool = false
    /// "Match physical display sizes" (Spanned only) and the diagonals
    /// entered for it, in inches by display UUID.
    @State private var spannedPhysicalSize: Bool = false
    @State private var displayDiagonals: [String: Double] = [:]

    /// Per-display spanned offsets (cm), keyed by CGDirectDisplayID.
    /// Persisted as the `AdvancedMargin` JSON in
    /// `PrefsDisplays.advancedMargins` — see `writeAdvancedMargins()`.
    @State private var perDisplayOffsets: [CGDirectDisplayID: DisplayOffset] = [:]

    private struct DisplayOffset: Equatable {
        var horizontal: Double = 0
        var vertical: Double = 0
    }

    /// Row model for the per-display margin list.
    private struct AdvancedMarginRow: Identifiable {
        let id: CGDirectDisplayID
        let name: String
        let isMain: Bool
    }

    // Changing this UUID forces the DisplayView to redraw
    @State private var displayViewRefresh = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Displays")
                    .font(.system(size: 24, weight: .bold))
                    .padding(.bottom, 8)

                displayPreviewSection
                displaySettingsSection
                if viewingMode == .spanned {
                    physicalSizeSection
                    marginsSection
                }

                Spacer()
            }
            .padding(.horizontal, 24).padding(.bottom, 24).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.controlBackgroundColor))
        .onAppear { loadSettings() }
    }

    // MARK: - Display Preview

    private var displayPreviewSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                DisplayPreviewView(refreshID: displayViewRefresh) {
                    displayViewRefresh = UUID()
                    // The tick is stored by UUID; tell the extension to
                    // re-read it for the next screensaver start.
                    WallpaperControl.shared.saverDisplaysDidChange()
                }
                .frame(height: 260)

                if displayMode == .selection {
                    Text("Click on a display to enable or disable it. With none selected, the screensaver plays on every display.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } label: {
            Label("Display Arrangement", systemImage: "display.2")
                .font(Font.title3.bold())
                .padding(4)
        }
    }

    // MARK: - Display Settings

    private var displaySettingsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Screensaver plays videos on")
                            .font(.system(size: 14))
                        Spacer()
                        Picker("", selection: $displayMode) {
                            Text("All displays").tag(DisplayMode.allDisplays)
                            Text("Main display only").tag(DisplayMode.mainOnly)
                            Text("Secondary displays only").tag(DisplayMode.secondaryOnly)
                            Text("Selected displays").tag(DisplayMode.selection)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 220, alignment: .trailing)
                        .onChange(of: displayMode) { newValue in
                            PrefsDisplays.displayMode = newValue
                            noteSaverDisplaysChanged()
                        }
                    }
                    Text("The desktop wallpaper always uses every display.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                    if displayMode != .allDisplays {
                        // "Override if only one display remains": a lone
                        // display plays in every mode by the rule's own
                        // fallback; the override states that policy
                        // explicitly (Play) or flips it to black (Don't
                        // play). Applies at the next saver start.
                        HStack {
                            Toggle("Override if only one display remains", isOn: $singleDisplayOverrideEnabled)
                                .font(.system(size: 14))
                                .onChange(of: singleDisplayOverrideEnabled) { newValue in
                                    PrefsDisplays.singleDisplayOverrideEnabled = newValue
                                    noteSaverDisplaysChanged()
                                }
                            Spacer()
                            Picker("", selection: $singleDisplayOverride) {
                                Text("Play").tag(SingleDisplayOverride.play)
                                Text("Don't play").tag(SingleDisplayOverride.dontPlay)
                            }
                            .pickerStyle(.menu)
                            .frame(width: 220, alignment: .trailing)
                            .disabled(!singleDisplayOverrideEnabled)
                            .onChange(of: singleDisplayOverride) { newValue in
                                PrefsDisplays.singleDisplayOverride = newValue
                                noteSaverDisplaysChanged()
                            }
                        }
                        .padding(.top, 6)

                        if overlayPerScreen {
                            // "Use overlays from": with per-screen overlay
                            // layouts (Settings › Overlays), the lone display
                            // borrows the selected screen's layout while the
                            // override is what keeps it playing — typically
                            // the undocked external the layout was made for.
                            HStack {
                                Text("Use overlays from")
                                    .font(.system(size: 14))
                                Spacer()
                                Picker("", selection: $singleDisplayOverlayScreenUUID) {
                                    Text("This display").tag("")
                                    ForEach(overlayScreenChoices) { choice in
                                        Text(choice.name).tag(choice.uuid)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(width: 220, alignment: .trailing)
                                .onChange(of: singleDisplayOverlayScreenUUID) { newValue in
                                    PrefsDisplays.singleDisplayOverlayScreenUUID = newValue
                                    singleDisplayOverlayScreenName = overlayScreenChoices.first { $0.uuid == newValue }?.rawName ?? ""
                                    PrefsDisplays.singleDisplayOverlayScreenName = singleDisplayOverlayScreenName
                                    noteSaverDisplaysChanged()
                                }
                            }
                            .padding(.leading, 20)
                            .disabled(!singleDisplayOverrideEnabled || singleDisplayOverride == .dontPlay)
                            .opacity(singleDisplayOverrideEnabled && singleDisplayOverride == .play ? 1 : 0.5)
                        }
                    }
                }

                Divider()

                HStack {
                    Text("Viewing mode")
                        .font(.system(size: 14))
                    Spacer()
                    Picker("", selection: $viewingMode) {
                        HStack(spacing: 8) {
                            Image(systemName: "display")
                            Text("Independent")
                        }.tag(ViewingMode.independent)
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.on.rectangle")
                            Text("Cloned")
                        }.tag(ViewingMode.cloned)
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.split.2x1")
                            Text("Spanned")
                        }.tag(ViewingMode.spanned)
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.2.swap")
                            Text("Mirrored")
                        }.tag(ViewingMode.mirrored)
                    }
                    .pickerStyle(.menu)
                    .accentColor(.aerial)
                    .frame(width: 220, alignment: .trailing)
                    .onChange(of: viewingMode) { newValue in
                        PrefsDisplays.viewingMode = newValue
                        displayViewRefresh = UUID()
                        WallpaperControl.shared.displaysConfigDidChange()
                    }
                }

                Divider()

                HStack {
                    Text("Aspect")
                        .font(.system(size: 14))
                    Spacer()
                    Picker("", selection: $aspectMode) {
                        HStack(spacing: 8) {
                            Image(systemName: "aspectratio.fill")
                            Text("Fill screen")
                        }.tag(AspectMode.fill)
                        HStack(spacing: 8) {
                            Image(systemName: "aspectratio")
                            Text("Fit to screen")
                        }.tag(AspectMode.fit)
                    }
                    .pickerStyle(.menu)
                    .frame(width: 220, alignment: .trailing)
                    .onChange(of: aspectMode) { newValue in
                        PrefsDisplays.aspectMode = newValue
                        displayViewRefresh = UUID()
                        WallpaperControl.shared.displaysConfigDidChange()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } label: {
            Label("Display Settings", systemImage: "rectangle.on.rectangle")
                .font(Font.title3.bold())
                .padding(4)
        }
    }

    // MARK: - Physical display sizes

    /// Row model for the display size list.
    fileprivate struct DisplaySizeRowModel: Identifiable {
        let id: CGDirectDisplayID
        /// The key an entered size is stored under (`Screen.uuid`); empty
        /// when the display has none, and then no size can be entered.
        let uuid: String
        let name: String
        let isMain: Bool
        /// The diagonal the display reports, in inches. Nil when it has
        /// never reported one.
        let reported: Double?
    }

    private var displaySizeRows: [DisplaySizeRowModel] {
        sortedScreens.map { screen in
            DisplaySizeRowModel(id: screen.id, uuid: screen.uuid, name: displayName(for: screen), isMain: screen.isMain,
                                reported: screen.reportedDiagonalInches)
        }
    }

    private var physicalSizeSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                Toggle("Match physical display sizes", isOn: $spannedPhysicalSize)
                    .font(.system(size: 14))
                    .onChange(of: spannedPhysicalSize) { newValue in
                        guard PrefsDisplays.spannedPhysicalSize != newValue else { return }
                        PrefsDisplays.spannedPhysicalSize = newValue
                        refreshAfterMarginChange()
                    }

                Text("Shows the video at the same physical size on every display, so it lines up across displays of different sizes. It can look softer on a smaller, sharper display.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if spannedPhysicalSize {
                    Divider()

                    Text("Each display's diagonal, as it reports it. Enter the real size if a display reports a wrong one.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(displaySizeRows) { row in
                        DisplaySizeRow(row: row, entered: displayDiagonals[row.uuid]) { outcome in
                            applyDiagonal(outcome, for: row)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } label: {
            Label("Physical Size", systemImage: "ruler")
                .font(Font.title3.bold())
                .padding(4)
        }
    }

    /// Stores or clears a display's entered diagonal, then lays the
    /// arrangement out again (here and, through the settings generation,
    /// in the extension).
    private func applyDiagonal(_ outcome: DisplaySizeEntry.Outcome, for row: DisplaySizeRowModel) {
        guard !row.uuid.isEmpty else { return }
        var entries = PrefsDisplays.displayDiagonals
        switch outcome {
        case .refuse: return
        case .store(let value): entries[row.uuid] = value
        case .clear: entries[row.uuid] = nil
        }
        guard entries != PrefsDisplays.displayDiagonals else { return }
        PrefsDisplays.displayDiagonals = entries
        displayDiagonals = entries
        refreshAfterMarginChange()
    }

    // MARK: - Margins

    private var marginsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                // The advanced path bypasses the global margins entirely
                // (DisplayDetection uses the per-display offsets instead)
                // — grey them out so the UI tells the truth.
                Group {
                    HStack {
                        Text("Horizontal margin")
                            .font(.system(size: 14))
                        Spacer()
                        TextField("", value: $horizontalMargin, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .onChange(of: horizontalMargin) { newValue in
                                PrefsDisplays.horizontalMargin = newValue
                                displayViewRefresh = UUID()
                                WallpaperControl.shared.displaysConfigDidChange()
                            }
                        Text("cm")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("Vertical margin")
                            .font(.system(size: 14))
                        Spacer()
                        TextField("", value: $verticalMargin, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .onChange(of: verticalMargin) { newValue in
                                PrefsDisplays.verticalMargin = newValue
                                displayViewRefresh = UUID()
                                WallpaperControl.shared.displaysConfigDidChange()
                            }
                        Text("cm")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                    }
                }
                .disabled(displayMarginsAdvanced)
                .opacity(displayMarginsAdvanced ? 0.5 : 1)

                Divider()

                Toggle("Advanced per-display margins", isOn: $displayMarginsAdvanced)
                    .font(.system(size: 14))
                    .onChange(of: displayMarginsAdvanced) { newValue in
                        PrefsDisplays.displayMarginsAdvanced = newValue
                        if newValue {
                            // Seed entries for every connected display so
                            // the engine's gate (non-empty displays array)
                            // matches what the UI shows.
                            writeAdvancedMargins()
                        } else {
                            // Keep the stored offsets for re-enabling;
                            // the pref alone gates the advanced path.
                            refreshAfterMarginChange()
                        }
                    }

                if displayMarginsAdvanced {
                    Text("Shifts where each display's slice sits in the spanned video — use it to compensate for bezels and physical alignment. Replaces the global margins above.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(advancedMarginRows) { row in
                        HStack(spacing: 8) {
                            Text(row.isMain ? String(localized: "\(row.name) (main)") : row.name)
                                .font(.system(size: 13))
                                .lineLimit(1)
                            Spacer()
                            Text("H")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                            TextField("", value: offsetBinding(for: row.id, \.horizontal), format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 64)
                            Text("V")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                            TextField("", value: offsetBinding(for: row.id, \.vertical), format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 64)
                            Text("cm")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } label: {
            Label("Margins", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                .font(Font.title3.bold())
                .padding(4)
        }
    }

    // MARK: - Per-display margins plumbing

    /// Connected displays, reading order (left→right, ties top-first).
    private var sortedScreens: [Screen] {
        DisplayDetection.sharedInstance.screens
            .sorted {
                if $0.bottomLeftFrame.origin.x != $1.bottomLeftFrame.origin.x {
                    return $0.bottomLeftFrame.origin.x < $1.bottomLeftFrame.origin.x
                }
                return $0.bottomLeftFrame.origin.y > $1.bottomLeftFrame.origin.y
            }
    }

    private var advancedMarginRows: [AdvancedMarginRow] {
        sortedScreens
            .map { screen in
                AdvancedMarginRow(id: screen.id, name: displayName(for: screen), isMain: screen.isMain)
            }
    }

    private func displayName(for screen: Screen) -> String {
        let nsScreen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == screen.id
        }
        return nsScreen?.localizedName ?? String(localized: "Display (\(screen.width)×\(screen.height))")
    }

    private func offsetBinding(for id: CGDirectDisplayID, _ keyPath: WritableKeyPath<DisplayOffset, Double>) -> Binding<Double> {
        Binding(
            get: { perDisplayOffsets[id]?[keyPath: keyPath] ?? 0 },
            set: { newValue in
                var offset = perDisplayOffsets[id] ?? DisplayOffset()
                offset[keyPath: keyPath] = newValue
                perDisplayOffsets[id] = offset
                writeAdvancedMargins()
            }
        )
    }

    /// Rebuild + persist the AdvancedMargin JSON: one entry per connected
    /// display (identity = its global origin, what
    /// `findDisplayAdvancedMargins` matches on), keeping entries whose
    /// origin matches no live screen (a disconnected display's offsets
    /// survive until it returns).
    private func writeAdvancedMargins() {
        let detection = DisplayDetection.sharedInstance
        let live = detection.screens.map { screen -> DisplayAdvancedMargin in
            let offset = perDisplayOffsets[screen.id] ?? DisplayOffset()
            return DisplayAdvancedMargin(
                zleft: screen.bottomLeftFrame.origin.x,
                ztop: screen.bottomLeftFrame.origin.y,
                offsetleft: offset.horizontal,
                offsettop: offset.vertical
            )
        }
        let liveOrigins = detection.screens.map(\.bottomLeftFrame.origin)
        let disconnected = detection.advancedMargins.displays.filter { entry in
            !liveOrigins.contains { $0.x == entry.zleft && $0.y == entry.ztop }
        }
        detection.advancedMargins = AdvancedMargin(displays: live + disconnected)
        refreshAfterMarginChange()
    }

    /// The advanced zeroed origins are precomputed at detect time, so the
    /// arrangement preview is stale without a re-detect; the extension
    /// re-detects on its own via the settings-generation reconcile.
    private func refreshAfterMarginChange() {
        DisplayDetection.sharedInstance.detectDisplays()
        displayViewRefresh = UUID()
        WallpaperControl.shared.displaysConfigDidChange()
    }

    /// One entry of the "Use overlays from" picker.
    private struct OverlayScreenChoice: Identifiable {
        let uuid: String
        /// `localizedName` as stored with the choice (no numbering).
        let rawName: String
        /// Menu label.
        let name: String
        var id: String { uuid }
    }

    /// Screens offered by "Use overlays from": every connected screen,
    /// labelled like the Overlay Editor's picker, plus the stored choice
    /// when it is not connected — the usual case while undocked, since it
    /// IS the display the layout was made for.
    private var overlayScreenChoices: [OverlayScreenChoice] {
        let screens = NSScreen.screens
        var choices: [OverlayScreenChoice] = screens.enumerated().compactMap { index, screen in
            let uuid = screen.screenUuid
            guard !uuid.isEmpty else { return nil }
            let name = screen.localizedName
            return OverlayScreenChoice(uuid: uuid, rawName: name,
                                       name: screens.count > 1 ? "\(index + 1): \(name)" : name)
        }
        let stored = singleDisplayOverlayScreenUUID
        if !stored.isEmpty, !choices.contains(where: { $0.uuid == stored }) {
            let saved = singleDisplayOverlayScreenName.isEmpty ? String(localized: "Saved display") : singleDisplayOverlayScreenName
            choices.append(OverlayScreenChoice(uuid: stored, rawName: singleDisplayOverlayScreenName,
                                               name: String(localized: "\(saved) (not connected)")))
        }
        return choices
    }

    /// A "Screensaver plays videos on" knob changed (mode, the
    /// single-display override, or a ticked display): refresh the
    /// arrangement preview and tell the extension to re-read the file
    /// for the next saver start — a light reload on its side, never a
    /// wallpaper reconfigure.
    private func noteSaverDisplaysChanged() {
        DisplayDetection.sharedInstance.detectDisplays()
        displayViewRefresh = UUID()
        WallpaperControl.shared.saverDisplaysDidChange()
    }

    // MARK: - Load Settings

    private func loadSettings() {
        displayMode = PrefsDisplays.displayMode
        singleDisplayOverrideEnabled = PrefsDisplays.singleDisplayOverrideEnabled
        singleDisplayOverride = PrefsDisplays.singleDisplayOverride
        overlayPerScreen = OverlayConfigManager.shared.config.perScreen
        singleDisplayOverlayScreenUUID = PrefsDisplays.singleDisplayOverlayScreenUUID
        singleDisplayOverlayScreenName = PrefsDisplays.singleDisplayOverlayScreenName
        viewingMode = PrefsDisplays.viewingMode
        aspectMode = PrefsDisplays.aspectMode
        horizontalMargin = PrefsDisplays.horizontalMargin
        verticalMargin = PrefsDisplays.verticalMargin
        displayMarginsAdvanced = PrefsDisplays.displayMarginsAdvanced
        spannedPhysicalSize = PrefsDisplays.spannedPhysicalSize
        displayDiagonals = PrefsDisplays.displayDiagonals

        // Hydrate per-display offsets from the persisted JSON, matched
        // to connected screens by global origin.
        let detection = DisplayDetection.sharedInstance
        var offsets: [CGDirectDisplayID: DisplayOffset] = [:]
        for screen in detection.screens {
            if let entry = detection.findDisplayAdvancedMargins(
                posx: screen.bottomLeftFrame.origin.x,
                posy: screen.bottomLeftFrame.origin.y
            ) {
                offsets[screen.id] = DisplayOffset(
                    horizontal: Double(entry.offsetleft),
                    vertical: Double(entry.offsettop)
                )
            }
        }
        perDisplayOffsets = offsets
    }

}

// MARK: - Preview

struct DisplaysSettingsPanel_Previews: PreviewProvider {
    static var previews: some View {
        DisplaysSettingsPanel()
            .frame(width: 500, height: 700)
    }
}

// MARK: - Display size entry

/// One display's size: its name, the diagonal in the region's unit
/// (`DisplaySizeUnit`), Set, and Reset once a size has been entered.
///
/// The field is a draft: nothing is stored, and the picture does not
/// change, until Set or Return. Applied as it was typed, each digit of
/// "29" laid the wallpaper out again. The draft is text: a field bound to
/// a number hands its value over only on Return or on losing focus, so Set
/// stayed disabled while typing. (Behaviour from the Magic Window Air fork.)
private struct DisplaySizeRow: View {
    let row: DisplaysSettingsPanel.DisplaySizeRowModel
    /// The diagonal entered for this display, nil while the reported one stands.
    let entered: Double?
    let apply: (DisplaySizeEntry.Outcome) -> Void

    @State private var draft = ""
    @State private var refused = false

    private let unit = DisplaySizeUnit.current()
    /// The reported diagonal as shown, in `unit`.
    private var reported: Double? { DisplaySizeEntry.shown(inches: row.reported, unit: unit) }
    /// What the field shows when untouched, in `unit`: the entered size, or the reported one.
    private var stored: Double? { DisplaySizeEntry.shown(inches: entered, unit: unit) ?? reported }
    private var storedText: String { DisplaySizeText.text(stored) }
    private var editable: Bool { !row.uuid.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(row.isMain ? "\(row.name) (main)" : row.name)
                    .font(.system(size: 14))
                    .lineLimit(1)
                Spacer()
                if entered != nil {
                    if let reported {
                        Text("Reported: \(DisplaySizeText.text(reported)) \(unit.symbol)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Button("Reset") { apply(.clear) }
                }
                TextField("Unknown", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit(submit)
                    .disabled(!editable)
                    .accessibilityLabel("\(row.name) diagonal in \(unit.name)")
                Text(unit.symbol)
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                Button("Set", action: submit)
                    .disabled(!editable || DisplaySizeText.same(draft, stored))
            }
            if refused {
                Text("Enter a size between \(unit.accepted.lowerBound) and \(unit.accepted.upperBound) \(unit.name).")
                    .font(.system(size: 12))
                    .foregroundColor(.red)
            }
        }
        .onAppear { draft = storedText }
        .onChange(of: stored) { _ in draft = storedText; refused = false }
        .onChange(of: draft) { _ in refused = false }
    }

    /// Stores the draft. A refused size leaves the draft as typed, with its
    /// message under the row.
    private func submit() {
        guard editable else { return }
        let outcome = DisplaySizeEntry.outcome(DisplaySizeText.entry(draft), reported: reported, unit: unit)
        if case .refuse = outcome {
            refused = true
            return
        }
        apply(outcome)
        draft = storedText
    }
}

/// The unit a display's diagonal is shown and typed in. Diagonals are
/// stored in inches whatever the unit.
enum DisplaySizeUnit: Equatable {
    case inches, centimetres

    /// Centimetres where the region measures in metric, inches elsewhere
    /// (the United States, and the United Kingdom's mixed system).
    static func current(locale: Locale = .current) -> DisplaySizeUnit {
        locale.measurementSystem == .metric ? .centimetres : .inches
    }

    /// This unit per inch.
    var perInch: Double { self == .inches ? 1 : 2.54 }
    var symbol: String { self == .inches ? "in" : "cm" }
    var name: String { self == .inches ? "inches" : "centimetres" }

    /// The whole sizes accepted, in this unit: `SpannedGeometry.enteredDiagonals`
    /// (inches), rounded inwards.
    var accepted: ClosedRange<Int> {
        let inches = SpannedGeometry.enteredDiagonals
        return Int((inches.lowerBound * perInch).rounded(.up))...Int((inches.upperBound * perInch).rounded(.down))
    }
}

/// What a typed display size does. Pure, unit tested.
enum DisplaySizeEntry {
    enum Outcome: Equatable {
        /// Keep this diagonal (in inches) for the display, in place of the
        /// reported one.
        case store(Double)
        /// Back to the size the display reports.
        case clear
        /// Not a number, or outside `SpannedGeometry.enteredDiagonals`.
        case refuse
    }

    /// A diagonal in inches as the field shows it: in `unit`, to one decimal.
    static func shown(inches: Double?, unit: DisplaySizeUnit) -> Double? {
        inches.flatMap { $0.isFinite ? ($0 * unit.perInch * 10).rounded() / 10 : nil }
    }

    /// `entry` is what was typed, in `unit`; `reported` the display's
    /// reported diagonal as shown (`shown(inches:unit:)`). An empty field,
    /// or the reported size typed back, is not an entry: it clears one.
    static func outcome(_ entry: DisplaySizeText.Entry, reported: Double?, unit: DisplaySizeUnit) -> Outcome {
        switch entry {
        case .empty: return .clear
        case .notANumber: return .refuse
        case .size(let value):
            let inches = value / unit.perInch
            guard inches.isFinite, SpannedGeometry.enteredDiagonals.contains(inches) else { return .refuse }
            return value == reported ? .clear : .store(inches)
        }
    }
}

/// The text of a display's size field, to and from the diagonal in the field's unit.
/// (From the Magic Window Air fork.)
enum DisplaySizeText {
    enum Entry: Equatable { case empty, size(Double), notANumber }

    /// A diagonal as the field shows it: at most one decimal, in the Mac's number format.
    static func text(_ diagonal: Double?, locale: Locale = .current) -> String {
        diagonal.map { $0.formatted(.number.precision(.fractionLength(0...1)).grouping(.never).locale(locale)) } ?? ""
    }

    /// What was typed: nothing (the reported size again), a number, or something else.
    ///
    /// Plain digits with one point or comma are read with that mark as the decimal, whatever
    /// the Mac's format: a size never has a thousands separator, and by the format alone
    /// "29.5" on a Mac set to German was 295. Anything else goes to the format's own parser.
    static func entry(_ text: String, locale: Locale = .current) -> Entry {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .empty }
        if trimmed.wholeMatch(of: #/[0-9]+([.,][0-9]+)?/#) != nil,
           let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")) {
            return .size(value)
        }
        guard let value = try? Double(trimmed, format: .number.locale(locale)) else { return .notANumber }
        return .size(value)
    }

    /// Whether the field shows the stored size, so that Set has nothing to do.
    static func same(_ text: String, _ stored: Double?, locale: Locale = .current) -> Bool {
        switch entry(text, locale: locale) {
        case .empty: return stored == nil
        case .size(let value): return value == stored || text.trimmingCharacters(in: .whitespaces) == Self.text(stored, locale: locale)
        case .notANumber: return false
        }
    }
}
