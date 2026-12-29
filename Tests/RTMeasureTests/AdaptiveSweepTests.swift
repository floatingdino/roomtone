import Foundation
import RTCore
import XCTest
@testable import RTMeasure

/// Live trace, confidence, merging sweeps and planning the next one.
final class AdaptiveSweepTests: XCTestCase {
    let fs = 48_000.0

    func sweep(_ range: ClosedRange<Double> = 20...20_000, seconds: Double = 3, levelDBFS: Double = -20, repeats: Int = 1) -> LogSweep {
        LogSweep(config: SweepConfig(startFrequency: range.lowerBound, endFrequency: range.upperBound, duration: seconds, sampleRate: fs,
                                     amplitudeDBFS: levelDBFS, repeats: repeats))
    }

    /// A "room" (peak at 100 Hz) heard after `delay` samples with white noise.
    func record(_ s: LogSweep, noiseDBFS: Double, seed: UInt64, gain: Double = 1, delay: Int = 200) -> [Float] {
        let dry = s.playback.map { Double($0) * gain } + [Double](repeating: 0, count: Int(fs / 2))
        let y = Synth.delay(Synth.Biquad.peak(f0: 100, gainDB: 9, q: 2, fs: fs).process(dry), delay)
        var state = seed
        func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        let a = pow(10, noiseDBFS / 20)
        return y.map { Float($0 + a * (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())) }
    }

    func observe(_ s: LogSweep, noiseDBFS: Double, seed: UInt64, gain: Double = 1, delay: Int = 200) throws -> SweepObservation {
        let r = try MeasurementAnalyzer.analyze(recording: record(s, noiseDBFS: noiseDBFS, seed: seed, gain: gain, delay: delay), sweep: s)
        return SweepObservation(response: r.response, quality: r.quality, latencySamples: r.latencySamples, sampleRate: fs)
    }

    func truth(_ f: Double) -> Double {
        let h = Synth.Biquad.peak(f0: 100, gainDB: 9, q: 2, fs: fs).response(f, fs: fs)
        return 10 * log10(h.re * h.re + h.im * h.im)
    }

    // MARK: Live trace

    func testLiveTraceGrowsUpwardsAndFollowsTheResponse() {
        let s = sweep()
        let rec = record(s, noiseDBFS: -90, seed: 1)
        var t = LiveSweepTrace(sweep: s)
        XCTAssertEqual(t.response.count, 0)
        t.append(Array(rec[0..<(rec.count / 2)]))
        let half = t.response
        XCTAssertGreaterThan(half.count, 20)
        XCTAssertLessThan(half.frequencies.last!, 2_000, "only what the sweep has passed")
        t.append(Array(rec[(rec.count / 2)...]))
        let all = t.response
        XCTAssertEqual(Array(all.frequencies.prefix(half.count)), half.frequencies)
        XCTAssertGreaterThan(all.frequencies.last!, 19_000)
        for (f, db) in zip(all.frequencies, all.magnitudeDB) where f > 30 && f < 18_000 {
            XCTAssertEqual(db, truth(f), accuracy: 2, "\(f) Hz")
        }
        XCTAssertFalse(t.isClipping)
        t.append([1])
        XCTAssertTrue(t.isClipping)
    }

    // MARK: Confidence

    func testConfidenceFollowsTheNoise() throws {
        let s = sweep()
        let values = try [-100.0, -55, -35].map { n -> SweepConfidence in
            let o = try observe(s, noiseDBFS: n, seed: 2)
            return try XCTUnwrap(SweepConfidence.evaluate(response: o.response, quality: o.quality, wanted: 20...20_000))
        }
        XCTAssertTrue(values[0].isReached)
        XCTAssertGreaterThan(values[0].value, values[1].value)
        XCTAssertGreaterThan(values[1].value, values[2].value)
        XCTAssertFalse(values[2].isReached)
        XCTAssertNotNil(values[2].weakRange)
        XCTAssertTrue(values.allSatisfy { (0...1).contains($0.value) })
    }

    func testDisagreeingSweepsLowerConfidence() throws {
        let o = try observe(sweep(), noiseDBFS: -100, seed: 3)
        let one = try XCTUnwrap(SweepConfidence.evaluate(response: o.response, quality: o.quality, wanted: 20...20_000, agreementDB: 0.3))
        let two = try XCTUnwrap(SweepConfidence.evaluate(response: o.response, quality: o.quality, wanted: 20...20_000, agreementDB: 3))
        XCTAssertGreaterThan(one.value, two.value + 0.3)
    }

    // MARK: Merging

    func testMergingANarrowSweepImprovesOnlyItsRangeAndKeepsTheResponse() throws {
        let first = try observe(sweep(), noiseDBFS: -45, seed: 4)
        let bass = try observe(sweep(20...400, seconds: 12), noiseDBFS: -45, seed: 5, delay: 230)
        let c = try XCTUnwrap(SweepCombiner.combine([first, bass]))
        XCTAssertEqual(c.response.frequencies, first.response.frequencies)
        let before = try XCTUnwrap(first.quality.effectiveSNR), after = try XCTUnwrap(c.quality.effectiveSNR)
        for (i, f) in before.frequencies.enumerated() {
            if f > 30 && f < 150 { XCTAssertGreaterThan(after.magnitudeDB[i], before.magnitudeDB[i] + 4, "\(f) Hz") }
            if f > 450 { XCTAssertEqual(after.magnitudeDB[i], before.magnitudeDB[i], accuracy: 0.5, "\(f) Hz") }
        }
        let smooth = c.response.smoothed(octaveFraction: 6)
        for (i, f) in smooth.frequencies.enumerated() where f > 40 && f < 10_000 {
            XCTAssertEqual(smooth.magnitudeDB[i], truth(f), accuracy: 1.5, "\(f) Hz")
        }
        // A different latency is taken out: the merged phase is still the first sweep's.
        if let p = c.response.phaseDeg, let q = first.response.phaseDeg {
            let i = c.response.frequencies.firstIndex { $0 >= 200 }!
            XCTAssertLessThan(abs(remainder(p[i] - q[i], 360)), 15)
        }
        XCTAssertLessThan(try XCTUnwrap(c.agreementDB), 1)
    }

