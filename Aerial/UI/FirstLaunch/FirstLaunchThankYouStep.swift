//
//  FirstLaunchThankYouStep.swift
//  Aerial Companion
//
//  Final step of the wizard: heading at the top, three-paragraph body
//  on the left, and a preview on the right so the user sees what
//  they're about to land on once they hit Get Started — the popover
//  screenshot (menu-bar presentation) or the Dock icon (Dock
//  presentation, chosen on the previous step).
//

import SwiftUI

struct FirstLaunchThankYouStep: View {

    /// Written by the presentation step right before this one.
    private var isDock: Bool { Preferences.appPresentation == .dock }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "heart.fill")
                    .foregroundColor(.pink)
                Text("Thank you for installing Aerial 4 !")
            }
            .font(.system(size: 25, weight: .semibold))

            HStack(alignment: .top, spacing: 24) {
                bodyText
                    .frame(maxWidth: .infinity, alignment: .leading)

                if isDock {
                    dockPreview
                } else {
                    popoverPreview
                }
            }.padding(.top, 24)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 24)
    }

    private var bodyText: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isDock {
                Text(LocalizedStringKey("Aerial 4 is configured. Press *Get Started* to head into the app — Aerial lives in your Dock, and the Video Library is its main window. Home shows what's playing on each display; pick and control what should play from there, or launch the wallpaper mode !"))
                Text(LocalizedStringKey("I **strongly** recommend you check the settings first (Aerial menu → *Settings…*, or the gear button in the window's toolbar). While similar in many ways to the previous version, many features have been entirely rethought/adapted and will need to be adjusted again to your liking."))
                Text(LocalizedStringKey("Closing the window keeps Aerial running in the background — downloads, overlays and auto-pause keep working. While you're in the Video Library, check out the new features, including new high quality videos in 4K 240 fps !"))
            } else {
                Text(LocalizedStringKey("Aerial 4 is configured. Press *Get Started* to head into the app, it will show up in your menu bar. You can pick and control what should play directly from the menu bar, or launch the wallpaper mode from there !"))
                Text(LocalizedStringKey("I **strongly** recommend you check the settings first (bottom left of the menu). While similar in many ways to the previous version, many features have been entirely rethought/adapted and will need to be adjusted again to your liking."))
                Text(LocalizedStringKey("Then head to the Video Library to check more of the new features, including new high quality videos in 4K 240 fps !"))
            }
            Text(LocalizedStringKey("Aerial is still free and open source. If you enjoy it, check out the about box for more information on how you can support it's development."))

        }
        .font(.system(size: 15))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var popoverPreview: some View {
        Image("FirstLaunchPopoverPreview")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 240)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 2)
            .accessibilityLabel("Aerial menu bar popover preview")
    }

    /// Dock presentation: the app icon, Dock-tile sized, in place of the
    /// popover screenshot.
    private var dockPreview: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 160, height: 160)
                .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 2)
            Text("Aerial in your Dock")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .frame(width: 240)
        .accessibilityLabel("Aerial Dock icon preview")
    }
}
