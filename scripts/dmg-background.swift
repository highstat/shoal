// Draws the disk image window background: fine water lines, a dotted arrow from the app to
// Applications, and the Open Anyway hint. Finder draws the icons and their labels on top.
//
//   swift scripts/dmg-background.swift <out.png> <scale>
//
// Geometry matches icon_locations in scripts/make-dmg.sh: icons centred at (180, 190) and
// (460, 190) in a 640 × 480 window.

import AppKit
import SwiftUI

let size = CGSize(width: 640, height: 480)
let iconY: CGFloat = 190
let ink = Color(.sRGB, red: 0x1D / 255, green: 0x1D / 255, blue: 0x1F / 255)

struct WaterLines: View {
    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 8
            var i = 0
            while y < size.height + 20 {
                var line = Path()
                let amp = 3 + 6 * (y / size.height)
                for x in stride(from: CGFloat(0), through: size.width, by: 4) {
                    let yy = y + amp * sin(x / 70 + CGFloat(i) * 0.45) + amp * 0.5 * sin(x / 23 + CGFloat(i))
                    if x == 0 { line.move(to: CGPoint(x: x, y: yy)) } else { line.addLine(to: CGPoint(x: x, y: yy)) }
                }
                ctx.stroke(line, with: .color(ink.opacity(0.10)), lineWidth: 0.8)
                y += 13
                i += 1
            }
        }
    }
}

/// Dots along a curve that levels out, ending in a chevron aligned with the curve's direction.
struct DotArrow: View {
    var body: some View {
        Canvas { ctx, size in
            let p0 = CGPoint(x: 2, y: size.height * 0.82), c1 = CGPoint(x: size.width * 0.32, y: size.height * 0.02)
            let c2 = CGPoint(x: size.width * 0.72, y: size.height * 0.40), p3 = CGPoint(x: size.width - 3, y: size.height * 0.52)
            func point(_ t: CGFloat) -> CGPoint {
                let u = 1 - t
                return CGPoint(x: u * u * u * p0.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * p3.x,
                               y: u * u * u * p0.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * p3.y)
            }
            let n = 10
            for i in 0..<n {
                let t = CGFloat(i) / CGFloat(n - 1) * 0.88
                let p = point(t)
                let d: CGFloat = 3.0 + t * 1.4
                ctx.fill(Path(roundedRect: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d), cornerRadius: d * 0.3),
                         with: .color(ink.opacity(0.35 + 0.6 * t)))
            }
            let dx = p3.x - c2.x, dy = p3.y - c2.y, l = sqrt(dx * dx + dy * dy)
            let dir = CGVector(dx: dx / l, dy: dy / l), normal = CGVector(dx: -dir.dy, dy: dir.dx)
            let base = CGPoint(x: p3.x - dir.dx * 7.5, y: p3.y - dir.dy * 7.5)
            var head = Path()
            head.move(to: CGPoint(x: base.x + normal.dx * 5.5, y: base.y + normal.dy * 5.5))
            head.addLine(to: p3)
            head.addLine(to: CGPoint(x: base.x - normal.dx * 5.5, y: base.y - normal.dy * 5.5))
            ctx.stroke(head, with: .color(ink), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 104, height: 34)
    }
}

struct Background: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(white: 0.988), Color(white: 0.935)], startPoint: .top, endPoint: .bottom)
            WaterLines()
            DotArrow().position(x: 320, y: iconY - 14)
            Text("First launch blocked? System Settings › Privacy & Security › Open Anyway")
                .font(.system(size: 10.5))
                .foregroundStyle(ink.opacity(0.55))
                .frame(width: size.width)
                .position(x: size.width / 2, y: 330)
        }
        .frame(width: size.width, height: size.height)
    }
}

@MainActor func render() {
    let args = CommandLine.arguments
    guard args.count == 3, let scale = Double(args[2]) else {
        FileHandle.standardError.write("usage: dmg-background.swift <out.png> <scale>\n".data(using: .utf8)!)
        exit(2)
    }
    let renderer = ImageRenderer(content: Background())
    renderer.scale = scale
    guard let image = renderer.cgImage else { exit(1) }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = size  // 72 dpi at 1x, 144 dpi at 2x, so tiffutil pairs them
    guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
    try! png.write(to: URL(fileURLWithPath: args[1]))
}

MainActor.assumeIsolated { render() }
