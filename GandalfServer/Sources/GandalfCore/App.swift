import Crypto
import Foundation
import Subprocess
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What `gandalf open` reviews, as the CLI target parses it.
public struct Options: Sendable {
    /// Any path in the repository to review (default: the cwd).
    public var repo: String?
    /// Ref to diff the working tree against.
    public var base = "HEAD"

    public init() {}
}

public struct ExitError: Error, CustomStringConvertible {
    public let description: String
    public let code: Int32

    public init(_ description: String, code: Int32 = 1) {
        self.description = description
        self.code = code
    }
}

public enum App {
    public static let defaultPort = 4633

    /// `$XDG_CONFIG_HOME/gandalf`, defaulting to `~/.config/gandalf`.
    public static var configDir: String {
        let env = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? ""
        let config = env.isEmpty ? Paths.join(NSHomeDirectory(), ".config") : env
        return Paths.join(config, "gandalf")
    }

    /// Resolves the options into a configuration: the repository root and the
    /// state directory.
    public static func configure(_ options: Options) async throws -> ReviewConfig {
        let dir = Paths.resolve(options.repo ?? FileManager.default.currentDirectoryPath)
        guard let repo = await repoRoot(dir) else {
            throw ExitError("error: \(dir) is not in a git repository")
        }
        return config(repo: repo, base: options.base, configDir: configDir)
    }

    static func config(repo: String, base: String?, configDir: String) -> ReviewConfig {
        ReviewConfig(
            repo: repo,
            base: base ?? "HEAD",
            stateRoot: stateRoot(repo: repo, configDir: configDir),
        )
    }

    /// A repo's state directory, keyed by a hash of its root's path.
    static func stateRoot(repo: String, configDir: String) -> String {
        let hash = SHA256.hash(data: Data(repo.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(16)
        return Paths.join(Paths.join(configDir, "repos"), String(hash))
    }

    /// The root of the work tree containing `dir`, or nil if there is none.
    static func repoRoot(_ dir: String) async -> String? {
        guard
            Paths.isDirectory(dir),
            let top = try? await Git.runText(dir, ["rev-parse", "--show-toplevel"]),
            !top.trimmed.isEmpty
        else {
            return nil
        }
        return Paths.resolve(top.trimmed)
    }

    /// A repo's review page: its absolute path, percent-encoded.
    static func pagePath(_ repo: String) -> String {
        repo.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repo
    }

    /// The review page for `cfg`, with only the non-default options in the query.
    public static func reviewURL(port: Int, cfg: ReviewConfig) -> String {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.percentEncodedPath = pagePath(cfg.repo)
        var query: [URLQueryItem] = []
        if cfg.base != "HEAD" {
            query.append(URLQueryItem(name: "base", value: cfg.base))
        }
        components.queryItems = query.isEmpty ? nil : query
        return components.string ?? "http://127.0.0.1:\(port)/"
    }

    /// Serves every repo on `port` until killed.
    public static func start(port: Int, version: String, verbose: Bool) async throws {
        let server = try await bind(port: port, version: version, verbose: verbose)
        say("gandalf: serving on http://127.0.0.1:\(port)")
        await server.serve()
    }

    /// Opens a review page in the daemon on `port`, first starting one in this
    /// process if none is running.
    public static func open(
        _ options: Options,
        port: Int,
        version: String,
        verbose: Bool,
    ) async throws {
        let cfg = try await configure(options)
        let url = reviewURL(port: port, cfg: cfg)
        if let running = await probe(port: port) {
            if running != version {
                say("gandalf: warning: the daemon is \(running) but this is \(version); "
                    + "restart it with `gandalf start` to update")
            }
            say("gandalf: \(url)")
            await openBrowser(url)
            return
        }
        say("gandalf: no daemon on port \(port), so starting one here; Ctrl-C stops it")
        let server = try await bind(port: port, version: version, verbose: verbose)
        say("gandalf: serving on http://127.0.0.1:\(port)")
        say("gandalf: \(url)")
        await openBrowser(url)
        await server.serve()
    }

    private static func bind(port: Int, version: String, verbose: Bool) async throws -> Server {
        Logger.verbose = verbose
        let daemon = Daemon(version: version, configDir: configDir)
        do {
            return try await Server(handler: daemon, port: port)
        } catch {
            if let running = await probe(port: port) {
                throw ExitError("error: gandalf \(running) is already running on port \(port)")
            }
            throw ExitError("error: cannot bind port \(port): \(error)")
        }
    }

    /// The version of the gandalf daemon on `port`, or nil if none answers.
    static func probe(port: Int) async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/hello") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard
            let (data, _) = try? await URLSession.shared.data(for: request),
            let hello = try? JSON.parse(data)
        else {
            return nil
        }
        return hello["gandalf"].stringValue
    }

    private static func say(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    /// Failures are silent; the printed URL is the fallback.
    static func openBrowser(_ url: String) async {
#if os(macOS)
        let opener = ["open", url]
#else
        let opener = ["xdg-open", url]
#endif
        _ = try? await Subprocess.run(
            .name(opener[0]),
            arguments: Arguments(Array(opener.dropFirst())),
            output: .discarded,
        )
    }
}
