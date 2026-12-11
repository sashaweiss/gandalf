import Foundation
import Testing
@testable import GandalfCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite(.serialized)
struct ServerTests {
    func fetch(
        _ url: String,
        method: String = "GET",
        body: Data? = nil,
        headers: [String: String] = [:],
    ) async throws -> (Int, [String: String], Data) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try #require(response as? HTTPURLResponse)
        var fields: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            fields[String(describing: k).lowercased()] = String(describing: v)
        }
        return (http.statusCode, fields, data)
    }

    /// Runs `body`, then shuts `servers` down whether or not it threw.
    func shuttingDown(
        _ servers: [Server],
        _ body: () async throws -> Void,
    ) async throws {
        do {
            try await body()
        } catch {
            for server in servers { await server.shutdown() }
            throw error
        }
        for server in servers { await server.shutdown() }
    }

    @Test
    func servesOverLoopback() async throws {
        let repo = try await FixtureRepo()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commit("one")
        try repo.write("a.txt", "b\n")
        try repo.write("sub/c.txt", "c\n")
        let config = try TempDir()
        let recents = Recents(file: Paths.join(config.path, "r.json"))
        let daemon = Daemon(version: "9.9.9", recents: recents)
        let server = try await Server(handler: daemon, port: 14633)
        try await shuttingDown([server]) {
            await #expect(throws: Server.BindError.self) {
                try await Server(handler: daemon, port: 14633)
            }
            #expect(await App.probe(port: 14633) == "9.9.9")
            #expect(await App.probe(port: 14634) == nil)

            let root = "http://127.0.0.1:14633"
            let path = repo.config().repo
            let (status, headers, body) = try await fetch(root + path)
            #expect(status == 200)
            #expect(headers["content-type"] == "text/html; charset=utf-8")
            #expect(headers["cache-control"] == "no-store")
            #expect(headers["content-length"] == String(uiFiles["index.html"]!.count))
            #expect(body == uiFiles["index.html"])
            // Redirected from a subdirectory to the repo's page.
            let (ss, _, sb) = try await fetch(root + path + "/sub")
            #expect(ss == 200 && sb == uiFiles["index.html"])

            let (rs, rh, rb) = try await fetch(root + "/api/review?ws=1&repo=" + path)
            #expect(rs == 200 && rh["content-type"] == "application/json; charset=utf-8")
            let review = try JSON.parse(rb)
            #expect(review["ignoreWhitespace"] == .bool(true))
            #expect(review["files"].arrayValue?.first?["path"] == .string("a.txt"))

            let (ps, _, pb) = try await fetch(
                root + "/api/drafts?repo=" + path,
                method: "POST",
                body: Data(#"{"drafts": [{"id": "x"}]}"#.utf8),
                headers: ["Content-Type": "application/json"],
            )
            #expect(ps == 200 && String(decoding: pb, as: UTF8.self) == #"{"count":1,"ok":true}"#)

            let (fs, _, fb) = try await fetch(
                "http://localhost:14633/api/hello",
                headers: ["Origin": "http://evil.example"],
            )
            #expect(fs == 403 && String(decoding: fb, as: UTF8.self) == #"{"error":"forbidden: cross-origin request"}"#)
            let (ns, _, nb) = try await fetch(root + "/missing")
            #expect(ns == 404 && nb == uiFiles["picker.html"])
        }
    }

    @Test
    func handlesConcurrentRequests() async throws {
        let repo = try await FixtureRepo()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commit("one")
        let server = try await Server(handler: Router(repo.config()), port: 14700)
        try await shuttingDown([server]) {
            let ok = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<12 {
                    group.addTask {
                        let result = try? await fetch("http://127.0.0.1:\(server.port)/api/review")
                        return result?.0 == 200
                    }
                }
                var ok = 0
                for await success in group where success {
                    ok += 1
                }
                return ok
            }
            #expect(ok == 12)
        }
    }
}
