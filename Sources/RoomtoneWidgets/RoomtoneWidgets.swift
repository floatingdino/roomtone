import AppIntents
import RTWidgets
import SwiftUI
import WidgetKit

/// The widget extension (`Roomtone.app/Contents/PlugIns/RoomtoneWidgets.appex`, W1). Contents, data and buttons
/// live in RTWidgets; this only declares the widgets. See docs/widgets.md.
@main
struct RoomtoneWidgetBundle: WidgetBundle {
    var body: some Widget {
        CorrectionWidget()
        TargetWidget()
        BalanceWidget()
        ListeningWidget()
    }
}

struct RoomtoneWidgetsIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [RTWidgetsIntentsPackage.self] }
}

struct Entry: TimelineEntry {
    var date: Date
    var snapshot: WidgetSnapshot
    var listening: ListeningLog.Day
}

/// Reads the shared folder. The app asks for a reload whenever something changed; the only change by itself is a new
/// day, which empties the listening widget.
struct Provider: TimelineProvider {
    private func entry(_ date: Date, _ log: ListeningLog?) -> Entry {
        Entry(date: date, snapshot: WidgetStore.shared.currentSnapshot(now: date), listening: (log ?? ListeningLog()).day(of: date))
    }

    func placeholder(in context: Context) -> Entry { sample }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? sample : entry(Date(), WidgetStore.shared.listening()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let now = Date(), log = WidgetStore.shared.listening()
        let tomorrow = Calendar.current.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(86_400)
        completion(Timeline(entries: [entry(now, log), entry(tomorrow, log)], policy: .after(tomorrow)))
    }

    /// What the widget gallery shows.
    private var sample: Entry { Entry(date: Date(), snapshot: .sample, listening: ListeningLog.sample.day(of: ListeningLog.sampleDate)) }
}

struct CorrectionWidget: Widget {

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.correction.rawValue, provider: Provider()) { e in
            FamilyReader { CorrectionWidgetView(snapshot: e.snapshot, family: $0) }
        }
        .configurationDisplayName("Correction")
        .description("Compare corrected and uncorrected sound, and switch profiles.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct TargetWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.target.rawValue, provider: Provider()) { e in
            FamilyReader { TargetWidgetView(snapshot: e.snapshot, family: $0) }
        }
        .configurationDisplayName("Target")
        .description("Switch the target curve of the current profile.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct BalanceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.balance.rawValue, provider: Provider()) { e in
            FamilyReader { _ in BalanceWidgetView(snapshot: e.snapshot) }
        }
        .configurationDisplayName("Tonal balance")
        .description("The average spectrum of what you played recently, against your target.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct ListeningWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.listening.rawValue, provider: Provider()) { e in
            FamilyReader { ListeningWidgetView(day: e.listening, family: $0) }
        }
        .configurationDisplayName("Listening")
        .description("How long and how loud you listened today.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

/// Hands the widget's size to its content and sets the background.
struct FamilyReader<Content: View>: View {
    @Environment(\.widgetFamily) private var family
    @ViewBuilder var content: (WidgetFamily) -> Content

    var body: some View {
        content(family).containerBackground(.background, for: .widget)
    }
}
