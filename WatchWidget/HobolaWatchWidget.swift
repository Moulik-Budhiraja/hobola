import SwiftUI
import WidgetKit

/// A complication that starts recording: tapping it opens the watch app
/// with recording already on. watchOS 10, as far as a Series 4 goes, can't
/// run anything from a complication without opening the app.
@main
struct RecordComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "record", provider: Provider()) { _ in
            RecordComplicationView()
        }
        .configurationDisplayName("Record")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline])
    }
}

/// Always the same, so it never needs refreshing.
private struct Provider: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
    }

    func placeholder(in context: Context) -> Entry { Entry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}

private struct RecordComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Label("Record", systemImage: "mic.fill")
            case .accessoryCorner:
                Image(systemName: "mic.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .widgetAccentable()
            default:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .widgetAccentable()
                }
            }
        }
        .widgetURL(URL(string: "hobola://record"))
        .containerBackground(Color.accentColor, for: .widget)
    }
}
