import ArgumentParser
import Foundation
import GandalfCore

@main
struct Gandalf: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gandalf",
        abstract: "Gandalf — local review UI",
        version: version,
        subcommands: [Start.self, Open.self]
    )
}

struct DaemonOptions: ParsableArguments {
    @Option(help: "port the daemon serves on")
    var port = App.defaultPort

    @Flag(help: "log every request and git call to stderr, not just problems")
    var verbose = false
}

struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run the daemon that serves reviews for every repository."
    )

    @OptionGroup var daemon: DaemonOptions

    func run() async throws {
        try await exiting {
            try await App.start(port: daemon.port, version: version, verbose: daemon.verbose)
        }
    }
}

struct Open: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open a repository's review in the browser, starting the daemon if needed."
    )

    @Argument(help: "a path in the repository to review (default: the cwd)")
    var path: String?

    @Option(help: "ref to diff the working tree against")
    var base = "HEAD"

    @Option(name: .customLong("state-dir"), help: "where review state lives (default: <repo root>/.gandalf)")
    var stateDir: String?

    @OptionGroup var daemon: DaemonOptions

    func run() async throws {
        var options = Options()
        options.repo = path
        options.base = base
        options.stateDir = stateDir
        try await exiting {
            try await App.open(
                options, port: daemon.port, version: version, verbose: daemon.verbose
            )
        }
    }
}

private func exiting(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let e as ExitError {
        FileHandle.standardError.write(Data((e.description + "\n").utf8))
        throw ExitCode(e.code)
    }
}
