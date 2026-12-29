import Foundation

/// One sweep to play.
public struct SweepPlan: Sendable, Equatable {
    public var range: ClosedRange<Double>
    /// Seconds.
    public var duration: Double
    /// Peak output level, dBFS.
    public var levelDBFS: Double

    public init(range: ClosedRange<Double>, duration: Double, levelDBFS: Double) {
        self.range = range; self.duration = duration; self.levelDBFS = levelDBFS
    }

    var octaves: Double { log2(range.upperBound / range.lowerBound) }
    /// Sweep energy per octave (relative): what the SNR at one frequency grows with.
    var density: Double { duration / octaves * pow(10, levelDBFS / 10) }
}

/// A played sweep and what became of it.
public struct SweepAttempt: Sendable, Equatable {
    public enum Result: Sendable, Equatable {
        case used
        /// Input at full scale: discarded.
        case clipped
        /// No impulse response: discarded.
        case notFound
        /// The interface dropped samples: discarded.
        case dropout
    }
    public var plan: SweepPlan
    public var result: Result
    /// Input peak, dBFS.
    public var peakDBFS: Double
    /// Confidence of everything used so far, after this sweep.
    public var confidence: Double

    public init(plan: SweepPlan, result: Result, peakDBFS: Double, confidence: Double = 0) {
        self.plan = plan; self.result = result; self.peakDBFS = peakDBFS; self.confidence = confidence
    }
}

/// What the planner needs from the user to get any further.
public enum SweepRequest: Sendable, Equatable {
    /// More volume would do it, but the volume limit is in the way.
    case raiseVolumeLimit(weak: ClosedRange<Double>)
    /// The input clips even after turning the sweep down.
    case inputClipping
    case sweepNotFound
    /// Sweeps keep dropping samples.
    case dropouts
    /// Repeated sweeps differ by this much, dB RMS: something moved, or a noise got in.
    case sweepsDisagree(Double)
    /// Background noise sets the limit.
    case tooNoisy(weak: ClosedRange<Double>)
    /// The user stopped the sweeps.
    case stopped
}

/// Decides, after each sweep, whether to stop, what to sweep next, or what to ask the user.
///
/// - It stops as soon as `SweepConfidence.target` is reached.
/// - Follow-up sweeps cover only the frequencies that hold the confidence back and are just long enough to get there.
/// - The level goes up by at most `maxLevelStepDB` per sweep, never above the user's volume limit and only while the
///   input has headroom; it comes down when the input clips, and then never returns to within 3 dB of that level.
/// - It asks as soon as it can tell that its own means won't do.
public struct SweepPlanner: Sendable {
    public enum Step: Sendable, Equatable {
        case finish
        case sweep(SweepPlan)
        case ask(SweepRequest)
    }

    /// Lengths to choose from, seconds, ascending.
    public var durations: [Double]
    public var maxSweeps: Int
    /// Sweep time after the first sweep, seconds.
    public var extraSeconds: Double
    /// The user's volume limit and the limit it can be raised to, dBFS.
    public var volumeLimitDBFS: Double
    public var hardMaxDBFS: Double

    public static let maxLevelStepDB = 6.0
    /// Input peak a louder sweep may reach, dBFS.
    public static let inputHeadroomDBFS = -6.0
    static let clipStepDB = 6.0
    static let maxClipped = 3, maxDropouts = 3
    static let minOctaves = 2.0

    public init(durations: [Double], maxSweeps: Int = 6, extraSeconds: Double = 60, volumeLimitDBFS: Double, hardMaxDBFS: Double) {
        self.durations = durations.sorted(); self.maxSweeps = maxSweeps; self.extraSeconds = extraSeconds
        self.volumeLimitDBFS = volumeLimitDBFS; self.hardMaxDBFS = hardMaxDBFS
    }

