ZIG ?= zig

.PHONY: build test smoke live fmt ci install clean

build:
	$(ZIG) build

test:
	$(ZIG) build test

smoke: build
	python3 tools/ai-smoke/run.py

live: build
	ZAIF_AI_LIVE=1 python3 tools/ai-smoke/live.py

fmt:
	$(ZIG) fmt src build.zig

ci: fmt test smoke

install:
	$(ZIG) build --prefix $(HOME)/.local

clean:
	rm -rf zig-out .zig-cache
