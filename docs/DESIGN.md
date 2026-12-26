# gandalf — design notes

For maintainers and agents. The README is the user-facing intro; this covers
the layout, the invariants, and the decisions that aren't obvious from the
code.

## Layout

- `GandalfServer/` — Swift package. `GandalfCore` is the library;
  `gandalf` is the CLI (argument parsing, then `App.run`). Version lives in
  `Sources/gandalf/Version.swift`.
  - `Server.swift` (SwiftNIO, loopback only, requests on a thread pool since
    git blocks), `Daemon.swift` (pages, embedded UI, per-repo dispatch),
    `Router.swift` (one repo's API), `Recents.swift`, `Review.swift` (diffs,
    snapshots, commit list), `Diff.swift` (unified-diff parser),
    `Drafts.swift` (re-anchoring, hunk patches), `State.swift`,
    `Markdown.swift` (agent handoff), `JSON.swift`, and git/path/text helpers.
- `public/` — the UI: plain HTML/CSS/JS, compiled into the binary via
  `.embedInCode` (through the `Sources/GandalfCore/public` symlink). A new
  file needs an entry in `uiFiles` in `Daemon.swift`; a test enforces it.
  UI changes need a rebuild.
- `tests/` — node tests for the pure parts of `app.js` (row building, split
  pairing, selection anchoring, file tree) and `syntax.js`.
- `vendor/` — licenses for third-party code vendored into `public/`.
- `GandalfRelease/` — `gandalf-release`, which tests, builds, signs,
  notarizes, tags `v<version>`, and publishes a GitHub release. macOS only.
- `gandalf` — symlink to the release build, for running from a checkout.

## Checks

```sh
(cd GandalfServer && swift build -c release && swift test)
node --check public/app.js
node --check public/picker.js
node tests/test_buildrows.js
node tests/test_syntax.js
node tests/test_filetree.js
```

For end-to-end checks, script a throwaway fixture repo and run
`gandalf start --port <spare>`; set `XDG_CONFIG_HOME` to keep recents out of
your own. Visual changes can be checked with headless
Firefox via `geckodriver`.

## Invariants

Ask before relaxing any of these.

- **Apple-only dependencies** for the server (SwiftNIO, Argument Parser,
  Crypto); no npm, CDN, or web fonts. Builds on macOS and Linux. The one
  third-party UI dependency is highlight.js, vendored (see Highlighting).
- **No network.** Binds `127.0.0.1`; strict CSP in `index.html` (so no
  inline styles); Host and Origin checks against DNS rebinding and
  cross-site requests.
- **Read-only `.git` works.** Git calls use `--no-optional-locks`. Staging is
  the only write into `.git` and fails gracefully. Snapshots go to gandalf's
  own object store.
- **Never auto-refresh.** Drift shows a "diff is out of date" banner; the
  view never moves on its own.
- **Predictable comment anchoring** (below); no fuzzy matching.
- **Single-level threads.** Replies attach to a root, never to a reply.
- **Deterministic JSON.** Everything goes through `JSON`, which sorts keys.
- **State at `<repo root>/.gandalf/`** (`--state-dir` overrides), excluded
  from the diff. The only state elsewhere is the picker's recents, in
  `~/.config/gandalf/`.
- **Firefox on macOS** is the target browser.

## Daemon

One server reviews every repo. A review page's path is its repo root (other
paths in the repo redirect there; non-repos get the picker), and its query
carries `base` and `stateDir`. The page passes all three to every API call,
and the daemon keeps a `Router` per combination, sharing one state lock.
`gandalf open` checks `/api/hello` for a running daemon, warning on a version
mismatch, and otherwise starts one in the foreground.

## Views

| View | Old side → new side | Query |
| --- | --- | --- |
| Uncommitted changes (default) | `--base` → working tree | — |
| Since review rN | rN's snapshot → working tree | `since=N` |
| One commit | first parent → commit | `commit=SHA` |
| All changes since main | branch point → working tree | `all=1` |

- `--base` resolves to its merge-base with HEAD, so `--base main` shows what
  the branch changed.
- The commit list is HEAD's first-parent history back to the branch point
  (merge-base with `origin/HEAD`, `main`, or `master`); on the default branch
  itself, its recent history. The picker lists 10 at a time: `/api/review`
  returns the first `commits=N` (default 10) and `moreCommits`, and "Show
  more commits…" appends pages from `/api/commits?skip=&limit=` without
  reloading the diff.
- Staging is offered only when the old side is HEAD. A shown hunk is never
  applied as is (under `-w` it isn't a valid patch, and it may mix staged and
  unstaged changes): staging applies the unstaged hunks whose changed lines
  overlap it, and unstaging reverse-applies the overlapping staged ones. So
  under `-w`, staging a hunk also stages hidden whitespace changes within it.

## Snapshots

Nothing need be committed between reviews, so finishing a review snapshots
the working tree as a git tree (temporary index, `GIT_OBJECT_DIRECTORY` set to
`.gandalf/objects` with `.git` as an alternate). "Since rN" is then a plain
tree diff, unaffected by commits or rebases. A `git gc` can prune blobs an old
snapshot relied on; that surfaces as the stale-view fallback.

**Wipe review history** deletes revisions and snapshots but keeps drafts and
Viewed marks. It's the only destructive action, so it sits behind the gear
menu and a confirmation.

## Comments

- **Anchoring:** a new-side draft follows the exact lines it quotes. On load,
  it's re-located by verbatim search of the working tree, nearest the old
  position winning; if the lines are gone, it detaches and shows its excerpt.
  Old-side drafts (on deleted lines) never move, and only anchor in views
  with the same old side.
- In split view, a selection with any new-side line anchors on the new side;
  only an all-deletions selection anchors on the old side, since mixed
  old-side anchors would detach on reload.
- **Surfaces:** comments made in a commit view are pinned to that commit and
  never re-anchored. Other views show a note linking to them. Comments on
  commits no longer in history collect in their own bucket.
- Half-written comments are never dropped implicitly: replacing an open form
  stashes it as an unfinished draft. Only Cancel or Esc discards.
- A review with no comments is an approval, and still checkpoints.

## Fold vs. Viewed

Folding is just display. Viewed collapses the file, resets expanded context,
and is keyed to a signature of the file's diff, so it clears when the diff
changes.

## Handoff

Finishing writes `revisions/<n>.json` (comments + the diff as seen), the
snapshot, and `.gandalf/pending-review.md`. The markdown is self-describing,
so an agent needs no knowledge of gandalf: "Line N" means the working tree
now, and commit-pinned comments get their own sections.

## State

```
.gandalf/
  pending-review.md      # latest review only
  objects/               # snapshot trees, shared across branches
  branches/<branch>/
    state.json           # drafts, viewed marks, revision index
    revisions/<n>.json
```

Detached HEAD uses `detached-<sha>`. Writes are atomic, under a process-wide
lock.

## Highlighting

`public/highlight.min.js` is highlight.js's prebuilt "common" bundle, vendored
unmodified apart from a header comment (version, source, how to update); its
license is in `vendor/highlight.js/`. `syntax.js` wraps it: languages come
from hljs's own extension aliases plus a few extras (`.m`, `Makefile`). Each
side of each visible stretch of a diff is highlighted as one document, then
split back into lines. We only call `hljs.highlight`, which is pure string
work; never `highlightAll` or the other DOM helpers.

## Known limits

- The staleness fingerprint doesn't hash untracked files' contents.
- Highlighting can't see past the visible lines, so a hunk starting inside a
  block comment, multiline string, or fenced code block is misread.
- Identical duplicate hunks can confuse the per-hunk staged badge.
