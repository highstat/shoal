// The built-in player, on VLCKit: plays MKV, AVI, HEVC and the rest, including files that are
// still downloading, with embedded or side-by-side subtitles and audio track choice.

import AppKit
import Observation
import SwiftUI
import VLCKit

@MainActor @Observable
final class PlayerModel {
    let player = VLCMediaPlayer()
    let title: String
    private(set) var playing = false
    private(set) var muted = false
    private(set) var volume = 100
    private(set) var position: Double = 0
    private(set) var elapsed = "0:00"
    private(set) var duration = "--:--"
    private(set) var audioTracks: [(id: Int32, name: String)] = []
    private(set) var subtitles: [(id: Int32, name: String)] = []
    private(set) var audioTrack: Int32 = -1
    private(set) var subtitle: Int32 = -1
    private(set) var failed = false
    var scrubbing: Double?
    /// Bumped on every pointer move or click in the player window, to bring the controls back.
    private(set) var activity = 0
    func noteActivity() { activity &+= 1 }

    @ObservationIgnored private var timer: Timer?
    // VLC can recreate its audio output on startup, replay or track changes.
    @ObservationIgnored private var requestedVolume: Int?
    @ObservationIgnored private var requestedMute: Bool?
    @ObservationIgnored private var pausedByUser = false

    init(request: PlaybackRequest) {
        title = request.video.lastPathComponent
        player.media = VLCMedia(url: request.video)
        if let subtitle = request.subtitle {
            player.addPlaybackSlave(subtitle, type: .subtitle, enforce: true)
        }
    }

    func start() {
        player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player.stop()
    }

    private func tick() {
        playing = player.isPlaying
        if let audio = player.audio {
            if let requestedVolume {
                if audio.volume >= 0, audio.volume != requestedVolume { audio.volume = Int32(requestedVolume) }
            } else if audio.volume >= 0 {
                volume = min(100, Int(audio.volume))
            }
            if let requestedMute {
                if audio.isMuted != requestedMute { audio.isMuted = requestedMute }
            } else {
                muted = audio.isMuted
            }
        }
        failed = player.state == .error
        if scrubbing == nil { position = Double(player.position) }
        elapsed = player.time.intValue > 0 ? player.time.stringValue : "00:00"
        if let length = player.media?.length, length.intValue > 0 { duration = length.stringValue }
        let audioNames = player.audioTrackNames as? [String] ?? []
        let audioIDs = (player.audioTrackIndexes as? [NSNumber] ?? []).map(\.int32Value)
        let tracks = zip(audioIDs, audioNames).map { (id: $0, name: $1) }
        if tracks.map(\.id) != audioTracks.map(\.id) { audioTracks = tracks }
        let subNames = player.videoSubTitlesNames as? [String] ?? []
        let subIDs = (player.videoSubTitlesIndexes as? [NSNumber] ?? []).map(\.int32Value)
        let subs = zip(subIDs, subNames).map { (id: $0, name: $1) }
        if subs.map(\.id) != subtitles.map(\.id) { subtitles = subs }
        audioTrack = player.currentAudioTrackIndex
        subtitle = player.currentVideoSubTitleIndex
    }

    func toggleMute() {
        muted.toggle()
        requestedMute = muted
        player.audio?.isMuted = muted
    }

    func setVolume(_ value: Int) {
        volume = min(100, max(0, value))
        requestedVolume = volume
        player.audio?.volume = Int32(volume)
        if muted { toggleMute() }
    }

    func togglePlay() {
        if player.isPlaying {
            pausedByUser = true
            player.pause()
            playing = false
        } else {
            // VLCKit can pause on the final frame. Its timestamps update less often
            // than the video, so the last reported time can lag by a few frames.
            if !pausedByUser, player.state == .paused || player.state == .ended,
               let length = player.media?.length.intValue, length > 0,
               player.time.intValue >= max(1, length - 750) {
                seek(to: 0)
            }
            pausedByUser = false
            player.play()
            playing = true
        }
    }

    func seek(to fraction: Double) {
        guard player.isSeekable else { return }
        player.position = Float(min(1, max(0, fraction)))
        position = fraction
    }

    func skip(seconds: Int32) {
        guard player.isSeekable else { return }
        if seconds >= 0 { player.jumpForward(seconds) } else { player.jumpBackward(-seconds) }
    }

    func setAudio(_ id: Int32) { player.currentAudioTrackIndex = id; audioTrack = id }
    func setSubtitle(_ id: Int32) { player.currentVideoSubTitleIndex = id; subtitle = id }

    func addSubtitleFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub"].compactMap { .init(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            player.addPlaybackSlave(url, type: .subtitle, enforce: true)
        }
    }
}

/// One window per video; closing it stops playback.
@MainActor
enum PlayerWindows {
    private static var open: [NSWindow: PlayerModel] = [:]
    private static var monitors: [ObjectIdentifier: Any] = [:]
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    private static func close(_ id: ObjectIdentifier) {
        guard let window = open.keys.first(where: { ObjectIdentifier($0) == id }) else { return }
        open[window]?.stop()
        open[window] = nil
        if let observer = closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        if let monitor = monitors.removeValue(forKey: id) { NSEvent.removeMonitor(monitor) }
    }

