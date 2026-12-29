import Foundation
import RTCore

/// How far a measured response can be trusted, as one number.
///
/// Every frequency of the band that matters scores 0…1 from its effective SNR (0 at 5 dB, ½ at 20 dB — the limit of
/// the trustworthy range — and 1 at 35 dB, where noise moves the curve by less than 0.2 dB). `value` is the mean of the
/// log-frequency average and of the worst octave, so one unknown octave can't hide behind nine good ones, reduced when
/// repeated sweeps disagree. Frequencies the speaker doesn't play (more than 20 dB under its level at either end) are
/// not counted: no amount of sweeping would make them measurable.
public struct SweepConfidence: Sendable, Equatable {
    /// 0…1.
    public var value: Double
    /// The band it was judged over, Hz.
    public var band: ClosedRange<Double>
    /// The span that holds it back (nil when every frequency scores at least `weakScore`).
    public var weakRange: ClosedRange<Double>?
    /// Mean effective SNR of the worst octave, dB.
    public var worstOctaveSNRDB: Double
    /// RMS difference between repeated sweeps where both are clean, dB (nil with a single sweep).
    public var agreementDB: Double?

    /// Confidence at which sweeping stops.
    public static let target = 0.9
    public static let zeroSNRDB = 5.0, fullSNRDB = 35.0
    static let weakScore = 0.9
    /// Repeated sweeps further apart than this mean that something changed between them, dB RMS.
    public static let agreementLimitDB = 1.0
    static let playedRangeDB = 20.0

    public var isReached: Bool { value >= Self.target }
    /// Whole percent, rounded down so 100 % means it.
    public var percent: Int { Int((value * 100 + 1e-6).rounded(.down)) }

    static func score(_ snrDB: Double) -> Double { min(1, max(0, (snrDB - zeroSNRDB) / (fullSNRDB - zeroSNRDB))) }

    /// The confidence of `response` over `wanted`. A clipped recording or one without the sweep scores 0; nil when the
    /// noise couldn't be estimated or the response doesn't reach into `wanted`.
    public static func evaluate(response: FrequencyResponse, quality: QualityReport, wanted: ClosedRange<Double>,
                                agreementDB: Double? = nil) -> SweepConfidence? {
        let failed = Set(quality.issues.filter { $0.severity == .fail }.map(\.code))
        if failed.contains(.clipping) || failed.contains(.sweepNotFound) {
            return SweepConfidence(value: 0, band: wanted, weakRange: wanted, worstOctaveSNRDB: BandSNR.floorDB, agreementDB: agreementDB)
        }
        guard let snr = quality.effectiveSNR, snr.count == response.count, response.count > 2 else { return nil }
        let level = response.smoothed(octaveFraction: 3).magnitudeDB, f = response.frequencies
        var idx = f.indices.filter { wanted.contains(f[$0]) }
        guard idx.count > 2 else { return nil }
        let reference = idx.map { level[$0] }.sorted()[idx.count * 3 / 4]
        guard let first = idx.first(where: { level[$0] >= reference - playedRangeDB }),
              let last = idx.last(where: { level[$0] >= reference - playedRangeDB }), last > first else { return nil }
        idx = Array(first...last)

        // The grid is log-spaced, so plain means are means over log frequency.
        let scores = idx.map { score(snr.magnitudeDB[$0]) }
        let mean = scores.reduce(0, +) / Double(scores.count)
        let perOctave = max(1, Int((Double(idx.count - 1) / max(log2(f[last] / f[first]), 1e-9)).rounded()))
        let width = min(perOctave, scores.count)
        var worst = Double.infinity, worstStart = 0
        var sum = scores[..<width].reduce(0, +)
        for s in 0...(scores.count - width) {
            if s > 0 { sum += scores[s + width - 1] - scores[s - 1] }
            if sum < worst - 1e-12 { worst = sum; worstStart = s }
        }
        let worstSNR = (worstStart..<(worstStart + width)).reduce(0.0) { $0 + snr.magnitudeDB[idx[$1]] } / Double(width)
        var value = 0.5 * (mean + worst / Double(width))
        if let a = agreementDB { value *= min(1, max(0, 1 - (a - agreementLimitDB) / 4)) }
        let weak = scores.indices.filter { scores[$0] < weakScore }
        let weakRange = weak.first.map { f[idx[$0]]...f[idx[weak.last!]] }
        return SweepConfidence(value: min(1, max(0, value)), band: f[first]...f[last], weakRange: weakRange,
                               worstOctaveSNRDB: worstSNR, agreementDB: agreementDB)
    }
}

/// One analysed sweep of a measurement made of several.
public struct SweepObservation: Sendable {
    /// Response without mic calibration, phase relative to the sweep's own arrival.
    public var response: FrequencyResponse
    public var quality: QualityReport
    public var latencySamples: Int
    /// Arrival against the loopback reference, when one was recorded.
    public var acousticDelaySamples: Int?
    public var sampleRate: Double

