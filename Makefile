# Shoal
DD := build/dd
APP := $(DD)/Build/Products/Debug/Shoal.app
CLI := $(DD)/Build/Products/Debug/shoal-cli

.PHONY: project build run cli smoke clean

project:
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
	rm -rf build Shoal.xcodeproj Config/Libtorrent.xcconfig
