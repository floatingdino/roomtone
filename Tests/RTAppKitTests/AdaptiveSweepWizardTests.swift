import Foundation
import RTCore
import RTCurves
import RTMeasure
import RTProfile
import XCTest
@testable import RTAppKit

/// A runner that streams its recording and lets the test look at the wizard halfway.
final class StreamingRunner: MeasurementAudioRunning, @unchecked Sendable {
    let room: any MeasurementAudioRunning
    private let lock = NSLock()
    private var _halfway: (@Sendable () async -> Void)?
    var halfway: (@Sendable () async -> Void)? { get { lock.withLock { _halfway } } set { lock.withLock { _halfway = newValue } } }

    init(_ room: any MeasurementAudioRunning) { self.room = room }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake { try await room.playRecord(r, signal: signal) }

    func playRecord(_ r: PlayRecordRequest, signal: [Float], onCapture: @escaping @Sendable ([[Float]]) -> Void) async throws -> RecordedTake {
        let take = try await room.playRecord(r, signal: signal)
        let n = take.recording[0].count
        onCapture(take.recording.map { Array($0[0..<(n / 2)]) })
        await halfway?()
        onCapture(take.recording.map { Array($0[(n / 2)...]) })
        return take
    }
}

@MainActor
final class AdaptiveSweepWizardTests: XCTestCase {
    func makeWizard(_ h: Harness, runner: (any MeasurementAudioRunning)? = nil) async -> (AppModel, MeasurementWizardModel) {
        var env = h.environment
        if let runner { env.audio = runner }
        let app = AppModel(environment: env)
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        return (app, w)
    }

