//
//  UpdateSettingsView.swift
//  Trop
//

import SwiftUI

/// Dedicated Settings screen for checking, decrypting and installing OTA updates.
struct UpdateSettingsView: View {
    private let updater = AppUpdater.shared
    @Environment(SettingsStore.self) private var settings

    @State private var keyInput = ""
    @State private var isEditingKey = false
    @State private var keyError: String?

    var body: some View {
        List {
            statusSection
            securityKeySection
        }
        .navigationTitle("Mise à jour")
        .navigationBarTitleDisplayMode(.inline)
        .tint(settings.accentColor)
        .miniPlayerTracksScroll()
        .task { await updater.check() }
    }

    private var statusSection: some View {
        Section {
            LabeledContent("Version installée", value: "\(AppUpdater.installedVersion) (Build #\(AppUpdater.installedBuild))")

            checkButton

            if let release = updater.availableRelease {
                availableCard(release)
            }

            if let readyURL = updater.readyIPAURL {
                ShareLink(item: readyURL) {
                    Label("Ouvrir / Exporter WoofMusic.ipa…", systemImage: "square.and.arrow.up")
                }
            }
        } header: {
            Text("Application")
        } footer: {
            Text(footerMessage)
        }
    }

    private var checkButton: some View {
        Button {
            Task { await updater.check(force: true) }
        } label: {
            HStack {
                Label("Rechercher les mises à jour", systemImage: "arrow.triangle.2.circlepath")
                Spacer(minLength: 8)
                switch updater.status {
                case .checking:
                    ProgressView()
                case .upToDate:
                    Text("À jour")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                case .failed(let msg):
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                default:
                    EmptyView()
                }
            }
        }
        .disabled(updater.isBusy)
    }

    @ViewBuilder
    private func availableCard(_ release: AppUpdater.AvailableRelease) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Build #\(release.build) disponible", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(settings.accentColor)
                Spacer()
                Text("v\(release.version)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if !release.notes.isEmpty {
                Text(release.notes)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            switch updater.installPhase {
            case .downloading(let fraction):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: fraction)
                    Text("Téléchargement chiffré… \(Int(fraction * 100)) %")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .decrypting:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Déchiffrement AES-256 et vérification…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .handedOff:
                Text("Transmis à SideStore. Si SideStore ne s'ouvre pas, utilise « Ouvrir / Exporter » ci-dessous.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .error(let err):
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            case .idle:
                EmptyView()
            }

            Button {
                Task { await updater.downloadAndInstall() }
            } label: {
                Label(
                    updater.hasSecretKey ? "Télécharger et mettre à jour" : "Clé requise ci-dessous",
                    systemImage: "arrow.down.circle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!updater.hasSecretKey || updater.isBusy)
        }
        .padding(.vertical, 4)
    }

    private var securityKeySection: some View {
        Section {
            if updater.hasSecretKey && !isEditingKey {
                HStack {
                    Label("Clé enregistrée (Trousseau iOS)", systemImage: "lock.shield.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Modifier") {
                        keyInput = ""
                        isEditingKey = true
                    }
                    .font(.footnote)
                }
                Button("Supprimer la clé", role: .destructive) {
                    updater.clearSecretKey()
                }
            } else {
                SecureField("Coller la clé de sécurité…", text: $keyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if let keyError {
                    Text(keyError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    Button("Enregistrer la clé") {
                        saveKey()
                    }
                    .fontWeight(.semibold)
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if updater.hasSecretKey {
                        Spacer()
                        Button("Annuler", role: .cancel) {
                            isEditingKey = false
                            keyError = nil
                        }
                    }
                }
            }
        } header: {
            Text("Clé de sécurité")
        } footer: {
            Text("Déchiffre localement les mises à jour privées compilées sur ton dépôt GitHub.")
        }
    }

    private var footerMessage: String {
        "Télécharge, déchiffre et envoie automatiquement la mise à jour à SideStore sur l'iPhone (VPN actif requis dans SideStore)."
    }

    private func saveKey() {
        do {
            try updater.saveSecretKey(keyInput)
            keyInput = ""
            keyError = nil
            isEditingKey = false
        } catch {
            keyError = "Impossible d'enregistrer dans le Trousseau."
        }
    }
}
