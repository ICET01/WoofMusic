//
//  LyricWindows.swift
//  Trop
//

import Foundation

/// The song cut in short pieces, so the AI starts with the one about to play
/// and its words show a few seconds later, piece by piece.
enum LyricWindows {
    /// Short enough that a piece is heard in about a second, long enough that
    /// the AI stays well ahead of the song.
    static let length: TimeInterval = 12
    /// About what one piece takes: one that ends sooner would come too late.
    private static let lead: TimeInterval = 3

    /// The pieces to listen to: those with sung lines, or all of them without official lyrics.
    static func needed(for lines: [LyricLine]?, duration: TimeInterval) -> Set<Int> {
        let count = max(0, Int(((duration - 0.5) / length).rounded(.up)))
        guard let lines else { return Set(0..<count) }
        let starts = lines.filter { !$0.text.isEmpty && $0.words == nil }.compactMap(\.startTime)
        // A line that starts near the end of a piece goes on in the next one.
        return Set(starts.flatMap { [Int($0 / length), Int(($0 + 5) / length)] }.filter { $0 < count })
    }

    /// The piece playing at `position`, then those after it, then the ones before.
    static func next(in left: Set<Int>, at position: TimeInterval) -> Int? {
        let playing = Int((position + lead) / length)
        return left.filter { $0 >= playing }.min() ?? left.min()
    }
}
