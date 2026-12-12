//
//  WhisperLyricsEngine.swift
//  Trop
//

import Foundation
import WhisperKit

/// On-device AI lyrics engine powered by WhisperKit.
/// - Aligns official line-synced lyrics to exact word-by-word audio timestamps.
/// - Falls back to direct AI transcription for tracks with no online lyrics (e.g. YouTube videos).
/// - Permanently caches word-by-word lyrics on disk per `videoId` for instant offline playback.
actor WhisperLyricsEngine {
    static let shared = WhisperLyricsEngine()

    private var pipeline: WhisperKit?
    private var loadingTask: Task<WhisperKit, Error>?
    private var activeJobs: [String: Task<[LyricLine], Error>] = [:]

    private static let modelName = "openai_whisper-base"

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

    /// Runs WhisperKit on the track's audio and aligns its word timestamps onto `officialLines`.
    func align(officialLines: [LyricLine], videoId: String) async throws -> [LyricLine] {
        let jobKey = "align:\(videoId)"
        if let running = activeJobs[jobKey] {
            return try await running.value
        }

        let task = Task<[LyricLine], Error> {
            let whisperWords = try await extractWordTimings(videoId: videoId)
            let aligned = HybridWordAligner.align(officialLines: officialLines, whisperWords: whisperWords)
            saveCachedLyrics(aligned, for: videoId)
            return aligned
        }
        return try await track(jobKey: jobKey, task: task)
    }

    /// Direct WhisperKit transcription fallback when no online provider has lyrics.
    func transcribe(videoId: String) async throws -> [LyricLine] {
        if let cached = cachedLyrics(for: videoId) {
            return cached
        }
        let jobKey = "transcribe:\(videoId)"
        if let running = activeJobs[jobKey] {
            return try await running.value
        }

        let task = Task<[LyricLine], Error> {
            let results = try await runWhisper(videoId: videoId)
            let lines = Self.convert(results: results)
            guard !lines.isEmpty else { throw LyricsError.notFound }
            saveCachedLyrics(lines, for: videoId)
            return lines
        }
        return try await track(jobKey: jobKey, task: task)
    }

    private func track(jobKey: String, task: Task<[LyricLine], Error>) async throws -> [LyricLine] {
        activeJobs[jobKey] = task
        do {
            let lines = try await task.value
            activeJobs.removeValue(forKey: jobKey)
            await MainActor.run { LyricsState.shared.aiStatus = nil }
            return lines
        } catch {
            activeJobs.removeValue(forKey: jobKey)
            await MainActor.run { LyricsState.shared.aiStatus = nil }
            throw error
        }
    }

    private func extractWordTimings(videoId: String) async throws -> [LyricWord] {
        let results = try await runWhisper(videoId: videoId)
        var words: [LyricWord] = []
        for result in results {
            for segment in result.segments {
                for word in segment.words ?? [] {
                    let cleaned = Self.clean(word.word)
                    guard !cleaned.isEmpty else { continue }
                    words.append(LyricWord(
                        text: cleaned,
                        startTime: TimeInterval(word.start),
                        endTime: TimeInterval(word.end)
                    ))
                }
            }
        }
        return words
    }

    private func runWhisper(videoId: String) async throws -> [TranscriptionResult] {
        let kit = try await loadPipeline()
        let (audioURL, isTemp) = try await resolveAudioFile(videoId: videoId)
        defer {
            if isTemp { try? FileManager.default.removeItem(at: audioURL) }
        }

        await MainActor.run { LyricsState.shared.aiStatus = "Synchronisation IA mot par mot…" }
        let options = DecodingOptions(
            task: .transcribe,
            detectLanguage: true,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: true
        )
        return try await kit.transcribe(audioPath: audioURL.path, decodeOptions: options)
    }

    private func loadPipeline() async throws -> WhisperKit {
        if let pipeline { return pipeline }
        if let loadingTask { return try await loadingTask.value }

        await MainActor.run { LyricsState.shared.aiStatus = "Préparation du modèle IA local…" }
        let task = Task<WhisperKit, Error> {
            let config = WhisperKitConfig(
                model: Self.modelName,
                verbose: false,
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
            throw error
        }
    }

    private func resolveAudioFile(videoId: String) async throws -> (URL, Bool) {
        if let local = await DownloadManager.shared.localURL(for: videoId),
           FileManager.default.fileExists(atPath: local.path) {
            return (local, false)
        }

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
        return (dest, true)
    }

    private static func convert(results: [TranscriptionResult]) -> [LyricLine] {
        var output: [LyricLine] = []
        for result in results {
            for segment in result.segments {
                let rawText = clean(segment.text)
                guard !rawText.isEmpty else { continue }
                let timedWords: [LyricWord]? = segment.words?.compactMap { word in
                    let cleaned = clean(word.word)
                    guard !cleaned.isEmpty else { return nil }
                    let leadingSpace = word.word.hasPrefix(" ") ? " " : ""
                    return LyricWord(
                        text: leadingSpace + cleaned,
                        startTime: TimeInterval(word.start),
                        endTime: TimeInterval(word.end)
                    )
                }
                let words = (timedWords?.isEmpty == false) ? timedWords : nil
                let lineStart = words?.first?.startTime ?? TimeInterval(segment.start)
                output.append(LyricLine(text: rawText, startTime: lineStart, words: words))
            }
        }
        return output
    }

    private static func clean(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
