import RTWidgets
import SwiftUI
import WidgetKit

/// Offscreen previews of the desktop widgets (W1) with the gallery's sample data, at macOS' widget sizes.
@MainActor
enum WidgetPreviews {
    static func size(_ family: WidgetFamily) -> CGSize {
        switch family {
        case .systemSmall: return CGSize(width: 170, height: 170)
        case .systemMedium: return CGSize(width: 364, height: 170)
        default: return CGSize(width: 364, height: 382)
        }
    }

    static func render(save: (String, AnyView, CGSize, Bool) -> Void) {
        func widget(_ name: String, _ family: WidgetFamily, _ view: some View) {
            let s = size(family)
            for dark in [false, true] {
                save("widget-" + name + (dark ? "-dark" : ""),
                     AnyView(view.padding(16).frame(width: s.width, height: s.height).background(.background)), s, dark)
            }
        }
        let on = WidgetSnapshot.sample
        var off = on
        off.state = .bypassed
        var failed = on
        failed.state = .failed
        failed.answer = .init(requestID: UUID(), finished: true, problem: "Correction couldn't start: the output is in use.")
        let day = ListeningLog.sample.day(of: ListeningLog.sampleDate)
        widget("correction-small", .systemSmall, CorrectionWidgetView(snapshot: on, family: .systemSmall))
        widget("correction-small-failed", .systemSmall, CorrectionWidgetView(snapshot: failed, family: .systemSmall))
        widget("correction-medium", .systemMedium, CorrectionWidgetView(snapshot: off, family: .systemMedium))
        widget("correction-closed", .systemMedium, CorrectionWidgetView(snapshot: WidgetSnapshot(state: .notRunning), family: .systemMedium))
        widget("target-medium", .systemMedium, TargetWidgetView(snapshot: on, family: .systemMedium))
        widget("target-large", .systemLarge, TargetWidgetView(snapshot: on, family: .systemLarge))
        widget("balance-medium", .systemMedium, BalanceWidgetView(snapshot: on))
        widget("balance-large", .systemLarge, BalanceWidgetView(snapshot: on))
        widget("listening-small", .systemSmall, ListeningWidgetView(day: day, family: .systemSmall))
        widget("listening-medium", .systemMedium, ListeningWidgetView(day: day, family: .systemMedium))
    }
}
