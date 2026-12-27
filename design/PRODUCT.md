# Product

<!-- impeccable:product-schema 1 -->

## Platform

macos

Native macOS app (SwiftUI). The mockups in this folder are static HTML stand-ins for the native window; they are not a web product.

## Stack

SwiftUI app on macOS 14+, universal (Apple silicon and Intel). Torrent engine: libtorrent-rasterbar 2.0, called from Swift through C++ interop, pinned as a dependency with our own patches only if needed. Distributed as a DMG through GitHub releases (`highstat/shoal`), with a stable `releases/latest/download/Shoal.dmg` link. Not on the Mac App Store (Apple does not allow BitTorrent clients there).

## Users

Everyday Mac users, many arriving from Russian-language Mac download sites such as Appstorrent. They download apps, films and series, and want it simple and safe: add a magnet link or a .torrent, see it finish, open the file. Advanced settings stay out of the way until needed.

## Product Purpose

A BitTorrent client that looks and behaves like a Mac app, is fast, and protects people from bad downloads. Success means people stop needing Transmission (too bare) or qBittorrent (not Mac-like) and trust what they download.

## Positioning

The market splits into a native but minimal client (Transmission), a powerful but non-native one whose macOS build its own project calls barely supported (qBittorrent), and paid or closed ones (Folx). Shoal is native and full-featured, free and open source, and checks a torrent's contents before downloading (files that don't match the name, programs disguised as video, dead swarms).

## Operating Context

Runs in the background most of the time; the main window is opened to add something or check progress. Magnet links arrive from the browser, .torrent files from Finder or drag and drop. Finished files go to Movies, Music or Downloads and are opened in other apps (IINA, Infuse, Finder). Laptops on battery, phone hotspots and VPNs are common.

## Capabilities and Constraints

Planned for the first version: magnet and .torrent intake, file selection, queue, speed limits, a trust check before download, play while downloading, Mac-aware rules (pause on battery, on a metered connection, during calls), a "VPN only" guard, and a menu bar item. Later: smart folders and auto-sorting, feeds, Shortcuts, widgets, Spotlight, a Quick Look plugin for .torrent files.

Interface languages: English and Russian, following the system language.

Undecided: exact feature cut for 1.0, icon, whether the trust score is shown as a number.

## Brand Commitments

Name: Shoal (a school of fish, like a swarm of peers). Repository on the user's GitHub account `highstat`. Sibling product: Sprout Terminal (same author). The user wants an Apple-quality interface with a GitHub-like clarity, explicitly without emoji or generic "AI slop" styling.

## Evidence on Hand

No users, reviews, benchmarks or download numbers yet. Do not invent any.

## Product Principles

1. Safe by default: a bad download should be stopped before it starts, and the app should say why in plain words.
2. Mac first: native controls, keyboard shortcuts, menu bar, system integrations; nothing that looks ported.
3. Calm when idle, clear when busy: the default view answers "is it done, how long left" and nothing more.
4. Power stays one step away, never in the way.
5. Free and open: no ads, no paywalled basics.
