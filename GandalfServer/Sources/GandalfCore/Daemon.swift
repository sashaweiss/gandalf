import Foundation
import NIOConcurrencyHelpers

let contentTypes = [
    "html": "text/html; charset=utf-8",
    "css": "text/css; charset=utf-8",
    "js": "text/javascript; charset=utf-8",
    "svg": "image/svg+xml",
]

/// The web UI, by file name, compiled in from `public/` so the binary is all
/// there is to install. A file added to `public/` needs an entry here; the
/// tests check that none is missing.
let uiFiles: [String: Data] = [
    "index.html": Data(PackageResources.index_html),
    "picker.html": Data(PackageResources.picker_html),
    "style.css": Data(PackageResources.style_css),
    "app.js": Data(PackageResources.app_js),
    "picker.js": Data(PackageResources.picker_js),
    "highlight.min.js": Data(PackageResources.highlight_min_js),
    "syntax.js": Data(PackageResources.syntax_js),
    "worddiff.js": Data(PackageResources.worddiff_js),
    "favicon.svg": Data(PackageResources.favicon_svg),
]

/// Serves every repository from one port. A review page's URL path is its
/// repo's absolute path; the page's API calls name the repo (plus optional
/// `base`) in the query, and go to that repo's `Router`.
public final class Daemon: RequestHandler {
    public let version: String
    let configDir: String
    let recents: Recents
    private let routers = NIOLockedValueBox<[RouterKey: Router]>([:])

    struct RouterKey: Hashable {
        var repo: String
        var base: String
    }

    public init(version: String, configDir: String) {
        self.version = version
        self.configDir = configDir
        recents = Recents(file: Paths.join(configDir, "recents.json"))
    }

    // MARK: - RequestHandler

    public func handle(_ req: Request) async -> Response {
        if let denied = Router.guardLocal(req) { return denied }
        if req.path.hasPrefix("/api/") {
            return await api(req)
        }
        guard req.method == "GET" else {
            return .error("unsupported method", status: 501)
        }
        if req.path == "/" {
            return serveStatic("picker.html")
        }
        let name = String(req.path.dropFirst())
        if uiFiles[name] != nil {
            return serveStatic(name)
        }
        return await repoPage(req)
    }

    // MARK: -

    private func api(_ req: Request) async -> Response {
        switch req.path {
        case "/api/hello":
            return .json(.object([
                "gandalf": .string(version),
                "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
                "cwd": .string(FileManager.default.currentDirectoryPath),
            ]))
        case "/api/recents":
            return await .json(.object([
                "pinned": .array(recentsEntries(recents.pinned())),
                "repos": .array(recentsEntries(recents.list())),
            ]))
        case "/api/pins":
            guard req.method == "POST" else {
                return .error("unsupported method", status: 501)
            }
            guard
                let pinned = (try? JSON.parse(req.body))?["pinned"].arrayValue,
                pinned.allSatisfy({ $0.stringValue != nil })
            else {
                return .error("expected {pinned: [path, ...]}", status: 400)
            }
            recents.setPinned(pinned.compactMap { $0.stringValue })
            return .json(.object(["ok": .bool(true)]))
        default:
            guard let router = await router(req) else {
                return .error("missing ?repo=, or not a repository root", status: 400)
            }
            return await router.handle(req)
        }
    }

    private func recentsEntries(_ repos: [String]) async -> [JSON] {
        var entries: [JSON] = []
        for repo in repos {
            let branch = try? await State.currentBranch(repo)
            entries.append(.object([
                "path": .string(repo),
                "branch": branch.map { .string($0) } ?? .null,
            ]))
        }
        return entries
    }

    /// The router for the request's `?repo=`, which must be a repo root.
    private func router(_ req: Request) async -> Router? {
        let key = RouterKey(
            repo: req.queryValue("repo"),
            base: req.queryValue("base"),
        )
        if key.repo.isEmpty { return nil }
        if let cached = routers.withLockedValue({ $0[key] }) {
            return cached
        }
        guard await App.repoRoot(key.repo) == key.repo else { return nil }
        let cfg = App.config(
            repo: key.repo,
            base: key.base.isEmpty ? nil : key.base,
            configDir: configDir,
        )
        return routers.withLockedValue { routers in
            if let raced = routers[key] { return raced }
            // Names the repo behind the state's hashed directory, for humans.
            try? State.writeJSONAtomic(
                Paths.join(cfg.stateRoot, "metadata.json"),
                .object(["repo": .string(cfg.repo)]),
            )
            let router = Router(cfg)
            routers[key] = router
            return router
        }
    }

    /// The review UI for the repo at the request's path. Any other directory
    /// in a repo redirects to the repo's root; anything else gets the picker.
    private func repoPage(_ req: Request) async -> Response {
        var path = req.path
        if path == "/~" || path.hasPrefix("/~/") {
            path = Paths.join(NSHomeDirectory(), String(path.dropFirst(3)))
        }
        guard let root = await App.repoRoot(path) else {
            var response = serveStatic("picker.html")
            response.status = 404
            return response
        }
        if root != req.path {
            let query = req.uri.firstIndex(of: "?").map { String(req.uri[$0...]) } ?? ""
            return .redirect(App.pagePath(root) + query)
        }
        recents.record(root)
        return serveStatic("index.html")
    }

    private func serveStatic(_ name: String) -> Response {
        guard let body = uiFiles[name] else {
            return .error("not found", status: 404)
        }
        let ext = (name as NSString).pathExtension
        return Response(
            status: 200,
            contentType: contentTypes[ext] ?? "application/octet-stream",
            body: body,
        )
    }
}
