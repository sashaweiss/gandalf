# `make release` reads the signing identity and notary profile from
# release-identity.json:
# {
#   "signingIdentity": "Developer ID Application: ...",
#   "notaryProfile": "..."
# }

.PHONY: install test format release

install:
	swift build --package-path GandalfServer -c release

# Set SCRATCH to build the Swift tests somewhere other than .build.
SCRATCH :=

test:
	swift test --package-path GandalfServer \
		$(if $(SCRATCH),--scratch-path "$(SCRATCH)")
	node --check public/app.js
	node --check public/picker.js
	node tests/test_buildrows.js
	node tests/test_syntax.js
	node tests/test_worddiff.js
	node tests/test_filetree.js

format:
	swiftformat .

# Set VERBOSE (e.g., `make release VERBOSE=1`) to show each step's output.
VERBOSE :=

# Extra gandalf-release flags go in ARGS, e.g. `make release ARGS=--dry-run`.
# Build and run separately, not with `swift run` because `swiftly` may set env
# vars that mess with xcodebuild.
release:
	@swift build $(if $(VERBOSE),,--quiet) --package-path GandalfRelease
	@$$(swift build --package-path GandalfRelease --show-bin-path)/gandalf-release \
		$(if $(VERBOSE),--verbose) $(ARGS)
