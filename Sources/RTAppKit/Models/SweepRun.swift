import Foundation
import Observation

/// A run of one or more sweeps the user can stop at any moment ("Stop sweep"), shared by the calibration wizard and
/// the microphone calibration. Between `begin()` and `end()` every sweep goes through `play`; `abandon()` silences
/// the one playing at once, and `play` / `checkNotAbandoned()` then throw `CancellationError` so nothing of the run
/// is kept.
@MainActor
@Observable
public final class SweepRun {
    /// A run is playing or being analysed and hasn't been stopped yet.
    public private(set) var canAbandon = false
    @ObservationIgnored private(set) var abandoned = false
    @ObservationIgnored private var playback: Task<RecordedTake, Error>?

    func begin() { abandoned = false; canAbandon = true }
    func end() { canAbandon = false }

    func abandon() {
        guard canAbandon else { return }
        canAbandon = false
        abandoned = true
        playback?.cancel()
    }

    /// Also catches a stop during the analysis, after the last sweep has played.
    func checkNotAbandoned() throws {
        if abandoned { throw CancellationError() }
    }

    /// Plays one sweep of the run in a task `abandon()` can cancel.
    /// `onCapture` receives the recording while it is made.
    func play(_ audio: MeasurementAudioRunning, _ request: PlayRecordRequest, signal: [Float],
              onCapture: (@Sendable ([[Float]]) -> Void)? = nil) async throws -> RecordedTake {
        try checkNotAbandoned()
        let task = Task {
            if let onCapture { return try await audio.playRecord(request, signal: signal, onCapture: onCapture) }
            return try await audio.playRecord(request, signal: signal)
        }
        playback = task
        defer { playback = nil }
        let take = try await task.value
        try checkNotAbandoned()
        return take
    }
}