    public init(response: FrequencyResponse, quality: QualityReport, latencySamples: Int, acousticDelaySamples: Int? = nil, sampleRate: Double) {
        self.response = response; self.quality = quality; self.latencySamples = latencySamples
        self.acousticDelaySamples = acousticDelaySamples; self.sampleRate = sampleRate
    }
}

/// Merges sweeps of the same speaker and mic position that differ in length, level or frequency range.
public enum SweepCombiner {
    /// A narrower sweep fades in over this much of its range at an edge the first sweep goes beyond, octaves: its
    /// response rings there.
    static let edgeOctaves = 0.5

    public struct Combined: Sendable {
        public var response: FrequencyResponse
        public var quality: QualityReport
        /// See `SweepConfidence.agreementDB`.
        public var agreementDB: Double?
    }

    /// The first observation sets the grid, arrival and range; the others are averaged into it, each frequency weighted
    /// by its SNR (magnitudes as power, phases on the first sweep's time base). The SNRs add up. nil when empty.
    public static func combine(_ sweeps: [SweepObservation], thresholds t: QualityThresholds = QualityThresholds()) -> Combined? {
        guard let base = sweeps.first else { return nil }
        guard sweeps.count > 1, let baseSNR = base.quality.effectiveSNR, baseSNR.count == base.response.count else {
            return Combined(response: base.response, quality: base.quality)
        }
        let f = base.response.frequencies, n = f.count
        let withPhase = sweeps.allSatisfy { $0.response.phaseDeg != nil }
        var weight = [Double](repeating: 0, count: n), power = weight, re = weight, im = weight
        var agreement: Double?
        let baseSmooth = base.response.smoothed(octaveFraction: 6)
        var ramps: [[Double]] = []

        for (k, s) in sweeps.enumerated() {
            var ramp = [Double](repeating: 0, count: n)
            defer { ramps.append(ramp) }
            guard let range = s.response.range, let snr = s.quality.effectiveSNR else { continue }
            let inside = f.indices.filter { f[$0] >= range.lowerBound * 0.9999 && f[$0] <= range.upperBound * 1.0001 }
            let sub = inside.map { f[$0] }
            guard let r = s.response.resampled(to: sub), let q = snr.resampled(to: sub) else { continue }
            let lowInner = range.lowerBound > f[0] * 1.02, highInner = range.upperBound < f[n - 1] * 0.98
            // Each phase is relative to the sweep's own arrival, whose estimate depends on the range swept.
            let late: Double
            if let a = s.acousticDelaySamples, let b = base.acousticDelaySamples { late = Double(a - b) }
            else if k > 0, withPhase { late = lag(of: r, snr: q, behind: base.response, snr: baseSNR, at: inside, sampleRate: s.sampleRate) }
            else { late = 0 }
            for (j, i) in inside.enumerated() {
                var w = 1.0
                if lowInner { w = min(w, log2(f[i] / range.lowerBound) / edgeOctaves) }
                if highInner { w = min(w, log2(range.upperBound / f[i]) / edgeOctaves) }
                ramp[i] = max(0, w)
                let g = ramp[i] * pow(10, q.magnitudeDB[j] / 10)
                weight[i] += g
                power[i] += g * pow(10, r.magnitudeDB[j] / 10)
                if withPhase, let p = r.phaseDeg {
                    let a = (p[j] - 360 * f[i] * late / s.sampleRate) * .pi / 180
                    re[i] += g * cos(a); im[i] += g * sin(a)
                }
            }
            if k > 0 {
                let smooth = r.smoothed(octaveFraction: 6)
                let diffs = inside.enumerated().compactMap { j, i in
                    ramp[i] >= 1 && q.magnitudeDB[j] >= 25 && baseSNR.magnitudeDB[i] >= 25 ? smooth.magnitudeDB[j] - baseSmooth.magnitudeDB[i] : nil
                }
                if diffs.count >= 24 { agreement = max(agreement ?? 0, (diffs.reduce(0) { $0 + $1 * $1 } / Double(diffs.count)).squareRoot()) }
            }
        }
        let response = FrequencyResponse(
            frequencies: f, magnitudeDB: f.indices.map { weight[$0] > 0 ? 10 * log10(max(power[$0] / weight[$0], 1e-30)) : base.response.magnitudeDB[$0] },
            phaseDeg: withPhase ? f.indices.map { weight[$0] > 0 ? atan2(im[$0], re[$0]) * 180 / .pi : base.response.phaseDeg![$0] } : nil)
        let snr = weight.map { min(BandSNR.ceilingDB, max(BandSNR.floorDB, 10 * log10(max($0, 1e-12)))) }
        return Combined(response: response, quality: quality(sweeps, snr: snr, ramps: ramps, thresholds: t), agreementDB: agreement)
    }

