<p align="center"><img src=".github/icon.png" width="128" alt="Shoal icon"></p>

<h1 align="center">Shoal</h1>

<p align="center">A native BitTorrent client for the Mac that checks what's inside a torrent before it downloads anything.</p>

Shoal is early: it downloads, shares, resumes after a restart and blocks fake torrents. See [Status](#status) for what is missing.

## Download

Get `Shoal.dmg` from the [latest release](../../releases/latest), open it and drag Shoal to Applications. It runs on macOS 14 or later, on Apple silicon and Intel.

Shoal isn't notarized by Apple yet, so the first launch is blocked. Open System Settings › Privacy & Security and click Open Anyway next to the Shoal message. macOS remembers the choice.

## What it does

The queue shows the filename, progress, time left and one action. Open Details (⌘I) for the route, file list and connection diagnostics. With a stalled transfer, the row reports what the engine knows about its peers, queue and rate limit.

Before starting a torrent, choose the files and destination. The sheet compares the selected size with space on that volume. Use Existing Files points Shoal at a previous download and verifies its pieces. The same command in Details can reconnect an existing transfer after moving its folder.

Download Next temporarily prioritizes one selected file. The priority survives a restart and returns to normal on completion or cancellation. Watch opens the selected video in its default player. During download, the button requires a verified starting buffer and a video that macOS can already read.

Before any data is downloaded, Shoal reads the torrent's file list and stops it if something looks wrong:

- a program named like a video, such as `movie.mp4.exe`
- a Windows program inside a torrent that looks like a film or a series
- a torrent named like a video with no video in it
- Windows shortcut (`.lnk`) files

A video packed in an archive is allowed with a warning. A blocked torrent shows the reason in plain words and has a "Download anyway" button. For magnet links the check runs as soon as the file list arrives; until then libtorrent is held in upload mode, so no file data is requested. The CLI smoke test checks this: the downloaded byte count stays at zero while a torrent is held.

Watch plays the video in Shoal's own player, built on VLCKit, so MKV, AVI, HEVC and files that are still downloading all play, with embedded or side-by-side subtitles and a choice of audio track. You can switch to the system player or any app in Settings.

Privacy and laptop rules, in Settings:

- **VPN only.** All traffic is bound to the VPN device; when the VPN drops, everything pauses at once and router port mapping and local discovery stay off.
- **Encryption** can be required for every peer connection.
- **IP blocklist** from a P2P or eMule DAT list, by address or file, plain or gzip.
- **Pause on battery** and **on a phone hotspot or in Low Data Mode**, and **slow down during calls** (when an app is using the microphone). A bar above the list says why downloads are held, with Resume Anyway where it makes sense.

**App Updates** is a beta and is off by default. Turn it on in Settings › General › Beta, and it appears in the sidebar and under File › App Updates (⇧⌘U). It looks at the apps in Applications and finds newer versions from official sources: the app's own Sparkle update feed, the Mac App Store, and Homebrew's cask catalogue (matched by bundle ID, never by an ambiguous name). It shows what's new and downloads the developer's file into your download folder, marked as downloaded from the web so Gatekeeper checks it, and looked up on VirusTotal when you have a key. It never changes an installed app.

**VirusTotal** checks programs, installers and archives with your own free API key: paste it in Settings › VirusTotal, where Shoal tries it with one lookup before saving it to the Keychain. Each file is looked up by its SHA-256 as soon as that file finishes, without waiting for the rest of the torrent; a torrent only carries piece hashes, so there is nothing to look up before the files arrive. Only the fingerprint leaves your Mac; uploading a file VirusTotal hasn't seen is a separate, confirmed step. Three or more detections mark the transfer red. Any file on disk can be checked from File › Check a File with VirusTotal (⇧⌘K).

**A script of your own** can run when a download finishes (Settings › General). It gets the full path, name, folder and info hash as arguments, and `SHOAL_PATH`, `SHOAL_NAME`, `SHOAL_FOLDER`, `SHOAL_HASH`, `SHOAL_SIZE`, `SHOAL_KIND` in the environment, after smart sorting has moved the files. Values are passed as arguments, never through a shell command line, and blocked torrents never run it. Output goes to `~/Library/Logs/Shoal/completion-script.log`. For example, a Telegram message:

```sh
#!/bin/sh
curl -s "https://api.telegram.org/bot$TOKEN/sendMessage" \
  --data-urlencode chat_id="$CHAT_ID" --data-urlencode text="Downloaded: $SHOAL_NAME"
```

**Speed schedule** switches to other limits for part of the day on chosen weekdays (for example slower from 08:00 to 23:00, unlimited at night); windows can cross midnight. **Sharing goals** stop a finished download once its ratio reaches a target or after a number of days, by pausing it or removing it from the list while keeping the files.

**Smart sorting** moves finished downloads out of the download folder: films to Movies, series to a folder per show and season (`TV Shows/Show/Season 1`), music to Music, apps to their own folder. Transfers keep sharing from the new place.

**Feeds** (⇧⌘F) subscribe to RSS or Atom feeds with a word filter (`show 1080p -cam`). New matching items are added automatically and still go through the contents check; items already in a feed when you add it are skipped.

The rest is what you'd expect from a Mac app:

- adding magnet links from the browser, `.torrent` files from Finder, drag and drop, or ⌘V
- choosing which files to download, and downloading in order so you can watch while it downloads
- pause, resume, remove with or without the files, and show in Finder
- picking up where it left off after a restart
- macOS notifications when the selected files finish downloading, configurable in Settings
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

`make dmg` builds a release: `scripts/build-deps.sh` compiles OpenSSL and libtorrent as static universal libraries (a few minutes the first time, then cached in `build/deps`), the app is built for arm64 and x86_64 and checked to load nothing outside the system, and the result is packed into `dist/Shoal-<version>.dmg`. It needs `brew install cmake ninja boost` and [uv](https://docs.astral.sh/uv/) or pipx. Pushing a `v<version>` tag builds the same disk image on GitHub and publishes a release.

`make smoke` builds `shoal-cli` and downloads 15 MB of Big Buck Bunny through the engine, then deletes it.

## How it's put together

```
Engine/    C++ wrapper over libtorrent with a small C API (shoal_core.h)
Shared/    Engine.swift: owns the session on one serial queue, publishes Sendable snapshots
App/       SwiftUI app: Store (main actor), main window, inspector, menu bar, settings
CLI/       shoal-cli, the same engine without UI
scripts/   dependency builds, the disk image and its background
```

All libtorrent calls happen on one queue. About once a second the engine asks libtorrent for status updates and hands immutable snapshots to the main actor. Each transfer is its own `@Observable` object, so an update only redraws that row. Resume data lives in `~/Library/Application Support/Shoal/`.

## Status

Working: the engine, the contents check, the main window, the inspector, the menu bar, settings, resume after restart, and the magnet and `.torrent` handlers.

Not done yet:

- Notarization. Releases are ad-hoc signed, so macOS asks to allow the first launch.
- Shortcuts, widgets and Spotlight.

## Credits

Shoal is built on [libtorrent](https://www.libtorrent.org) by Arvid Norberg (BSD license). The player uses [VLCKit](https://code.videolan.org/videolan/VLCKit) by VideoLAN, linked dynamically and shipped unmodified under the LGPL 2.1 (see `Licenses/`); `scripts/fetch-vlckit.sh` downloads the exact binary release.

## License

Shoal’s original code is MIT licensed. See [LICENSE](LICENSE).
