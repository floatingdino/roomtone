import Foundation

// Invented data for the widget gallery and the offscreen previews.

extension WidgetSnapshot {
    public static let sample: WidgetSnapshot = {
        var s = WidgetSnapshot(state: .correcting)
        s.outputName = "Studio Interface"
        s.profileID = "desk"
        s.profileName = "Desk speakers"
        s.profiles = [Item(id: "desk", name: "Desk speakers", isActive: true), Item(id: "sofa", name: "Sofa", isActive: false),
                      Item(id: "over-ear", name: "Over-ear headphones", isActive: false)]
        s.targets = [Item(id: "warm", name: "Warm room", isActive: true), Item(id: "flat", name: "Flat", isActive: false),
                     Item(id: "cinema", name: "Cinema", isActive: false, needsRefit: true)]
        let f = (0...60).map { 20 * pow(1000, Double($0) / 60) }
        let target = f.map { 5 / (1 + pow($0 / 110, 2)) - 0.9 * log2(max(1, $0 / 1000)) }
        s.response = Curves(frequencies: f, levels: zip(f, target).map { $1 + 1.1 * sin(log2($0) * 3.1) - 9 * max(0, log2(38 / $0)) }, target: target)
        let music = zip(f, target).map { $1 + 2.6 * sin(log2($0) * 1.7) + 1.2 * sin(log2($0) * 5.3) - 12 * max(0, log2(42 / $0)) - 5 * max(0, log2($0 / 9000)) }
        s.balance = Balance(curves: Curves(frequencies: f, levels: music, target: target), measuredAt: ListeningLog.sampleDate)
        return s
    }()
}

extension ListeningLog {
    /// 14:32 on the sample day.
    public static let sampleDate = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 3, hour: 14, minute: 32))!

    public static let sample: ListeningLog = {
        var log = ListeningLog()
        for day in 1...3 { log.add(lufs: -21, seconds: 3000, at: sampleDate.addingTimeInterval(-86_400 * Double(day))) }
        for (hour, minutes, lufs) in [(8, 22.0, -23.0), (9, 48, -20), (10, 60, -18.5), (11, 35, -19), (13, 51, -17), (14, 30, -18)] {
            let t = Calendar.current.date(bySettingHour: hour, minute: 30, second: 0, of: sampleDate)!
            log.add(lufs: lufs, seconds: minutes * 60, at: t)
        }
        return log
    }()
}
