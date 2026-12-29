import Foundation
import Observation
import RTCore
import RTEngine
import RTProfile
import RTWidgets
import WidgetKit

/// macOS' widget host as the publisher needs it.
@MainActor
protocol WidgetReloading {
    func reload(_ kind: WidgetKind)
    /// The kinds the user has placed.
    func placedKinds() async -> Set<WidgetKind>
}

@MainActor
struct LiveWidgetCenter: WidgetReloading {
    func reload(_ kind: WidgetKind) { WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue) }

    func placedKinds() async -> Set<WidgetKind> {
        await withCheckedContinuation { done in
            WidgetCenter.shared.getCurrentConfigurations { result in
                done.resume(returning: Set(((try? result.get()) ?? []).compactMap { WidgetKind(rawValue: $0.kind) }))
            }
        }
    }
}

/// The app's side of the widgets (W1; docs/widgets.md): writes the snapshot whenever the state it shows changes, keeps
/// the listening log and the recent average spectrum, and carries out the widgets' button presses through the same
/// control surface as the shortcuts (`AppControlActions.swift`).
///
/// macOS allows an app only a few dozen reloads a day (reloads after a button press are free), so the slow-moving widgets
/// are reloaded at most every `slowReloadSeconds`, only while they are placed and only when something new was played.
@MainActor
final class WidgetPublisher {
    /// Loudness is sampled this often: the length of the engine's short-term window, so every moment counts once.
    static let tickSeconds = 3.0
    static let slowReloadSeconds = 900.0
    static let logSaveSeconds = 60.0

    private unowned let app: AppModel
    private let store: WidgetStore
    private let center: any WidgetReloading
    private let now: @Sendable () -> Date

    private(set) var log = ListeningLog()
    private(set) var spectrum = SpectrumAverage()
    private(set) var published: WidgetSnapshot?
    private var answer: WidgetSnapshot.Answer?
    private var placed: Set<WidgetKind> = []
    private var unsavedLog = false
    private var lastLogSave = Date.distantPast
    private var lastSlowReload: [WidgetKind: Date] = [:]
    /// Kinds with data newer than their last reload.
    private var pendingSlowReload: Set<WidgetKind> = []
    private var tasks: [Task<Void, Never>] = []
    private var refresh: Task<Void, Never>?
    private var watcher: (any DispatchSourceFileSystemObject)?
    private var running = false

    init(app: AppModel, store: WidgetStore, center: any WidgetReloading, now: @escaping @Sendable () -> Date = { Date() }) {
        self.app = app; self.store = store; self.center = center; self.now = now
    }

    // MARK: Lifecycle

    /// Call once the app has launched. A request left from before is confirmed but not carried out.
    func start() throws {
        try store.createDirectory()
        log = store.listening() ?? ListeningLog()
        log.prune(now: now())
        if let old = store.request() { answer = .init(requestID: old.id, finished: true) }
        running = true
        publish()
        watchRequests()
        tasks.append(Task { [weak self] in
            // Fixed cadence whatever a tick takes; the suspending clock doesn't make up for ticks while the Mac slept.
            let clock = SuspendingClock()
            var tick = 0, next = clock.now
            while !Task.isCancelled {
                guard let self else { return }
                if tick % 20 == 0 { self.placed = await self.center.placedKinds() }
                await self.sample(withSpectrum: tick % 2 == 0 && self.placed.contains(.balance))
                self.saveAndReloadSlowWidgets()
                tick += 1
                next = max(next.advanced(by: .seconds(Self.tickSeconds)), clock.now)
                try? await Task.sleep(until: next, clock: clock)
            }
        })
    }

    /// The app quits: the widgets say so.
    func stop() {
        guard running else { return }
        running = false
        tasks.forEach { $0.cancel() }
        refresh?.cancel()
        watcher?.cancel()
        if unsavedLog { try? store.write(log) }
        var s = published ?? WidgetSnapshot(state: .notRunning)
        s.state = .notRunning
        try? store.write(s)
        WidgetKind.allCases.forEach(center.reload)
    }

    // MARK: Snapshot

