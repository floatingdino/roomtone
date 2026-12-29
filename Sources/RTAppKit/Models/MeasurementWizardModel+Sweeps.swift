import Foundation
import RTCore
import RTCurves
import RTMeasure

// How the wizard sweeps: every sweep's curve is drawn while it is captured (`liveSweep`), and with `adaptiveSweeps` on
// the number of sweeps, their frequency range, length and level follow from the confidence reached so far
// (`RTMeasure.SweepPlanner`). When the planner needs the user — above all to raise the volume limit — the run stops
// there with a `sweepRequest`, and `continueSweeps` picks it up with everything captured so far.

/// Which speakers a sweep plays on. The subwoofer keeps its own level: it is often much louder than the main speakers.
public enum SweepRole: Sendable, Equatable {
    case main
    /// The Subwoofer and Sub setup steps.
    case subwoofer
}

/// The sweep being captured.
public struct LiveSweep: Sendable, Equatable {
    /// "Left speaker", "Subwoofer", …
    public var label: String
    public var role: SweepRole
    /// 1 for the first sweep of this speaker at this spot.
    public var number: Int
    public var range: ClosedRange<Double>
    public var levelDBFS: Double
    /// The curve so far, mic calibration applied (nil until the first point).
    public var trace: FrequencyResponse?
    /// The average of the sweeps before this one.
    public var average: FrequencyResponse?
    /// Confidence before this sweep.
    public var confidence: SweepConfidence?
    public var isClipping = false
}

/// The sweeps of one speaker (or all ticked channels) at one spot, so far.
struct SweepPass: Sendable {
    var label: String
    var channels: [Int]
    var role: SweepRole
    /// Band the confidence is judged over, and the band the first sweep covers (full range for a subwoofer too: its
    /// timing is worked out from well above the crossover).
    var wanted: ClosedRange<Double>
    var range: ClosedRange<Double>
    var observations: [SweepObservation] = []
    var attempts: [SweepAttempt] = []
    /// Times the user asked for more; each allows more sweeps and time.
    var extensions = 0
    /// The merged sweeps (or, when none could be used, the last one, with what is wrong with it).
    var measured: PositionMeasurement?
    /// The user keeps the confidence reached.
    var accepted = false
}

/// A run that stopped to ask, with what is needed to carry on.
struct AdaptiveSweepRun: Sendable {
    enum Purpose: Sendable, Equatable {
        case position(Int), subwoofer, hardwareMains, hardwareSubwoofer, hardwareCheck
    }
    var purpose: Purpose
    var passes: [SweepPass]
    /// The pass that stopped.
    var index: Int
}

/// A stopped run, for the step to show.
public struct PendingSweepRequest: Sendable, Equatable {
    public var request: SweepRequest
    /// Speaker it is about ("Left speaker").
    public var label: String
    public var role: SweepRole
    public var confidence: SweepConfidence?
    /// Speakers still to sweep at this spot when this one is accepted.
    public var hasMorePasses: Bool

    public var title: String {
        switch request {
        case .raiseVolumeLimit: return "Louder sweeps needed: \(label.lowercased())"
        case .inputClipping: return "The microphone input keeps clipping"
        case .sweepNotFound: return "The sweep wasn't heard: \(label.lowercased())"
        case .dropouts: return "The audio interface keeps dropping out"
        case .sweepsDisagree: return "The sweeps don't agree: \(label.lowercased())"
        case .tooNoisy: return "Too noisy to be sure: \(label.lowercased())"
        case .stopped: return "Stopped before the confidence was reached"
        }
    }

