//
//  SmartDownloads.swift
//  Trop
//

import Foundation

/// Keeps recommended songs downloaded: radios of liked and recently played songs, up to `limit`.
/// Runs when the app opens or comes back, on Wi-Fi only.
@MainActor
final class SmartDownloads {
    static let shared = SmartDownloads()
    static let limit = 500

    private static let savedKey = "downloads.recommendedIds"
    /// Fewer than the download slots, so a song the user picks doesn't wait behind these.
    private static let atOnce = 4
    private static let freeSpaceToKeep: Int64 = 2_000_000_000

    private var run: Task<Void, Never>?

    private init() {}

    /// Every song ever downloaded here. One the user deleted stays in it, so it doesn't come back.
    private var savedIds: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.savedKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.savedKey) }
    }

    func refill() {
        guard run == nil else { return }
        run = Task {
            // Lets the app open first; the network is known by then.
            try? await Task.sleep(for: .seconds(5))
            await fill()
            run = nil
        }
    }

    func stop() { run?.cancel() }

    private func fill() async {
        guard mayDownload else { return }
        let downloaded = DownloadManager.shared.downloadedIds
        let saved = Set(savedIds)
        let missing = Self.limit - saved.intersection(downloaded).count
        guard missing > 0 else { return }
        let songs = await recommendations(missing, skipping: saved.union(downloaded))
        await inParallel(songs, limit: Self.atOnce) { await SmartDownloads.shared.save($0) }
    }

    private func save(_ song: SongItem) async {
        guard mayDownload else { return }
        await DownloadManager.shared.download(song: song, isAutomatic: true)
        if DownloadManager.shared.downloadedIds.contains(song.videoId) { savedIds.append(song.videoId) }
    }

    private var mayDownload: Bool {
        guard !Task.isCancelled, SettingsStore.shared.autoDownloadRecommended,
              DownloadManager.shared.isOnWiFi, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        let values = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return (values?.volumeAvailableCapacityForImportantUsage ?? .max) > Self.freeSpaceToKeep
    }

    private func recommendations(_ count: Int, skipping known: Set<String>) async -> [SongItem] {
        let liked = (try? await DatabaseService.shared.fetchLikedSongs()) ?? []
        let recent = (try? await DatabaseService.shared.fetchRecentSongs(days: 90, limit: 50)) ?? []
        let seeds = Set((liked + recent).map(\.id)).filter { !LocalSong.isLocal($0) }.shuffled().prefix(60)
        let options = RadioOptions(limit: 50, allowExplicit: !SettingsStore.shared.hideExplicit)
        var seen = known
        var songs: [SongItem] = []
        for seed in seeds where songs.count < count && !Task.isCancelled {
            guard let radio = try? await PersonalizationService.shared.fetchRadio(
                videoId: seed, options: options, includeAutomix: false
            ) else { continue }
            // Hour-long mixes are left out.
            songs += radio.songs.filter { $0.isAvailable && $0.duration < 900 && seen.insert($0.videoId).inserted }
        }
        return Array(songs.prefix(count))
    }
}
