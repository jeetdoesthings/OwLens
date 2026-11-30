import SwiftUI
import WidgetKit

private struct LaunchEntry: TimelineEntry {
    let date: Date
}

private struct LaunchProvider: TimelineProvider {
    func placeholder(in context: Context) -> LaunchEntry {
        LaunchEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (LaunchEntry) -> Void) {
        completion(LaunchEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LaunchEntry>) -> Void) {
        completion(Timeline(entries: [LaunchEntry(date: .now)], policy: .never))
    }
}

/// The original OwLens mark, using the geometry of owlens-mark.svg.
/// Drawn as vector paths so WidgetKit can apply the system's tint.
private struct OwLensMark: View {
    var body: some View {
        GeometryReader { geometry in
            // Give the mark breathing room within the circular accessory.
            let scale = min(geometry.size.width, geometry.size.height) / 21.5
            let origin = CGPoint(x: (geometry.size.width - 24 * scale) / 2,
                                 y: (geometry.size.height - 24 * scale) / 2)
            // Center the original artwork's visible bounds, including the beak.
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: origin.x, ty: origin.y - 0.8 * scale)
            ZStack {
                Path { path in
                    for x in [8.6, 15.4] {
                        path.addEllipse(in: CGRect(x: x - 3.3, y: 8.7, width: 6.6, height: 6.6))
                    }
                }
                .applying(transform)
                .stroke(style: StrokeStyle(lineWidth: 1.4 * scale, lineCap: .round, lineJoin: .round))

                Path { path in
                    for x in [8.6, 15.4] {
                        path.addEllipse(in: CGRect(x: x - 0.95, y: 11.05, width: 1.9, height: 1.9))
                    }
                    path.move(to: CGPoint(x: 12, y: 15.4))
                    path.addLine(to: CGPoint(x: 13.7, y: 17.6))
                    path.addLine(to: CGPoint(x: 10.3, y: 17.6))
                    path.closeSubpath()
                }
                .applying(transform)
                .fill()
            }
        }
        .foregroundStyle(.primary)
        .accessibilityHidden(true)
    }
}

private struct LaunchWidgetView: View {
    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            OwLensMark()
                .padding(4)
        }
        .containerBackground(for: .widget) { Color.clear }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open OwLens")
        // WidgetKit launches the containing app by default on a widget tap.
    }
}

@main
struct OwLensWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OwLens.Launch", provider: LaunchProvider()) { _ in
            LaunchWidgetView()
        }
        .configurationDisplayName("OwLens")
        .description("Open OwLens from your Lock Screen.")
        .supportedFamilies([.accessoryCircular])
        .contentMarginsDisabled()
    }
}
