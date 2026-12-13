import XCTest
@testable import TropLogic

/// Which 20-second piece of a song the AI listens to first.
final class LyricWindowsTests: XCTestCase {
    func testStartsWithWhatPlaysThenGoesOnThenComesBack() {
        var left = LyricWindows.needed(for: nil, duration: 100)
        var order: [Int] = []
        while let window = LyricWindows.next(in: left, at: 45) {
            order.append(window)
            left.remove(window)
        }
        XCTAssertEqual(order, [2, 3, 4, 0, 1])
    }

    func testASeekChangesTheNextPiece() {
        let left: Set = [1, 2, 3, 4, 5, 6]
        XCTAssertEqual(LyricWindows.next(in: left, at: 0), 1)
        XCTAssertEqual(LyricWindows.next(in: left, at: 95), 4)
        // Two seconds left in the piece: the following one is more useful.
        XCTAssertEqual(LyricWindows.next(in: left, at: 98), 5)
    }

    func testPiecesWithoutSungLinesAreSkipped() {
        let lines = [
            LyricLine(text: "intro over", startTime: 38),
            LyricLine(text: "", startTime: 70),
            LyricLine(text: "past the end", startTime: 500)
        ]
        XCTAssertEqual(LyricWindows.needed(for: lines, duration: 180), [1, 2])
        XCTAssertEqual(LyricWindows.needed(for: [LyricLine(text: "untimed", startTime: nil)], duration: 180), [])
    }
}
