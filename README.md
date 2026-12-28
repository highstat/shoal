<p align="center"><img src=".github/icon.png" width="92" alt=""></p>

<h1 align="center">Shoal</h1>

<p align="center">A native BitTorrent client for macOS. See the files, spot suspicious names and choose what to save.</p>

<p align="center"><a href="https://github.com/highstat/shoal/releases/latest"><b>Download for Mac</b></a> · <a href="#install">Installation</a> · <a href="docs/Guide.md">Guide</a> · <a href="CHANGELOG.md">Release notes</a></p>

![Shoal on macOS with two local downloads in progress, a paused transfer and two completed transfers](.github/screenshots/transfers.png)

Shoal is free and open source. It runs on macOS 14 or later on Apple silicon and Intel, in English and Russian. The screenshots show local test transfers in version 0.3.0. Check the [release number](https://github.com/highstat/shoal/releases/latest) for the features available in the published DMG.

## Try it with one torrent

1. Open a `.torrent` in Finder, drop it onto Shoal, or paste magnet links with **⌘V**. Put each link on its own line.
2. Filter the list by a name or extension. Type `.mp4` and click **Only Matches** to keep just those matches. Clear the filter to check the full list. Your selection stays put.
3. Check the selected size and destination. If you already have some of the files, choose **Use Existing Files** to verify the pieces on disk.
4. Open **Details** with **⌘I** to see the file list, prioritize a file or find out why a transfer has stopped. Search works on names inside the torrent too.

| Choose files | Review a suspicious name |
| --- | --- |
| [![Three of eight files selected for download](.github/screenshots/select.png)](.github/screenshots/select.png) | [![Shoal flags a .command file disguised as a movie and offers to add it paused](.github/screenshots/warning.png)](.github/screenshots/warning.png) |

### What the check can tell you

A torrent described as a film might contain `Northern Lights.mp4.command`. Finder can run a command file as a script. Shoal reads the file list and stops this transfer before requesting its payload. You can cancel or add it paused for inspection. Resuming the rest of the queue keeps the block in place.

The check uses filenames and sizes. It can miss harmful content and flag legitimate software. It cannot establish that a file is safe. Opening a magnet link requires network access to retrieve metadata. Other peers and trackers may see your IP address during that step.

Read [how the checks and network controls work](docs/Guide.md#privacy-and-file-checks) before using Shoal on a sensitive network.

## Install

Download `Shoal.dmg` from [GitHub Releases](https://github.com/highstat/shoal/releases/latest), open it and drag Shoal to Applications. Homebrew is only needed for building from source.

**The app is ad-hoc signed and has not been notarized by Apple.** macOS may block the first launch. If you trust the source and want to proceed, try opening it once, then use **System Settings → Privacy & Security → Open Anyway** for Shoal. [Apple explains the prompt and its risks](https://support.apple.com/en-us/102445).

From 0.3.0 onward, the release provides `SHA256SUMS`. To check a download, run `shasum -a 256 ~/Downloads/Shoal.dmg` and compare the result with the entry for that filename. A matching checksum confirms file integrity. It does not verify the identity of the developer.

## More ways to use Shoal

- Press Space on a `.torrent` in Finder for a local Quick Look preview.
- Import completed Transmission downloads with **⇧⌘I**. Shoal checks the pieces and leaves imported transfers paused.
- Choose **Prepare for Playback** to prioritize the start of a video and see how much has been verified. The built-in VLCKit player supports subtitles, audio tracks and volume controls. Some formats need the complete file.
- Set sharing goals, speed schedules, battery and network rules, RSS or Atom subscriptions, and folders for completed downloads. See the [guide](docs/Guide.md) for details.
- Use the menu bar to check progress and click a completion notification to return to Shoal.

## Build and test

Use Xcode 26 or later and Homebrew. Run the following commands in Terminal.

```bash
brew install libtorrent-rasterbar xcodegen pkg-config
git clone https://github.com/highstat/shoal.git
cd shoal
make test
make build
make cli
```

`make run` opens the debug build. `make project` downloads the pinned VLCKit bundle, writes the libtorrent flags from `pkg-config` and generates the Xcode project. The local build uses Homebrew's libtorrent. The universal release uses the pinned library with Shoal's TCP preference patch.

`make test` checks the engine, network settings, selection and metadata readers using local fixtures. It needs no public swarm. `make smoke` is a separate network test using the Blender Foundation’s Big Buck Bunny torrent.

For a universal build, install `cmake ninja boost uv` with Homebrew and run `make dmg`. The script builds OpenSSL and libtorrent, tests the bundled engine, checks for local build paths, verifies both architectures and checks the signature inside the mounted image. The DMG and checksums appear in `dist/`.

## Feedback

[Report a bug](https://github.com/highstat/shoal/issues/new/choose) with the Shoal version, macOS version, processor and steps to reproduce it. Please redact private file paths, magnet links, tracker passkeys and IP addresses.

## Credits and license

Shoal’s original code is [MIT licensed](LICENSE). The engine uses Arvid Norberg’s [libtorrent](https://www.libtorrent.org/) under its BSD license. The built-in player dynamically links VideoLAN’s [VLCKit](https://code.videolan.org/videolan/VLCKit) under [LGPL 2.1](Licenses/VLCKit-LGPL-2.1.txt). The release build uses [OpenSSL](https://www.openssl.org/) under [Apache 2.0](Licenses/OpenSSL-Apache-2.0.txt). The distribution includes the [license notices](Licenses/) in the app’s Resources folder.