    public var message: String {
        switch request {
        case .raiseVolumeLimit(let r): return "\(Fmt.range(r)) is too close to the background noise, and the volume limit keeps the sweep from getting louder. Allow more volume, or keep what there is."
        case .inputClipping: return "Turn down the microphone's input gain (or the speaker), then try again."
        case .sweepNotFound: return "Check that the speaker is on and the microphone is connected, then try again."
        case .dropouts: return "Close other audio apps or unplug and replug the interface, then try again."
        case .sweepsDisagree(let d): return String(format: "Two sweeps of the same spot differ by %.1f dB. Was there a noise, or did the mic or a volume knob move? Start this measurement over.", d)
        case .tooNoisy(let r): return "Background noise covers \(Fmt.range(r)). Switch off fans or wait for quiet, then sweep more, or keep what there is: the correction leaves the noisy part alone."
        case .stopped: return "Carry on sweeping, or keep what there is."
        }
    }

    var needsVolume: Bool { if case .raiseVolumeLimit = request { return true } else { return false } }

    /// There is a curve worth keeping.
    public var canKeep: Bool {
        switch request {
        case .inputClipping, .sweepNotFound, .dropouts: return false
        case .raiseVolumeLimit, .sweepsDisagree, .tooNoisy, .stopped: return true
        }
    }

    /// Carrying on starts from nothing: the sweeps so far are no use or no longer match.
    public var startsOver: Bool {
        switch request {
        case .inputClipping, .sweepNotFound, .dropouts, .sweepsDisagree: return true
        case .raiseVolumeLimit, .tooNoisy, .stopped: return false
        }
    }
}

extension MeasurementWizardModel {
    /// Sweeps and seconds allowed per speaker and spot, and what each "sweep more" adds.
    static let adaptiveMaxSweeps = 6, adaptiveExtraSeconds = 60.0
    static let extensionSweeps = 3, extensionSeconds = 45.0

    /// Repeats played back to back in one go: the adaptive sweeps are single, so that each can be judged.
    var repeatsPerPlay: Int { adaptiveSweeps ? 1 : sweepRepeats }

    // MARK: Level and volume limit

    /// The role of the sweeps on the current step.
    public var currentSweepRole: SweepRole { step == .subwoofer || step == .subwooferSetup ? .subwoofer : .main }

    /// The level the next sweep of `role` plays at, dBFS.
    public func sweepLevel(_ role: SweepRole) -> Double {
        role == .main ? levelDBFS : min(subwooferLevelDBFS ?? levelDBFS, ceilingDBFS)
    }

    private func setSweepLevel(_ v: Double, _ role: SweepRole) {
        if role == .main { levelDBFS = v } else { subwooferLevelDBFS = v }
    }

    /// The level can go up a step without going back to the level check: within the volume limit and at most 6 dB
    /// above what the microphone has already heard.
    public func canRaiseSweepLevel(_ role: SweepRole) -> Bool { !busy && raisedSweepLevel(role) > sweepLevel(role) }

    private func raisedSweepLevel(_ role: SweepRole) -> Double {
        guard let heard = role == .main ? lastReading?.levelDBFS : (subwooferHeardLevelDBFS ?? levelDBFS) else { return sweepLevel(role) }
        return min(AudioSafety.raisedLevel(sweepLevel(role), ceiling: ceilingDBFS, step: levelStepDB), heard + SweepPlanner.maxLevelStepDB)
    }

    /// Explicit user action on a sweeping step: one level step up or down for the next sweep.
    public func raiseSweepLevel(_ role: SweepRole) { if canRaiseSweepLevel(role) { setSweepLevel(raisedSweepLevel(role), role) } }
    public func lowerSweepLevel(_ role: SweepRole) {
        guard !busy else { return }
        setSweepLevel(AudioSafety.loweredLevel(sweepLevel(role), step: levelStepDB), role)
    }

    // MARK: One sweep

