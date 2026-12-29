import Foundation
import RTCore

/// The magnitude response of a sweep while it is still being captured, for drawing the curve as it grows.
///
/// A log sweep passes each frequency at a known time, so a point is final once the recording has gone a little past
/// it: the energy the recording holds in a third of an octave around the frequency, over the stretch in which the
/// sweep crosses that band (plus `tailSeconds` for latency and decay), divided by the same energy of the excitation.
/// Repeats are power-averaged. It is a display estimate (about a third of an octave of smoothing, no windowing, the
/// room's noise included); `MeasurementAnalyzer` makes the measurement.
public struct LiveSweepTrace: Sendable {
    /// Points per octave of the trace.
    public static let pointsPerOctave = 12
    /// Recording needed after the sweep has left a band, seconds.
    static let tailSeconds = 0.2

    public let sweep: LogSweep
    private let grid: [Double]
    private var power: [Double]
    private var counts: [Int]
    private var recording: [Float] = []
    private var nextRepeat = 0
    private var nextPoint = 0
    /// Highest |sample| so far (linear).
    public private(set) var peak: Float = 0

    public init(sweep: LogSweep) {
        self.sweep = sweep
        grid = DSP.logGrid(from: sweep.config.startFrequency, to: sweep.config.endFrequency, pointsPerOctave: Self.pointsPerOctave)
        power = [Double](repeating: 0, count: grid.count)
        counts = [Int](repeating: 0, count: grid.count)
    }

    /// The input reached full scale.
    public var isClipping: Bool { peak >= 0.999 }

    /// The curve so far (empty until the first point is complete).
    public var response: FrequencyResponse {
        let done = grid.indices.filter { counts[$0] > 0 }
        return FrequencyResponse(frequencies: done.map { grid[$0] },
                                 magnitudeDB: done.map { 10 * log10(max(power[$0] / Double(counts[$0]), 1e-20)) })
    }

    /// Adds the next recorded samples (the recording starts with playback) and completes the points they cover.
    public mutating func append(_ samples: [Float]) {
        recording += samples
        for v in samples { peak = max(peak, abs(v)) }
        let fs = sweep.sampleRate, perOctave = sweep.rate * log(2) * fs
        let half = Int(perOctave / 3), tail = Int(Self.tailSeconds * fs)
        while nextRepeat < sweep.config.repeats {
            let f = grid[nextPoint]
            let centre = Int(sweep.rate * log(f / sweep.config.startFrequency) * fs)
            let a = max(0, centre - half), b = min(sweep.sweepSamples, centre + half)
            let base = sweep.leadingSamples + nextRepeat * sweep.periodSamples
            guard recording.count >= base + b + tail else { return }
            let nfft = FFT.nextPowerOfTwo(b - a + tail)
            func bandEnergy(_ x: [Double]) -> Double {
                let X = FFT.forward(real: x + [Double](repeating: 0, count: nfft - x.count))
                let r = pow(2, 1.0 / 6)
                let lo = max(1, Int((f / r / fs * Double(nfft)).rounded())), hi = min(nfft / 2, max(lo, Int((f * r / fs * Double(nfft)).rounded())))
                guard hi >= lo else { return 0 }
                return (lo...hi).reduce(0) { $0 + X.real[$1] * X.real[$1] + X.imag[$1] * X.imag[$1] }
            }
            let x = bandEnergy(Array(sweep.excitation[a..<b]))
            let y = bandEnergy(recording[(base + a)..<(base + b + tail)].map(Double.init))
            if x > 0 { power[nextPoint] += y / x; counts[nextPoint] += 1 }
            nextPoint += 1
            if nextPoint == grid.count { nextPoint = 0; nextRepeat += 1 }
        }
    }
}
