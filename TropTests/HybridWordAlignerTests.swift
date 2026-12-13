import XCTest
@testable import TropLogic

/// Estimated word timing, shown before the on-device AI has listened to the song.
final class HybridWordAlignerTests: XCTestCase {
    func testLineOnlyLyricsGetOrderedWordsInsideTheLine() throws {
        let lines = [
            LyricLine(text: "un deux trois", startTime: 10),
            LyricLine(text: "quatre", startTime: 13)
        ]
        let words = try XCTUnwrap(HybridWordAligner.align(officialLines: lines, whisperWords: [])[0].words)
        XCTAssertEqual(words.map(\.text).joined(), "un deux trois")
        XCTAssertEqual(words[0].startTime, 10)
        XCTAssertEqual(try XCTUnwrap(words[2].endTime), 13, accuracy: 0.001)
        XCTAssertEqual(words.map(\.startTime), words.map(\.startTime).sorted())
    }

    func testRealWordTimingAndUntimedLinesStayUnchanged() {
        let timed = LyricLine(text: "a", startTime: 1, words: [LyricWord(text: "a", startTime: 1.2, endTime: 1.4)])
        let plain = LyricLine(text: "b", startTime: nil)
        XCTAssertEqual(HybridWordAligner.align(officialLines: [timed, plain], whisperWords: []), [timed, plain])
    }
}