    static func show(_ request: PlaybackRequest) {
        let model = PlayerModel(request: request)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = model.title
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = NSSize(width: 480, height: 300)
        // The video and the controls are sibling views: VLC draws into its own view, which would
        // otherwise cover SwiftUI content and swallow the pointer.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 560))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        let video = VLCVideoView(frame: container.bounds)
        video.autoresizingMask = [.width, .height]
        video.backColor = .black
        model.player.drawable = video
        let overlay = NSHostingView(rootView: PlayerView(model: model).environment(\.colorScheme, .dark))
        overlay.sizingOptions = []
        overlay.frame = container.bounds
        overlay.autoresizingMask = [.width, .height]
        container.addSubview(video)
        container.addSubview(overlay)
        window.contentView = container
        window.center()
        window.setFrameAutosaveName("ShoalPlayer")
        open[window] = model
        let id = ObjectIdentifier(window)
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { close(id) }
        }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .keyDown]) { [weak window] event in
            // Key events can arrive without a window; for them, ask whether the player is key.
            guard let window, event.window === window || (event.type == .keyDown && window.isKeyWindow) else { return event }
            model.noteActivity()
            if event.type == .keyDown {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if flags.isDisjoint(with: [.command, .option, .control]),
                   event.charactersIgnoringModifiers?.lowercased() == "m" || event.keyCode == 46 {
                    if !event.isARepeat { model.toggleMute() }
                    return nil
                }
                if flags == .command, event.charactersIgnoringModifiers == "w" { window.performClose(nil); return nil }
                if event.keyCode == 53, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil); return nil }
            }
            return event
        }
        monitors[id] = monitor
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.start()
    }
}

struct PlayerView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: PlayerModel
    @State private var controlsVisible = true
    @State private var adjustingVolume = false
    @State private var lastMove = Date()
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear.contentShape(Rectangle())
            if model.failed {
                ContentUnavailableView("This video can't be played", systemImage: "film",
                                       description: Text("The file may be incomplete or damaged."))
            }
            if controlsVisible || !model.playing {
                controls
                    .padding(16)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .onChange(of: model.activity) { reveal() }
        .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
        .onTapGesture { model.togglePlay() }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.space) { model.togglePlay(); reveal(); return .handled }
        .onKeyPress(.leftArrow) { model.skip(seconds: -10); reveal(); return .handled }
        .onKeyPress(.rightArrow) { model.skip(seconds: 10); reveal(); return .handled }
        .onKeyPress(.upArrow) { model.setVolume(model.volume + 5); reveal(); return .handled }
        .onKeyPress(.downArrow) { model.setVolume(model.volume - 5); reveal(); return .handled }
        .onKeyPress("f") { NSApp.keyWindow?.toggleFullScreen(nil); return .handled }
        .task {
            // Hide the controls after a few quiet seconds while playing.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if model.playing && model.scrubbing == nil && !adjustingVolume && controlsVisible && Date().timeIntervalSince(lastMove) > 2.5 {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { controlsVisible = false }
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.playing)
    }

    private func reveal() {
        lastMove = Date()
        if !controlsVisible {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { controlsVisible = true }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            ScrubBar(model: model)
            HStack(spacing: 10) {
                Button { model.togglePlay() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                }
                .accessibilityLabel(model.playing ? Text("Pause") : Text("Play"))
                Button { model.skip(seconds: -10) } label: { Image(systemName: "gobackward.10") }
                    .accessibilityLabel(Text("Back 10 seconds"))
                Button { model.skip(seconds: 10) } label: { Image(systemName: "goforward.10") }
                    .accessibilityLabel(Text("Forward 10 seconds"))
                Text("\(model.elapsed) / \(model.duration)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 8)
                Button { model.toggleMute() } label: {
                    Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 20)
                }
                .accessibilityLabel(model.muted ? Text("Unmute") : Text("Mute"))
                .disabled(model.audioTracks.isEmpty)
                Slider(value: Binding(get: { Double(model.volume) }, set: { model.setVolume(Int($0.rounded())) }),
                       in: 0...100, onEditingChanged: { adjustingVolume = $0; reveal() })
                    .frame(minWidth: 48, idealWidth: 84, maxWidth: 100)
                    .controlSize(.small).tint(.white)
                    .disabled(model.audioTracks.isEmpty)
                    .accessibilityLabel(Text("Volume"))
                Menu {
                    if model.audioTracks.isEmpty { Text("No audio tracks") }
                    ForEach(model.audioTracks, id: \.id) { track in
                        Button { model.setAudio(track.id) } label: {
                            if track.id == model.audioTrack { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                        }
                    }
                } label: { Image(systemName: "waveform") }
                    .menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text("Audio track"))
                Menu {
                    ForEach(model.subtitles, id: \.id) { track in
                        Button { model.setSubtitle(track.id) } label: {
                            if track.id == model.subtitle { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                        }
                    }
                    Divider()
                    Button("Add Subtitle File…") { model.addSubtitleFile() }
                } label: { Image(systemName: "captions.bubble") }
                    .menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text("Subtitles"))
                Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel(Text("Full Screen"))
            }
            .buttonStyle(.plain)
            .menuStyle(.button)
            .foregroundStyle(.white)
            .font(.system(size: 15))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black.opacity(0.62)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.10)))
        .frame(maxWidth: 760)
    }
}

/// A thin track that thickens under the pointer; dragging previews the position before seeking.
private struct ScrubBar: View {
    let model: PlayerModel
    @State private var hover = false

    var body: some View {
        GeometryReader { geo in
            let value = model.scrubbing ?? model.position
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22))
                Capsule().fill(.white).frame(width: max(0, geo.size.width * value))
            }
            .frame(height: hover || model.scrubbing != nil ? 6 : 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { model.scrubbing = min(1, max(0, $0.location.x / geo.size.width)) }
                .onEnded { _ in
                    if let target = model.scrubbing { model.seek(to: target) }
                    model.scrubbing = nil
                })
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
        }
        .frame(height: 14)
        .accessibilityElement()
        .accessibilityLabel(Text("Playback position"))
        .accessibilityValue(Text("\(Int((model.scrubbing ?? model.position) * 100))%"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.skip(seconds: 10)
            case .decrement: model.skip(seconds: -10)
            @unknown default: break
            }
        }
    }
}
