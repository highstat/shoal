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
    /// Position along the line, 0...1.
    var position: Double {
        switch self {
        case .added: 0
        case .checked: 0.12
        case .connected: 0.24
        case .ready: 1
        }
    }
}

struct RouteState: Equatable {
    var position: Double          // where the train is
    var reached: Station          // last station passed
    var held: Bool                // paused: hollow train
    var blocked: Bool             // stopped at Contents checked, on a siding
    var done: Bool

    init(_ s: TransferSnapshot) {
        blocked = s.trust == .blocked
        done = s.isDone
        held = s.paused && !s.isDone
        if done { position = 1; reached = .ready; return }
        if blocked { position = Station.checked.position; reached = .checked; return }
        if !s.hasMetadata || s.trust == .pending { position = 0.06; reached = .added; return }
        if s.peers == 0 && s.progress == 0 { position = Station.checked.position; reached = .checked; return }
        reached = .connected
        position = Station.connected.position + (1 - Station.connected.position) * min(max(s.progress, 0), 1)
    }
}

/// One-line route under a transfer's name.
struct RouteLine: View {
    let state: RouteState
    let color: Color
    let number: Int
    let emphasized: Bool

    private var lineColor: Color { emphasized ? color : color.opacity(0.55) }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width - 20
            let x = { (p: Double) in 10 + w * p }
            ZStack(alignment: .leading) {
                if !state.blocked {
                    Capsule().fill(state.done ? lineColor : Color.primary.opacity(0.12))
                        .frame(width: w, height: 2).offset(x: 10)
                }
                Capsule().fill(state.blocked ? Color.red : lineColor)
                    .frame(width: max(0, w * state.position), height: 2).offset(x: 10)
                if state.blocked {
                    Siding(color: .red).offset(x: x(state.position), y: 0)
                }
                ForEach(Station.allCases, id: \.self) { st in
                    if !(state.blocked && st.position > Station.checked.position) {
                        let passed = st.rawValue <= state.reached.rawValue
                        Circle()
                            .strokeBorder(passed ? (state.blocked ? Color.red : lineColor) : Color.secondary, lineWidth: passed ? 2 : 1.5)
                            .background(Circle().fill(state.blocked && st == .checked ? Color.red : Color(nsColor: .textBackgroundColor)))
                            .frame(width: 10, height: 10)
                            .offset(x: x(st.position) - 5)
                    }
                }
                if !state.done && !state.blocked {
                    Text("\(number)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(state.held ? color : (emphasized ? .white : .primary))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(state.held ? Color(nsColor: .textBackgroundColor) : lineColor))
                        .overlay(Circle().strokeBorder(state.held ? color : .clear, lineWidth: 2))
                        .background(Circle().fill(Color(nsColor: .textBackgroundColor)).padding(-2))
                        .offset(x: x(state.position) - 9)
                        .animation(.easeOut(duration: 0.6), value: state.position)
                }
            }
            .frame(height: geo.size.height)
        }
        .frame(height: 18)
        .accessibilityElement()
        .accessibilityLabel(Text(state.done ? "Ready" : state.blocked ? "Blocked at contents check" : "\(Int(state.position * 100)) percent along the route"))
    }
}

/// A dead-end track leaving the line at 45°, ending in a buffer bar.
private struct Siding: View {
    let color: Color
    var body: some View {
        ZStack(alignment: .trailing) {
            Rectangle().fill(color).frame(width: 26, height: 2)
            Rectangle().fill(color).frame(width: 2, height: 10)
        }
        .frame(width: 26, height: 10, alignment: .leading)
        .rotationEffect(.degrees(45), anchor: .leading)
    }
}

/// The numbered round badge used for lines.
struct LineBadge: View {
    let kind: Kind?
    var size: CGFloat = 18
    var body: some View {
        Text(kind.map { "\($0.rawValue)" } ?? "·")
            .font(.system(size: size * 0.55, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(kind?.color ?? .gray))
    }
}
