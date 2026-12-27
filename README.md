# gandalf 📖

> "this code shall eventually pass"

A local-only "code review" tool designed for working alongside an AI agent.

Review and comment on uncommitted changes in a browser-based UI powered by a local Swift server, then easily copy-paste feedback to an agent.

`gandalf` is a self-contained binary that makes no network requests, and depends only on `git`, a browser, and Swift packages shipped by Apple. It persists review and app state in ~/.config/gandalf.

## Installing

`gandalf` is a Swift CLI that runs a local HTTP server serving embedded HTML/CSS/JS.

To install, download the appropriate [release](https://github.com/sashaweiss/gandalf/releases) for your system (e.g., `-macos-arm64.zip`). Unzip it, and add it to your `PATH`.

### Building from source

Alternatively, build `gandalf` from source. From the repo root:

```sh
swift build -c release --package-path GandalfServer
./gandalf <command> # symlink to the built product
```

### Releases

For releasing, see `GandalfRelease/`.

## Quickstart

From a repo you want to review, simply run:

```sh
gandalf open
```

This starts the `gandalf` server, and opens a `gandalf` tab for the repo.

Alternatively, you can start the server (and open repo tabs later) by running:

```sh
gandalf start
```

See `gandalf --help` for full usage.

### Shell completions

To generate completions for `gandalf` for a given shell (such as `zsh`), run:

```sh
gandalf --generate-completion-script <shell>
```

You can use this to add `gandalf` completions to your shell by adding the following to your shell config:

```sh
source <(gandalf --generate-completion-script <shell>)
```

### Reviewing

Review should be familiar if you've used browser-based code-review tools before. Submitting a review provides you with self-describing, copy-paste-ready feedback in Markdown.

Submitting a review "checkpoints" changes, such that you can subsequently re-review only the diff since your last submitted review.

## Resources

See also: [docs/](docs/).
