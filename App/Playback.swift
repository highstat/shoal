import AVKit
import SwiftUI

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let video: URL
    let subtitle: URL?
}

nonisolated struct Caption: Sendable {
    let start: Double
    let end: Double
    let text: String

    static func read(_ url: URL) throws -> [Self] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 2 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { return [] }
        let source = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        func seconds(_ value: Substring) -> Double? {
            let fields = value.replacingOccurrences(of: ",", with: ".").split(separator: ":")
            guard (2...3).contains(fields.count) else { return nil }
            var time = 0.0
            for field in fields {
                guard let n = Double(field), n.isFinite, n >= 0 else { return nil }
                time = time * 60 + n
            }
            return time
        }
        return source.components(separatedBy: "\n\n").compactMap { block -> Self? in
            let lines = block.components(separatedBy: "\n")
            guard let i = lines.firstIndex(where: { $0.contains(" --> ") }) else { return nil }
            let fields = lines[i].split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[1] == "-->", let start = seconds(fields[0]),
                  let end = seconds(fields[2]), start < end else { return nil }
            let text = lines.dropFirst(i + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Self(start: start, end: end, text: text)
        }.sorted { $0.start < $1.start }
    }

    static func current(in cues: [Self], at time: Double) -> String? {
        var low = 0, high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0, time < cues[low - 1].end else { return nil }
        return cues[low - 1].text
    }
}

struct PlaybackSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: PlaybackRequest
    @State private var player = AVPlayer()
    @State private var caption: String?
    @State private var captionsOn = true
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(request.video.lastPathComponent).font(.headline).lineLimit(1)
                Spacer()
                if request.subtitle != nil {
                    Toggle("Subtitles", isOn: $captionsOn).toggleStyle(.button)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            if let error {
                ContentUnavailableView("Playback unavailable", systemImage: "film", description: Text(error))
            } else {
                MovieView(player: player, caption: captionsOn ? caption : nil)
            }
        }
        .frame(minWidth: 580, idealWidth: 740, minHeight: 380, idealHeight: 460)
        .task(id: request.id) {
            let item = AVPlayerItem(url: request.video)
            player.replaceCurrentItem(with: item)
            player.play()
            let cues = await Task.detached { [url = request.subtitle] in
                url.flatMap { try? Caption.read($0) } ?? []
            }.value
            while !Task.isCancelled {
                if item.status == .failed {
                    error = item.error?.localizedDescription ?? String(localized: "The video could not be opened.")
                    return
                }
                caption = Caption.current(in: cues, at: player.currentTime().seconds)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }
}

private struct MovieView: NSViewRepresentable {
    let player: AVPlayer
    let caption: String?

    final class Coordinator {
        let label = NSTextField(wrappingLabelWithString: "")
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.player = player
        if let overlay = view.contentOverlayView {
            let label = context.coordinator.label
            label.alignment = .center
            label.font = .systemFont(ofSize: 18, weight: .medium)
            label.backgroundColor = .black.withAlphaComponent(0.78)
            label.textColor = .white
            label.drawsBackground = true
            label.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                label.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.90),
                label.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -58)
            ])
        }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        let label = context.coordinator.label
        label.stringValue = caption ?? ""
        label.isHidden = caption == nil
    }
}