    /// Samples by which `r` (sampled at the indices `at` of `base`) lags `base`: where their phases line up best. Used
    /// without a loopback reference: the interface's own latency can change from one playback to the next.
    private static func lag(of r: FrequencyResponse, snr: FrequencyResponse, behind base: FrequencyResponse, snr baseSNR: FrequencyResponse,
                            at inside: [Int], sampleRate: Double) -> Double {
        guard let p = r.phaseDeg, let b = base.phaseDeg else { return 0 }
        let points = inside.enumerated().compactMap { j, i -> (w: Double, d: Double, f: Double)? in
            let s = min(snr.magnitudeDB[j], baseSNR.magnitudeDB[i])
            return s >= 10 ? (min(s, 40), (p[j] - b[i]) * .pi / 180, 2 * .pi * base.frequencies[i] / sampleRate) : nil
        }
        guard points.count >= 12 else { return 0 }
        func score(_ t: Double) -> Double { points.reduce(0) { $0 + $1.w * cos($1.d - $1.f * t) } }
        let limit = (0.005 * sampleRate).rounded()
        return stride(from: -limit, through: limit, by: 1).max { score($0) < score($1) } ?? 0
    }

    /// The first sweep's report with everything that depends on the SNR worked out again.
    private static func quality(_ sweeps: [SweepObservation], snr: [Double], ramps: [[Double]], thresholds t: QualityThresholds) -> QualityReport {
        var q = sweeps[0].quality
        let f = sweeps[0].response.frequencies
        q.effectiveSNR = FrequencyResponse(frequencies: f, magnitudeDB: snr)
        q.peakDBFS = sweeps.map(\.quality.peakDBFS).max()!
        q.bandSNR = q.bandSNR.map { b in
            var b = b
            let i = f.indices.filter { f[$0] >= b.centerFrequency / 2.0.squareRoot() && f[$0] < b.centerFrequency * 2.0.squareRoot() }
            let total = zip(sweeps, ramps).reduce(0.0) { sum, s in
                guard let x = s.0.quality.bandSNR.first(where: { $0.centerFrequency == b.centerFrequency }), !i.isEmpty else { return sum }
                return sum + pow(10, x.effectiveSNRDB / 10) * i.reduce(0) { $0 + s.1[$1] } / Double(i.count)
            }
            b.effectiveSNRDB = min(BandSNR.ceilingDB, max(BandSNR.floorDB, 10 * log10(max(total, 1e-12))))
            b.sweepScaleForTarget = pow(10, max(0, t.effectiveSNRWarnDB - b.effectiveSNRDB) / 10)
            return b
        }
        var best: ClosedRange<Int>?, start: Int?
        for i in 0...f.count {
            let ok = i < f.count && snr[i] >= t.effectiveSNRFailDB
            if ok, start == nil { start = i }
            if !ok, let s = start {
                if best == nil || i - 1 - s > best!.count - 1 { best = s...(i - 1) }
                start = nil
            }
        }
        q.usableRange = best.map { f[$0.lowerBound]...f[$0.upperBound] }
        let unreliable = q.bandSNR.filter { $0.effectiveSNRDB < t.effectiveSNRFailDB }
        let marginal = q.bandSNR.filter { $0.effectiveSNRDB >= t.effectiveSNRFailDB && $0.effectiveSNRDB < t.effectiveSNRWarnDB }
        q.unreliableBands = unreliable.map(\.centerFrequency)
        q.marginalBands = marginal.map(\.centerFrequency)
        q.recommendation = nil
        q.issues.removeAll { $0.code == .lowSNR }
        func list(_ b: [BandSNR]) -> String { b.map { String(format: "%g Hz (%.0f dB)", $0.centerFrequency, $0.effectiveSNRDB) }.joined(separator: ", ") }
        if !unreliable.isEmpty {
            let lowOnly = unreliable.allSatisfy { $0.centerFrequency < t.lowBandLimitHz }
            q.issues.append(QualityIssue(severity: lowOnly ? .warn : .fail, code: .lowSNR,
                message: String(format: "Effective SNR below %.0f dB in %@ after %d sweeps.", t.effectiveSNRFailDB, list(unreliable), sweeps.count)))
        }
        if !marginal.isEmpty {
            q.issues.append(QualityIssue(severity: .warn, code: .lowSNR,
                message: String(format: "Marginal effective SNR (below %.0f dB) in %@ after %d sweeps.", t.effectiveSNRWarnDB, list(marginal), sweeps.count)))
        }
        if unreliable.isEmpty, marginal.isEmpty {   // noise that no longer limits anything is only information
            for i in q.issues.indices where q.issues[i].severity == .warn && [.mainsHum, .tonalNoise].contains(q.issues[i].code) { q.issues[i].severity = .pass }
        }
        q.issues.sort { $0.severity > $1.severity }
        q.verdict = q.issues.first?.severity ?? .pass
        return q
    }
}
