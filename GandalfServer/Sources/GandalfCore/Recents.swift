import Foundation
import NIOConcurrencyHelpers

/// Recently opened repos, most recent first, plus pinned repos in the user's
/// order, for the picker.
public final class Recents: Sendable {
    static let limit = 20

    let file: String
    private let lock = NIOLock()

    public init(file: String) {
        self.file = file
    }

    /// Pinned repos that still exist, in order.
    func pinned() -> [String] {
        lock.withLock { read().pinned }.filter { Paths.isDirectory($0) }
    }

    /// Unpinned recents that still exist.
    func list() -> [String] {
        let stored = lock.withLock { read() }
        let pinned = Set(stored.pinned)
        return stored.repos.filter { !pinned.contains($0) && Paths.isDirectory($0) }
    }

    func record(_ repo: String) {
        lock.withLock {
            var stored = read()
            stored.repos.removeAll { $0 == repo }
            stored.repos.insert(repo, at: 0)
            write(stored)
        }
    }

    /// Replaces the pinned repos, keeping the given order.
    func setPinned(_ repos: [String]) {
        lock.withLock {
            var stored = read()
            var seen = Set<String>()
            stored.pinned = repos.filter { seen.insert($0).inserted }
            write(stored)
        }
    }

    // MARK: -

    private struct Stored {
        var repos: [String]
        var pinned: [String]
    }

    private func read() -> Stored {
        let json = State.readJSONFile(file)
        func strings(_ key: String) -> [String] {
            json?[key].arrayValue?.compactMap { $0.stringValue } ?? []
        }
        return Stored(repos: strings("repos"), pinned: strings("pinned"))
    }

    private func write(_ stored: Stored) {
        do {
            try State.writeJSONAtomic(file, .object([
                "repos": .array(stored.repos.prefix(Self.limit).map { .string($0) }),
                "pinned": .array(stored.pinned.map { .string($0) }),
            ]))
        } catch {
            Logger.warn("cannot save recents to \(file): \(error)")
        }
    }
}
