import Foundation

/// A video to open in the built-in player, with an optional subtitle file found next to it.
struct PlaybackRequest: Identifiable {
    let id = UUID()
    let video: URL
    let subtitle: URL?
}
