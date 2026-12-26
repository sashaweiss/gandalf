import Foundation
import NIOConcurrencyHelpers

/// A request as the router sees it, independent of the HTTP library.
public struct Request: Sendable {
    public var method: String
    /// The raw request target, e.g. `/api/review?since=2`.
    public var uri: String
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data

    public init(method: String, uri: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.uri = uri
        self.headers = headers
        self.body = body
    }

    private var components: URLComponents? { URLComponents(string: uri) }

    public var path: String { components?.path ?? uri }

    /// The first value of a query parameter, or "" when absent.
    public func queryValue(_ key: String) -> String {
        components?.queryItems?.first { $0.name == key }?.value ?? ""
    }
}

public struct Response: Sendable {
    public var status: Int
    public var contentType: String
    public var body: Data
    public var headers: [String: String] = [:]

    public static func json(_ value: JSON, status: Int = 200) -> Response {
        Response(
            status: status,
            contentType: "application/json; charset=utf-8",
            body: Data(value.serialized().utf8),
        )
    }

    public static func error(_ message: String, status: Int = 500) -> Response {
        json(.object(["error": .string(message)]), status: status)
    }

    public static func redirect(_ location: String) -> Response {
        Response(
            status: 302,
            contentType: "text/plain; charset=utf-8",
            body: Data(),
            headers: ["Location": location],
        )
    }
}

/// Anything the server can put in front of: a `Router` for one repo, or the
/// `Daemon` that dispatches to them.
public protocol RequestHandler: Sendable {
    func handle(_ req: Request) async -> Response
}

// Hostnames that count as "this machine". The server only ever binds
// loopback, so a request whose Host names anything else reached us via DNS
// rebinding.
let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

/// Guards every review-state read-modify-write, across all repos' routers.
let stateLock = NIOLock()

/// Routes API requests for one repository to the review logic. Safe to call
/// from any thread: the only mutable state is on disk, behind `stateLock`.
public final class Router: RequestHandler {
    public let cfg: ReviewConfig

    public init(_ cfg: ReviewConfig) {
        self.cfg = cfg
    }

    private var repo: String { cfg.repo }
    private var stateRoot: String { cfg.stateRoot }

    // MARK: - RequestHandler

    public func handle(_ req: Request) async -> Response {
        if let denied = Router.guardLocal(req) { return denied }
        do {
            switch req.method {
            case "GET": return try await get(req)
            case "POST": return try await post(req)
            default: return .error("unsupported method", status: 501)
            }
        } catch let e as GitError {
            return .error("git: \(e)", status: 500)
        } catch {
            return .error("\(error)", status: 500)
        }
    }

    // MARK: - Request-origin guard

    //
    // The server is unauthenticated and loopback-only; these two checks keep
    // *other* things on the machine from driving it. The Host check defeats
    // DNS rebinding (a rebound page still sends the attacker's hostname); the
    // Origin check defeats cross-site requests (a browser always attaches
    // Origin to cross-origin fetches, and can't forge a loopback one). Absent
    // Origin => not a browser CSRF vector (e.g. curl, or a same-origin
    // top-level navigation), so it's allowed through.

    static func hostIsLoopback(_ host: String) -> Bool {
        let hostname: String
        if host.hasPrefix("[") { // bracketed IPv6, e.g. [::1]:4633
            if let close = host.firstIndex(of: "]") {
                hostname = String(host[host.index(after: host.startIndex)..<close])
            } else {
                hostname = host
            }
        } else if let colon = host.lastIndex(of: ":") {
            hostname = String(host[..<colon])
        } else {
            hostname = host
        }
        return loopbackHosts.contains(hostname)
    }

