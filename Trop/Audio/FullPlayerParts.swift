//
//  FullPlayerParts.swift
//  Trop
//
//  Smaller views of the full player, each redrawing on its own.
//

import SwiftUI

/// A gradient whose colours animate, which a `LinearGradient`'s don't. It's never see-through:
/// the player's own background is clear, so the app would show.
struct PlayerGradient: View {
    let top: Color
    let bottom: Color
    /// How far down it reaches the bottom colour.
    var end: CGFloat = 1

    var body: some View {
        bottom.overlay {
            top.mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0), .init(color: .clear, location: end)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }
}

extension View {
    /// The player's small speed button, filled with the accent colour when on.
    func playerChip(isOn: Bool) -> some View {
        font(.caption2.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(isOn ? SettingsStore.shared.accentColor.opacity(0.55) : .white.opacity(0.14)))
            .overlay { Capsule().strokeBorder(isOn ? SettingsStore.shared.accentColor : .white.opacity(0.2), lineWidth: 1) }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .tapArea(outset: 8)
    }
}

final class CoverFrameBox {
    var rect: CGRect = .zero
}

/// The current lyric line under the title. Its own view so only this line,
/// not the whole player, redraws as `currentTime` ticks.
struct PlayerLyricPreview: View {
    let lines: [LyricLine]

    @Environment(SettingsStore.self) private var settings
    private let np = NowPlaying.shared

    private var activeLyricText: String? {
        guard let firstLine = lines.first else { return nil }
        let lyricTime = np.currentTime + settings.lyricsOffsetSeconds
        return lines.last { line in
            guard let startTime = line.startTime else { return false }
            return startTime <= lyricTime
        }?.text ?? firstLine.text
    }

    var body: some View {
        Group {
            if let activeLyricText {
                Text(activeLyricText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(settings.lyricsAlignment.multilineTextAlignment)
                    .frame(maxWidth: .infinity, alignment: settings.lyricsAlignment.textAlignment)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 2)
                    .accessibilityLabel("Current lyric: \(activeLyricText)")
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 33, alignment: .bottom)
        .allowsHitTesting(false)
    }
}

/// Progress bar and time labels. Its own view so only this part, not the
/// whole player, redraws as `currentTime` ticks.
struct PlayerProgressSection: View {
    /// The open dial stands in for the chip.
    let hidesChip: Bool
    let onChipTap: () -> Void

    private let player = PlayerController.shared
    private let np = NowPlaying.shared
    private let speed = PlaybackSpeed.shared
    @State private var editingProgress: Float = 0
    @State private var isEditingSlider = false

    var body: some View {
        let elapsed = isEditingSlider ? TimeInterval(editingProgress) * np.duration : np.currentTime
        let rate = speed.rate
        VStack(spacing: 6) {
            ProgressBar(
                progress: Binding(
                    get: { isEditingSlider ? editingProgress : np.progress },
                    set: { editingProgress = $0 }
                ),
                accentColor: np.dominantColors.first ?? .white,
                isPlaying: np.isPlaying,
                onEditingChanged: { editing in
                    if !editing {
                        player.seek(to: TimeInterval(editingProgress) * np.duration)
                    }
                    isEditingSlider = editing
                }
            )

            HStack {
                Text(DurationFormat.playbackTime(elapsed))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))

                Spacer()

                // Away from 1×: the time left at that speed.
                Text(rate == 1
                    ? DurationFormat.playbackTime(np.duration)
                    : "−\(DurationFormat.playbackTime(max(0, np.duration - elapsed) / rate))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            // The dial takes the chip's place while open; its header closes it.
            .overlay {
                speedChip(rate: rate)
                    .scaleEffect(hidesChip ? 0.6 : 1)
                    .opacity(hidesChip ? 0 : 1)
                    .allowsHitTesting(!hidesChip)
            }
        }
        .padding(.horizontal, 32)
    }

    /// Shows the speed and opens the dial; accent-filled away from 1×.
    private func speedChip(rate: Double) -> some View {
        let isChanged = rate != 1
        return Button {
            onChipTap()
        } label: {
            Text(PlaybackSpeed.label(rate))
                .playerChip(isOn: isChanged)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback speed, \(PlaybackSpeed.label(rate))")
        .accessibilityHint("Opens the speed dial")
    }
}

/// The full player's "⋯" menu. `.equatable()` skips the player's redraws
/// here, because a menu rebuilt while open flickers.
struct PlayerSongMenu: View, Equatable {
    let song: SongItem
    let onCollapse: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.song.videoId == rhs.song.videoId
    }

