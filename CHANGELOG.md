# Changelog

## 0.3.0

- Paste several magnet links, one per line. Shoal skips exact duplicates in a batch and opens each review in order.
- Filter by path or extension and click **Only Matches** to keep just those files. The review shows how many selected files are hidden by the filter. It also handles disks that previously showed zero free space incorrectly.
- **Prepare for Playback** prioritizes the start of the chosen video and shows verified bytes as they arrive. The player now has a volume slider, arrow key volume controls and a mute shortcut (**M**). Press Play at the end of a video to restart it.
- Search by a file inside a transfer. Sort each queue section by date, name, size or progress. The sidebar now separates paused transfers and items that need review.
- Pause All now handles active seeds even when every download is finished. Paused seeds no longer count as sharing. Click a completion notification to return to Shoal.
- The filename check recognizes more macOS packages and scripts disguised as media. Finder previews and Transmission import use the same examples in regression tests.
- The engine starts with external connections disabled until initial network settings have been applied. Magnet review follows the session's interface, IP filter, encryption and pause state. An invalid replacement blocklist leaves the existing filter in place.
- Opening a transfer no longer reads a VirusTotal secret on the main thread. Keychain operations run separately from the interface.
- The DMG build runs local regression tests against the bundled engine. Releases include SHA256SUMS for the two DMG filenames. Packaging checks the app and Quick Look extension for local build paths.

**Installation** requires macOS 14 or later on Apple silicon or Intel. The DMG contains an ad-hoc signed build. Apple has not notarized it. Read the installation notes in the README before opening it.

## 0.2.2

- Faster downloads: the bundled libtorrent tries TCP before uTP and falls back to uTP for peers that refuse TCP (`scripts/libtorrent-tcp-first.patch`). From a local seed over loopback, 128 MiB took 0.46 s instead of 1.18 s. On the public Debian netinst swarm, 300 MB took 30–37 s, while uTP-first took 39 s or more and twice did not reach 300 MB within 60 s.
- Fixed: a new transfer whose trackers did not answer could find no peers for up to 15 minutes, because its first DHT lookup ran before the routing table had any nodes. Shoal now asks the DHT again at 1, 3, 6 and 12 s while a transfer has no peers.
- Speed profiles in Settings › General: Halo (light, uTP first), Orbit (default) and Nova. Connection and open-file limits are sized from the process limit, which Shoal now raises from the GUI default of 256.
- Disk problems get their own messages and actions: a full disk, missing permissions, too many open files, and downloaded files that were deleted (Locate or Retry re-checks them). A download disk that is simply unmounted is not mistaken for deleted files.
- Only one Shoal uses a data folder at a time. Opening a second copy brings the running one forward.
- Router port mapping status and the engine in Settings › General › Network. Rename a transfer in its details. Optional exact byte counts.
- Writes to disk with pwrite instead of memory-mapped files.

## 0.2.1

- App Updates, a beta that is off by default. Turn it on in Settings › General › Beta to get it in the sidebar and under File (⇧⌘U). It checks the apps in Applications against their developer's Sparkle feed, the Mac App Store and Homebrew; shows what's new and downloads the developer's own file into your download folder, marked for Gatekeeper and checked with VirusTotal when a key is set. Skip a version, or check once a day.

## 0.2.0

- Settings › VirusTotal: paste your own API key, checked with one lookup before it is saved; shows the saved key's last characters, warns when VirusTotal rejects it, and links straight to the key page.
- Fixed: release builds of 0.1.0 crashed as soon as a torrent or magnet link was added. Engine calls now return to the main thread correctly in optimised builds.
- Run your own script when a download finishes, with the final path as arguments and SHOAL_* variables, after smart sorting.
- VirusTotal: programs, installers and archives are looked up by SHA-256 as each file finishes; manual checks and confirmed uploads; any file on disk from the File menu.
- Speed schedule: other limits for part of the day on chosen weekdays, including overnight windows.
- Sharing goals: stop or remove finished downloads after a ratio or a number of days.
- Removed design mockups and the UI test target from the repository.

## 0.1.0

First release.

- Checks a torrent's file list before downloading and stops programs disguised as video, video-named torrents with no video, and Windows shortcuts. Magnet links are held until their file list arrives.
- Choose files and the destination before starting, with the space left on that disk. Point Shoal at files you already have and it verifies them.
- Built-in player on VLCKit: MKV, AVI, HEVC and files still downloading, with subtitles and audio track choice.
- Privacy: download only through a VPN (pauses the moment it drops), required encryption, IP blocklists.
- Laptop rules: pause on battery or on a phone hotspot, slow down during calls.
- Smart sorting of finished downloads into Movies, TV Shows/Show/Season N, Music and Apps.
- RSS and Atom feeds with word filters that add new episodes automatically.
- Picks up where it left off after a restart. Imports transfers from Transmission.
- Menu bar item with the time everything will be ready, notifications when downloads finish, speed limits, magnet and `.torrent` handling.
- English and Russian.
- Universal disk image: Apple silicon and Intel, nothing to install from Homebrew.
