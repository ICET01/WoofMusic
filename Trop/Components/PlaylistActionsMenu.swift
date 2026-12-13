//
//  PlaylistActionsMenu.swift
//  Trop
//
//  Created by 686udjie on 28/08/2026.
//

import SwiftUI
import UIKit

/// The playlist header's "⋯" button: a native pull-down menu. Edit opens
/// the Edit Playlist sheet (cover, name and sync) after the menu closes.
struct PlaylistActionsMenu<MenuLabel: View>: View {
    let playlist: PlaylistDetailInfo
    var onSync: (() -> Void)?
    /// Only playlists you own can be edited.
    var isOwned = false
    /// Shown as "Delete Playlist" for owned playlists and "Remove from Library" for saved ones.
    var onDelete: (() -> Void)?
    @ViewBuilder var label: () -> MenuLabel

    @Environment(\.dismiss) private var dismissScreen
    @State private var showEdit = false
    @State private var showAddToPlaylist = false
    @State private var showRemoveDownloads = false
    @State private var showDelete = false

    var body: some View {
        Menu {
            ControlGroup {
                Button("Edit", systemImage: "pencil") { showEdit = true }
                    .disabled(!isOwned)
                    // The compact icon row keeps the accent colour when disabled.
                    .tint(isOwned ? SettingsStore.shared.accentColor : Color.gray)
                Button("Sync", systemImage: "arrow.triangle.2.circlepath") { onSync?() }
                    .disabled(onSync == nil)
                if let url = URL.playlistShareURL(id: playlist.playlistId) {
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                } else if !shareLinksPayload.isEmpty {
                    ShareLink(item: shareLinksPayload) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .controlGroupStyle(.compactMenu)

            Section {
                SongsMenuActions(songs: playlist.songs)
                Button("Ajouter tout à une playlist", systemImage: "text.badge.plus") {
                    showAddToPlaylist = true
                }
                if !shareLinksPayload.isEmpty {
                    ShareLink(item: shareLinksPayload) {
                        Label("Partager tous les liens", systemImage: "square.and.arrow.up")
                    }
                    Button("Copier tous les liens YouTube", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = shareLinksPayload
                        Haptics.success()
                    }
                }
                Button("Générer paroles IA (tous les sons)", systemImage: "waveform.and.magnifyingglass") {
                    generateAllLyrics()
                }
                Button("Remove Downloads", systemImage: "trash", role: .destructive) {
                    showRemoveDownloads = true
                }
                .tint(.red)
            }
            .disabled(playlist.songs.isEmpty)

            if onDelete != nil {
                Section {
                    Button(isOwned ? "Delete Playlist" : "Remove from Library", systemImage: "trash", role: .destructive) {
                        showDelete = true
                    }
                    .tint(.red)
                }
            }
        } label: {
            label()
        }
        .menuOrder(.fixed)
        .bouncesOnTap()
        .sheet(isPresented: $showEdit) {
            PlaylistEditSheet(playlist: playlist, onSaved: { onSync?() }, onUploaded: { dismissScreen() })
        }
        .sheet(isPresented: $showAddToPlaylist) {
            AddSongToPlaylistSheet(songs: playlist.songs)
        }
        .destructiveConfirm(
            "Remove Downloads?",
            isPresented: $showRemoveDownloads,
            message: Text("Remove offline copies of this playlist’s songs from your device? The playlist stays in your library."),
            confirmTitle: "Remove Downloads",
            onConfirm: deleteAllDownloads
        )
        .destructiveConfirm(
            isOwned ? "Delete Playlist?" : "Remove from Library?",
            isPresented: $showDelete,
            message: Text(isOwned
                ? "Delete \"\(playlist.title)\"? This can't be undone."
                : "Remove \"\(playlist.title)\" from your library? The playlist itself stays on YouTube Music."),
            confirmTitle: isOwned ? "Delete" : "Remove",
            onConfirm: { onDelete?() }
        )
    }

    // MARK: - Actions

    private var shareLinksPayload: String {
        let ids = playlist.songs.map(\.videoId).filter { !$0.isEmpty && !$0.hasPrefix("local:") }
        guard !ids.isEmpty else { return "" }
        var lines: [String] = []
        for start in stride(from: 0, to: ids.count, by: 50) {
            let chunk = ids[start..<min(start + 50, ids.count)].joined(separator: ",")
            lines.append("https://www.youtube.com/watch_videos?video_ids=\(chunk)")
        }
        lines.append("")
        lines.append(contentsOf: ids.map { "https://music.youtube.com/watch?v=\($0)" })
        return lines.joined(separator: "\n")
    }

    private func generateAllLyrics() {
        let targets = playlist.songs
        Task {
            for song in targets {
                await LyricsService.shared.prepareOfflineWordTimedLyrics(for: song)
            }
        }
    }

    private func deleteAllDownloads() {
        let dm = DownloadManager.shared
        for song in playlist.songs {
            Task { await dm.delete(videoId: song.videoId) }
        }
    }
}

/// Add to Queue and Download for a page's songs, shared by the playlist,
/// album and podcast "⋯" menus.
struct SongsMenuActions: View {
    let songs: [SongItem]

    var body: some View {
        Button("Add to Queue", systemImage: "text.append") {
            Haptics.success()
            NowPlaying.shared.appendToQueue(songs)
        }
        Button("Download", systemImage: "arrow.down.to.line") {
            DownloadManager.shared.download(songs: songs)
        }
    }
}