    var body: some View {
        SongActionsMenu(song: song, showsQueueActions: false, isPlayerMenu: true, onNavigate: { AppRouter.shared.presentSheet($0) }) {
            PlayerOptionsGlyph()
        }
    }
}

/// Compact Apple Music header shown above full-screen lyrics: mini cover, title/artist, like and options.
struct PlayerLyricsHeader: View {
    let isLiked: Bool
    let likeFlavor: LikeFlavor
    let onCloseLyrics: () -> Void
    let onArtistTap: () -> Void
    let onToggleLike: () -> Void

    private let np = NowPlaying.shared

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onCloseLyrics) {
                Group {
                    if let image = np.thumbnailImage {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        AsyncImageView(
                            url: np.currentSong?.thumbnailUrl ?? np.videoId.map(NowPlaying.artworkURL(for:)),
                            videoId: np.videoId
                        )
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.32), radius: 8, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return to album cover")

            VStack(alignment: .leading, spacing: 2) {
                Text(np.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Button(action: onArtistTap) {
                    Text(np.displayArtist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if let videoId = np.videoId {
                    DownloadedBadge(
                        videoId: videoId,
                        tint: AnyShapeStyle(.white.opacity(0.72)),
                        rowIconSize: 18
                    )
                    .id(videoId)
                    .padding(.trailing, 4)
                }

                PlayerLikeButton(isLiked: isLiked, flavor: likeFlavor, onToggle: onToggleLike)

                LyricsOptionsMenu {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(.white.opacity(0.14)))
                        .frame(width: 42, height: 42)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Lyrics options")
                }
            }
        }
    }
}

/// Immersive cover: 3x3 mirrored extension behind the square cover with a
/// completely seamless 4-stage progressive Gaussian blur (0% in the cover,
/// gently starting right at its contours and ramping smoothly to 100% heavy
/// Gaussian blur toward the outer edges — zero border, zero visible seam).
struct ImmersiveMirrorCover<Content: View>: View {
    let size: CGSize
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        let side = min(size.width * 0.84, size.height * 0.84)
        let mirrorDist = max(size.width - side, size.height - side) * 0.5
        let ramp20 = max(6, mirrorDist * 0.2)

        ZStack {
            // Stage 4 (20% -> 100%): balanced Gaussian blur cloud (halved from 64 -> 32).
            mirroredTiles(side: side)
                .blur(radius: 32)
                .scaleEffect(1.06)

            // Stage 3 (10% -> 20%): medium Gaussian bridge.
            mirroredTiles(side: side)
                .blur(radius: 14)
                .mask {
                    squareFeatherMask(side: side + ramp20 * 2.2, feather: max(10, ramp20 * 0.9))
                }

            // Stage 2 (0% -> 10%): gentle mirror blur right outside the contour.
            mirroredTiles(side: side)
                .blur(radius: 5)
                .mask {
                    squareFeatherMask(side: side + ramp20 * 0.9, feather: max(8, ramp20 * 0.7))
                }

            // Stage 1 (center): sharp cover dissolving invisibly into Stage 2 at its contour.
            mirroredTiles(side: side)
                .mask {
                    squareFeatherMask(side: side, feather: max(6, ramp20 * 0.55))
                }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    /// Square mask: 100% opaque across the center, smoothly feathered on all 4 edges.
    private func squareFeatherMask(side: CGFloat, feather: CGFloat) -> some View {
        Rectangle()
            .fill(Color.white)
            .frame(width: max(0, side - feather * 0.5), height: max(0, side - feather * 0.5))
            .blur(radius: feather)
    }

    private func mirroredTiles(side: CGFloat) -> some View {
        ZStack {
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: 1)
                .offset(x: -side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: 1)
                .offset(x: side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: 1, y: -1)
                .offset(y: -side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: 1, y: -1)
                .offset(y: side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: -1)
                .offset(x: -side, y: -side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: -1)
                .offset(x: side, y: -side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: -1)
                .offset(x: -side, y: side)
            artwork()
                .frame(width: side, height: side)
                .scaleEffect(x: -1, y: -1)
                .offset(x: side, y: side)
            artwork()
                .frame(width: side, height: side)
        }
    }
}
