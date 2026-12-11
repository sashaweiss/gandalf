import Foundation
import NIOConcurrencyHelpers

/// Recently opened repos, most recent first, for the picker.
public final class Recents: Sendable {
    static let limit = 20

    let file: String
    private let lock = NIOLock()

    public init(file: String) {
        self.file = file
    }

    /// `$XDG_CONFIG_HOME/gandalf/recents.json`, defaulting to `~/.config`.
    public static var defaultFile: String {
        let env = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? ""
        let config = env.isEmpty ? Paths.join(NSHomeDirectory(), ".config") : env
        return Paths.join(Paths.join(config, "gandalf"), "recents.json")
    }

    /// Recents that still exist.
    func list() -> [String] {
        lock.withLock { read() }.filter { Paths.isDirectory($0) }
    }

    func record(_ repo: String) {
        lock.withLock {
            var repos = read().filter { $0 != repo }
            repos.insert(repo, at: 0)
            do {
                try State.writeJSONAtomic(
                    file,
                    .object(["repos": .array(repos.prefix(Self.limit).map { .string($0) })]),
                )
            } catch {
                Logger.warn("cannot save recents to \(file): \(error)")
            }
        }
    }

    private func read() -> [String] {
        State.readJSONFile(file)?["repos"].arrayValue?.compactMap { $0.stringValue } ?? []
    }
}
