//
//  LyricsService.swift
//  Trop
//
//  Created by 686udjie on 16/07/2026.
//

import Foundation

@MainActor
@Observable
final class LyricsState {
    static let shared = LyricsState()

    /// Songs with confirmed lyrics. Populated by preload/fetch.
    var availableVideoIds: Set<String> = []
    var providerName: String?
    var refreshToken: Int = 0
    /// The songs whose lyrics the AI is writing right now: their panel keeps a
    /// skeleton under the lines it has, because more are coming.
    var listeningIds: Set<String> = []
    /// The lyrics on screen have word-level timing, so karaoke can run.
    var hasWordTiming = false
    /// Bumped on each karaoke start or stop; the player's play button greets it.
    var karaokeGreeting = 0
    /// Karaoke after the last change: on plays the countdown, off the goodbye.
    var karaokeGreetingIsOn = false

    /// UserDefaults key of the karaoke toggle in the lyrics menu.
    nonisolated static let karaokeEnabledKey = "settings.lyricsKaraoke"

    private init() {}
}

actor LyricsService {
    static let shared = LyricsService()

    private var cache: [String: [LyricLine]] = [:]
    /// Songs the AI is writing lyrics for: they count as having lyrics even
    /// before the first words land.
    private var listening: Set<String> = []
    private var customs: [String: (lines: [LyricLine], providerName: String)] = [:]
    /// Nil result: no query could be built for the song (not cached as not found).
    private var inFlight: [String: Task<FetchResult?, Error>] = [:]
    /// Songs no provider had lyrics for, so reopening or preloading them skips
    /// the providers for a while. Entries expire because lyrics can be
    /// published later.
    private var notFoundUntil: [String: Date] = [:]
    private static let notFoundTTL: TimeInterval = 10 * 60

    private init() {}

    private static func customKey(_ videoId: String) -> String { "lyrics.custom.\(videoId)" }
    private static func customProviderKey(_ videoId: String) -> String { "lyrics.customProvider.\(videoId)" }

    private struct FetchResult: Sendable {
        let lines: [LyricLine]
        let providerName: String?
        let query: LyricsQuery?
    }

    func fetchLyrics(videoId: String) async throws -> [LyricLine] {
        if let known = try await knownLyrics(videoId: videoId) { return known }
        return try await fetchFresh(videoId: videoId)
    }

    /// Edited, cached or already-loading lyrics; throws for a song recently found without any.
    private func knownLyrics(videoId: String) async throws -> [LyricLine]? {
        if let custom = customEntry(for: videoId) {
            await updateAvailability(videoId: videoId, available: true, providerName: custom.providerName)
            return custom.lines
        }
        if let cached = cache[videoId] {
            await updateAvailability(videoId: videoId, available: !cached.isEmpty || listening.contains(videoId))
            return cached
        }
        if let diskCached = await WhisperLyricsEngine.shared.cachedLyrics(for: videoId) {
            // Saved line-only when AI alignment failed: estimate the words now, retry the AI in the background.
            let lines = HybridWordAligner.align(officialLines: diskCached, whisperWords: [])
            cache[videoId] = lines
            if !diskCached.contains(where: { $0.words != nil }), diskCached.contains(where: { $0.startTime != nil }) {
                alignOfficialLyricsInBackground(
                    videoId: videoId, query: nil, shown: diskCached, shownAnchorId: lines.first?.id, providerName: nil
                )
            }
            await updateAvailability(videoId: videoId, available: true, providerName: "Offline • Mot-à-mot")
            return lines
        }
        if let until = notFoundUntil[videoId], until > Date() {
            await updateAvailability(videoId: videoId, available: false)
            throw LyricsError.notFound
        }
        if let flight = inFlight[videoId] {
            guard let result = try await flight.value else { throw LyricsError.notFound }
            return HybridWordAligner.align(officialLines: result.lines, whisperWords: [])
        }
        return nil
    }

    /// Hybrid engine: fetches official lyrics from existing providers first,
    /// aligns line-only lyrics word-by-word with local WhisperKit AI, and falls
    /// back to local WhisperKit transcription when no online lyrics exist.
    private func fetchFresh(videoId: String) async throws -> [LyricLine] {
        let flight = Task<FetchResult?, Error> {
            // Loads while the providers answer, so a song without lyrics online doesn't wait for the model.
            await WhisperLyricsEngine.shared.warmUp()
            if let query = await resolveQuery(videoId: videoId) {
                if let (lines, providerName) = try? await LyricsManager.shared.fetchLyricsReturningProvider(query: query),
                   !lines.isEmpty {
                    return FetchResult(lines: lines, providerName: providerName, query: query)
                }
                // Remix / YouTube upload fallback: strip "(Veridis Project)", "[Remix]", etc. and split "ARTIST - TITLE".
                if let cleaned = Self.cleanedRemixQuery(from: query),
                   let (lines, providerName) = try? await LyricsManager.shared.fetchLyricsReturningProvider(query: cleaned),
                   !lines.isEmpty {
                    return FetchResult(lines: lines, providerName: providerName, query: cleaned)
                }
            }
            // No waiting for the AI: the words come in through `aiHeard`, piece by piece.
            let heard = await WhisperLyricsEngine.shared.start(videoId: videoId)
            return FetchResult(lines: heard, providerName: "Whisper IA", query: nil)
        }
        inFlight[videoId] = flight
        let fetched: FetchResult?
        do {
            fetched = try await flight.value
        } catch {
            inFlight.removeValue(forKey: videoId)
            if !error.isCancellation {
                await updateAvailability(videoId: videoId, available: false)
            }
            throw error
        }
        inFlight.removeValue(forKey: videoId)
        guard let result = fetched else {
            await updateAvailability(videoId: videoId, available: false)
            throw LyricsError.notFound
        }
        if result.query == nil {
            // The AI is writing them: what it has heard so far, which `aiHeard` adds to.
            let lines = cache[videoId] ?? result.lines
            cache[videoId] = lines
            await updateAvailability(videoId: videoId, available: true, providerName: result.providerName)
            return lines
        } else if result.lines.isEmpty {
            await updateAvailability(videoId: videoId, available: false)
            throw LyricsError.notFound
        } else if result.lines.contains(where: { $0.words != nil }) {
            cache[videoId] = result.lines
            await WhisperLyricsEngine.shared.saveCachedLyrics(result.lines, for: videoId)
            await updateAvailability(videoId: videoId, available: true, providerName: result.providerName)
            return result.lines
        } else {
            // Instant 1ms character-weighted word-by-word so karaoke starts immediately;
            // WhisperKit silently refines exact word timestamps in the background.
            let instantWordTimed = HybridWordAligner.align(officialLines: result.lines, whisperWords: [])
            cache[videoId] = instantWordTimed
            alignOfficialLyricsInBackground(
                videoId: videoId,
                query: result.query,
                shown: result.lines,
                shownAnchorId: instantWordTimed.first?.id,
                providerName: result.providerName
            )
            await updateAvailability(videoId: videoId, available: true, providerName: result.providerName)
            return instantWordTimed
        }
    }

    /// Cleans YouTube remix titles like "BUSHI - BATMAN (Veridis Project)" into artist="BUSHI", title="BATMAN"
    /// so online lyrics providers match instantly in ~0.3s instead of waiting for local WhisperKit.
    private static func cleanedRemixQuery(from query: LyricsQuery) -> LyricsQuery? {
        var cleaned = query.title
            .replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(remix|slowed|reverb|sped\s*up|nightcore|official|audio|video|clip|visualizer|lyrics|paroles|hq|hd|4k)\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-|–—")))
        var artist = query.artist
        if let dashRange = cleaned.range(of: " - ") {
            let left = String(cleaned[..<dashRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(cleaned[dashRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !left.isEmpty, !right.isEmpty {
                artist = left
                cleaned = right
            }
        }
        guard !cleaned.isEmpty, (cleaned != query.title || artist != query.artist) else { return nil }
        return LyricsQuery(title: cleaned, artist: artist, album: nil, duration: query.duration)
    }

    /// Bundles finalized word-by-word lyrics into a downloaded song (official word-timed
    /// provider -> official lines aligned with WhisperKit -> WhisperKit fallback).
    func prepareOfflineWordTimedLyrics(for song: SongItem) async {
        if await saveOfficialLyrics(for: song) { await finishWithAI(song.videoId) }
    }

    private static let offlineDoneKey = "lyrics.offlineDone"
    /// Songs whose saved lyrics can't get better, so a launch doesn't go through them again.
    private(set) var offlineDone = Set(UserDefaults.standard.stringArray(forKey: offlineDoneKey) ?? [])
    private var waitingForAI: [String] = []
    private var isAIRunning = false

    private func markOfflineDone(_ videoId: String) {
        guard offlineDone.insert(videoId).inserted else { return }
        UserDefaults.standard.set(Array(offlineDone), forKey: Self.offlineDoneKey)
    }

    /// The downloaded song's lyrics: official ones are saved right away and play word by word,
    /// then the AI listens to one song at a time for what is left.
    func prepareDownloaded(_ song: SongItem) async {
        guard !waitingForAI.contains(song.videoId), await saveOfficialLyrics(for: song),
              !waitingForAI.contains(song.videoId) else { return }
        waitingForAI.append(song.videoId)
        guard !isAIRunning else { return }
        isAIRunning = true
        Task(priority: .utility) {
            while !waitingForAI.isEmpty {
                let videoId = waitingForAI.removeFirst()
                while ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    try? await Task.sleep(for: .seconds(30))
                }
                // Deleted while it waited.
                guard await DownloadManager.shared.localURL(for: videoId) != nil else { continue }
                await finishWithAI(videoId)
            }
            isAIRunning = false
        }
    }

    /// The slow part: the AI times the saved official lines, or writes the lyrics when there are none.
    private func finishWithAI(_ videoId: String) async {
        do {
            if let saved = await WhisperLyricsEngine.shared.cachedLyrics(for: videoId) {
                cache[videoId] = try await WhisperLyricsEngine.shared.align(officialLines: saved, videoId: videoId, keep: true)
            } else {
                cache[videoId] = try await WhisperLyricsEngine.shared.transcribe(videoId: videoId, keep: true)
            }
            markOfflineDone(videoId)
            await MainActor.run {
                if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
            }
        } catch LyricsError.notFound {
            markOfflineDone(videoId)
        } catch {
            // No AI model or no network yet: the next launch tries again.
        }
    }

    /// The AI timed one more piece of the song: shows it, unless other lyrics were picked meanwhile.
    func aiHeard(_ lines: [LyricLine], videoId: String, areOfficial: Bool) async {
        guard customEntry(for: videoId) == nil else { return }
        if areOfficial, let shown = cache[videoId], shown.map(\.text) != lines.map(\.text) { return }
        cache[videoId] = lines
        if !areOfficial { await updateAvailability(videoId: videoId, available: true, providerName: "Whisper IA") }
        await MainActor.run {
            if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
        }
    }

    /// The AI started on this song: the panel shows a skeleton where its lines will go.
    func aiStarted(_ videoId: String) async {
        listening.insert(videoId)
        await MainActor.run { _ = LyricsState.shared.listeningIds.insert(videoId) }
    }

    /// The AI is done writing this song's lyrics, or stopped. Lyrics it left
    /// half-written are dropped, so opening the song again starts it over.
    func aiEnded(_ videoId: String, wroteLyrics: Bool, stopped: Bool) async {
        listening.remove(videoId)
        if !wroteLyrics {
            cache[videoId] = nil
            if !stopped {
                // It heard nothing at all: hold off, or the panel's own refresh
                // would send it round again, song after song.
                notFoundUntil[videoId] = Date().addingTimeInterval(Self.notFoundTTL)
                await updateAvailability(videoId: videoId, available: false)
            }
        }
        await MainActor.run {
            LyricsState.shared.listeningIds.remove(videoId)
            if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
        }
    }

    /// Word timing failed on lyrics a provider gave: the half-timed copy goes, so the
    /// next opening fetches the lines again and times them afresh. The lines stay available.
    func aiTimingFailed(_ videoId: String) async {
        if cache[videoId]?.contains(where: { $0.words != nil }) == true { cache[videoId] = nil }
    }

    /// The quick part: saves the best official lyrics. False when there is nothing left for the AI.
    private func saveOfficialLyrics(for song: SongItem) async -> Bool {
        let videoId = song.videoId
        if let existing = await WhisperLyricsEngine.shared.cachedLyrics(for: videoId) {
            let needsAI = !existing.contains(where: { $0.words != nil }) && existing.contains(where: { $0.startTime != nil })
            if !needsAI { markOfflineDone(videoId) }
            return needsAI
        }
        let artist = song.artists.map(\.name).joined(separator: ", ")
        let rawQuery = LyricsQuery(title: song.title, artist: artist, album: song.album, duration: TimeInterval(song.duration))
        let fetchedOfficial: ([LyricLine], String?, LyricsQuery)?
        if let res = try? await LyricsManager.shared.fetchLyricsReturningProvider(query: rawQuery), !res.0.isEmpty {
            fetchedOfficial = (res.0, res.1, rawQuery)
        } else if let cleanQ = Self.cleanedRemixQuery(from: rawQuery),
                  let res = try? await LyricsManager.shared.fetchLyricsReturningProvider(query: cleanQ), !res.0.isEmpty {
            fetchedOfficial = (res.0, res.1, cleanQ)
        } else {
            fetchedOfficial = nil
        }

        guard let (official, provider, query) = fetchedOfficial else { return true }
        var lines = official
        if !lines.contains(where: { $0.words != nil }),
           let wordTimed = await LyricsManager.shared.fetchWordTimed(query: query, excluding: provider) {
            lines = wordTimed.0
        }
        cache[videoId] = HybridWordAligner.align(officialLines: lines, whisperWords: [])
        await WhisperLyricsEngine.shared.saveCachedLyrics(lines, for: videoId)
        let needsAI = !lines.contains(where: { $0.words != nil }) && lines.contains(where: { $0.startTime != nil })
        if !needsAI { markOfflineDone(videoId) }
        return needsAI
    }

    /// Upgrades line-only official lyrics to word-by-word timing: first checks
    /// word-timed providers, then runs local WhisperKit forced alignment on the official text.
    private func alignOfficialLyricsInBackground(
        videoId: String,
        query: LyricsQuery?,
        shown: [LyricLine],
        shownAnchorId: UUID?,
        providerName: String?
    ) {
        let shownId = shownAnchorId ?? shown.first?.id
        Task {
            if let query, let wordTimed = await LyricsManager.shared.fetchWordTimed(query: query, excluding: providerName),
               customs[videoId] == nil, cache[videoId]?.first?.id == shownId {
                cache[videoId] = wordTimed.0
                await WhisperLyricsEngine.shared.saveCachedLyrics(wordTimed.0, for: videoId)
                await updateAvailability(videoId: videoId, available: true, providerName: wordTimed.providerName)
                await MainActor.run {
                    if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
                }
                return
            }
            guard let aligned = try? await WhisperLyricsEngine.shared.align(officialLines: shown, videoId: videoId),
                  customs[videoId] == nil, cache[videoId]?.first?.id == shownId else { return }
            cache[videoId] = aligned
            let label = providerName.map { "\($0) + IA" } ?? "IA Aligné"
            await updateAvailability(videoId: videoId, available: true, providerName: label)
            await MainActor.run {
                if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
            }
        }
    }

    // MARK: - Manual Manipulations (edit / refetch / search selection / copy)

    /// Raw text of the active lyrics for the editor.
    func editableText(videoId: String) -> String {
        if let custom = customEntry(for: videoId) {
            return LyricsParsing.serializeLines(custom.lines)
        }
        if let cached = cache[videoId] {
            return LyricsParsing.serializeLines(cached)
        }
        return ""
    }

    /// Plain text without timestamps for the clipboard.
    func plainTextForCopy(videoId: String) -> String? {
        if let custom = customEntry(for: videoId) {
            return LyricsParsing.plainText(custom.lines)
        }
        if let cached = cache[videoId] {
            return LyricsParsing.plainText(cached)
        }
        return nil
    }

    /// Stores edited or search-selected lyrics and signals the view to reload.
    func saveCustom(videoId: String, rawText: String, providerName: String?) {
        let lines = LyricsParsing.parseStoredText(rawText)
        guard !lines.isEmpty else { return }
        // Edits keep the existing provider; fresh selections pass their own.
        let provider = providerName
            ?? customs[videoId]?.providerName
            ?? UserDefaults.standard.string(forKey: Self.customProviderKey(videoId))
            ?? "Manual"
        customs[videoId] = (lines, provider)
        UserDefaults.standard.set(rawText, forKey: Self.customKey(videoId))
        UserDefaults.standard.set(provider, forKey: Self.customProviderKey(videoId))
        cache.removeValue(forKey: videoId)
        Task {
            await MainActor.run {
                LyricsState.shared.availableVideoIds.insert(videoId)
                LyricsState.shared.providerName = provider
                LyricsState.shared.refreshToken += 1
            }
        }
    }

    /// Re-fetches official lyrics + re-runs hybrid word-by-word alignment.
    func refetch(videoId: String) async {
        await WhisperLyricsEngine.shared.cancel(videoId: videoId)
        cache.removeValue(forKey: videoId)
        customs.removeValue(forKey: videoId)
        UserDefaults.standard.removeObject(forKey: Self.customKey(videoId))
        UserDefaults.standard.removeObject(forKey: Self.customProviderKey(videoId))
        notFoundUntil.removeValue(forKey: videoId)
        await WhisperLyricsEngine.shared.clearCache(for: videoId)
        func signalReload() {
            Task { await MainActor.run { LyricsState.shared.refreshToken += 1 } }
        }
        _ = try? await fetchFresh(videoId: videoId)
        signalReload()
    }

    /// Karaoke was turned on: looks for word timing for the provider lyrics
    /// on screen. A song's own copy (edited or picked) is left alone.
    func requestWordTiming(videoId: String) async {
        guard customEntry(for: videoId) == nil, let shown = cache[videoId],
              let query = await resolveQuery(videoId: videoId) else { return }
        upgradeToWordTiming(videoId: videoId, query: query, shown: shown, excluding: nil)
    }

    private static func wantsWordTiming(_ lines: [LyricLine]) -> Bool {
        UserDefaults.standard.bool(forKey: LyricsState.karaokeEnabledKey) && !lines.contains { $0.words != nil }
    }

    /// When karaoke is on and the shown lyrics are line-only, asks the other
    /// providers for a word-timed copy in the background and swaps it in, so
    /// the line-synced lyrics appear without waiting for it.
    private func upgradeToWordTiming(videoId: String, query: LyricsQuery, shown: [LyricLine], excluding providerName: String?) {
        guard Self.wantsWordTiming(shown) else { return }
        let shownId = shown.first?.id
        Task {
            guard let wordTimed = await LyricsManager.shared.fetchWordTimed(query: query, excluding: providerName),
                  // Other lyrics may have been picked or refetched meanwhile.
                  customs[videoId] == nil, cache[videoId]?.first?.id == shownId else { return }
            cache[videoId] = wordTimed.0
            await updateAvailability(videoId: videoId, available: true, providerName: wordTimed.providerName)
            await MainActor.run {
                if NowPlaying.shared.videoId == videoId { LyricsState.shared.refreshToken += 1 }
            }
        }
    }

    private func customEntry(for videoId: String) -> (lines: [LyricLine], providerName: String)? {
        if let entry = customs[videoId] { return entry }
        guard let raw = UserDefaults.standard.string(forKey: Self.customKey(videoId)) else { return nil }
        let lines = LyricsParsing.parseStoredText(raw)
        guard !lines.isEmpty else { return nil }
        let provider = UserDefaults.standard.string(forKey: Self.customProviderKey(videoId)) ?? "Manual"
        let entry = (lines, provider)
        customs[videoId] = entry
        return entry
    }

    func preload(videoId: String, upcoming: [String] = []) async {
        _ = try? await fetchLyrics(videoId: videoId)
        for id in upcoming where cache[id] == nil && customEntry(for: id) == nil {
            _ = try? await fetchLyrics(videoId: id)
        }
    }

    private func updateAvailability(videoId: String, available: Bool, providerName: String? = nil) async {
        await MainActor.run {
            if available {
                LyricsState.shared.availableVideoIds.insert(videoId)
                if NowPlaying.shared.videoId == videoId { LyricsState.shared.providerName = providerName }
            } else {
                LyricsState.shared.availableVideoIds.remove(videoId)
            }
        }
    }

    private func resolveQuery(videoId: String) async -> LyricsQuery? {
        let info = await MainActor.run {
            let np = NowPlaying.shared
            return (
                title: np.title,
                artist: np.displayArtist,
                album: np.albumTitle.isEmpty ? nil : np.albumTitle,
                duration: np.duration,
                currentId: np.videoId,
                queue: np.queueSongs
            )
        }

        let (npTitle, npArtist, npAlbum, npDuration, currentId, queue) = info

        let title: String
        let artist: String
        let album: String?
        let duration: TimeInterval

        if currentId == videoId, !npTitle.isEmpty, !npArtist.isEmpty {
            title = npTitle
            artist = npArtist
            album = npAlbum
            duration = npDuration
        } else if let song = queue.first(where: { $0.videoId == videoId }) {
            title = song.title
            artist = song.artists.map(\.name).joined(separator: ", ")
            album = song.album?.isEmpty == false ? song.album : nil
            let dur = song.duration > 0 ? song.duration : (DurationCache.get(videoId) ?? 0)
            duration = TimeInterval(dur)
        } else {
            return nil
        }

        guard !title.isEmpty, !artist.isEmpty else { return nil }
        let cleaned = cleanQuery(title: title, artist: artist, album: album)
        return LyricsQuery(
            title: cleaned.title,
            artist: cleaned.artist,
            album: cleaned.album,
            duration: duration > 0 ? duration : 0
        )
    }

    private struct CleanedQuery {
        let title: String
        let artist: String
        let album: String?
    }

    private func cleanQuery(title: String, artist: String, album: String?) -> CleanedQuery {
        let (extractedTitle, extractedArtist) = Self.extractArtistTitle(from: title, channelArtist: artist)
        let cleanedTitle = Self.cleanTitle(extractedTitle)
        let cleanedArtist = Self.cleanArtist(extractedArtist ?? artist)
        let cleanedAlbum = album.map { Self.cleanAlbum($0) }
        return CleanedQuery(title: cleanedTitle, artist: cleanedArtist, album: cleanedAlbum)
    }

    static func extractArtistTitle(from rawTitle: String, channelArtist: String) -> (title: String, artist: String?) {
        guard isChannelLike(channelArtist) else { return (rawTitle, nil) }
        let separators = [" - ", " – ", " — "]
        for sep in separators {
            if let range = rawTitle.range(of: sep) {
                let left = String(rawTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(rawTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !left.isEmpty, !right.isEmpty else { break }
                // left = real artist, right = real title
                return (right, left)
            }
        }
        return (rawTitle, nil)
    }

    private static func isChannelLike(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !lower.isEmpty else { return false }
        let channelWords = ["music", "channel", "official", "records", "record",
                           "tv", "studio", "entertainment", "4k", "中文", "古风",
                           "chinese", "ort", "ehp", "vip", "lyrics", "mv",
                           "topic", "vevo", "remix", "dj", "radio"]
        return channelWords.contains(where: { lower.contains($0) })
    }

    static func cleanTitle(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"「[^」]*」"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"『[^』]*』"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        for marker in ["|", "♪", "mv", "lyrics", "歌词", "動態", "动态", "official", "官方"] {
            if let r = s.range(of: marker, options: .caseInsensitive) {
                s = String(s[..<r.lowerBound])
                break
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanArtist(_ raw: String) -> String {
        let parts = raw
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { part -> String in
                var p = part
                if let range = p.range(of: " - ") {
                    p = String(p[..<range.lowerBound])
                }
                p = p.replacingOccurrences(of: " - Topic", with: "")
                p = p.replacingOccurrences(of: "-Topic", with: "")
                p = p.replacingOccurrences(of: "Topic", with: "")
                return p.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        return parts.joined(separator: ", ")
    }

    static func cleanAlbum(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