    /// The origin's hostname: lowercased, without port or brackets.
    static func originHostname(_ origin: String) -> String? {
        guard let range = origin.range(of: "//") else { return nil }
        var rest = origin[range.upperBound...]
        if let slash = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            rest = rest[..<slash]
        }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        var host: Substring
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = rest[rest.index(after: rest.startIndex)..<close]
        } else if let colon = rest.lastIndex(of: ":") {
            host = rest[..<colon]
        } else {
            host = rest
        }
        if host.isEmpty { return nil }
        return host.lowercased()
    }

    static func guardLocal(_ req: Request) -> Response? {
        if !Router.hostIsLoopback(req.headers["host"] ?? "") {
            return .error("forbidden: non-local Host header", status: 403)
        }
        if let origin = req.headers["origin"] {
            guard let hostname = Router.originHostname(origin), loopbackHosts.contains(hostname) else {
                return .error("forbidden: cross-origin request", status: 403)
            }
        }
        return nil
    }

    private func bodyJSON(_ req: Request) throws -> JSON {
        if req.body.count > 20 * 1024 * 1024 {
            throw ServerError("request too large")
        }
        return try JSON.parse(req.body)
    }

    // MARK: - Routes

    private func get(_ req: Request) async throws -> Response {
        switch req.path {
        case "/api/review": return try await apiReview(req)
        case "/api/commits": return try await apiCommits(req)
        case "/api/status": return try await apiStatus(req)
        case "/api/file": return try await apiFile(req)
        case "/api/revision": return try await apiRevision(req, markdown: false)
        case "/api/revision-md": return try await apiRevision(req, markdown: true)
        default: return .error("not found", status: 404)
        }
    }

    private func post(_ req: Request) async throws -> Response {
        switch req.path {
        case "/api/drafts": return try await apiDrafts(req)
        case "/api/submit": return try await apiSubmit(req)
        case "/api/stage": return try await apiStage(req)
        case "/api/viewed": return try await apiViewed(req)
        case "/api/reset-history": return try await apiResetHistory(req)
        default: return .error("not found", status: 404)
        }
    }

    /// --base as a commit: its merge-base with HEAD, so a branch name reviews
    /// what this branch changed (GitHub's `base...HEAD`).
    private func defaultBase() async throws -> String {
        if let sha = try? await Git.runText(repo, ["merge-base", cfg.base, "HEAD"]) {
            return sha.trimmed
        }
        guard let sha = await Git.revParse(repo, cfg.base) else {
            throw GitError("unknown base ref '\(cfg.base)'")
        }
        return sha
    }

    /// Diff options from `?ws=1` and `?ctx=N`.
    private func diffOptions(_ req: Request) -> DiffOptions {
        DiffOptions(
            ignoreWs: req.queryValue("ws") == "1",
            context: Int(req.queryValue("ctx")) ?? DiffOptions.defaultContext,
        )
    }

    /// The view a request asks for.
    struct ViewParams {
        var since: Int?
        var commit: String?
        var all = false

        init() {}

        /// From query parameters.
        init(_ req: Request) {
            since = Int(req.queryValue("since"))
            commit = req.queryValue("commit").isEmpty ? nil : req.queryValue("commit")
            all = !req.queryValue("all").isEmpty
        }

        /// From a submit payload's `view`: the client sends the same values
        /// it put in the query, as strings.
        init(_ view: JSON) {
            since = view["since"].intValue ?? view["since"].stringValue.flatMap { Int($0) }
            commit = view["commit"].stringValue.flatMap { $0.isEmpty ? nil : $0 }
            all = view["all"].isTrue || !(view["all"].stringValue ?? "").isEmpty
        }
    }

    /// `params` picks the view: since=N (review rN's snapshot -> working
    /// tree), commit=SHA (one commit vs its parent), or all=1 (the branch
    /// point -> working tree). Without any, --base -> working tree.
    private func collectView(
        _ params: ViewParams,
        revisions: [JSON],
        defaultBase: String,
        options: DiffOptions,
        raws: Raws? = nil,
    ) async throws -> ([DiffFile], View) {
        if let since = params.since {
            guard
                let rev = revisions.first(where: { $0["revision"].intValue == since }),
                let tree = rev["tree"].stringValue, !tree.isEmpty
            else {
                throw ViewError("no snapshot for review r\(since)")
            }
            let files: [DiffFile]
            do {
                files = try await Review.collectReviewSince(cfg, tree: tree, options: options)
            } catch let e as GitError {
                throw ViewError("snapshot for review r\(since) is unreadable (\(e))")
            }
            return (files, .since(revision: since))
        }
        if let commit = params.commit {
            guard Git.isSha(commit), let info = await Review.commitInfo(cfg, commit) else {
                throw ViewError("no such commit \(commit)")
            }
            return (
                try await Review.collectCommit(cfg, info.sha, options: options),
                .commit(sha: info.sha, short: info.short, subject: info.subject),
            )
        }
        var viewBase = defaultBase
        var sinceBranch: String?
        if params.all {
            guard let point = await Review.branchPoint(cfg) else {
                throw ViewError("no default branch to diff against")
            }
            // On the default branch, that is just the default view.
            if point.sha != defaultBase {
                viewBase = point.sha
                sinceBranch = point.name
            }
        }
        var (files, _) = try await Review.collectReview(
            cfg,
            base: viewBase,
            raws: viewBase == defaultBase ? raws : nil,
            options: options,
        )
        // Staging works on the index, so its badges and hunk patches only
        // make sense when the diff is relative to HEAD.
        let head = await Git.revParse(repo, "HEAD")
        if viewBase != head {
            for i in files.indices {
                files[i].stagedState = nil
                for h in files[i].hunks.indices {
                    files[i].hunks[h].staged = false
                }
            }
        }
        return (files, .base(base: viewBase, all: sinceBranch))
    }

    private func apiReview(_ req: Request) async throws -> Response {
        let branch = try await State.currentBranch(repo)
        let options = diffOptions(req)
        let params = ViewParams(req)
        let revisions = stateLock.withLock {
            State.read(stateRoot, branch)["revisions"]?.arrayValue ?? []
        }
        let defaultBase = try await defaultBase()
        let raws = try await Review.gatherRaws(cfg, base: defaultBase, options: options)
        let files: [DiffFile]
        let view: View
        do {
            (files, view) = try await collectView(
                params,
                revisions: revisions,
                defaultBase: defaultBase,
                options: options,
                raws: raws,
            )
        } catch let e as ViewError {
            return .error("\(e)", status: 404)
        }
        var state: [String: JSON] = [:]
        var drafts: [JSON] = []
        try stateLock.withLock {
            state = State.read(stateRoot, branch)
            drafts = state["drafts"]?.arrayValue ?? []
            if try Drafts.reanchor(cfg, files: files, drafts: &drafts, view: view) {
                state["drafts"] = .array(drafts)
                try State.write(stateRoot, branch, state)
            }
        }
        // Viewed marks are per path in the working-tree views, and per
        // commit + path in a commit view.
        let viewedMap = state["viewed"]?.objectValue ?? [:]
        var filesJSON: [JSON] = []
        for f in files {
            var f = f
            let key: String
            if case .commit(let sha, _, _) = view {
                key = "\(sha):\(f.pathOrEmpty)"
            } else {
                key = f.pathOrEmpty
            }
            f.viewedKey = key
            f.viewed = viewedMap[key]?.stringValue == f.sig
            filesJSON.append(f.json)
        }
        let pinned = Set(drafts.compactMap { Git.isSha($0["commit"]) ? $0["commit"].stringValue : nil })
        let point = await Review.branchPoint(cfg)
        let head = await Git.revParse(repo, "HEAD")
        // "All changes" only means something off the default branch, and
        // when it isn't what the default view already shows.
        var allChanges: String?
        if let point, point.sha != head, point.sha != defaultBase {
            allChanges = point.name
        }
        let (commits, moreCommits) = await commitPage(
            revisions: revisions,
            skip: 0,
            limit: max(1, Int(req.queryValue("commits")) ?? Review.commitPageSize),
        )
        var lostCommits: [JSON] = []
        for sha in pinned.sorted() where !(await Git.isAncestor(repo, sha)) {
            lostCommits.append(.string(sha))
        }
        var fingerprint: JSON = .string(raws.fingerprint)
        if case .commit = view {
            fingerprint = .null // A commit never changes, so nothing goes stale.
        }
        return .json(.object([
            "repo": .string(Paths.name(repo)),
            "branch": .string(branch),
            "base": .string(cfg.base),
            "view": view.json,
            "ignoreWhitespace": .bool(options.ignoreWs),
            "head": .string(raws.head),
            "fingerprint": fingerprint,
            "files": .array(filesJSON),
            "drafts": .array(drafts),
            "revisions": state["revisions"] ?? .array([]),
            "commits": .array(commits),
            "moreCommits": .bool(moreCommits),
            "allChanges": allChanges.map { .string($0) } ?? .null,
            "lostCommits": .array(lostCommits),
        ]))
    }

    /// More of the view picker's commit list, without the whole review.
    private func apiCommits(_ req: Request) async throws -> Response {
        let branch = try await State.currentBranch(repo)
        let revisions = stateLock.withLock {
            State.read(stateRoot, branch)["revisions"]?.arrayValue ?? []
        }
        let (commits, more) = await commitPage(
            revisions: revisions,
            skip: max(0, Int(req.queryValue("skip")) ?? 0),
            limit: max(1, Int(req.queryValue("limit")) ?? Review.commitPageSize),
        )
        return .json(.object(["commits": .array(commits), "more": .bool(more)]))
    }

    /// A page of the view picker's commits, and whether more follow it. On
    /// the default branch that is its recent history.
    private func commitPage(
        revisions: [JSON],
        skip: Int,
        limit: Int,
    ) async -> (commits: [JSON], more: Bool) {
        let point = await Review.branchPoint(cfg)
        let head = await Git.revParse(repo, "HEAD")
        let reviewedHead = revisions.reversed()
            .first { $0["headSha"].stringValue != nil }?["headSha"].stringValue
        // One extra commit tells whether there are more to show.
        var commits = await Review.listCommits(
            cfg,
            point: point?.sha == head ? nil : point?.sha,
            reviewedHead: reviewedHead,
            skip: skip,
            limit: limit + 1,
        )
        let more = commits.count > limit
        if more { commits.removeLast() }
        return (commits, more)
    }

    private func apiStatus(_ req: Request) async throws -> Response {
        // Same options the review was fetched with, so fingerprints compare.
        let raws = try await Review.gatherRaws(cfg, base: try await defaultBase(), options: diffOptions(req))
        return .json(.object(["fingerprint": .string(raws.fingerprint), "head": .string(raws.head)]))
    }

    /// A file's lines in the working tree, or at ?rev= (a commit view).
    private func apiFile(_ req: Request) async throws -> Response {
        let rel = req.queryValue("path")
        if rel.isEmpty {
            return .error("missing ?path=", status: 400)
        }
        let rev = req.queryValue("rev")
        if !rev.isEmpty, !Git.isSha(rev) {
            return .error("bad ?rev=", status: 400)
        }
        guard let data = try await Review.fileBytes(cfg, rel: rel, rev: rev.isEmpty ? nil : rev) else {
            return .error("file missing or too large for context expansion", status: 404)
        }
        return .json(.object([
            "path": .string(rel),
            "lines": .array(Diff.splitLines(data).map { .string($0) }),
        ]))
    }

    private func apiRevision(_ req: Request, markdown: Bool) async throws -> Response {
        guard let number = Int(req.queryValue("n")), number >= 0 else {
            return .error("missing ?n=", status: 400)
        }
        let branch = try await State.currentBranch(repo)
        let p = Paths.join(Paths.join(State.branchDir(stateRoot, branch), "revisions"), "\(number).json")
        guard Paths.isFile(p) else {
            return .error("no such revision", status: 404)
        }
        let snap = try JSON.parse(try Paths.readData(p))
        if !markdown { return .json(snap) }
        return .json(.object(["markdown": .string(Markdown.render(snap))]))
    }

    private func apiDrafts(_ req: Request) async throws -> Response {
        let payload = try bodyJSON(req)
        guard let drafts = payload["drafts"].arrayValue else {
            return .error("expected {drafts: [...]}", status: 400)
        }
        let branch = try await State.currentBranch(repo)
        try stateLock.withLock {
            var state = State.read(stateRoot, branch)
            state["drafts"] = .array(drafts)
            try State.write(stateRoot, branch, state)
        }
        return .json(.object(["ok": .bool(true), "count": .int(drafts.count)]))
    }

    private func apiViewed(_ req: Request) async throws -> Response {
        let payload = try bodyJSON(req)
        guard
            let path = payload["path"].stringValue, let sig = payload["sig"].stringValue,
            let viewed = payload["viewed"].boolValue
        else {
            return .error("expected {path, sig, viewed}", status: 400)
        }
        let branch = try await State.currentBranch(repo)
        try stateLock.withLock {
            var state = State.read(stateRoot, branch)
            var viewedMap = state["viewed"]?.objectValue ?? [:]
            viewedMap[path] = viewed ? .string(sig) : nil
            state["viewed"] = .object(viewedMap)
            try State.write(stateRoot, branch, state)
        }
        return .json(.object(["ok": .bool(true)]))
    }

    private func apiResetHistory(_ req: Request) async throws -> Response {
        let payload = try bodyJSON(req)
        guard let scope = payload["scope"].stringValue, scope == "branch" || scope == "all" else {
            return .error("expected {scope: \"branch\"|\"all\"}", status: 400)
        }
        let branch = try await State.currentBranch(repo)
        let stats = try stateLock.withLock {
            try State.wipeHistory(stateRoot, branch, allBranches: scope == "all")
        }
        return .json(.object([
            "ok": .bool(true),
            "reviews": .int(stats.reviews),
            "branches": .int(stats.branches),
        ]))
    }

    private func apiSubmit(_ req: Request) async throws -> Response {
        let payload = try bodyJSON(req)
        // An empty list is a valid review: it approves the changes.
        guard let comments = payload["comments"].arrayValue else {
            return .error("expected {comments: [...]}", status: 400)
        }
        let branch = try await State.currentBranch(repo)
        let options = DiffOptions(
            ignoreWs: payload["ignoreWs"].isTrue,
            context: payload["context"].intValue ?? DiffOptions.defaultContext,
        )
        let viewParams = ViewParams(payload["view"])
        let defaultBase = try await defaultBase()
        let revisions = stateLock.withLock {
            State.read(stateRoot, branch)["revisions"]?.arrayValue ?? []
        }
        // Freeze the diff the way the reviewer saw it, for the audit trail
        // (comments carry their own excerpts either way).
        var files: [DiffFile]
        var view: View
        do {
            (files, view) = try await collectView(
                viewParams,
                revisions: revisions,
                defaultBase: defaultBase,
                options: options,
            )
        } catch is ViewError {
            (files, view) = try await collectView(
                ViewParams(),
                revisions: revisions,
                defaultBase: defaultBase,
                options: options,
            )
        }
        // The checkpoint the next "since" view diffs against.
        let tree = try await Review.snapshotTree(cfg)
        let headSha = await Git.revParse(repo, "HEAD")
        let head = try await Git.runText(repo, ["rev-parse", "--short", "HEAD"]).trimmed
        var commits: [String: JSON] = [:]
        for c in comments {
            guard Git.isSha(c["commit"]), let sha = c["commit"].stringValue, commits[sha] == nil else { continue }
            let info = await Review.commitInfo(cfg, sha)
            let gone = !(await Git.isAncestor(repo, sha))
            commits[sha] = .object([
                "sha": .string(sha),
                "short": .string(info?.short ?? String(sha.prefix(7))),
                "subject": .string(info?.subject ?? ""),
                "time": .int(info?.time ?? 0),
                "gone": .bool(gone),
            ])
        }
        let submittedAt = State.nowISO()
        var revision = 0
        var revisionsOut: JSON = .array([])
        var markdown = ""
        try stateLock.withLock {
            var state = State.read(stateRoot, branch)
            let existing = state["revisions"]?.arrayValue ?? []
            revision = (existing.last?["revision"].intValue ?? 0) + 1
            let snapshot: JSON = .object([
                "revision": .int(revision),
                "branch": .string(branch),
                "base": .string(cfg.base),
                "baseSha": .string(defaultBase),
                "head": .string(head),
                "headSha": headSha.map { .string($0) } ?? .null,
                "submittedAt": .string(submittedAt),
                "view": view.json,
                "commits": .object(commits),
                "comments": .array(comments),
                "files": .array(files.map { $0.json }),
            ])
            try State.writeJSONAtomic(
                Paths.join(Paths.join(State.branchDir(stateRoot, branch), "revisions"), "\(revision).json"),
                snapshot,
            )
            let entry: JSON = .object([
                "revision": .int(revision),
                "submittedAt": .string(submittedAt),
                "head": .string(head),
                "headSha": headSha.map { .string($0) } ?? .null,
                "tree": .string(tree),
                "commentCount": .int(comments.count),
            ])
            state["revisions"] = .array(existing + [entry])
            state["drafts"] = .array([])
            try State.write(stateRoot, branch, state)
            markdown = Markdown.render(snapshot)
            revisionsOut = state["revisions"] ?? .array([])
        }
        return .json(.object([
            "ok": .bool(true),
            "revision": .int(revision),
            "revisions": revisionsOut,
            "markdown": .string(markdown),
        ]))
    }

    /// Stage/unstage a whole file or a single hunk. Requires a writable
    /// .git; failures (e.g. read-only mounts) surface as error toasts.
    private func apiStage(_ req: Request) async throws -> Response {
        let payload = try bodyJSON(req)
        let action = payload["action"].stringValue
        guard let rel = payload["path"].stringValue, !rel.isEmpty else {
            return .error("missing path", status: 400)
        }
        _ = try Review.safeRepoPath(repo, rel) // traversal guard; git does the real work
        var paths = [rel]
        if let oldRel = payload["oldPath"].stringValue, !oldRel.isEmpty {
            _ = try Review.safeRepoPath(repo, oldRel)
            paths.append(oldRel)
        }
        switch action {
        case "stage-file":
            try await Git.run(repo, ["add", "--"] + paths)
        case "unstage-file":
            try await Git.run(repo, ["reset", "-q", "HEAD", "--"] + paths)
        case "stage-hunk", "unstage-hunk":
            guard let hunkJSON = payload["hunk"].objectValue else {
                return .error("missing hunk", status: 400)
            }
            // The shown hunk may come from a `-w` diff, or span both staged
            // and unstaged changes, so it isn't applied as is. Instead, apply
            // the unstaged (worktree side) or staged (HEAD side) hunks whose
            // changes overlap it.
            let target = try Hunk(json: .object(hunkJSON))
            let staging = action == "stage-hunk"
            let raw = try await Git.runText(
                repo,
                ["diff", "--no-color"] + (staging ? [] : ["--cached"]) + ["--", rel],
            )
            let side: Hunk.Side = staging ? .new : .old
            let hunks = (Diff.parseUnifiedDiff(raw).first?.hunks ?? [])
                .filter { $0.changesOverlap(other: target, side: side) }
            guard !hunks.isEmpty else {
                return .error(staging ? "nothing to stage" : "nothing to unstage", status: 409)
            }
            var args = ["apply", "--cached", "--whitespace=nowarn"]
            if !staging {
                args.append("--reverse")
            }
            args.append("-")
            try await Git.run(repo, args, input: Drafts.hunksPatch(path: rel, hunks: hunks))
        default:
            return .error("unknown action", status: 400)
        }
        return .json(.object(["ok": .bool(true)]))
    }
}
