//
//  AppearanceSettingsView.swift
//  Trop
//
//  Created by 686udjie on 20/08/2026.
//

import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 6)

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                SettingsPickerRow("Theme Mode", icon: "sun.max", selection: $settings.themeMode)
                SettingsPickerRow("Color Ambiance", icon: "sparkles.rectangle.stack", selection: $settings.surfaceAmbiance)
            } header: {
                Text("Theme")
            } footer: {
                Text("Color Ambiance tints the interface background with your selected theme colour.")
            }

            Section {
                classicAccentGrid
                    .padding(.vertical, 4)
            } header: {
                Text("Classic Accent & Icon (24)")
            } footer: {
                Text("Changes buttons, highlights, tinted surfaces and the home-screen music note.")
            }

            Section {
                signatureIconGrid
                    .padding(.vertical, 4)
            } header: {
                Text("Signature Full-Color Icons (12)")
            } footer: {
                Text("Full-bleed coloured app icon with a white Liquid Glass note, plus matching interface theme.")
            }

            Section {
                SettingsPickerRow("Player Style", icon: "play.rectangle", selection: $settings.playerStyle)
                SettingsPickerRow("Player Background", icon: "photo", selection: $settings.playerBackgroundStyle)
            } header: {
                Text("Player")
            } footer: {
                Text("Immersive spreads the cover behind the controls. Card shows it as a square on one colour from the cover.")
            }

            Section {
                SettingsPickerRow("Library Layout", icon: "square.grid.2x2", selection: $settings.libraryLayout)
            } header: {
                Text("Library")
            }

            Section {
                SettingsPickerRow("Lyrics Alignment", icon: settings.lyricsAlignment.iconName, selection: $settings.lyricsAlignment)
            } header: {
                Text("Lyrics")
            }

            Section {
                Picker("Default Tab", selection: $settings.defaultTab) {
                    Text("Home").tag(0)
                    Text("Library").tag(1)
                    Text("Explore").tag(2)
                    Text("Search").tag(3)
                }
                Toggle(isOn: $settings.leftHandedTabBar) {
                    Label("Left-Handed Tab Bar", systemImage: "hand.point.left")
                }
            } header: {
                Text("General")
            } footer: {
                Text("Puts Search on the left, closer to your left thumb. Home, Library and Explore keep their order.")
            }
        }
        .id(settings.accentName)
        .tint(settings.accentColor)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
    }

    private var classicAccentGrid: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(AccentPreset.classic) { preset in
                Button {
                    applyAppIcon(for: preset)
                } label: {
                    ZStack {
                        Circle()
                            .fill(preset.color)
                            .frame(width: 34, height: 34)
                        if settings.accentName == preset.name {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.label)
            }
        }
    }

    private var signatureIconGrid: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(AccentPreset.signature) { preset in
                Button {
                    applyAppIcon(for: preset)
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(preset.name == "FullNoir" ? Color(white: 0.08) : preset.color)
                            .frame(width: 40, height: 40)
                            .shadow(color: preset.color.opacity(0.28), radius: 3, y: 2)

                        Image(systemName: settings.accentName == preset.name ? "checkmark" : "music.note")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.label)
            }
        }
    }

    /// Applies the selected accent and selects its bundled alternate app icon.
    private func applyAppIcon(for preset: AccentPreset) {
        settings.accentName = preset.name

        guard UIApplication.shared.supportsAlternateIcons else { return }
        let target = preset.alternateIconName
        guard UIApplication.shared.alternateIconName != target else { return }

        UIApplication.shared.setAlternateIconName(target) { error in
            if let error {
                Log.settings.error("Failed to set alternate icon '\(target ?? "nil")': \(error)")
            }
        }
    }
}