    func testAMovedMicShowsUpAsDisagreement() throws {
        let c = try XCTUnwrap(SweepCombiner.combine([try observe(sweep(), noiseDBFS: -90, seed: 6),
                                                     try observe(sweep(), noiseDBFS: -90, seed: 7, gain: 1.6)]))
        XCTAssertEqual(try XCTUnwrap(c.agreementDB), 20 * log10(1.6), accuracy: 0.3)
    }

    // MARK: Planning

    let full = SweepPlan(range: 20...20_000, duration: 6, levelDBFS: -30)
    func planner(limit: Double = -30) -> SweepPlanner {
        SweepPlanner(durations: [3, 6, 12, 20, 30], volumeLimitDBFS: limit, hardMaxDBFS: -6)
    }
    func confidence(_ v: Double, weak: ClosedRange<Double>? = 20...60, snr: Double = 28, agreement: Double? = nil) -> SweepConfidence {
        SweepConfidence(value: v, band: 20...20_000, weakRange: weak, worstOctaveSNRDB: snr, agreementDB: agreement)
    }
    func used(_ p: SweepPlan, peak: Double = -30, confidence: Double = 0.7) -> SweepAttempt {
        SweepAttempt(plan: p, result: .used, peakDBFS: peak, confidence: confidence)
    }

    func testStopsAsSoonAsConfidenceIsReached() {
        XCTAssertEqual(planner().next(after: [used(full)], confidence: confidence(0.93)), .finish)
        XCTAssertEqual(planner().next(after: [used(full)], confidence: nil), .finish)
    }

    func testFollowUpCoversOnlyTheWeakRangeAndStaysWithinTheLimit() {
        guard case .sweep(let p) = planner(limit: -20).next(after: [used(full)], confidence: confidence(0.7)) else { return XCTFail() }
        XCTAssertEqual(p.range.lowerBound, 20)
        XCTAssertLessThan(p.range.upperBound, 200)
        XCTAssertGreaterThan(p.levelDBFS, full.levelDBFS)
        XCTAssertLessThanOrEqual(p.levelDBFS, full.levelDBFS + 6)
        // At the limit only length and range are left.
        guard case .sweep(let q) = planner().next(after: [used(full)], confidence: confidence(0.8, snr: 32)) else { return XCTFail() }
        XCTAssertEqual(q.levelDBFS, -30)
        // Input headroom caps the level too.
        guard case .sweep(let r) = planner(limit: -6).next(after: [used(full, peak: -8)], confidence: confidence(0.7)) else { return XCTFail() }
        XCTAssertLessThanOrEqual(r.levelDBFS, full.levelDBFS + 2)
    }

    func testAsksForVolumeWhenTheLimitIsInTheWayAndForQuietWhenItIsNot() {
        let weak = confidence(0.3, weak: 20...2_000, snr: 5)
        XCTAssertEqual(planner().next(after: [used(full, confidence: 0.3)], confidence: weak), .ask(.raiseVolumeLimit(weak: 20...2_000)))
        // Same level, limit raised: goes on louder.
        guard case .sweep(let p) = planner(limit: -24).next(after: [used(full, confidence: 0.3)], confidence: weak) else { return XCTFail() }
        XCTAssertEqual(p.levelDBFS, -24)
        // No headroom left at the input: more volume wouldn't help, and the budget is spent.
        let spent = [used(full, peak: -5, confidence: 0.3)] + (0..<5).map { _ in used(full, peak: -5, confidence: 0.3) }
        XCTAssertEqual(planner().next(after: spent, confidence: weak), .ask(.tooNoisy(weak: 20...2_000)))
    }

    func testClippingTurnsTheSweepDownThenAsks() {
        let clipped = SweepAttempt(plan: full, result: .clipped, peakDBFS: 0)
        guard case .sweep(let p) = planner().next(after: [clipped], confidence: nil) else { return XCTFail() }
        XCTAssertEqual(p.levelDBFS, -36)
        XCTAssertEqual(p.range, full.range)
        XCTAssertEqual(planner().next(after: [clipped, clipped, clipped], confidence: nil), .ask(.inputClipping))
        // It never climbs back to where it clipped.
        guard case .sweep(let q) = planner(limit: -6).next(after: [clipped, used(p)], confidence: confidence(0.6)) else { return XCTFail() }
        XCTAssertLessThanOrEqual(q.levelDBFS, -33)
    }

    func testAMissingSweepIsNeverAnsweredWithMoreVolume() {
        XCTAssertEqual(planner(limit: -6).next(after: [SweepAttempt(plan: full, result: .notFound, peakDBFS: -80)], confidence: nil), .ask(.sweepNotFound))
        XCTAssertEqual(planner().next(after: [used(full)], confidence: confidence(0.5, agreement: 2)), .ask(.sweepsDisagree(2)))
        let d = SweepAttempt(plan: full, result: .dropout, peakDBFS: -30)
        XCTAssertEqual(planner().next(after: [d], confidence: nil), .sweep(full))
        XCTAssertEqual(planner().next(after: [d, d, d], confidence: nil), .ask(.dropouts))
    }
}
