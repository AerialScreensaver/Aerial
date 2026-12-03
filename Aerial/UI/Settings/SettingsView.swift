//
//  SettingsView.swift
//  Aerial Companion
//
//  Created by Guillaume Louel on 19/01/2026.
//

import SwiftUI

// MARK: - Settings Panel Enum

enum SettingsPanel: String, CaseIterable, Identifiable {
    case desktop = "Wallpaper"
    case screensaver = "Screensaver"
    case displays = "Displays"
    case cache = "Cache"
    case time = "Time"
    case overlays = "Overlays"
    case accessibility = "Accessibility"
    case advanced = "Advanced"
    case autoUpdates = "Auto Updates"
    case about = "About"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .desktop: return String(localized: "Wallpaper")
        case .screensaver: return String(localized: "Screensaver")
        case .displays: return String(localized: "Displays")
        case .cache: return String(localized: "Cache")
        case .time: return String(localized: "Time")
        case .overlays: return String(localized: "Overlays")
        case .accessibility: return String(localized: "Accessibility")
        case .advanced: return String(localized: "Advanced")
        case .autoUpdates: return String(localized: "Auto Updates")
        case .about: return String(localized: "About")
        }
    }

    var icon: String {
        switch self {
        case .time:
            return "clock"
        case .overlays:
            return "text.below.photo"
        case .cache:
            return "internaldrive"
        case .displays:
            return "display.2"
        case .desktop:
            return "desktopcomputer"
        case .screensaver:
            return "tv"
        case .accessibility:
            return "accessibility"
        case .autoUpdates:
            return "gearshape"
        case .advanced:
            return "wrench.and.screwdriver"
        case .about:
            return "info.circle"
        }
    }

    var description: String {
        switch self {
        case .time:
            return String(localized: "Day/Night adaptation")
        case .overlays:
            return String(localized: "Clock, weather & more")
        case .cache:
            return String(localized: "Network/Disk use")
        case .displays:
            return String(localized: "Screen layout")
        case .desktop:
            return String(localized: "Live wallpaper")
        case .screensaver:
            return String(localized: "Activation & playback")
        case .accessibility:
            return String(localized: "Shortcuts & visuals")
        case .autoUpdates:
            return String(localized: "Via Sparkle")
        case .advanced:
            return String(localized: "Settings & tweaks")
        case .about:
            return String(localized: "Help & support")
        }
    }
}

// MARK: - Sidebar Navigation Item

struct SettingsNavItem: View {
    let panel: SettingsPanel
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: panel.icon)
                .font(.system(size: 24))
                .foregroundColor(isSelected ? .aerial : .secondary)
                .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(panel.title)
                    .font(.system(size: 14, weight: .medium))

                Text(panel.description)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(isSelected ? Color.aerial.opacity(0.1) : Color.clear)
        .cornerRadius(8)
        .contentShape(Rectangle())
    }
}

// MARK: - Main Settings View

struct SettingsView: View {
    @State private var selectedPanel: SettingsPanel = .desktop
    @Environment(\.openWindow) private var openWindow

    init() {
        // Honor a deferred panel set by a caller right before
        // `SettingsWindowController.show(panel:via:)` (e.g. Home "More options…").
        _selectedPanel = State(initialValue: SettingsWindowController.pendingInitialPanel ?? .desktop)
        SettingsWindowController.pendingInitialPanel = nil
    }

    var body: some View {
        NavigationSplitView {
            // Sidebar
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)

                ForEach(SettingsPanel.allCases) { panel in
                    SettingsNavItem(panel: panel, isSelected: selectedPanel == panel)
                        .onTapGesture {
                            selectedPanel = panel
                        }
                        .padding(.horizontal, 8)
                }

                Spacer()
            }
            .frame(minWidth: 200, maxWidth: 220)
            .background(Color(NSColor.windowBackgroundColor))
            // The sidebar-toggle item is added to the sidebar column's
            // toolbar slot — `.toolbar(removing:)` only takes effect
            // when applied to that column, not the NavigationSplitView
            // root.
            .toolbar(removing: .sidebarToggle)
        } detail: {
            // Content panel
            Group {
                switch selectedPanel {
                case .time:
                    TimeSettingsPanel()
                case .overlays:
                    OverlaysSettingsPanel()
                case .cache:
                    CacheSettingsPanel()
                case .displays:
                    DisplaysSettingsPanel()
                case .desktop:
                    DesktopSettingsPanel()
                case .screensaver:
                    ScreensaverSettingsPanel()
                case .accessibility:
                    AccessibilityPanel()
                case .autoUpdates:
                    AutoUpdatesPanel()
                case .advanced:
                    AdvancedSettingsPanel()
                case .about:
                    AboutSettingsPanel()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Real `ToolbarItem` is required to engage SwiftUI's
            // unified-window-chrome path on the detail column —
            // empty / 1×1 placeholders aren't enough; AppKit falls
            // back to the legacy layout (separate titlebar, traffic
            // lights above the sidebar instead of overlaid on it).
            //
            // The leading `.principal` Spacer pushes the
            // `.primaryAction` item to the trailing (right) edge —
            // without it, a lone `.primaryAction` falls back to the
            // leading slot on macOS once the title is removed.
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Spacer()
                }
                // Mirrors the Settings button in the Video Library
                // toolbar — quick jump between the two windows.
                ToolbarItem(placement: .primaryAction) {
                    Button(action: {
                        VideoBrowserWindowController.show(via: openWindow)
                    }) {
                        Label("Video Library", systemImage: "film.stack")
                    }
                    .labelStyle(.titleAndIcon)
                    .help("Open Video Library")
                    .accessibilityLabel("Open Video Library")
                }
            }
        }
        .toolbar(removing: .title)
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 950, minHeight: 700)
        .tint(.aerial)
        // Already-open window: a caller asked to jump to a specific panel.
        .onReceive(NotificationCenter.default.publisher(for: SettingsWindowController.openPanelRequest)) { note in
            if let panel = note.object as? SettingsPanel { selectedPanel = panel }
        }
    }
}

// MARK: - Preview

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView()
            .frame(width: 950, height: 700)
    }
}