    /// Plays `signal` (`sweep`'s playback, or that through a correction) and records it, drawing the curve as it comes in.
    func playSweep(_ request: PlayRecordRequest, sweep: LogSweep, signal: [Float]? = nil, live: LiveSweep) async throws -> RecordedTake {
        liveSweep = live
        let signal = signal ?? sweep.playback
        let ticker = startProgress(seconds: Double(signal.count) / sweep.sampleRate + request.tailSeconds)
        defer { ticker.cancel(); liveSweep = nil }
        let (chunks, feed) = AsyncStream.makeStream(of: [Float].self)
        let micCal = effectiveMicCalibration
        let drawing = Task.detached(priority: .userInitiated) { [weak self] in
            var trace = LiveSweepTrace(sweep: sweep)
            var drawn = 0
            for await chunk in chunks {
                trace.append(chunk)
                let r = trace.response, clipping = trace.isClipping
                guard r.count != drawn || clipping || sweep.config.repeats > 1 else { continue }
                drawn = r.count
                let shown = r.count > 1 ? micCal.map { $0.apply(to: r) } ?? r : nil
                await self?.updateLiveSweep(trace: shown, isClipping: clipping)
            }
        }
        defer { feed.finish(); drawing.cancel() }
        let take = try await sweepRun.play(app.environment.audio, request, signal: signal) { rows in
            if let mic = rows.first { feed.yield(mic) }
        }
        feed.finish()
        await drawing.value
        return take
    }

    private func updateLiveSweep(trace: FrequencyResponse?, isClipping: Bool) {
        liveSweep?.trace = trace
        liveSweep?.isClipping = isClipping
    }

    // MARK: Sweeping one speaker

    func makePass(label: String, channels: [Int], role: SweepRole, wanted: ClosedRange<Double>? = nil) -> SweepPass {
        let full = WizardAnalysis.sweepConfig(sampleRate: outputDevice?.sampleRate ?? 48_000, levelDBFS: levelDBFS, duration: sweepDuration)
        return SweepPass(label: label, channels: channels, role: role, wanted: wanted ?? 20...min(20_000, full.endFrequency),
                         range: full.startFrequency...full.endFrequency)
    }

    /// Sweeps `pass` until its confidence is reached or the planner has a question (returned; nil = finished). The
    /// caller holds `busy`. With `adaptiveSweeps` off: one play of the chosen length and repeats.
    func sweep(_ pass: inout SweepPass, status: String) async throws -> SweepRequest? {
        guard let device = outputDevice else { throw WizardRefusal.noOutputSelected }
        let micCal = effectiveMicCalibration
        var plan = SweepPlan(range: pass.range, duration: sweepDuration, levelDBFS: sweepLevel(pass.role))
        if !pass.attempts.isEmpty {   // carrying on: ask the planner, with the volume limit as it is now
            switch planner(for: pass).next(after: pass.attempts, confidence: pass.measured?.confidence) {
            case .finish: return nil
            case .ask(let r): return r
            case .sweep(let p):
                plan = p
                // A level the user set meanwhile wins over the planner's.
                if abs(sweepLevel(pass.role) - pass.attempts.last!.plan.levelDBFS) > 0.01 { plan.levelDBFS = sweepLevel(pass.role) }
            }
        }
        while true {
            setSweepLevel(plan.levelDBFS, pass.role)
            let number = pass.attempts.count + 1
            let (req, _) = try makeRequest(tail: WizardAnalysis.sessionTailSeconds, outputChannels: pass.channels, level: plan.levelDBFS)
            var config = WizardAnalysis.sweepConfig(sampleRate: device.sampleRate, levelDBFS: plan.levelDBFS, duration: plan.duration, repeats: repeatsPerPlay)
            config.startFrequency = plan.range.lowerBound
            config.endFrequency = plan.range.upperBound
            statusText = status + (number > 1 ? " Sweep \(number): \(Fmt.range(plan.range)) at \(Fmt.dbfs(plan.levelDBFS))" : "")
            let sweep = LogSweep(config: config)
            let live = LiveSweep(label: pass.label, role: pass.role, number: number, range: plan.range, levelDBFS: plan.levelDBFS,
                                 average: pass.observations.isEmpty ? nil : pass.measured?.response, confidence: pass.measured?.confidence)
            let take = try await playSweep(req, sweep: sweep, live: live)
            let before = pass
            let analysed = try await Task.detached(priority: .userInitiated) {
                var p = before
                try p.add(take: take, plan: plan, sweep: sweep, micCal: micCal)
                return p
            }.value
            try sweepRun.checkNotAbandoned()
            pass = analysed
            noteHeard(take: take, level: plan.levelDBFS, role: pass.role)

            guard adaptiveSweeps else { return nil }
            let step = planner(for: pass).next(after: pass.attempts, confidence: pass.measured?.confidence)
            switch step {
            case .finish: return nil
            case .ask(let r): return r
            case .sweep(let p):
                if sweepStopRequested { return .stopped }
                plan = p
            }
        }
    }

