import Foundation
import XCTest
@testable import RTWidgets

final class ListeningLogTests: XCTestCase {
    private var utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    /// 2026-06-03 14:32 UTC.
    private let now = Date(timeIntervalSince1970: 1_780_497_120)

    func testAveragesEnergyNotDecibels() throws {
        var log = ListeningLog()
        log.add(lufs: -10, seconds: 60, at: now, calendar: utc)
        log.add(lufs: -20, seconds: 60, at: now, calendar: utc)
        let day = log.day(of: now, calendar: utc)
        XCTAssertEqual(day.seconds, 120)
        XCTAssertEqual(try XCTUnwrap(day.averageLUFS), 10 * log10((0.1 + 0.01) / 2), accuracy: 1e-9)
        XCTAssertEqual(day.hours.compactMap { $0 }.count, 1)
        XCTAssertEqual(day.hours[14]?.seconds, 120)
        XCTAssertNil(day.differenceFromUsual, "nothing earlier to compare with")
    }

    func testANewDayStartsEmptyAndYesterdayBecomesUsual() throws {
        var log = ListeningLog()
        log.add(lufs: -20, seconds: 3600, at: now, calendar: utc)
        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertEqual(log.day(of: tomorrow, calendar: utc).seconds, 0)
        log.add(lufs: -14, seconds: 60, at: tomorrow, calendar: utc)
        XCTAssertEqual(try XCTUnwrap(log.day(of: tomorrow, calendar: utc).differenceFromUsual), 6, accuracy: 1e-9)
    }

    func testUsualNeedsAnHourOfEarlierPlayback() {
        var log = ListeningLog()
        log.add(lufs: -20, seconds: 3599, at: now.addingTimeInterval(-86_400), calendar: utc)
        log.add(lufs: -20, seconds: 60, at: now, calendar: utc)
        XCTAssertNil(log.day(of: now, calendar: utc).differenceFromUsual)
    }

    func testKeepsEightDays() {
        var log = ListeningLog()
        for d in (0..<12).reversed() { log.add(lufs: -20, seconds: 10, at: now.addingTimeInterval(-86_400 * Double(d)), calendar: utc) }
        XCTAssertEqual(log.hours.count, ListeningLog.daysKept)
    }
}

final class WidgetStoreTests: XCTestCase {
    private var store: WidgetStore!

    override func setUpWithError() throws {
        store = WidgetStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("RTWidgets-\(UUID().uuidString)"))
        try store.createDirectory()
    }
    override func tearDown() { try? FileManager.default.removeItem(at: store.directory) }

    func testRoundTrips() throws {
        try store.write(WidgetSnapshot.sample)
        try store.write(ListeningLog.sample)
        for action in [WidgetRequest.Action.setCorrection(true), .setProfile(id: "a"), .setTarget(id: "t", profileID: "a"), .refreshBalance] {
            let r = WidgetRequest(date: Date(timeIntervalSince1970: 1), action: action)
            try store.write(r)
            XCTAssertEqual(store.request(), r)
        }
        XCTAssertEqual(store.snapshot(), .sample)
        XCTAssertEqual(store.listening(), .sample)
    }

    func testMissingOrUnreadableSnapshotReadsAsNotRunning() throws {
        XCTAssertEqual(store.currentSnapshot(now: Date()).state, .notRunning)
        try Data("{}".utf8).write(to: store.snapshotURL)
        XCTAssertEqual(store.currentSnapshot(now: Date()).state, .notRunning)
    }

    func testAnUnansweredRequestMeansTheAppIsGone() throws {
        let t = Date(timeIntervalSince1970: 1000)
        var s = WidgetSnapshot.sample
        try store.write(s)
        let r = WidgetRequest(date: t, action: .refreshBalance)
        try store.write(r)
        XCTAssertEqual(store.currentSnapshot(now: t.addingTimeInterval(1)).state, .correcting, "still within the time to answer")
        XCTAssertEqual(store.currentSnapshot(now: t.addingTimeInterval(3)).state, .notRunning)
        s.answer = .init(requestID: r.id, finished: false)
        try store.write(s)
        XCTAssertEqual(store.currentSnapshot(now: t.addingTimeInterval(3)).state, .correcting)
    }

    func testSendReturnsWhenAnswered() async throws {
        let store = self.store!
        try store.write(WidgetSnapshot.sample)
        let app = Task {
            while store.request() == nil { try await Task.sleep(for: .milliseconds(10)) }
            var s = WidgetSnapshot.sample
            s.answer = .init(requestID: store.request()!.id, finished: true)
            try store.write(s)
        }
        let start = Date()
        try await store.send(.setCorrection(false))
        try await app.value
        XCTAssertLessThan(Date().timeIntervalSince(start), WidgetRequest.receiptTimeout)
    }
}

final class WidgetViewLogicTests: XCTestCase {
    func testChoicesKeepTheActiveOneVisible() {
        let items = (0..<6).map { WidgetSnapshot.Item(id: "\($0)", name: "\($0)", isActive: $0 == 5) }
        XCTAssertEqual(WidgetChoices<WidgetRefreshBalanceIntent>.visible(items, limit: 4).map(\.id), ["0", "1", "2", "5"])
        XCTAssertEqual(WidgetChoices<WidgetRefreshBalanceIntent>.visible(items, limit: 6).count, 6)
    }

    func testWording() {
        XCTAssertEqual(ListeningWidgetView.duration(59), "0 min")
        XCTAssertEqual(ListeningWidgetView.duration(3 * 3600 + 720), "3 h 12 min")
        XCTAssertEqual(ListeningWidgetView.comparison(2.4), "2 dB louder than usual")
        XCTAssertEqual(ListeningWidgetView.comparison(-3), "3 dB quieter than usual")
        XCTAssertEqual(ListeningWidgetView.comparison(0.3), "As loud as your usual")
    }
}
