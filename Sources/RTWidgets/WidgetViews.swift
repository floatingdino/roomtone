import AppIntents
import SwiftUI
import WidgetKit

// The widgets' contents, without their background (the extension adds `containerBackground`), so the app's offscreen
// previews can draw them too. macOS tints or desaturates widgets that sit on the desktop, so nothing is told by hue
// alone: state has a symbol and a word, the target is dashed, the active row has a tick.

enum WidgetPalette {
    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        func c(_ h: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((h >> 16) & 0xFF) / 255, green: CGFloat((h >> 8) & 0xFF) / 255, blue: CGFloat(h & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? c(dark) : c(light) })
    }
    // The app's plot colours (RTAppKit `SeriesStyle.palette`): corrected sound, target, measurement.
    static let corrected = dynamic(0x007A5A, 0x2CC79A)
    static let target = dynamic(0xB86E00, 0xE69F00)
    static let music = dynamic(0x0072B2, 0x56B4E9)
}

extension WidgetSnapshot.State {
    var title: String {
        switch self {
        case .correcting: return "Correcting"
        case .bypassed: return "Bypassed"
        case .starting: return "Starting"
        case .failed: return "Stopped"
        case .needsSetup: return "Not set up"
        case .notRunning: return "Not running"
        }
    }

    var symbol: String {
        switch self {
        case .correcting: return "checkmark.circle.fill"
        case .bypassed: return "circle.slash"
        case .starting: return "ellipsis.circle"
        case .failed: return "exclamationmark.triangle.fill"
        case .needsSetup, .notRunning: return "power.circle"
        }
    }

    /// The app is up and can act on a button.
    var takesRequests: Bool { self != .notRunning && self != .needsSetup }
}

// MARK: - Shared pieces

struct WidgetHeader<Trailing: View>: View {
    var title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.headline).lineLimit(1)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 4)
            trailing
        }
    }
}

/// Shown instead of the content while the app can't act. Clicking a widget opens its app.
struct WidgetClosedView: View {
    var state: WidgetSnapshot.State

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: WidgetSnapshot.State.notRunning.symbol).font(.title).foregroundStyle(.secondary)
            Text(state == .needsSetup ? "Roomtone isn’t set up" : "Roomtone isn’t running").font(.headline)
            Text(state == .needsSetup ? "Click Continue in its menu first." : "Click to open it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A list of choices, the active one ticked. Always keeps the active one among the `limit` rows it has room for.
struct WidgetChoices<I: AppIntent>: View {
    var items: [WidgetSnapshot.Item]
    var limit: Int
    var intent: (WidgetSnapshot.Item) -> I

    static func visible(_ items: [WidgetSnapshot.Item], limit: Int) -> [WidgetSnapshot.Item] {
        guard items.count > limit, limit > 0 else { return items }
        let head = Array(items.prefix(limit))
        guard !head.contains(where: \.isActive), let active = items.first(where: \.isActive) else { return head }
        return head.dropLast() + [active]
    }

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Self.visible(items, limit: limit)) { item in
                Button(intent: intent(item)) {
                    HStack(spacing: 6) {
                        Text(item.name).lineLimit(1)
                        Spacer(minLength: 0)
                        if item.isActive {
                            Image(systemName: "checkmark").fontWeight(.semibold).widgetAccentable()
                        } else if item.needsRefit {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tertiary)
                                .accessibilityLabel("Takes a moment")
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 25)
                    .background(.fill.opacity(item.isActive ? 1 : 0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.isActive ? .isSelected : [])
            }
        }
    }
}

/// A response or spectrum over log frequency with its dashed target.
struct WidgetCurvePlot: View {
    var curves: WidgetSnapshot.Curves
    var color: Color
    /// Fill under the curve (spectrum) instead of a bare line (response).
    var filled = false

    static let domain = 20.0...20_000.0
    static let ticks: [(Double, String)] = [(100, "100"), (1_000, "1k"), (10_000, "10k")]

    /// At least 24 dB tall, so small wiggles stay small.
    static func levelRange(_ c: WidgetSnapshot.Curves) -> ClosedRange<Double> {
        let v = (c.levels + (c.target ?? [])).filter(\.isFinite)
        guard let top = v.max(), let bottom = v.min() else { return -12...12 }
        // Silent bands at the ends of a spectrum must not squash the rest.
        let lo = max(bottom, top - 48), pad = max(2, (24 - (top - lo)) / 2)
        return (lo - pad)...(top + pad)
    }

