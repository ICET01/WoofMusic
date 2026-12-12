//
//  AppUpdater.swift
//  Trop
//

import CryptoKit
import Foundation
import Observation
import SwiftUI
import UIKit

/// Checks `ICET01/WoofMusic` releases for encrypted OTA builds, decrypts them
/// with the user's Keychain secret key, and hands the `.ipa` to SideStore.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    struct AvailableRelease: Equatable {
        let version: String
        let build: Int
        let sha256: String
        let notes: String
        let encryptedAssetURL: URL?
        let pageURL: URL
    }

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(AvailableRelease)
        case failed(String)
    }

    enum InstallPhase: Equatable {
        case idle
        case downloading(Double)
        case decrypting
        case handedOff
        case error(String)
    }

    private(set) var status: Status = .idle
    private(set) var installPhase: InstallPhase = .idle
    private(set) var readyIPAURL: URL?
    private(set) var hasSecretKey = false

    @ObservationIgnored private let store = SecureStore(service: "com.trop.updater")
    private static let keyAccount = "otaUpdateSecretKey"
    private var lastCheck: Date?

    static let installedVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    static let installedBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/ICET01/WoofMusic/releases/latest")!
    private static let recheckInterval: TimeInterval = 3 * 60 * 60

    var availableRelease: AvailableRelease? {
        if case .available(let release) = status { return release }
        return nil
    }

    var availableVersion: String? {
        guard let release = availableRelease else { return nil }
        return "\(release.version) (#\(release.build))"
    }

    var hasUpdate: Bool { availableRelease != nil }

    var isBusy: Bool {
        if status == .checking { return true }
        switch installPhase {
        case .downloading, .decrypting: return true
        default: return false
        }
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let html_url: URL
        let body: String?
        let assets: [Asset]
    }

    private struct OTAManifest: Decodable {
        let version: String
        let build: Int
        let sha256: String
        let notes: String?
    }

    private init() {
        reloadKeyState()
    }

    func reloadKeyState() {
        let loaded = (try? store.load(for: Self.keyAccount))
            .flatMap { String(data: $0, encoding: .utf8) }
        hasSecretKey = !(loaded?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func saveSecretKey(_ rawKey: String) throws {
        let clean = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        try store.save(Data(clean.utf8), for: Self.keyAccount)
        hasSecretKey = !clean.isEmpty
    }

    func clearSecretKey() {
        try? store.delete(for: Self.keyAccount)
        hasSecretKey = false
    }

    private func loadSecretKey() -> String? {
        (try? store.load(for: Self.keyAccount))
            .flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func check(force: Bool = false) async {
        guard !isBusy else { return }
        if !force, let lastCheck, Date().timeIntervalSince(lastCheck) < Self.recheckInterval { return }
        status = .checking
        installPhase = .idle
        lastCheck = Date()

        var request = URLRequest(url: Self.latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 {
                status = .upToDate
                return
            }
            guard code == 200 else {
                status = .failed("GitHub indisponible (\(code))")
                return
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            if let manifestAsset = release.assets.first(where: { $0.name == "manifest.json" }) {
                let (mData, _) = try await URLSession.shared.data(from: manifestAsset.browser_download_url)
                let manifest = try JSONDecoder().decode(OTAManifest.self, from: mData)
                let currentBuild = Int(Self.installedBuild) ?? 0
                let isNewer = manifest.build > currentBuild
                    || AppVersion.isNewer(manifest.version, than: Self.installedVersion)
                if isNewer {
                    let encAsset = release.assets.first { $0.name == "WoofMusic.ipa.enc" }
                    status = .available(AvailableRelease(
                        version: manifest.version,
                        build: manifest.build,
                        sha256: manifest.sha256.lowercased(),
                        notes: manifest.notes ?? "",
                        encryptedAssetURL: encAsset?.browser_download_url,
                        pageURL: release.html_url
                    ))
                } else {
                    status = .upToDate
                }
            } else {
                let tag = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
                if AppVersion.isNewer(tag, than: Self.installedVersion) {
                    status = .available(AvailableRelease(
                        version: tag,
                        build: (Int(Self.installedBuild) ?? 0) + 1,
                        sha256: "",
                        notes: release.body ?? "",
                        encryptedAssetURL: nil,
                        pageURL: release.html_url
                    ))
                } else {
                    status = .upToDate
                }
            }
        } catch {
            status = .failed("Connexion impossible")
        }
    }

    func downloadAndInstall() async {
        guard let release = availableRelease else { return }
        guard let secret = loadSecretKey(), !secret.isEmpty else {
            installPhase = .error("Enregistre d'abord ta clé de sécurité.")
            return
        }
        guard let assetURL = release.encryptedAssetURL else {
            await UIApplication.shared.open(release.pageURL)
            return
        }

        installPhase = .downloading(0)
        do {
            let encryptedData = try await fetchWithProgress(from: assetURL)
            installPhase = .decrypting

            let decrypted = try await Task.detached(priority: .userInitiated) {
                let keyHash = SHA256.hash(data: Data(secret.utf8))
                let symKey = SymmetricKey(data: keyHash)
                let box = try AES.GCM.SealedBox(combined: encryptedData)
                let plain = try AES.GCM.open(box, using: symKey)
                let digest = SHA256.hash(data: plain).map { String(format: "%02x", $0) }.joined()
                return (plain, digest)
            }.value

            if !release.sha256.isEmpty, decrypted.1 != release.sha256 {
                installPhase = .error("Empreinte SHA-256 invalide.")
                return
            }

            let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("WoofOTA", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let ipaURL = outDir.appendingPathComponent("WoofMusic.ipa")
            try? FileManager.default.removeItem(at: ipaURL)
            try decrypted.0.write(to: ipaURL, options: .atomic)
            readyIPAURL = ipaURL

            let localHTTP = try await LocalLoopbackServer.shared.serve(fileURL: ipaURL)
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&+=?")
            let encoded = localHTTP.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            if let sideStoreURL = URL(string: "sidestore://install?url=\(encoded)"),
               UIApplication.shared.canOpenURL(URL(string: "sidestore://")!) {
                installPhase = .handedOff
                await UIApplication.shared.open(sideStoreURL)
            } else {
                installPhase = .handedOff
            }
        } catch is CryptoKitError {
            installPhase = .error("Clé de sécurité incorrecte (déchiffrement refusé).")
        } catch {
            installPhase = .error("Échec : \(error.localizedDescription)")
        }
    }

    private func fetchWithProgress(from url: URL) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        let expected = max(response.expectedContentLength, 1)
        var buffer = Data()
        if expected > 1 { buffer.reserveCapacity(Int(expected)) }
        var chunk = [UInt8]()
        chunk.reserveCapacity(65_536)
        var lastReported: Double = 0

        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 65_536 {
                buffer.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                let fraction = min(0.99, Double(buffer.count) / Double(expected))
                if fraction - lastReported >= 0.02 {
                    lastReported = fraction
                    installPhase = .downloading(fraction)
                }
            }
        }
        if !chunk.isEmpty { buffer.append(contentsOf: chunk) }
        installPhase = .downloading(1)
        return buffer
    }
}

/// The App section of the profile: links directly to `UpdateSettingsView`.
struct AppUpdateSection: View {
    private let updater = AppUpdater.shared
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        Section {
            LabeledContent("Version", value: "\(AppUpdater.installedVersion) (\(AppUpdater.installedBuild))")
            NavigationLink {
                UpdateSettingsView()
            } label: {
                HStack {
                    Label("Mise à jour", systemImage: "arrow.triangle.2.circlepath")
                    Spacer(minLength: 8)
                    if let release = updater.availableRelease {
                        Text("Build #\(release.build)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(settings.accentColor)
                    }
                }
            }
        } header: {
            Text("App")
        }
        .tint(settings.accentColor)
        .task { await updater.check() }
    }
}
