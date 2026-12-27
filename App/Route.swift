// The metro line: each transfer's progress drawn as a route from Added to Ready.

import SwiftUI

enum Station: Int, CaseIterable {
    case added, checked, connected, ready

    var title: LocalizedStringKey {
        switch self {
        case .added: "Added"
        case .checked: "Contents checked"
        case .connected: "Connected"
        case .ready: "Ready"
        }
    }

}

struct RouteState: Equatable {
    let reached: Station
    let blocked: Bool
    let done: Bool

    init(_ s: TransferSnapshot) {
        blocked = s.trust == .blocked
        done = s.isDone
        if done { reached = .ready }
        else if blocked { reached = .checked }
        else if !s.hasMetadata || s.trust == .pending { reached = .added }
        else if s.peers == 0 && s.progress == 0 { reached = .checked }
        else { reached = .connected }
    }
}

/// The category glyph in a small bordered box. The glyph darkens while the transfer moves.
struct KindTile: View {
    let kind: Kind?
    var tone: Color = ShoalPalette.muted
    var size: CGFloat = 34
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Image(systemName: (kind ?? .other).symbol)
            .font(.system(size: size * 0.4, weight: .regular))
            .foregroundStyle(tone)
            .frame(width: size, height: size)
            .background(shape.fill(ShoalPalette.subtle))
            .overlay(shape.strokeBorder(ShoalPalette.border))
            .accessibilityHidden(true)
            .shoalAnimation(value: tone)
    }
}
