//
//  HybridWordAligner.swift
//  Trop
//

import Foundation

/// Aligns official line-synced lyrics against local WhisperKit word timestamps
/// using monotonic fuzzy sequence alignment (DP) + character-weighted anchor
/// interpolation so the UI keeps 100% official spelling with real audio word timing.
enum HybridWordAligner {
    static func align(officialLines: [LyricLine], whisperWords: [LyricWord]) -> [LyricLine] {
        guard !officialLines.isEmpty else { return officialLines }
        let sortedWhisper = whisperWords.sorted { $0.startTime < $1.startTime }

        return officialLines.enumerated().map { index, line in
            // Already has native word-level timing from an official provider.
            if let existing = line.words, !existing.isEmpty {
                return line
            }
            let tokens = tokenizeDisplayWords(line.text)
            guard !tokens.isEmpty, let lineStart = line.startTime else {
                return line
            }

            let nextStart = nextTimedStart(after: index, in: officialLines)
            let fallbackEnd = nextStart.map { max(lineStart + 0.5, min($0, lineStart + 12)) } ?? (lineStart + 4.5)

            let windowStart = max(0, lineStart - 1.2)
            let windowEnd = fallbackEnd + 1.2
            let candidates = sortedWhisper.filter { $0.startTime >= windowStart && $0.startTime <= windowEnd }

            let aligned = alignLine(
                tokens: tokens,
                candidates: candidates,
                lineStart: lineStart,
                lineEnd: fallbackEnd
            )
            // The same line, so its place on screen doesn't change.
            var timed = line
            timed.words = aligned
            return timed
        }
    }

    private static func nextTimedStart(after index: Int, in lines: [LyricLine]) -> TimeInterval? {
        for next in lines[(index + 1)...] {
            if let start = next.startTime { return start }
        }
        return nil
    }

    /// Splits a line into display words while keeping leading spaces attached
    /// so `KaraokeLineText` concatenates them back into the exact original line.
    private static func tokenizeDisplayWords(_ text: String) -> [String] {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        return parts.enumerated().map { idx, part in
            idx == 0 ? String(part) : " " + String(part)
        }
    }

    private static func alignLine(
        tokens: [String],
        candidates: [LyricWord],
        lineStart: TimeInterval,
        lineEnd: TimeInterval
    ) -> [LyricWord] {
        let n = tokens.count
        let m = candidates.count
        var anchors = [LyricWord?](repeating: nil, count: n)

        if m > 0 {
            let normTokens = tokens.map(normalize)
            let normCands = candidates.map { normalize($0.text) }

            // Monotonic DP maximizing fuzzy word similarity.
            var dp = Array(repeating: Array(repeating: 0.0, count: m + 1), count: n + 1)
            var choice = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)

            for i in 1...n {
                for j in 1...m {
                    var best = dp[i - 1][j]
                    var dir = 1 // skip token
                    if dp[i][j - 1] > best {
                        best = dp[i][j - 1]
                        dir = 2 // skip candidate
                    }
                    let sim = similarity(normTokens[i - 1], normCands[j - 1])
                    if sim >= 0.45, dp[i - 1][j - 1] + sim > best {
                        best = dp[i - 1][j - 1] + sim
                        dir = 3 // match
                    }
                    dp[i][j] = best
                    choice[i][j] = dir
                }
            }

            var i = n
            var j = m
            while i > 0 && j > 0 {
                switch choice[i][j] {
                case 3:
                    anchors[i - 1] = candidates[j - 1]
                    i -= 1
                    j -= 1
                case 1:
                    i -= 1
                default:
                    j -= 1
                }
            }
        }

        // Fill matched anchors and interpolate unmatched gaps proportionally by character length.
        var result = [LyricWord]()
        result.reserveCapacity(n)

        var cursor = 0
        while cursor < n {
            if let matched = anchors[cursor] {
                let s = max(lineStart, matched.startTime)
                let e = max(s + 0.08, matched.endTime ?? (s + 0.35))
                result.append(LyricWord(text: tokens[cursor], startTime: s, endTime: e))
                cursor += 1
                continue
            }

            // Contiguous run of unmatched tokens [cursor ..< runEnd].
            var runEnd = cursor
            while runEnd < n && anchors[runEnd] == nil {
                runEnd += 1
            }

            let spanStart = result.last?.endTime ?? lineStart
            let spanEnd: TimeInterval
            if runEnd < n, let nextAnchor = anchors[runEnd] {
                spanEnd = max(spanStart + 0.12 * Double(runEnd - cursor), nextAnchor.startTime)
            } else {
                spanEnd = max(spanStart + 0.15 * Double(runEnd - cursor), lineEnd)
            }

            let weights = (cursor..<runEnd).map { max(1, normalize(tokens[$0]).count) }
            let totalWeight = Double(weights.reduce(0, +))
            var t = spanStart
            let totalDuration = max(0.1, spanEnd - spanStart)

            for offset in 0..<(runEnd - cursor) {
                let w = Double(weights[offset]) / totalWeight
                let dur = max(0.06, totalDuration * w)
                result.append(LyricWord(text: tokens[cursor + offset], startTime: t, endTime: t + dur))
                t += dur
            }
            cursor = runEnd
        }

        return result
    }

    private static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        let dist = levenshtein(Array(a), Array(b))
        let maxLen = max(a.count, b.count)
        return max(0, 1 - Double(dist) / Double(maxLen))
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var curr = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, cb) in b.enumerated() {
                let cost = ca == cb ? 0 : 1
                curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost)
            }
            prev = curr
        }
        return prev[b.count]
    }
}
