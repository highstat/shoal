# Shoal
DD := build/dd
APP := $(DD)/Build/Products/Debug/Shoal.app
CLI := $(DD)/Build/Products/Debug/shoal-cli

.PHONY: project build run cli smoke clean deps dmg

project:
	./scripts/fetch-vlckit.sh
	./scripts/gen-config.sh
	xcodegen generate

build: project
	xcodebuild -project Shoal.xcodeproj -scheme Shoal -configuration Debug -derivedDataPath $(DD) build

run: build
	open $(APP)

cli: project
	xcodebuild -project Shoal.xcodeproj -scheme shoal-cli -configuration Debug -derivedDataPath $(DD) build

# Downloads 15 MB of Big Buck Bunny (CC BY, Blender Foundation) through the engine, then deletes it.
smoke: cli
	curl -fsSL -o build/bbb.torrent https://webtorrent.io/torrents/big-buck-bunny.torrent
	$(CLI) build/bbb.torrent --dir build/smoke --state build/smoke-state --seconds 90 --stop-after-mb 15 --cleanup

clean:
	rm -rf build dist Shoal.xcodeproj Config/Libtorrent.xcconfig

.PHONY: test-review
test-review: cli
	$(CXX) -std=c++17 $$(pkg-config --cflags libtorrent-rasterbar) -I$$(brew --prefix)/include -IEngine tests/review_flow.cpp $(DD)/Build/Products/Debug/libShoalEngine.a -L$$(brew --prefix)/lib $$(pkg-config --libs libtorrent-rasterbar) -o build/test-review
	@root=$$(mktemp -d); trap 'rm -rf "$$root"' EXIT; build/test-review "$$root"

# Static universal libtorrent and OpenSSL in build/deps (a few minutes, cached).
deps:
	./scripts/build-deps.sh

# Universal Shoal.app without Homebrew run-time dependencies, packed into dist/Shoal-<version>.dmg.
dmg:
	./scripts/make-dmg.sh
