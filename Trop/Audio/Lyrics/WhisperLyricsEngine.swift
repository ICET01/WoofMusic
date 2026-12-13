//
//  WhisperLyricsEngine.swift
//  Trop
//

import AVFoundation
import CoreML
import ffmpegkit
import Foundation
import NaturalLanguage
import WhisperKit

/// Available on-device CoreML WhisperKit models.
enum WhisperAIModel: String, CaseIterable, Identifiable {
    case largeV3 = "openai_whisper-large-v3_947MB"
    case largeTurbo = "openai_whisper-large-v3-v20240930_turbo_632MB"
    case small = "openai_whisper-small_216MB"
    case base = "openai_whisper-base"

    static let defaultsKey = "settings.whisperAIModel"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .largeV3: return "Large v3 Complet (947 Mo • Max précision)"
        case .largeTurbo: return "Large v3 Turbo (632 Mo • Recommandé)"
        case .small: return "Small (216 Mo • Équilibré)"
        case .base: return "Base (145 Mo • Rapide)"
        }
    }

    static var selected: WhisperAIModel {
        let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
        return WhisperAIModel(rawValue: raw) ?? .largeTurbo
    }
}

/// On-device AI lyrics engine powered by WhisperKit.
/// - Listens in short pieces, starting with the one playing, so words come in seconds (`LyricWindows`).
/// - Aligns official line-synced lyrics to exact word-by-word timestamps via `HybridWordAligner`.
/// - Falls back to direct AI transcription when no online lyrics exist (e.g. YouTube videos).
actor WhisperLyricsEngine {
    static let shared = WhisperLyricsEngine()

    private var pipeline: WhisperKit?
    private var loadedModelName: String?
    private var loadingTask: Task<WhisperKit, Error>?
    private var jobs: [String: Task<[LyricLine], Error>] = [:]
    /// The songs in `jobs`, oldest first.
    private var order: [String] = []
    /// Songs to finish even when they aren't playing: downloads.
    private var kept: Set<String> = []
    /// A piece is being listened to.
    private var isListening = false
    private var heardSoFar: [String: [LyricLine]] = [:]

    private struct CachedWord: Codable {
        let text: String
        let startTime: TimeInterval
        let endTime: TimeInterval?
    }

    private struct CachedLine: Codable {
        let text: String
        let startTime: TimeInterval?
        let words: [CachedWord]?
    }

    private init() {}

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("WhisperLyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheFile(for videoId: String) -> URL {
        let safe = videoId.replacingOccurrences(of: "/", with: "_")
        return cacheDirectory.appendingPathComponent("\(safe).json")
    }

    func cachedLyrics(for videoId: String) -> [LyricLine]? {
        let url = cacheFile(for: videoId)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([CachedLine].self, from: data),
              !decoded.isEmpty else { return nil }
        return decoded.map { line in
            LyricLine(
                text: line.text,
                startTime: line.startTime,
                words: line.words?.map { LyricWord(text: $0.text, startTime: $0.startTime, endTime: $0.endTime) }
            )
        }
    }

    func saveCachedLyrics(_ lines: [LyricLine], for videoId: String) {
        guard !lines.isEmpty else { return }
        let payload = lines.map { line in
            CachedLine(
                text: line.text,
                startTime: line.startTime,
                words: line.words?.map { CachedWord(text: $0.text, startTime: $0.startTime, endTime: $0.endTime) }
            )
        }
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheFile(for: videoId), options: .atomic)
        }
    }

    func clearCache(for videoId: String) {
        try? FileManager.default.removeItem(at: cacheFile(for: videoId))
    }

    // MARK: - Listening

    /// Times `officialLines` word by word from the audio, then saves them.
    /// `keep`: finish even when the song isn't playing or about to play.
    func align(officialLines: [LyricLine], videoId: String, keep: Bool = false) async throws -> [LyricLine] {
        try await job(videoId, officialLines: officialLines, keep: keep).value
    }

    /// Writes the whole song's lyrics from the audio, when no online provider has them.
    func transcribe(videoId: String, keep: Bool = false) async throws -> [LyricLine] {
        if let cached = cachedLyrics(for: videoId) { return cached }
        return try await job(videoId, officialLines: nil, keep: keep).value
    }

    /// Starts writing the song's lyrics without waiting: each piece reaches
    /// `LyricsService` as it is heard. Returns what has been heard so far.
    func start(videoId: String) -> [LyricLine] {
        if let cached = cachedLyrics(for: videoId) { return cached }
        _ = job(videoId, officialLines: nil, keep: false)
        return heardSoFar[videoId] ?? []
    }

    /// Loads the AI model in the background, so a song that needs it doesn't wait for it.
    func warmUp() {
        guard pipeline == nil, loadingTask == nil else { return }
        Task(priority: .utility) { _ = try? await loadPipeline() }
    }

    /// Returns once the job has ended, so a new one can start.
    func cancel(videoId: String) async {
        guard let running = jobs[videoId] else { return }
        running.cancel()
        _ = await running.result
    }

    /// One job per song, shared by everyone who asks for it.
    private func job(_ videoId: String, officialLines: [LyricLine]?, keep: Bool) -> Task<[LyricLine], Error> {
        if keep { kept.insert(videoId) }
        if let running = jobs[videoId] { return running }
        // Only a job writing the lyrics itself shows a skeleton; timing official
        // lines leaves the panel as it is.
        let writing = officialLines == nil
        let task = Task<[LyricLine], Error> {
            // Marked as listening from inside the job, and cleared by `end`, so the
            // panel's skeleton always goes away, however fast the job ends.
            if writing { await LyricsService.shared.aiStarted(videoId) }
            do {
                let lines = try await listen(to: videoId, officialLines: officialLines)
                await end(videoId, .success(lines), writing: writing)
                return lines
            } catch {
                await end(videoId, .failure(error), writing: writing)
                throw error
            }
        }
        jobs[videoId] = task
        order.append(videoId)
        return task
    }

    private func end(_ videoId: String, _ result: Result<[LyricLine], Error>, writing: Bool) async {
        jobs[videoId] = nil
        order.removeAll { $0 == videoId }
        kept.remove(videoId)
        heardSoFar[videoId] = nil
        let written = (try? result.get())?.isEmpty == false
        // A song skipped mid-job isn't a song without lyrics: only a real failure is.
        var stopped = false
        if case .failure(let error) = result { stopped = error is CancellationError }
        if writing {
            await LyricsService.shared.aiEnded(videoId, wroteLyrics: written, stopped: stopped)
        } else if !written {
            await LyricsService.shared.aiTimingFailed(videoId)
        }
    }

    private func listen(to videoId: String, officialLines: [LyricLine]?) async throws -> [LyricLine] {
        if let officialLines, !officialLines.contains(where: { $0.startTime != nil }) { return officialLines }
        async let loading = loadPipeline()
        var audio = try await findAudio(for: videoId)
        defer { if audio.isTemporary { try? FileManager.default.removeItem(atPath: audio.source) } }
        let kit = try await loading
        var language = officialLines.flatMap { Self.language(of: $0) }
        var left = LyricWindows.needed(for: officialLines, duration: audio.duration)
        var heard: [Int: [LyricLine]] = [:]
        var lines = officialLines ?? []

        while !left.isEmpty {
            try await waitForTurn(videoId)
            defer { isListening = false }
            // Read again for each piece: a seek changes which one comes next.
            let position = await MainActor.run { NowPlaying.shared.videoId == videoId ? NowPlaying.shared.currentTime : 0 }
            guard let window = LyricWindows.next(in: left, at: position) else { break }
            left.remove(window)

            var piece = await extract(window, from: audio)
            if piece == nil, audio.isRemote {
                // The stream can't be read in pieces: get the whole file.
                audio = try await downloadAudio(of: videoId)
                piece = await extract(window, from: audio)
            }
            guard let piece else { continue }
            defer { try? FileManager.default.removeItem(at: piece) }
            let results = try await kit.transcribe(audioPath: piece.path, decodeOptions: Self.options(language: language))
            try Task.checkCancellation()
            let found = Self.lines(in: results, window: window)
            guard !found.isEmpty else { continue }
            heard[window] = found
            language = language ?? results.first?.language

            let soFar = heard.keys.sorted().flatMap { heard[$0] ?? [] }
            lines = officialLines.map {
                HybridWordAligner.align(officialLines: $0, whisperWords: soFar.flatMap { $0.words ?? [] })
            } ?? soFar
            heardSoFar[videoId] = lines
            await LyricsService.shared.aiHeard(lines, videoId: videoId, areOfficial: officialLines != nil)
        }

        guard !lines.isEmpty else { throw LyricsError.notFound }
        // Lines the AI heard nothing for keep their estimated words.
        lines = HybridWordAligner.align(officialLines: lines, whisperWords: [])
        saveCachedLyrics(lines, for: videoId)
        return lines
    }

    /// One piece at a time for the whole app: the playing song first, then the next ones, then the oldest job.
    /// Throws for a song that was skipped and isn't to be kept.
    private func waitForTurn(_ videoId: String) async throws {
        while true {
            try Task.checkCancellation()
            let wanted = await MainActor.run {
                [NowPlaying.shared.videoId].compactMap { $0 } + NowPlaying.shared.upcomingSongs(prefixLimit: 3).map(\.videoId)
            }
            guard wanted.contains(videoId) || kept.contains(videoId) else { throw CancellationError() }
            let next = wanted.first { jobs[$0] != nil } ?? order.first
            if !isListening, next == videoId {
                isListening = true
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func options(language: String?) -> DecodingOptions {
        DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0.2,
            temperatureIncrementOnFallback: 0.2,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: true,
            suppressBlank: true,
            compressionRatioThreshold: 2,
            noSpeechThreshold: 0.7
        )
    }

    /// The official lyrics' language, so the AI doesn't spend time on it for each piece.
    private static func language(of lines: [LyricLine]) -> String? {
        guard let found = NLLanguageRecognizer.dominantLanguage(for: lines.map(\.text).joined(separator: "\n")) else { return nil }
        // Apple says "nb" for Norwegian and "zh-Hans" for Chinese, Whisper "no" and "zh".
        let code = found == .norwegian ? "no" : String(found.rawValue.prefix(2))
        return Constants.languageCodes.contains(code) ? code : nil
    }

    // MARK: - Audio

    private struct Audio {
        /// A file path, or the stream's address.
        let source: String
        var isRemote = false
        var isTemporary = false
        let duration: TimeInterval
    }

    /// Seconds heard before and after a piece, so words at its edges are whole.
    private static let margin: TimeInterval = 2

    /// The piece as clean 16 kHz mono WAV, without aggressive EQ (proven +13 pts on autotune rap).
    /// Reads only that part of a stream.
    private func extract(_ window: Int, from audio: Audio) async -> URL? {
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper-raw16k-\(UUID().uuidString).wav")
        var args = ["-y", "-v", "error"]
        if audio.isRemote {
            guard let caPath = Bundle.main.path(forResource: "cacert", ofType: "pem") else { return nil }
            args += ["-rw_timeout", "10000000", "-cafile", caPath, "-headers", "User-Agent: Mozilla/5.0\r\n"]
        }
        args += [
            "-ss", "\(Self.audioStart(of: window))",
            "-t", "\(LyricWindows.length + 2 * Self.margin)",
            "-i", audio.source,
            "-vn",
            "-ar", "16000",
            "-ac", "1",
            outURL.path
        ]
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            _ = FFmpegKit.execute(withArgumentsAsync: args) { session in
                continuation.resume(returning: ReturnCode.isSuccess(session?.getReturnCode()))
            }
        }
        // Half a second at least: past the end of the song the file has only its header.
        let size = (try? outURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard ok, size > 16_000 else {
            try? FileManager.default.removeItem(at: outURL)
            return nil
        }
        return outURL
    }

    private static func audioStart(of window: Int) -> TimeInterval {
        max(0, Double(window) * LyricWindows.length - margin)
    }

    private func loadPipeline() async throws -> WhisperKit {
        let targetModel = WhisperAIModel.selected.rawValue
        if let pipeline, loadedModelName == targetModel { return pipeline }
        if let loadingTask, loadedModelName == targetModel { return try await loadingTask.value }

        pipeline = nil
        loadedModelName = targetModel
        let task = Task<WhisperKit, Error> {
            let compute = ModelComputeOptions(
                // Not the GPU: iOS refuses it while the app is in the background.
                melCompute: .cpuOnly,
                audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine
            )
            let config = WhisperKitConfig(
                model: targetModel,
                computeOptions: compute,
                verbose: false,
                // Runs the models once on load, so the first piece isn't the slow one.
                prewarm: true,
                load: true,
                download: true
            )
            return try await WhisperKit(config)
        }
        loadingTask = task
        do {
            let kit = try await task.value
            pipeline = kit
            loadingTask = nil
            return kit
        } catch {
            loadingTask = nil
            loadedModelName = nil
            throw error
        }
    }

    private func findAudio(for videoId: String) async throws -> Audio {
        if let local = await DownloadManager.shared.localURL(for: videoId) {
            return Audio(source: local.path, duration: try await Self.duration(of: local))
        }
        let listed = await MainActor.run {
            let np = NowPlaying.shared
            let length = np.queueSongs.first { $0.videoId == videoId }.map { TimeInterval($0.duration) } ?? 0
            return length > 0 || np.videoId != videoId ? length : np.duration
        }
        guard listed > 0 else { return try await downloadAudio(of: videoId) }
        let resolved = try await PlaybackManager.shared.resolve(videoId: videoId, forDownload: true)
        return Audio(source: resolved.streamUrl, isRemote: true, duration: listed)
    }

    private static func duration(of file: URL) async throws -> TimeInterval {
        try await AVURLAsset(url: file).load(.duration).seconds
    }

    private func downloadAudio(of videoId: String) async throws -> Audio {
        let resolved = try await PlaybackManager.shared.resolve(videoId: videoId, forDownload: true)
        guard let streamURL = URL(string: resolved.streamUrl) else {
            throw LyricsError.notFound
        }
        let (tempURL, _) = try await URLSession.shared.download(from: streamURL)
        let ext = resolved.mimeType.lowercased().contains("webm") ? "webm" : "m4a"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper-\(videoId)-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        do {
            // AVFoundation can't open WebM; then the listed length is all there is.
            let listed = await MainActor.run { NowPlaying.shared.videoId == videoId ? NowPlaying.shared.duration : 0 }
            let length = listed > 0 ? listed : try await Self.duration(of: dest)
            return Audio(source: dest.path, isTemporary: true, duration: length)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }

    /// The words heard in a piece, in song time. Those in its margins belong to the pieces around it.
    private static func lines(in results: [TranscriptionResult], window: Int) -> [LyricLine] {
        let offset = audioStart(of: window)
        let start = Double(window) * LyricWindows.length
        return results.flatMap(\.segments).compactMap { segment in
            let words: [LyricWord] = (segment.words ?? []).compactMap { word in
                let cleaned = clean(word.word)
                let wordStart = offset + TimeInterval(word.start)
                guard !cleaned.isEmpty, wordStart >= start, wordStart < start + LyricWindows.length else { return nil }
                return LyricWord(
                    text: (word.word.hasPrefix(" ") ? " " : "") + cleaned,
                    startTime: wordStart,
                    endTime: offset + TimeInterval(word.end)
                )
            }
            guard let first = words.first else { return nil }
            let text = words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            return LyricLine(text: text, startTime: first.startTime, words: words)
        }
    }

    private static func clean(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
