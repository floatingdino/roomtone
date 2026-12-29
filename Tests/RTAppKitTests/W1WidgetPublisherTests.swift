import Foundation
import RTEngine
import RTProfile
import RTWidgets
import XCTest
@testable import RTAppKit

@MainActor
private final class FakeWidgetCenter: WidgetReloading {
    var reloads: [WidgetKind] = []
    var placed: Set<WidgetKind> = []
    func reload(_ kind: WidgetKind) { reloads.append(kind) }
    func placedKinds() async -> Set<WidgetKind> { placed }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_900_000_000)
}

/// The app's side of the widgets (W1), on fakes: no WidgetKit host, no audio.
@MainActor
final class W1WidgetPublisherTests: XCTestCase {
    /// The publisher doesn't retain its app (the app owns it), so the tests do.
    private var apps: [AppModel] = []

    override func tearDown() async throws { apps = [] }

    private func make(_ h: Harness, profiles: [Profile] = [], placed: Set<WidgetKind> = []) async throws -> (AppModel, WidgetPublisher, WidgetStore, FakeWidgetCenter, Clock) {
        let app = await h.makeApp()
        apps.append(app)
        app.settings.update { $0.introAcknowledged = true }
        for p in profiles { try app.save(p) }
        await app.setEngineEnabled(true)
        let store = WidgetStore(directory: h.paths.widgets), center = FakeWidgetCenter(), clock = Clock()
        center.placed = placed
        let w = WidgetPublisher(app: app, store: store, center: center, now: { clock.now })
        try w.start()
        return (app, w, store, center, clock)
    }

    private func press(_ action: WidgetRequest.Action, _ w: WidgetPublisher, _ clock: Clock) async -> WidgetRequest {
        let r = WidgetRequest(date: clock.now, action: action)
        await w.handle(r)
        return r
    }

    func testSnapshotFollowsTheAppAndReloadsOnlyWhatChanged() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let p = sampleProfile(name: "Desk")
        let (app, w, store, center, _) = try await make(h, profiles: [p])
        XCTAssertEqual(store.snapshot()?.state, .correcting)
        XCTAssertEqual(store.snapshot()?.profiles.map(\.name), ["Desk"])
        XCTAssertEqual(Set(center.reloads), Set(WidgetKind.allCases), "all widgets learn that the app is up")

        center.reloads = []
        app.bypass = true
        await waitUntil { store.snapshot()?.state == .bypassed }
        XCTAssertEqual(center.reloads, [.correction])

        center.reloads = []
        app.assignToCurrentOutput(app.profiles[0].id)
        await waitUntil { store.snapshot()?.profileName == "Desk" }
        XCTAssertTrue(center.reloads.contains(.target))
        XCTAssertNotNil(store.snapshot()?.response)

        w.stop()
        XCTAssertEqual(store.snapshot()?.state, .notRunning)
    }

    func testButtonsActAndAreAnswered() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (app, w, store, _, clock) = try await make(h, profiles: [sampleProfile(name: "A"), sampleProfile(name: "B")])
        defer { w.stop() }
        var r = await press(.setCorrection(false), w, clock)
        XCTAssertTrue(app.bypass)
        XCTAssertEqual(store.snapshot()?.answer, .init(requestID: r.id, finished: true))
        XCTAssertEqual(store.snapshot()?.state, .bypassed)

        let b = try XCTUnwrap(app.profiles.first { $0.name == "B" })
        r = await press(.setProfile(id: b.id.uuidString), w, clock)
        XCTAssertEqual(app.activeProfile?.profile?.id, b.id)
        XCTAssertEqual(store.snapshot()?.profileName, "B")

        r = await press(.setProfile(id: UUID().uuidString), w, clock)
        XCTAssertEqual(store.snapshot()?.answer?.problem, AppControlError.profileNotFound.message)
        r = await press(.setCorrection(true), w, clock)
        XCTAssertFalse(app.bypass)
        XCTAssertNil(store.snapshot()?.answer?.problem)
    }

    func testTargetPressForAnotherProfileIsRefused() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w, store, _, clock) = try await make(h, profiles: [sampleProfile()])
        defer { w.stop() }
        _ = await press(.setTarget(id: "any", profileID: UUID().uuidString), w, clock)
        XCTAssertEqual(store.snapshot()?.answer?.problem, WidgetActionError.profileChanged.errorDescription)
    }

    func testPressReachesTheAppThroughTheFolder() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (app, w, store, _, clock) = try await make(h)
        defer { w.stop() }
        try store.write(WidgetRequest(date: clock.now, action: .setCorrection(false)))
        await waitUntil { app.bypass }
        XCTAssertTrue(app.bypass)
    }

    func testAPressFromBeforeLaunchDoesNothing() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let store = WidgetStore(directory: h.paths.widgets)
        try store.createDirectory()
        let old = WidgetRequest(date: Clock().now, action: .setCorrection(false))
        try store.write(old)
        let (app, w, _, _, clock) = try await make(h)
        defer { w.stop() }
        XCTAssertEqual(store.snapshot()?.answer?.requestID, old.id, "confirmed, so the widgets don't think the app is gone")
        XCTAssertFalse(app.bypass)
        await w.handle(WidgetRequest(date: clock.now.addingTimeInterval(-60), action: .setCorrection(false)))
        XCTAssertFalse(app.bypass, "expired")
    }

    func testListeningIsSavedAndReloadedSparingly() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w, store, center, clock) = try await make(h, placed: [.listening])
        try await Task.sleep(for: .milliseconds(200))   // the first tick asks which widgets are placed
        center.reloads = []
        for _ in 0..<20 { w.heard(lufs: -20); w.saveAndReloadSlowWidgets(); clock.now += 3 }
        XCTAssertEqual(center.reloads, [.listening], "one reload, then at most every 15 minutes")
        clock.now += WidgetPublisher.slowReloadSeconds
        w.saveAndReloadSlowWidgets()
        XCTAssertEqual(center.reloads, [.listening, .listening])
        w.stop()
        XCTAssertEqual(try XCTUnwrap(store.listening()?.hours.map(\.seconds).reduce(0, +)), 60, accuracy: 1e-9)
    }

    func testSpectrumAverageAlignsWithTheTarget() throws {
        var a = SpectrumAverage()
        let id = UUID(), t = Date(timeIntervalSince1970: 0)
        let f = SpectrumSnapshot.bandCentres(bandsPerOctave: 6)
        func flat(_ db: Double) -> SpectrumSnapshot { .init(frequencies: f, levelsDB: f.map { _ in db }, bandsPerOctave: 6, sampleRate: 48_000) }
        XCTAssertFalse(a.add(flat(-120), profileID: id, at: t), "silence is left out")
        XCTAssertNil(a.balance(profileID: id, target: nil))
        XCTAssertTrue(a.add(flat(-30), profileID: id, at: t))
        let target = f.enumerated().map { PlotPoint(id: $0.offset, frequency: $0.element, db: 75) }
        let b = try XCTUnwrap(a.balance(profileID: id, target: target))
        XCTAssertEqual(b.curves.levels.first ?? 0, 75, accuracy: 1e-6)
        XCTAssertNil(a.balance(profileID: UUID(), target: target), "not another profile's music")
        XCTAssertTrue(a.add(flat(-40), profileID: UUID(), at: t))
        XCTAssertEqual(a.count, 1, "a new profile starts over")
    }
}