    func testOneSweepIsEnoughInAQuietRoom() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -100, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        XCTAssertTrue(w.adaptiveSweeps)
        w.sweepRepeats = 4   // belongs to the manual mode
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertNil(w.error)
        XCTAssertEqual(h.audio.callCount, 2, "the level check and a single sweep")
        XCTAssertEqual(w.step, .result)
        XCTAssertNil(w.sweepRequest)
        XCTAssertTrue(try XCTUnwrap(w.measurementConfidence).isReached)
        XCTAssertEqual(w.outcome?.sweep, SweepSettings(duration: 3, repeats: 1))
    }

    func testMoreSweepsFollowWithinTheVolumeLimit() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.raiseCeiling(); w.raiseCeiling()   // room to go up
        await w.playLevelCheck()
        await w.measureNextPosition()
        let levels = h.audio.requests.dropFirst().map(\.maxOutputGainDB)
        XCTAssertGreaterThan(levels.count, 1)
        for (a, b) in zip(levels, levels.dropFirst()) { XCTAssertLessThanOrEqual(b - a, 6.001) }
        XCTAssertLessThanOrEqual(levels.max()!, w.ceilingDBFS)
        XCTAssertGreaterThan(levels.last!, levels.first!)
        XCTAssertTrue(try XCTUnwrap(w.measurementConfidence).isReached, "\(String(describing: w.measurementConfidence))")
        XCTAssertGreaterThan(w.takes[0].left.sweepCount, 1)
        XCTAssertTrue(w.canStartMeasuring, "the last sweep counts as the level check for its level")
    }

    func testAsksToRaiseTheLimitOnTheSpotAndCarriesOn() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        let limit = w.ceilingDBFS
        await w.playLevelCheck()
        await w.measureNextPosition()
        guard case .raiseVolumeLimit? = w.sweepRequest?.request else { return XCTFail("\(String(describing: w.sweepRequest)) \(String(describing: w.error))") }
        XCTAssertEqual(w.step, .measure, "asks here, not at an earlier step")
        XCTAssertEqual(w.ceilingDBFS, limit, "only the user raises the limit")
        XCTAssertTrue(h.audio.requests.allSatisfy { $0.maxOutputGainDB <= limit })
        XCTAssertFalse(w.busy)
        let before = try XCTUnwrap(w.measurementConfidence).value, calls = h.audio.callCount
        await w.continueSweeps(raisingLimit: true)
        XCTAssertEqual(w.ceilingDBFS, limit + 6)
        XCTAssertGreaterThan(h.audio.callCount, calls)
        XCTAssertGreaterThan(h.audio.requests.last!.maxOutputGainDB, limit)
        XCTAssertGreaterThan(try XCTUnwrap(w.measurementConfidence).value, before)
        XCTAssertEqual(w.step, w.sweepRequest == nil ? .result : .measure)
        if w.sweepRequest != nil {
            await w.acceptSweeps()
            XCTAssertNil(w.sweepRequest)
            XCTAssertEqual(w.step, .result)
        }
    }

    func testLeftRightAsksBeforeTheOtherSpeakerPlays() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0; w.rightSpeakerChannel = 1
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.sweepRequest?.label, "Left speaker")
        XCTAssertEqual(w.sweepRequest?.hasMorePasses, true)
        XCTAssertFalse(h.audio.requests.dropFirst().contains { $0.outputChannels.contains(1) })
        XCTAssertTrue(w.takes.isEmpty, "left and right are stored together")
        await w.acceptSweeps()
        XCTAssertTrue(h.audio.requests.last!.outputChannels.contains(1))
        XCTAssertEqual(w.takes.count, 1)
        XCTAssertNotNil(w.takes.first?.right)
    }

    func testStopFinishesAfterTheRunningSweep() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let runner = StreamingRunner(h.audio)
        let (_, w) = await makeWizard(h, runner: runner)
        w.raiseCeiling(); w.raiseCeiling()
        await w.playLevelCheck()
        runner.halfway = { await w.stopSweeps() }
        await w.measureNextPosition()
        XCTAssertEqual(h.audio.callCount, 2)
        XCTAssertEqual(w.sweepRequest?.request, .stopped)
        XCTAssertEqual(w.takes.count, 1)
        runner.halfway = nil
        await w.continueSweeps()
        XCTAssertGreaterThan(h.audio.callCount, 2)
    }

    func testStopSweepDuringAFollowUpKeepsWhatWasCapturedBefore() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let runner = StreamingRunner(h.audio)
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        await w.measureNextPosition()
        let request = try XCTUnwrap(w.sweepRequest), takes = w.takes.count
        runner.halfway = { await w.abandonSweep() }
        await w.continueSweeps(raisingLimit: true)
        XCTAssertNil(w.error)
        XCTAssertFalse(w.busy)
        XCTAssertNil(w.liveSweep)
        XCTAssertEqual(w.sweepRequest, request)
        XCTAssertEqual(w.takes.count, takes)
        runner.halfway = nil
        await w.continueSweeps()
        XCTAssertGreaterThan(w.takes[0].left.sweepCount, 1)
    }

    func testTheCurveIsDrawnWhileTheSweepPlays() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        let runner = StreamingRunner(h.audio)
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        nonisolated(unsafe) var points = 0, top = 0.0
        runner.halfway = {
            await waitUntil { (w.liveSweep?.trace?.count ?? 0) > 20 }
            await MainActor.run {
                points = w.liveSweep?.trace?.count ?? 0
                top = w.liveSweep?.trace?.frequencies.last ?? 0
                let plot = w.liveSweepPlot
                XCTAssertEqual(plot?.traces.first?.label, "This sweep")
                XCTAssertEqual(plot?.canShowDeviation, false)
            }
        }
        await w.measureNextPosition()
        XCTAssertGreaterThan(points, 20)
        XCTAssertLessThan(top, 5_000, "only what has been swept so far")
        XCTAssertNil(w.liveSweep, "gone when the sweep ends")
        XCTAssertNil(w.error)
    }

    func testSubwooferSweepsKeepTheirOwnLevel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = SubRoomRunner()
        let (w, room) = await SB10WizardSubwooferTests().makeWizard(h, room: runner)
        room.set(2) { $0.gainDB = -62 }   // a quiet subwoofer
        await SB10WizardSubwooferTests().measureMains(w)
        let mains = w.levelDBFS, limit = w.ceilingDBFS
        await w.measureSubwoofer()
        XCTAssertNil(w.error)
        guard case .raiseVolumeLimit? = w.sweepRequest?.request else { return XCTFail("\(String(describing: w.sweepRequest)), \(String(describing: w.subwooferMeasurement?.confidence))") }
        XCTAssertEqual(w.step, .subwoofer)
        XCTAssertEqual(w.sweepRequest?.role, .subwoofer)
        await w.continueSweeps(raisingLimit: true)
        XCTAssertEqual(w.ceilingDBFS, limit + 6)
        XCTAssertEqual(w.levelDBFS, mains, "the main speakers' level is left alone")
        XCTAssertGreaterThan(w.sweepLevel(.subwoofer), mains)
        XCTAssertEqual(w.step, .subwoofer)
        XCTAssertNotNil(w.subwooferMeasurement?.confidence)
    }

    func testManualModePlaysExactlyWhatWasSet() async throws {
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -50, roomMode: nil)); defer { h.cleanup() }
        let (app, w) = await makeWizard(h)
        w.adaptiveSweeps = false
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(h.audio.callCount, 2)
        XCTAssertNil(w.sweepRequest)
        XCTAssertNotNil(w.measurementConfidence, "still shown")
        XCTAssertFalse(app.makeWizard().adaptiveSweeps, "remembered")
    }
}