    private func planner(for pass: SweepPass) -> SweepPlanner {
        SweepPlanner(durations: WizardAnalysis.sweepDurations, maxSweeps: Self.adaptiveMaxSweeps + pass.extensions * Self.extensionSweeps,
                     extraSeconds: Self.adaptiveExtraSeconds + Double(pass.extensions) * Self.extensionSeconds,
                     volumeLimitDBFS: ceilingDBFS, hardMaxDBFS: AudioSafety.hardMaxDBFS)
    }

    /// A sweep is as good a level check as the test signal: when the level has moved, it becomes the current reading.
    private func noteHeard(take: RecordedTake, level: Double, role: SweepRole) {
        guard role == .main else { subwooferHeardLevelDBFS = level; return }
        guard !readingIsCurrent, let mic = take.recording.first else { return }
        lastReading = LevelReading.evaluate(recording: mic, loopback: take.recording.count > 1 ? take.recording[1] : nil, levelDBFS: level)
    }

    /// Explicit user action: play no further sweep after the running one.
    public func stopSweeps() {
        guard liveSweep != nil, adaptiveSweeps else { return }
        sweepStopRequested = true
    }

    // MARK: Asking

    /// Stops the run at `run.index` with a question for the user.
    func ask(_ request: SweepRequest, run: AdaptiveSweepRun) {
        let pass = run.passes[run.index]
        pendingRun = run
        sweepRequest = PendingSweepRequest(request: request, label: pass.label, role: pass.role, confidence: pass.measured?.confidence,
                                           hasMorePasses: run.index + 1 < run.passes.count)
    }

    func clearSweepRequest() { pendingRun = nil; sweepRequest = nil }

    /// Explicit user action: carry on with the stopped run (from the start when the sweeps so far are no use), after
    /// allowing 6 dB more volume if `raisingLimit`.
    public func continueSweeps(raisingLimit: Bool = false) async {
        guard !busy, var run = pendingRun, let pending = sweepRequest else { return }
        if raisingLimit { raiseCeiling() }
        if pending.startsOver {
            let p = run.passes[run.index]
            run.passes[run.index] = SweepPass(label: p.label, channels: p.channels, role: p.role, wanted: p.wanted, range: p.range)
        } else {
            run.passes[run.index].extensions += 1
        }
        await resume(run)
    }

    /// Explicit user action: keep the confidence reached. Sweeps the remaining speakers of the spot, if any.
    public func acceptSweeps() async {
        guard !busy, var run = pendingRun, let pending = sweepRequest else { return }
        guard pending.hasMorePasses else {
            clearSweepRequest()
            if step == .measure, isCentreOnly, allPositionsDone, outcome != nil { goTo(.result) }
            return
        }
        run.passes[run.index].accepted = true
        await resume(run)
    }

    private func resume(_ run: AdaptiveSweepRun) async {
        let stopped = (pendingRun, sweepRequest)
        switch run.purpose {
        case .position(let spot): await measure(spot: spot, resuming: run)
        case .subwoofer: await measureSubwoofer(resuming: run)
        case .hardwareMains: await measureHardwareMains(resuming: run)
        case .hardwareSubwoofer: await measureHardwareSubwoofer(resuming: run)
        case .hardwareCheck: await checkHardwareSettings(resuming: run)
        }
        // "Stop sweep" drops only the new sweeps: back to the question, with what was captured before it.
        if sweepRun.abandoned, sweepRequest == nil { (pendingRun, sweepRequest) = stopped }
    }

