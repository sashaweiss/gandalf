import Foundation
import Testing
@testable import GandalfCore

@Suite
struct DaemonTests {
    func makeDaemon() async throws -> (FixtureRepo, TempDir, Daemon) {
        let repo = try await FixtureRepo()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commit("one")
        try repo.write("a.txt", "b\n")
        try repo.write("sub/c.txt", "c\n")
        let config = try TempDir()
        return (repo, config, Daemon(version: "1.2.3", configDir: config.path))
    }

    @Test
    func servesTheEmbeddedUI() async throws {
        let (repo, config, daemon) = try await makeDaemon()
        defer { withExtendedLifetime((repo, config)) {} }
        let picker = await daemon.get("/")
        #expect(picker.status == 200 && picker.contentType == "text/html; charset=utf-8")
        #expect(picker.body == uiFiles["picker.html"])
        #expect(await daemon.get("/app.js").contentType == "text/javascript; charset=utf-8")
        #expect(await daemon.get("/api/nope?repo=" + repo.config().repo).status == 404)
        let post = Request(method: "POST", uri: "/", headers: ["host": "localhost"])
        #expect(await daemon.handle(post).status == 501)
        #expect(await daemon.get("/", headers: ["host": "evil.example"]).status == 403)
    }

    /// Every file in the repo's `public/` is compiled in and served as is.
    @Test
    func embedsAllOfPublic() async throws {
        let publicDir = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .appending(path: "../../../public")
            .standardized.path
        let names = try FileManager.default.contentsOfDirectory(atPath: publicDir)
            .filter { !$0.hasPrefix(".") } // e.g. .DS_Store
        #expect(Set(names) == Set(uiFiles.keys))
        let (repo, config, daemon) = try await makeDaemon()
        defer { withExtendedLifetime((repo, config)) {} }
        for name in names {
            let served = await daemon.get("/" + name)
            #expect(served.status == 200, "\(name)")
            #expect(served.contentType != "application/octet-stream", "\(name)")
            #expect(served.body == FileManager.default.contents(atPath: Paths.join(publicDir, name)), "\(name)")
        }
    }

    @Test
    func servesRepoPagesAndRecordsRecents() async throws {
        let (repo, config, daemon) = try await makeDaemon()
        defer { withExtendedLifetime((repo, config)) {} }
        let root = repo.config().repo
        #expect(daemon.recents.list().isEmpty)

        let page = await daemon.get(root)
        #expect(page.status == 200 && page.body == uiFiles["index.html"])
        #expect(daemon.recents.list() == [root])

        let sub = await daemon.get(root + "/sub?base=main")
        #expect(sub.status == 302 && sub.headers["Location"] == App.pagePath(root) + "?base=main")
        #expect(await daemon.get(root + "/").status == 302)

        let missing = await daemon.get(root + "/nope")
        #expect(missing.status == 404 && missing.body == uiFiles["picker.html"])
        let outside = await daemon.get(config.path)
        #expect(outside.status == 404 && outside.body == uiFiles["picker.html"])

        let recents = await daemon.get("/api/recents")
        let entry: JSON = .object(["branch": .string("main"), "path": .string(root)])
        #expect(recents.json == .object(["pinned": .array([]), "repos": .array([entry])]))

        #expect(await daemon.post("/api/pins", .object(["pinned": .array([.string(root)])])).status == 200)
        let pinned = await daemon.get("/api/recents")
        #expect(pinned.json == .object(["pinned": .array([entry]), "repos": .array([])]))
        #expect(await daemon.post("/api/pins", .object(["pinned": .string(root)])).status == 400)
        #expect(await daemon.get("/api/pins").status == 501)
        let hello = await daemon.get("/api/hello").json
        #expect(hello["gandalf"] == .string("1.2.3"))
        #expect(hello["pid"].intValue == Int(ProcessInfo.processInfo.processIdentifier))
        #expect(hello["cwd"] == .string(FileManager.default.currentDirectoryPath))
    }

    @Test
    func routesAPICallsByRepo() async throws {
        let (repo, config, daemon) = try await makeDaemon()
        defer { withExtendedLifetime((repo, config)) {} }
        let root = repo.config().repo
        let review = await daemon.get("/api/review?repo=" + root)
        #expect(review.status == 200 && review.json["files"].arrayValue?.count == 2)
        #expect(await daemon.get("/api/review").status == 400)
        #expect(await daemon.get("/api/review?repo=" + root + "/sub").status == 400)
        #expect(await daemon.get("/api/review?repo=" + config.path).status == 400)

        let drafts = await daemon.post("/api/drafts?repo=\(root)", .object(["drafts": .array([])]))
        #expect(drafts.status == 200)
        let state = App.stateRoot(repo: root, configDir: config.path)
        #expect(Paths.isDirectory(Paths.join(state, "branches")))
        #expect(Paths.parent(state) == Paths.join(config.path, "repos") && Paths.name(state).count == 16)
        let metadata = try JSON.parse(Paths.readData(Paths.join(state, "metadata.json")))
        #expect(metadata == .object(["repo": .string(root)]))

        let based = await daemon.get("/api/review?repo=\(root)&base=nope")
        #expect(based.status == 500 && based.text.contains("unknown base ref 'nope'"))
    }

    @Test
    func recentsAreCappedAndDeduplicated() throws {
        let config = try TempDir()
        let recents = Recents(file: Paths.join(config.path, "recents.json"))
        for i in 0..<25 {
            try config.write("r\(i)/x", "")
            recents.record(Paths.join(config.path, "r\(i)"))
        }
        recents.record(Paths.join(config.path, "r3"))
        let list = recents.list()
        #expect(list.count == Recents.limit)
        #expect(list.first == Paths.join(config.path, "r3"))
        #expect(list.filter { $0.hasSuffix("/r3") }.count == 1)
        Paths.removeTree(Paths.join(config.path, "r3"))
        #expect(recents.list().first == Paths.join(config.path, "r24"))
    }

    @Test
    func pinsKeepTheirOrderAndLeaveRecents() throws {
        let config = try TempDir()
        let recents = Recents(file: Paths.join(config.path, "recents.json"))
        let repos = (0..<4).map { Paths.join(config.path, "r\($0)") }
        for (i, repo) in repos.enumerated() {
            try config.write("r\(i)/x", "")
            recents.record(repo)
        }
        recents.setPinned([repos[0], repos[2], repos[0]])
        #expect(recents.pinned() == [repos[0], repos[2]])
        #expect(recents.list() == [repos[3], repos[1]])

        recents.record(repos[2])
        recents.setPinned([repos[2], repos[1]])
        #expect(recents.pinned() == [repos[2], repos[1]])
        #expect(recents.list() == [repos[3], repos[0]])

        Paths.removeTree(repos[2])
        #expect(recents.pinned() == [repos[1]])
        recents.setPinned([])
        #expect(recents.list() == [repos[3], repos[1], repos[0]])
    }
}

extension Daemon {
    func get(_ uri: String, headers: [String: String] = [:]) async -> Response {
        var h = ["host": "127.0.0.1:4633"]
        for (k, v) in headers { h[k] = v }
        return await handle(Request(method: "GET", uri: uri, headers: h))
    }

    func post(_ uri: String, _ body: JSON) async -> Response {
        let h = ["host": "127.0.0.1:4633"]
        let body = Data(body.serialized().utf8)
        return await handle(Request(method: "POST", uri: uri, headers: h, body: body))
    }
}