    static func x(_ f: Double, width: CGFloat) -> CGFloat {
        width * CGFloat(log(f / domain.lowerBound) / log(domain.upperBound / domain.lowerBound))
    }

    var body: some View {
        VStack(spacing: 2) {
            Canvas { ctx, size in
                let range = Self.levelRange(curves)
                func path(_ levels: [Double]) -> Path {
                    var p = Path()
                    for (f, l) in zip(curves.frequencies, levels) where l.isFinite {
                        let t = (min(max(l, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)
                        let pt = CGPoint(x: Self.x(f, width: size.width), y: size.height * (1 - t))
                        if p.isEmpty { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                    return p
                }
                for (f, _) in Self.ticks {
                    let x = Self.x(f, width: size.width)
                    ctx.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) },
                               with: .color(.primary.opacity(0.1)), lineWidth: 1)
                }
                let line = path(curves.levels)
                if filled, let box = Optional(line.boundingRect), !line.isEmpty {
                    var area = line
                    area.addLine(to: CGPoint(x: box.maxX, y: size.height))
                    area.addLine(to: CGPoint(x: box.minX, y: size.height))
                    area.closeSubpath()
                    ctx.fill(area, with: .color(color.opacity(0.22)))
                }
                if let t = curves.target {
                    ctx.stroke(path(t), with: .color(WidgetPalette.target), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
                }
                ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            .widgetAccentable()
            GeometryReader { g in
                ForEach(Self.ticks, id: \.0) { f, label in
                    Text(label).font(.caption2).foregroundStyle(.secondary).fixedSize()
                        .position(x: Self.x(f, width: g.size.width), y: 6)
                }
            }
            .frame(height: 12)
        }
        .accessibilityHidden(true)
    }
}

/// Names the two lines of a plot.
struct WidgetPlotLegend: View {
    var name: String
    var color: Color
    var showsTarget: Bool

    var body: some View {
        HStack(spacing: 10) {
            key(name, color, [])
            if showsTarget { key("Target", WidgetPalette.target, [4, 3]) }
        }
        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
    }

    private func key(_ text: String, _ c: Color, _ dash: [CGFloat]) -> some View {
        HStack(spacing: 4) {
            Path { $0.move(to: CGPoint(x: 0, y: 1)); $0.addLine(to: CGPoint(x: 14, y: 1)) }
                .stroke(c, style: StrokeStyle(lineWidth: 2, dash: dash)).frame(width: 14, height: 2)
            Text(text)
        }
    }
}

// MARK: - Correction

public struct CorrectionWidgetView: View {
    var snapshot: WidgetSnapshot
    var family: WidgetFamily
    public init(snapshot: WidgetSnapshot, family: WidgetFamily) { self.snapshot = snapshot; self.family = family }

    public var body: some View {
        if !snapshot.state.takesRequests {
            WidgetClosedView(state: snapshot.state)
        } else if family == .systemSmall {
            status
        } else {
            HStack(spacing: 14) {
                status.frame(width: 128)
                if snapshot.profiles.isEmpty {
                    Text("No profiles yet. Calibrate your speakers or add headphones in Roomtone.")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 0) {
                        WidgetChoices(items: snapshot.profiles, limit: 4) { WidgetSetProfileIntent(profileID: $0.id) }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private var status: some View {
        let on = snapshot.state == .correcting || snapshot.state == .starting
        return VStack(alignment: .leading, spacing: 3) {
            Label(snapshot.state.title, systemImage: snapshot.state.symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(snapshot.state == .correcting ? AnyShapeStyle(WidgetPalette.corrected) : AnyShapeStyle(.secondary))
                .widgetAccentable()
            Text(snapshot.profileName ?? "No profile").font(.headline).lineLimit(2)
            Text(snapshot.answer?.problem ?? snapshot.outputName ?? "No output")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            Button(intent: WidgetSetCorrectionIntent(on: !on)) {
                Text(on ? "Bypass" : (snapshot.state == .failed ? "Try again" : "Correct"))
                    .font(.callout.weight(.medium)).frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Target

public struct TargetWidgetView: View {
    var snapshot: WidgetSnapshot
    var family: WidgetFamily
    public init(snapshot: WidgetSnapshot, family: WidgetFamily) { self.snapshot = snapshot; self.family = family }

    public var body: some View {
        if !snapshot.state.takesRequests {
            WidgetClosedView(state: snapshot.state)
        } else if let id = snapshot.profileID, !snapshot.targets.isEmpty {
            if family == .systemLarge {
                VStack(alignment: .leading, spacing: 8) {
                    WidgetHeader(title: snapshot.profileName ?? "") { EmptyView() }
                    plot
                    choices(id, limit: 5)
                }
            } else {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snapshot.profileName ?? "").font(.headline).lineLimit(1)
                        plot
                    }
                    VStack(spacing: 0) {
                        choices(id, limit: 4)
                        Spacer(minLength: 0)
                    }
                    .frame(width: 148)
                }
            }
        } else {
            VStack(spacing: 4) {
                Text(snapshot.profileName ?? "No profile").font(.headline)
                Text(snapshot.profileID == nil ? "Choose a profile for this output first."
                                               : "This profile has no other targets to switch to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func choices(_ profileID: String, limit: Int) -> some View {
        WidgetChoices(items: snapshot.targets, limit: limit) { WidgetSetTargetIntent(targetID: $0.id, profileID: profileID) }
    }

    @ViewBuilder private var plot: some View {
        if let problem = snapshot.answer?.problem {
            Text(problem).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let r = snapshot.response {
            WidgetCurvePlot(curves: r, color: WidgetPalette.corrected)
            WidgetPlotLegend(name: r.target == nil ? "Correction" : "Expected", color: WidgetPalette.corrected, showsTarget: r.target != nil)
        }
    }
}

// MARK: - Tonal balance

public struct BalanceWidgetView: View {
    var snapshot: WidgetSnapshot
    public init(snapshot: WidgetSnapshot) { self.snapshot = snapshot }

    public var body: some View {
        if !snapshot.state.takesRequests {
            WidgetClosedView(state: snapshot.state)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                WidgetHeader(title: "Tonal balance", subtitle: snapshot.profileName) {
                    Button(intent: WidgetRefreshBalanceIntent()) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).accessibilityLabel("Refresh")
                }
                if let b = snapshot.balance {
                    WidgetCurvePlot(curves: b.curves, color: WidgetPalette.music, filled: true)
                    HStack {
                        WidgetPlotLegend(name: "Recent playback", color: WidgetPalette.music, showsTarget: b.curves.target != nil)
                        Spacer()
                        Text("At \(b.measuredAt, style: .time)").font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Play something for a few seconds, then refresh.")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

// MARK: - Listening

public struct ListeningWidgetView: View {
    var day: ListeningLog.Day
    var family: WidgetFamily
    public init(day: ListeningLog.Day, family: WidgetFamily) { self.day = day; self.family = family }

    public var body: some View {
        if family == .systemSmall {
            summary
        } else {
            HStack(alignment: .top, spacing: 16) {
                summary.frame(width: 122)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Minutes per hour").font(.caption).foregroundStyle(.secondary)
                    ListeningBars(hours: day.hours)
                }
            }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Played today").font(.caption).foregroundStyle(.secondary)
            Text(Self.duration(day.seconds)).font(.title2.weight(.semibold)).widgetAccentable()
            if let l = day.averageLUFS {
                Text("\(l, format: .number.precision(.fractionLength(1))) LUFS average").font(.callout)
                    .lineLimit(1).minimumScaleFactor(0.8)
                if let d = day.differenceFromUsual { Text(Self.comparison(d)).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            Text("Digital level, not the level at your ears").font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded(.down))
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }

    static func comparison(_ d: Double) -> String {
        let n = Int(abs(d).rounded())
        return n == 0 ? "As loud as your usual" : "\(n) dB \(d > 0 ? "louder" : "quieter") than usual"
    }
}

/// Playback per clock hour, midnight to midnight.
struct ListeningBars: View {
    var hours: [ListeningLog.Hour?]

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { g in
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(hours.indices, id: \.self) { i in
                        let share = min(1, (hours[i]?.seconds ?? 0) / 3600)
                        UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
                            .fill(WidgetPalette.music)
                            .frame(height: share > 0 ? max(2, g.size.height * share) : 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .widgetAccentable()
                .background(alignment: .top) { rule }
                .background(alignment: .center) { rule }
                .overlay(alignment: .bottom) { rule }
                .overlay(alignment: .topTrailing) { Text("60").font(.caption2).foregroundStyle(.secondary).offset(y: 1) }
            }
            HStack(spacing: 0) {
                ForEach([0, 6, 12, 18], id: \.self) { h in
                    Text(Self.label(h)).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityHidden(true)
    }

    private var rule: some View { Rectangle().fill(.primary.opacity(0.1)).frame(height: 1) }

    static func label(_ hour: Int) -> String {
        let d = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return d.formatted(.dateTime.hour())
    }
}
