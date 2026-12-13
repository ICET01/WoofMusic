import XCTest
@testable import TropLogic

final class InParallelTests: XCTestCase {
    private actor Meter {
        var running = 0, most = 0, done: Set<Int> = []
        func start() { running += 1; most = max(most, running) }
        func end(_ item: Int) { running -= 1; done.insert(item) }
    }

    func testEveryItemRunsAndTheLimitHolds() async {
        let meter = Meter()
        await inParallel(Array(0..<20), limit: 4) { item in
            await meter.start()
            try? await Task.sleep(for: .milliseconds(5))
            await meter.end(item)
        }
        let (most, done) = await (meter.most, meter.done)
        XCTAssertEqual(done.count, 20)
        XCTAssertLessThanOrEqual(most, 4)
    }
}
