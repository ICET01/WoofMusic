//
//  DownloadsMoreSheet.swift
//  Trop
//
//  Created by 686udjie on 28/08/2026.
//

import SwiftUI
import UIKit

struct DownloadsMoreSheet: View {
    let songs: [SongItem]

    @Environment(\.dismiss) private var dismiss
    @State private var showClearConfirmation = false
    @State private var showAddToPlaylist = false
    @State private var copiedFeedback = false
    @State private var batchProgress: String?

    var body: some View {
        SheetChrome {
            MenuCard {
                MenuRow(
                    icon: "list.bullet",
                    title: "Add to Queue",
                    subtitle: "Add to the end of the queue"
                ) {
                    addToQueue()
                    dismiss()
                }
                Divider()
                MenuRow(
                    icon: "text.badge.plus",
                    title: "Ajouter tout à une playlist",
                    subtitle: "Envoie tous les téléchargements dans une playlist"
                ) {
                    showAddToPlaylist = true
                }
                Divider()
                ShareLink(item: sharePayload) {
                    HStack(spacing: 14) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 24)
                            .foregroundStyle(.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Partager la playlist en liens")
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text("\(youtubeVideoIds.count) titres • lien playlist + liste complète")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
                MenuRow(
                    icon: copiedFeedback ? "checkmark" : "doc.on.doc",
                    title: copiedFeedback ? "Liens copiés !" : "Copier tous les liens YouTube",
                    subtitle: "Prêt à coller dans le chat ou l'entraîneur IA"
                ) {
                    UIPasteboard.general.string = sharePayload
                    copiedFeedback = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedFeedback = false
                    }
                }
                Divider()
                MenuRow(
                    icon: "waveform.and.magnifyingglass",
                    title: batchProgress ?? "Générer paroles IA (tous les sons)",
                    subtitle: "Prépare le mot-à-mot hors-ligne pour les anciens téléchargements"
                ) {
                    generateMissingLyrics()
                }
                Divider()
                MenuRow(
                    icon: "trash",
                    title: "Remove All Downloads",
                    subtitle: "Delete all offline tracks",
                    destructive: true
                ) {
                    showClearConfirmation = true
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            AddSongToPlaylistSheet(songs: songs)
        }
        .destructiveConfirm(
            "Remove All Downloads?",
            isPresented: $showClearConfirmation,
            message: Text("This permanently deletes all offline tracks from your device."),
            confirmTitle: "Remove All"
        ) {
            Task {
                await DownloadManager.shared.deleteAll()
                dismiss()
            }
        }
    }

    // MARK: - Actions

    private var youtubeVideoIds: [String] {
        songs.map(\.videoId).filter { !$0.isEmpty && !$0.hasPrefix("local:") }
    }

    private var sharePayload: String {
        let ids = youtubeVideoIds
        guard !ids.isEmpty else { return "" }
        var lines: [String] = []
        // YouTube supports instant shareable playlists of up to 50 video IDs per watch_videos URL.
        for start in stride(from: 0, to: ids.count, by: 50) {
            let chunk = ids[start..<min(start + 50, ids.count)].joined(separator: ",")
            lines.append("https://www.youtube.com/watch_videos?video_ids=\(chunk)")
        }
        lines.append("")
        lines.append(contentsOf: ids.map { "https://music.youtube.com/watch?v=\($0)" })
        return lines.joined(separator: "\n")
    }

    private func generateMissingLyrics() {
        guard batchProgress == nil else { return }
        let targets = songs
        Task {
            for (idx, song) in targets.enumerated() {
                await MainActor.run {
                    batchProgress = "Paroles IA : \(idx + 1)/\(targets.count)…"
                }
                await LyricsService.shared.prepareOfflineWordTimedLyrics(for: song)
            }
            await MainActor.run {
                batchProgress = "Paroles IA prêtes (\(targets.count)/\(targets.count))"
            }
            try? await Task.sleep(for: .seconds(2))
            await MainActor.run { batchProgress = nil }
        }
    }

    private func addToQueue() {
        NowPlaying.shared.appendToQueue(songs)
    }
}
