# Using Shoal

[Download and installation](../README.md#install) · [Release notes](../CHANGELOG.md)

## The queue

Paste one magnet per line or choose multiple torrent files. Shoal opens each review in order. **Cancel** skips one review. **Cancel All** closes every remaining review in the batch. Click the checkbox next to a folder to select its contents.

Filter by any part of a path. **Only Matches** replaces the selection. **Select Matches** adds to it, and **Deselect Matches** removes just those files. The count below the list includes selected files hidden by the filter. For example, filter for `.mp4` and click **Only Matches**, then filter for `.srt` and click **Select Matches** to include subtitles. Clear the filter to review everything before starting.

The sidebar counts active downloads, sharing, paused transfers and completed downloads. A completed file can still be sharing. **Pause All** stops sharing too. **Resume All** leaves blocked transfers alone. The bottom bar shows total rates across the queue and a menu to sort within each section.

Use the arrow keys to select a transfer, Return to inspect it, **⌘I** to toggle Details and Escape to clear the selection. Search matches display names, original names and paths inside torrents. Renaming a transfer changes its label in Shoal and leaves the files on disk alone.

![A blocked example in the queue with its file list and the reason shown in Details](../.github/screenshots/safety.png)

### Existing files and playback

Choose **Use Existing Files** in the review or in Details to reconnect an existing folder. Shoal verifies pieces and downloads missing or damaged ones. A missing disk and a deleted file have different recovery steps.

**File → Import from Transmission** scans local torrent and resume metadata for completed downloads. Select the entries to verify. Shoal leaves imported transfers paused. Keep the original data and avoid having two clients write to the same files during verification.

**Download Next** temporarily raises one selected file’s priority until completion or cancellation. **Prepare for Playback** prioritizes the chosen video, starting with the first 8 MiB or the whole file if it’s smaller. The progress bar shows how many consecutive bytes Shoal has verified from the start. Once the buffer is full, the built-in player offers **Watch**. Some formats need data from the end of the file too. Wait for completion if playback stalls. Choose the built-in player, system default or another app in Settings.

In the built-in player, press **Space** to pause or play, **←** or **→** to skip ten seconds, **↑** or **↓** to adjust volume, **M** to mute or unmute and **F** to toggle full screen. Use the subtitles menu to load a separate subtitle file.

### Automation

- **Speed** controls the connection profile and download and upload limits. Zero means unlimited. Schedule a different set of limits for particular weekdays, including windows across midnight.
- **Rules** can pause transfers on battery, on a phone hotspot or in Low Data Mode, and slow the session while the microphone is in use. Rules preserve individual pauses.
- **Sharing goals** can stop a completed download after a ratio or a number of days. Removing it from the list under this rule keeps its files.
- **Sorting** moves finished films, series, music and apps into configured folders. A series can have separate show and season folders.
- **Feeds** (**⇧⌘F**) accepts RSS and Atom. A filter such as `workshop 1080p -trailer` requires the first two words and excludes the last. Shoal skips existing items on subscription. Future matches are added automatically through the engine’s contents check, without the manual selection sheet.
- **Completion scripts** are optional. Shoal runs the selected script after sorting. The arguments are the full path, name, folder and info hash. The environment also includes `SHOAL_PATH`, `SHOAL_NAME`, `SHOAL_FOLDER`, `SHOAL_HASH`, `SHOAL_SIZE` and `SHOAL_KIND`. Treat filenames as untrusted input and quote variables. Output goes to `~/Library/Logs/Shoal/completion-script.log`.

## Privacy and file checks

A Finder preview reads the local torrent metadata. Magnet review contacts the network to learn the file list. The BitTorrent engine holds the payload until its contents check runs. The check can flag a program named like a video or audio file, a program inside a media torrent, a Windows shortcut, or a video-like title with no video. An apparent video packed in an archive triggers a warning. Inspect unexpected files before using **Download Anyway**. No filename check can guarantee safety.

**VPN only** binds the BitTorrent engine and magnet review to a detected tunnel. When Shoal detects that the tunnel is missing, it pauses those sessions and restricts them to loopback. It disables port mapping and local peer discovery while bound. Detection depends on the network interfaces macOS exposes. With multiple tunnels, verify the selected interface in Settings. This feature cannot guarantee anonymity. Browser traffic, feeds, blocklist updates, app update checks, completion scripts and VirusTotal requests are outside this binding.

**Require encrypted connections** limits peer connections to BitTorrent protocol encryption. Peers can still see your address. **IP blocklist** accepts P2P and eMule DAT data from a file or URL, including gzip. A list with no usable ranges leaves the previous filter in place.

**VirusTotal** is optional and uses your own API key stored in the macOS Keychain. Testing a key sends a lookup for a known test hash. With automatic checking enabled, completed programs, installers and archives are looked up by SHA-256. A hash can identify a file to the service. Uploading an unknown file requires a separate confirmation and may share its contents with security companies. **⇧⌘K** opens a manual file check.

**App Updates** is an optional beta under Settings → General. It checks installed apps against Sparkle feeds, the Mac App Store and Homebrew. Enabling it may disclose app identifiers or contact developers’ servers. Shoal saves the chosen installer to the download folder for you to review and never replaces an installed app.

### Local state

The normal session lives in `~/Library/Application Support/Shoal/`. It includes resume data and may include feed subscriptions, update data and cached verdicts. Preferences live in macOS defaults. Do not post these files publicly. Removing a transfer from the list keeps its files unless you explicitly choose the deletion option.

The engine is a C++ wrapper over libtorrent. `Shared/Engine.swift` serializes calls and publishes snapshots. The app, Finder extension and CLI live in `App/`, `PreviewExtension/` and `CLI/` respectively.