    // MARK: Display

    /// The curve being captured, the average of the sweeps before it and the target (nil when nothing is sweeping).
    public var liveSweepPlot: PlotModel? {
        guard let live = liveSweep else { return nil }
        let band: ClosedRange<Double> = live.role == .main ? 200...2000 : 40...100
        // 0 dB is the level in the reference band: of the average, else of the trace once it is well into the band, else
        // what the level check leads to expect.
        var reference = live.role == .main ? lastReading.map { $0.peakDBFS - $0.levelDBFS - 3 } ?? 0 : -10
        if let l = live.average?.meanLevel(in: band) { reference = l }
        else if let t = live.trace, let last = t.frequencies.last, last >= band.lowerBound * 1.5 {
            reference = t.meanLevel(in: max(band.lowerBound, t.frequencies[0])...min(band.upperBound, last)) ?? reference
        }
        var traces: [PlotTrace] = []
        if let a = live.average, a.count > 2 { traces.append(PlotTrace(label: "Sweeps so far", role: .reference, response: a.smoothed(octaveFraction: 6).offset(by: -reference))) }
        if let t = live.trace { traces.append(PlotTrace(label: "This sweep", role: .measurement, response: t.offset(by: -reference))) }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        if let t = effectiveTarget?.response(on: grid) {
            traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -(t.meanLevel(in: band) ?? 0))))
        }
        // A steady axis: it only grows when the curve leaves it.
        let values = traces.filter { $0.role != .target }.flatMap { $0.points.map(\.db) }
        let lo = max(-60, min(-25, ((values.min() ?? 0) / 10).rounded(.down) * 10)), hi = min(40, max(15, ((values.max() ?? 0) / 10).rounded(.up) * 10))
        var plot = PlotModel(traces: traces, dbRange: lo...hi)
        plot.isLive = true
        return plot
    }

    /// Lowest confidence of the measured spots (both speakers in left/right mode); nil when it wasn't worked out.
    public var measurementConfidence: SweepConfidence? {
        takes.flatMap { [$0.left, $0.right].compactMap { $0?.confidence } }.min { $0.value < $1.value }
    }
}

extension SweepPass {
    /// Analyses one play and merges it with the ones before.
    mutating func add(take: RecordedTake, plan: SweepPlan, sweep: LogSweep, micCal: MicCalibration?) throws {
        let m = try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
        let failed = Set(m.quality.issues.filter { $0.severity == .fail }.map(\.code))
        let result: SweepAttempt.Result = failed.contains(.clipping) ? .clipped : failed.contains(.sweepNotFound) ? .notFound : take.isClean ? .used : .dropout
        attempts.append(SweepAttempt(plan: plan, result: result, peakDBFS: m.quality.peakDBFS))
        if result == .used {
            observations.append(SweepObservation(response: m.uncalibrated, quality: m.quality, latencySamples: m.latencySamples,
                                                 acousticDelaySamples: m.acousticDelaySamples, sampleRate: sweep.sampleRate))
        }
        var merged = m
        if observations.isEmpty {   // nothing usable yet: keep the last sweep, with what is wrong with it
            merged.confidence = SweepConfidence.evaluate(response: m.uncalibrated, quality: m.quality, wanted: wanted)
        } else if result != .used, let old = measured {
            merged = old
        } else if let c = SweepCombiner.combine(observations), let first = observations.first {
            merged.uncalibrated = c.response
            merged.response = micCal.map { $0.apply(to: c.response) } ?? c.response
            merged.quality = c.quality
            merged.latencySamples = first.latencySamples
            merged.acousticDelaySamples = first.acousticDelaySamples
            merged.confidence = SweepConfidence.evaluate(response: c.response, quality: c.quality, wanted: wanted, agreementDB: c.agreementDB)
        }
        merged.sweepCount = max(1, observations.count * sweep.config.repeats)
        measured = merged
        attempts[attempts.count - 1].confidence = merged.confidence?.value ?? 0
    }
}
