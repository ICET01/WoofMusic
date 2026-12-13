//
//  InParallel.swift
//  Trop
//

/// Runs `work` on every item in order, at most `limit` at once, and returns when all are done.
func inParallel<Item: Sendable>(_ items: [Item], limit: Int, _ work: @escaping @Sendable (Item) async -> Void) async {
    await withTaskGroup(of: Void.self) { group in
        for (index, item) in items.enumerated() {
            if index >= limit { await group.next() }
            group.addTask { await work(item) }
        }
    }
}