    /// Writes the snapshot if it changed, reloads the widgets it changes, and does so again on the next change of
    /// anything it was made from.
    func publish() {
        guard running else { return }
        var s = withObservationTracking { makeSnapshot() } onChange: { [weak self] in
            Task { @MainActor in self?.publishSoon() }
        }
        if let p = published, p.answer == answer, p.state != s.state || p.profileID != s.profileID || p.targets != s.targets {
            answer?.problem = nil   // things moved on since the failed press
        }
        s.answer = answer
        guard s != published else { return }
        do { try store.write(s) } catch { return }   // disk full or no permission: the next change tries again
        let old = published
        published = s
        for kind in WidgetKind.allCases where old.map({ s.differs(from: $0, for: kind) }) ?? true { center.reload(kind) }
    }

    /// Several properties change together (a new output brings its profile, target and curve): publish once.
    private func publishSoon() {
        refresh?.cancel()
        refresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { self?.publish() }
        }
    }

    func makeSnapshot() -> WidgetSnapshot {
        _ = app.storeRevision
        var s = WidgetSnapshot(state: state)
        s.outputName = app.currentOutput?.name
        let active = app.activeProfile?.profile
        s.profileID = active?.id.uuidString
        s.profileName = active?.name
        s.profiles = app.profiles.map { .init(id: $0.id.uuidString, name: $0.name, isActive: $0.id == active?.id) }
        guard let active else { return s }
        s.targets = app.targetChoices(for: active).filter(\.isAvailable)
            .map { .init(id: $0.id, name: $0.name, isActive: $0.isActive, needsRefit: !$0.isInstant) }
        let plot = app.activePlot
        if let curve = plot?.heroTrace ?? plot?.traces.first {
            s.response = Self.curves(curve.points, target: plot?.target?.points)
        }
        s.balance = spectrum.balance(profileID: active.id, target: plot?.target?.points)
        return s
    }

    private var state: WidgetSnapshot.State {
        if !app.settings.settings.introAcknowledged { return .needsSetup }
        switch app.engineStatus.phase {
        case .running: return app.engineStatus.bypassed ? .bypassed : .correcting
        case .starting, .waitingForDevice: return .starting
        case .failed, .stopped: return app.engineBusy ? .starting : .failed
        }
    }

    /// Resampled to 1/6 octave, plenty for a widget. nil when the curve has no points in the audible range.
    nonisolated static func curves(_ points: [PlotPoint], target: [PlotPoint]?) -> WidgetSnapshot.Curves? {
        let level = PlotSummary.interpolator(points), reference = target.map(PlotSummary.interpolator)
        var f: [Double] = [], l: [Double] = [], t: [Double] = []
        for x in SpectrumSnapshot.bandCentres(bandsPerOctave: 6) {
            guard let v = level(x) else { continue }
            if let reference {
                guard let r = reference(x) else { continue }
                t.append(r)
            }
            f.append(x); l.append(v)
        }
        return f.count > 1 ? .init(frequencies: f, levels: l, target: target == nil ? nil : t) : nil
    }

    // MARK: Playback

    private func sample(withSpectrum: Bool) async {
        let status = app.liveEngineStatus()
        guard status.isRunning, let lufs = status.outputLoudness?.shortTermLUFS, lufs > OutputLoudness.absoluteGateLUFS else { return }
        heard(lufs: lufs)
        if withSpectrum { await captureSpectrum() }
    }

    /// `tickSeconds` of playback at `lufs` just ended.
    func heard(lufs: Double) {
        log.add(lufs: lufs, seconds: Self.tickSeconds, at: now())
        unsavedLog = true
        pendingSlowReload.insert(.listening)
    }

    /// The engine captures audio for the spectrum only for a second after it was asked, so ask, wait, then read.
    func captureSpectrum() async {
        guard let id = app.activeProfile?.profile?.id, app.liveOutputSpectrum(bandsPerOctave: 6) != nil else { return }
        try? await Task.sleep(for: .milliseconds(600))
        guard let s = app.liveOutputSpectrum(bandsPerOctave: 6), app.activeProfile?.profile?.id == id else { return }
        if spectrum.add(s, profileID: id, at: now()) { pendingSlowReload.insert(.balance) }
    }

    func saveAndReloadSlowWidgets() {
        let t = now()
        if unsavedLog, t.timeIntervalSince(lastLogSave) >= Self.logSaveSeconds, (try? store.write(log)) != nil {
            unsavedLog = false
            lastLogSave = t
        }
        for kind in pendingSlowReload.intersection(placed) where t.timeIntervalSince(lastSlowReload[kind] ?? .distantPast) >= Self.slowReloadSeconds {
            if kind == .balance { publish() }
            center.reload(kind)
            pendingSlowReload.remove(kind)
            lastSlowReload[kind] = t
        }
    }

    // MARK: Requests

    private func watchRequests() {
        let fd = open(store.directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        w.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let r = self.store.request(), r.id != self.answer?.requestID else { return }
                Task { await self.handle(r) }
            }
        }
        w.setCancelHandler { close(fd) }
        w.resume()
        watcher = w
    }

    func handle(_ request: WidgetRequest) async {
        guard running, request.id != answer?.requestID else { return }
        let expired = request.isExpired(at: now())
        answer = .init(requestID: request.id, finished: expired)
        publish()
        guard !expired else { return }
        do {
            try await perform(request.action)
            finish(request, problem: nil)
        } catch {
            finish(request, problem: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    private func finish(_ request: WidgetRequest, problem: String?) {
        // Only the newest press is answered: the widgets take an unanswered newest press to mean that the app is gone.
        if answer?.requestID == request.id { answer = .init(requestID: request.id, finished: true, problem: problem) }
        publish()
    }

    private func perform(_ action: WidgetRequest.Action) async throws {
        switch action {
        case .setCorrection(let on):
            try await app.setCorrection(on)
            if on, app.activeProfile?.bypassedByAssignment == true { throw WidgetActionError.outputBypassed }
        case .setProfile(let id):
            guard let id = UUID(uuidString: id) else { throw AppControlError.profileNotFound }
            try app.selectProfileForCurrentOutput(id: id)
        case .setTarget(let target, let profile):
            guard let id = UUID(uuidString: profile), app.activeProfile?.profile?.id == id else { throw WidgetActionError.profileChanged }
            try await app.retargetProfile(id: id, to: target)
        case .refreshBalance:
            await captureSpectrum()
        }
    }
}

enum WidgetActionError: LocalizedError {
    case outputBypassed, profileChanged
    var errorDescription: String? {
        switch self {
        case .outputBypassed: return "This output is set to play without correction. Choose a profile for it."
        case .profileChanged: return "The profile changed. Try again."
        }
    }
}

/// Power average of the output's spectrum over roughly the last ten minutes of playback with one profile.
struct SpectrumAverage {
    /// Samples (one every other tick, 6 s) after which old ones fade out.
    static let memory = 100.0

    private(set) var count = 0.0
    private var frequencies: [Double] = []
    private var power: [Double] = []
    private var profileID: UUID?
    private var measuredAt = Date.distantPast

    /// Returns false for a silent spectrum, which is left out.
    mutating func add(_ s: SpectrumSnapshot, profileID id: UUID, at date: Date) -> Bool {
        guard let peak = s.peak, peak.levelDB > -90 else { return false }
        if id != profileID || s.frequencies != frequencies {
            profileID = id; frequencies = s.frequencies; count = 0
            power = Array(repeating: 0, count: s.frequencies.count)
        }
        count = min(count + 1, Self.memory)
        for (i, l) in s.levelsDB.enumerated() { power[i] += (pow(10, l / 10) - power[i]) / count }
        measuredAt = date
        return true
    }

    /// The average moved onto the target's level (as the app's own overlay does), or onto 0 dB without a target.
    func balance(profileID id: UUID, target: [PlotPoint]?) -> WidgetSnapshot.Balance? {
        guard id == profileID, count > 0 else { return nil }
        let levels = power.map { max(SpectrumSnapshot.floorDB, 10 * log10(max($0, 1e-12))) }
        let reference = target ?? frequencies.enumerated().map { PlotPoint(id: $0.offset, frequency: $0.element, db: 0) }
        guard let offset = SpectrumAlignment.levelOffset(frequencies: frequencies, levels: levels, reference: reference) else { return nil }
        let points = zip(frequencies, levels).enumerated().map { PlotPoint(id: $0.offset, frequency: $0.element.0, db: $0.element.1 + offset) }
        return WidgetPublisher.curves(points, target: target).map { .init(curves: $0, measuredAt: measuredAt) }
    }
}
