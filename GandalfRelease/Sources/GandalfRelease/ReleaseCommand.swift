import AllezKit
import ArgumentParser

private let project = Project(
    name: "gandalf",
    versionSource: .swiftConstant(
        path: "GandalfServer/Sources/gandalf/Version.swift",
        name: "version",
    ),
    products: [.swiftPMExecutable(packagePath: "GandalfServer", product: "gandalf")],
    testCommand: { buildDirectory in ["make", "test", "SCRATCH=\(buildDirectory.path)"] },
    testTools: ["make", "node"],
)

@main
struct ReleaseCommand: AsyncParsableCommand {
    static let configuration = project.commandConfiguration

    @OptionGroup
    var options: ReleaseOptions

    func run() async throws {
        try await Release(project: project, options: options).run()
    }
}
