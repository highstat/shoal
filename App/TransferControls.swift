import SwiftUI

struct AddTransferControl: View {
    @Environment(Store.self) private var store
    @State private var useImport = false

    private var title: LocalizedStringKey { useImport ? "Import" : "Add Torrent" }
    private var ink: Color { ShoalPalette.onInk }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if useImport { store.showTransmissionImport = true }
                else { store.showAdd = true }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: useImport ? "square.and.arrow.down" : "plus")
                        .frame(width: 15).contentTransition(.opacity)
                    ZStack(alignment: .leading) {
                        Text("Add Torrent").hidden().accessibilityHidden(true)
                        Text("Import").hidden().accessibilityHidden(true)
                        Text(title).contentTransition(.opacity)
                    }
                }
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title))
            Rectangle().fill(ink.opacity(0.28)).frame(width: 1, height: 14)
            Menu {
                Picker("Add method", selection: $useImport) {
                    Text("Add Torrent").tag(false)
                    Text("Import from Transmission…").tag(true)
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "chevron.down").opacity(0)
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .frame(width: 30, height: 30)
            .overlay {
                Image(systemName: "chevron.down").font(.caption.bold())
                    .foregroundStyle(ink)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .accessibilityLabel("Add method")
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(ink)
        .padding(2)
        .background(ShoalPalette.ink, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shoalAnimation(value: useImport)
    }
}

/// Fixed dots describe a sphere. Only the light across its surface moves.
struct MetadataOrb: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var active = true

    private struct Dot {
        let x: Double
        let y: Double
        let z: Double
    }

    private static let dots: [Dot] = (-8...8).flatMap { row in
        (-8...8).compactMap { column -> Dot? in
            let x = Double(column) / 8.45
            let y = Double(row) / 8.45
            let depth = 1 - x * x - y * y
            guard depth > 0 else { return nil }
            return Dot(x: x, y: y, z: sqrt(depth))
        }
    }

    var body: some View {
        Group {
            if active && !reduceMotion && scenePhase == .active {
                TimelineView(.animation(minimumInterval: 1 / 30.0)) { time in
                    let cycle = time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 4.8) / 4.8
                    sphere(phase: cycle * 2 * .pi)
                }
            } else {
                sphere(phase: 0)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func sphere(phase: Double) -> some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) * 0.46
            let lightX = cos(phase) * 0.7
            let lightZ = 0.48 + sin(phase) * 0.23
            for dot in Self.dots {
                let light = max(0, min(1, dot.x * lightX - 0.4 * dot.y + dot.z * lightZ))
                let side = radius * (0.037 + 0.065 * light)
                let cell = CGRect(x: size.width / 2 + radius * dot.x - side / 2,
                                  y: size.height / 2 + radius * dot.y - side / 2, width: side, height: side)
                let mark = Path(roundedRect: cell, cornerRadius: side * 0.22)
                context.fill(mark, with: .color(ShoalPalette.ink.opacity(0.18 + 0.82 * light)))
            }
        }
    }
}

/// A determinate rail. Only the clipped edge animates as new bytes arrive.
struct DotRailStyle: ProgressViewStyle {
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorSchemeContrast) private var contrast
    let moving: Bool

    func makeBody(configuration: Configuration) -> some View {
        let value = min(1, max(0, configuration.fractionCompleted ?? 0))
        let ink: Color = prominence == .increased ? .white : (moving ? ShoalPalette.ink : ShoalPalette.muted)
        Rail(value: value, ink: ink, track: ShoalPalette.ink.opacity(contrast == .increased ? 0.3 : 0.12),
             rightToLeft: direction == .rightToLeft)
            .frame(height: 5)
            .frame(maxWidth: .infinity)
            .shoalAnimation(ShoalMotion.progress, value: value)
            .accessibilityRepresentation { ProgressView(value: value).progressViewStyle(.linear) }
    }

    private struct Rail: View, Animatable {
        var value: Double
        let ink: Color
        let track: Color
        let rightToLeft: Bool
        var animatableData: Double {
            get { value }
            set { value = newValue }
        }

        var body: some View {
            Canvas { context, size in
                guard size.width >= 1 else { return }
                if rightToLeft {
                    context.translateBy(x: size.width, y: 0)
                    context.scaleBy(x: -1, y: 1)
                }
                let count = max(1, Int(size.width / 5))
                let pitch = size.width / CGFloat(count)
                let side = min(3, pitch)
                var dots = Path()
                for index in 0..<count {
                    let rect = CGRect(x: (CGFloat(index) + 0.5) * pitch - side / 2,
                                      y: (size.height - side) / 2, width: side, height: side)
                    dots.addRoundedRect(in: rect, cornerSize: CGSize(width: 0.7, height: 0.7))
                }
                context.fill(dots, with: .color(track))
                context.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * value, height: size.height)))
                context.fill(dots, with: .color(ink))
            }
        }
    }
}
