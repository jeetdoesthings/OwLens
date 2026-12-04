import SwiftUI

/// Rule-of-thirds grid + precision spirit-level horizon, framed to video aspect ratio.
struct GridLevelOverlay: View {
    var showGrid: Bool
    var showLevel: Bool
    /// Active recording format aspect (width/height), e.g. 4/3 open gate, 16/9.
    var videoAspect: CGFloat
    let levelMonitor: LevelMonitor
    var gridStyle: String = "Thirds"
    var frameGuide: String = "Off"

    var body: some View {
        GeometryReader { geo in
            let frame = videoFrame(in: geo.size, aspect: videoAspect)
            ZStack {
                if let guideAspect = guideAspectRatio {
                    guide(in: frame, aspect: guideAspect)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
                if showGrid {
                    grid(in: frame)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
                if showLevel {
                    HorizonLevelView(frame: frame, levelMonitor: levelMonitor)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var guideAspectRatio: CGFloat? {
        switch frameGuide {
        case "9:16": return 9.0 / 16.0
        case "1:1": return 1
        case "2.39:1": return 2.39
        case "16:9": return 16.0 / 9.0
        default: return nil
        }
    }

    private func guide(in frame: CGRect, aspect: CGFloat) -> some View {
        let bounds = CGRect(origin: .zero, size: frame.size)
        let crop = videoFrame(in: frame.size, aspect: aspect)
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.addRect(bounds)
                path.addRect(crop)
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            Path { $0.addRect(crop) }
                .stroke(Color.white.opacity(0.65), lineWidth: 0.75)
        }
    }

    /// Aspect-fit math matching viewfinder framing.
    private func videoFrame(in size: CGSize, aspect: CGFloat) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let viewAspect = size.width / size.height
        if aspect > viewAspect {
            let h = size.width / aspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        } else {
            let w = size.height * aspect
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        }
    }

    private func grid(in frame: CGRect) -> some View {
        let w = frame.width
        let h = frame.height
        let crossSize: CGFloat = 8

        return ZStack {
            // Rule of thirds lines
            if gridStyle != "Center" {
                Path { path in
                    // Vertical lines
                    path.move(to: CGPoint(x: w / 3, y: 0))
                    path.addLine(to: CGPoint(x: w / 3, y: h))
                    path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                    path.addLine(to: CGPoint(x: 2 * w / 3, y: h))

                    // Horizontal lines
                    path.move(to: CGPoint(x: 0, y: h / 3))
                    path.addLine(to: CGPoint(x: w, y: h / 3))
                    path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                    path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
                }
                .stroke(Color.white.opacity(0.30), lineWidth: 0.5)
                .shadow(color: Color.black.opacity(0.6), radius: 0.5, x: 0, y: 0.5)
            }

            // Center target crosshair
            Path { path in
                path.move(to: CGPoint(x: w / 2 - crossSize, y: h / 2))
                path.addLine(to: CGPoint(x: w / 2 + crossSize, y: h / 2))
                path.move(to: CGPoint(x: w / 2, y: h / 2 - crossSize))
                path.addLine(to: CGPoint(x: w / 2, y: h / 2 + crossSize))
            }
            .stroke(Color.white.opacity(0.55), lineWidth: 0.75)
            .shadow(color: Color.black.opacity(0.7), radius: 1, x: 0, y: 0.5)
        }
    }

}

/// Only the moving horizon observes motion; the grid and crop guides stay static.
private struct HorizonLevelView: View {
    let frame: CGRect
    @ObservedObject var levelMonitor: LevelMonitor

    var body: some View {
        let tilt = -levelMonitor.tiltDegrees
        let isLevel = levelMonitor.isLevel
        let clamped = max(-45, min(45, tilt))
        let levelColor = isLevel ? OwLensTheme.cinemaAmber : Color.white.opacity(0.50)

        return ZStack {
            // Artificial horizon line
            Rectangle()
                .fill(levelColor.opacity(isLevel ? 1.0 : 0.65))
                .frame(width: min(frame.width * 0.45, 240), height: 1.5)
                .shadow(color: Color.black.opacity(0.85), radius: 1, x: 0, y: 0.5)
                .rotationEffect(.degrees(clamped))

            // Center spirit reticle
            Circle()
                .strokeBorder(levelColor.opacity(isLevel ? 1.0 : 0.65), lineWidth: 1.25)
                .shadow(color: Color.black.opacity(0.85), radius: 1, x: 0, y: 0.5)
                .frame(width: 12, height: 12)

            // Tilt degree readout (clean text only, illuminated when level)
            Text(String(format: "%+.1f°", tilt))
                .font(.appMono(isLevel ? .bold : .medium, size: 10))
                .foregroundColor(levelColor)
                .shadow(color: Color.black.opacity(0.8), radius: 2, x: 0, y: 1)
                .offset(y: 20)
        }
    }
}
