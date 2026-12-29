import Foundation

/// How long and how loud Roomtone's output played, per clock hour (W1). Levels are LUFS of the digital output: they say
/// nothing about the level at the ear, which depends on the volume knob (docs/hearing-exposure-research.md).
public struct ListeningLog: Codable, Equatable, Sendable {
    public struct Hour: Codable, Equatable, Sendable {
        /// Start of the clock hour.
        public var start: Date
        public var seconds: Double
        /// Σ 10^(LUFS/10) · seconds.
        public var energy: Double

        public init(start: Date, seconds: Double = 0, energy: Double = 0) {
            self.start = start; self.seconds = seconds; self.energy = energy
        }

        public var averageLUFS: Double? { ListeningLog.average(energy: energy, seconds: seconds) }
    }

    /// Today plus the seven days "usual" is taken from. Nothing older is kept.
    public static let daysKept = 8
    /// "Usual" needs at least this much playback on earlier days.
    static let usualMinimumSeconds = 3600.0

    public private(set) var hours: [Hour] = []

    public init(hours: [Hour] = []) { self.hours = hours.sorted { $0.start < $1.start } }

    static func average(energy: Double, seconds: Double) -> Double? {
        energy > 0 && seconds > 0 ? 10 * log10(energy / seconds) : nil
    }

    /// Adds `seconds` of playback at `lufs`, heard up to `date`, and drops hours that are too old.
    public mutating func add(lufs: Double, seconds: Double, at date: Date, calendar: Calendar = .current) {
        guard lufs.isFinite, seconds > 0, let hour = calendar.dateInterval(of: .hour, for: date)?.start else { return }
        let i: Int
        if let known = hours.lastIndex(where: { $0.start == hour }) {
            i = known
        } else {
            hours.append(Hour(start: hour))
            hours.sort { $0.start < $1.start }
            i = hours.firstIndex { $0.start == hour }!
        }
        hours[i].seconds += seconds
        hours[i].energy += pow(10, lufs / 10) * seconds
        prune(now: date, calendar: calendar)
    }

    public mutating func prune(now: Date, calendar: Calendar = .current) {
        guard let oldest = calendar.date(byAdding: .day, value: 1 - Self.daysKept, to: calendar.startOfDay(for: now)) else { return }
        hours.removeAll { $0.start < oldest }
    }

    /// What the listening widget shows for the day of `now`.
    public struct Day: Equatable, Sendable {
        /// Playback per clock hour, 0…23.
        public var hours: [Hour?]
        public var seconds: Double
        public var averageLUFS: Double?
        /// Today's average minus that of the previous seven days; nil without enough earlier playback.
        public var differenceFromUsual: Double?
    }

    public func day(of now: Date, calendar: Calendar = .current) -> Day {
        let start = calendar.startOfDay(for: now)
        let today = hours.filter { calendar.isDate($0.start, inSameDayAs: now) }
        let weekAgo = calendar.date(byAdding: .day, value: 1 - Self.daysKept, to: start) ?? start
        let earlier = hours.filter { $0.start >= weekAgo && $0.start < start }
        func total(_ hs: [Hour]) -> (energy: Double, seconds: Double) {
            hs.reduce((0, 0)) { ($0.0 + $1.energy, $0.1 + $1.seconds) }
        }
        let t = total(today), u = total(earlier)
        let average = Self.average(energy: t.energy, seconds: t.seconds)
        let usual = u.seconds >= Self.usualMinimumSeconds ? Self.average(energy: u.energy, seconds: u.seconds) : nil
        var slots = [Hour?](repeating: nil, count: 24)
        for h in today {
            let i = calendar.component(.hour, from: h.start)
            // The repeated hour when daylight saving ends shares one slot.
            if let e = slots[i] { slots[i] = Hour(start: e.start, seconds: e.seconds + h.seconds, energy: e.energy + h.energy) } else { slots[i] = h }
        }
        return Day(hours: slots, seconds: t.seconds, averageLUFS: average,
                   differenceFromUsual: average.flatMap { a in usual.map { a - $0 } })
    }
}
