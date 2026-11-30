<p align="center"><img src="design/icon.png" width="128" alt="Shoal icon"></p>

<h1 align="center">Shoal</h1>

<p align="center">A native BitTorrent client for the Mac that checks what's inside a torrent before it downloads anything.</p>

Shoal is early. It downloads, shares, resumes after a restart and blocks fake torrents, but there is no release build yet (see [Status](#status)). The design is a first pass and will change.

## What it does

Every download is drawn as a metro line, from Added through Contents checked and Connected to Ready, with the train showing where it is and the time left on the right. Torrents are grouped into numbered lines by what they hold: films, series, apps and systems, music.

Before any data is downloaded, Shoal reads the torrent's file list and stops it if something looks wrong:

- a program named like a video, such as `movie.mp4.exe`
- a Windows program inside a torrent that looks like a film or a series
- a torrent named like a video with no video in it
- Windows shortcut (`.lnk`) files

A video packed in an archive is allowed with a warning. A blocked torrent shows the reason in plain words and has a "Download anyway" button. For magnet links the check runs as soon as the file list arrives; until then libtorrent is held in upload mode, so no file data is requested. The CLI smoke test checks this: the downloaded byte count stays at zero while a torrent is held.

The rest is what you'd expect from a Mac app:

- adding magnet links from the browser, `.torrent` files from Finder, drag and drop, or ⌘V
- choosing which files to download, and downloading in order so you can watch while it downloads
- pause, resume, remove with or without the files, and show in Finder
- picking up where it left off after a restart
- a menu bar item that shows when everything will be ready
- speed limits, and making Shoal the default app for magnet links and `.torrent` files
- English and Russian, following the system language

## Build

You need Xcode 26 or later and Homebrew.

```bash
brew install libtorrent-rasterbar xcodegen pkg-config
git clone https://github.com/highstat/shoal.git
cd shoal
make run
```

`make project` writes `Config/Libtorrent.xcconfig` from `pkg-config`, so the C++ wrapper is compiled with exactly the defines Homebrew's libtorrent was built with, then generates the Xcode project from `project.yml`. Open `Shoal.xcodeproj` after that if you prefer Xcode.

`make smoke` builds `shoal-cli` and downloads 15 MB of Big Buck Bunny through the engine, then deletes it.

## How it's put together

```
Engine/    C++ wrapper over libtorrent with a small C API (shoal_core.h)
Shared/    Engine.swift: owns the session on one serial queue, publishes Sendable snapshots
App/       SwiftUI app: Store (main actor), main window, inspector, menu bar, settings
CLI/       shoal-cli, the same engine without UI, for tests
design/    product notes, the design direction and the HTML mockup
```

All libtorrent calls happen on one queue. About once a second the engine asks libtorrent for status updates and hands immutable snapshots to the main actor. Each transfer is its own `@Observable` object, so an update only redraws that row. Resume data lives in `~/Library/Application Support/Shoal/`.

## Status

Working: the engine, the contents check, the main window, the inspector, the menu bar, settings, resume after restart, and the magnet and `.torrent` handlers.

Not done yet:

- Release builds. The current build links Homebrew's libtorrent, Boost and OpenSSL dynamically from `/opt/homebrew`, for Apple silicon only, so it won't run on a Mac without them. A release needs libtorrent and OpenSSL built statically for both architectures. Until then there is no DMG.
- Rules from the plan: pause on battery, slow down during calls, only through VPN.
- Notifications, feeds, Shortcuts, widgets, Spotlight and a Quick Look preview for `.torrent` files.
- Dark mode tuning and the rest of the visual design.

## Credits

Shoal is built on [libtorrent](https://www.libtorrent.org) by Arvid Norberg (BSD license). The mockup in `design/` uses frames from Big Buck Bunny and Sintel by the Blender Foundation (CC BY 3.0).

## License

MIT. See [LICENSE](LICENSE).
