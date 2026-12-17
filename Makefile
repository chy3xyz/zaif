ZIG ?= zig

.PHONY: build test smoke scenarios live fmt ci install dist clean

build:
	$(ZIG) build

test:
	$(ZIG) build test

smoke: build
	python3 tools/ai-smoke/run.py

# Scenario tests: short stories that chain features (first-day, facets-memory,
# migrate-old, attach, capabilities, prompt-surface).
scenarios: build
	python3 tools/scenarios/run.py

live: build
	ZAIF_AI_LIVE=1 python3 tools/ai-smoke/live.py

fmt:
	$(ZIG) fmt src build.zig

ci: fmt test smoke scenarios

install:
	$(ZIG) build --prefix $(HOME)/.local

# Build the ReleaseSafe archive the release workflow attaches. TARGET defaults
# to this host and VERSION to git describe; pass both for a tagged archive.
dist:
	ZIG="$(ZIG)" TARGET="$(TARGET)" VERSION="$(VERSION)" ./tools/release.sh

clean:
	rm -rf zig-out .zig-cache