    /// The step after `attempts` (at least one). `confidence` is that of the used sweeps together (nil: unknown).
    public func next(after attempts: [SweepAttempt], confidence: SweepConfidence?) -> Step {
        guard let last = attempts.last, let first = attempts.first else { return .finish }
        let used = attempts.filter { $0.result == .used }
        func count(_ r: SweepAttempt.Result) -> Int { attempts.filter { $0.result == r }.count }
        switch last.result {
        case .clipped:
            guard count(.clipped) < Self.maxClipped else { return .ask(.inputClipping) }
            var p = last.plan
            p.levelDBFS -= Self.clipStepDB
            return .sweep(p)
        case .notFound: return .ask(.sweepNotFound)
        case .dropout: return count(.dropout) < Self.maxDropouts ? .sweep(last.plan) : .ask(.dropouts)
        case .used: break
        }
        guard let c = confidence, !c.isReached else { return .finish }
        let full = first.plan.range

        if let a = c.agreementDB, a > SweepConfidence.agreementLimitDB { return .ask(.sweepsDisagree(a)) }
        guard let weak = c.weakRange else { return .finish }
        let left = extraSeconds - attempts.dropFirst().reduce(0) { $0 + $1.plan.duration }
        let sweepsLeft = maxSweeps - attempts.count

        // Volume: what the limit, the input and earlier clipping leave.
        let clipCap = attempts.filter { $0.result == .clipped }.map { $0.plan.levelDBFS - 3 }.min() ?? .infinity
        let level = last.plan.levelDBFS
        let deficit = max(1, SweepConfidence.fullSNRDB - c.worstOctaveSNRDB)
        let inputRoom = min(Self.inputHeadroomDBFS - last.peakDBFS, clipCap - level)
        let limitRoom = min(volumeLimitDBFS, hardMaxDBFS) - level
        let raise = max(0, min(Self.maxLevelStepDB, deficit.rounded(.up), inputRoom.rounded(.down), limitRoom))
        let limitIsInTheWay = limitRoom < 1 && volumeLimitDBFS < hardMaxDBFS && inputRoom >= 3

        // Range: the weak span with room for the combiner's edge fade, when that is clearly less than everything.
        var lo = weak.lowerBound / 2, hi = weak.upperBound * 2
        let short = Self.minOctaves - log2(hi / lo)
        if short > 0 { lo /= pow(2, short / 2); hi *= pow(2, short / 2) }
        lo = max(full.lowerBound, lo); hi = min(full.upperBound, hi)
        // A sliver at an edge would only make that edge ring where it matters: keep the whole side.
        if log2(lo / full.lowerBound) < 1 { lo = full.lowerBound }
        if log2(full.upperBound / hi) < 1 { hi = full.upperBound }
        var plan = SweepPlan(range: lo...hi, duration: durations.last ?? last.plan.duration, levelDBFS: level + raise)
        if plan.octaves > 0.7 * first.plan.octaves { plan.range = full }

        // Length: the shortest that closes the gap, given the energy already spent on the weak span.
        let mid = (weak.lowerBound * weak.upperBound).squareRoot()
        let have = used.filter { $0.plan.range.contains(mid) }.reduce(0) { $0 + $1.plan.density }
        let missing = have * (pow(10, deficit / 10) - 1)
        let perSecond = pow(10, plan.levelDBFS / 10) / plan.octaves
        // Louder sweeps may follow this one, up to the limit.
        let best = pow(10, (level + max(0, min(limitRoom, inputRoom))) / 10) / plan.octaves
        let reachable = sweepsLeft > 0 && min(left, Double(sweepsLeft) * (durations.last ?? 0)) * best >= 0.6 * missing
        if !reachable, limitIsInTheWay { return .ask(.raiseVolumeLimit(weak: weak)) }
        let improving = used.count < 2 || c.value - used[used.count - 2].confidence >= 0.02
        let affordable = durations.filter { $0 <= left + 1e-9 }
        guard sweepsLeft > 0, improving || raise >= 1, let longest = affordable.last else { return .ask(.tooNoisy(weak: weak)) }
        plan.duration = affordable.first { $0 * perSecond >= missing } ?? longest
        return .sweep(plan)
    }
}
