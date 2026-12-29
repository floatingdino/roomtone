import Foundation

/// The folder the app and the widget extension share: `~/Library/Application Support/Roomtone/Widget/`.
///
/// Not an App Group: those need a signing team on macOS 15+, and Roomtone's releases have none. The sandboxed extension
/// reaches this one folder through a home-relative file exception in its entitlements (scripts/bundle.sh).
public struct WidgetStore: Sendable, Equatable {
    public static let folderName = "Widget"
    /// Home-relative path of the shared folder; must match the entitlement in scripts/bundle.sh.
    public static let homeRelativePath = "Library/Application Support/Roomtone/" + folderName

    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    /// The real folder, also from inside the sandbox (where `NSHomeDirectory()` is the container).
    public static var shared: WidgetStore {
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) } ?? NSHomeDirectory()
        return WidgetStore(directory: URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(homeRelativePath, isDirectory: true))
    }

    var snapshotURL: URL { directory.appendingPathComponent("snapshot.json") }
    var listeningURL: URL { directory.appendingPathComponent("listening.json") }
    var requestURL: URL { directory.appendingPathComponent("request.json") }

    /// nil when missing or unreadable (written by another version): the widgets then show "Open Roomtone".
    public func snapshot() -> WidgetSnapshot? { read(snapshotURL) }
    public func listening() -> ListeningLog? { read(listeningURL) }
    public func request() -> WidgetRequest? { read(requestURL) }

    public func write(_ s: WidgetSnapshot) throws { try write(s, to: snapshotURL) }
    public func write(_ l: ListeningLog) throws { try write(l, to: listeningURL) }
    public func write(_ r: WidgetRequest) throws { try write(r, to: requestURL) }

    public func createDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func read<T: Decodable>(_ url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// Atomic (write + rename), so a reader never sees half a file.
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    // MARK: Widget side

    /// What the widgets show: the snapshot, or `.notRunning` when there is none or the app left a request unanswered
    /// (it crashed or was force-quit, so it could not say goodbye).
    public func currentSnapshot(now: Date) -> WidgetSnapshot {
        guard var s = snapshot() else { return WidgetSnapshot(state: .notRunning) }
        if let r = request(), r.id != s.answer?.requestID, now.timeIntervalSince(r.date) >= WidgetRequest.receiptTimeout {
            s.state = .notRunning
        }
        return s
    }

    /// Sends `action` to the app and waits until it is done, so that the reload which follows a widget's button shows
    /// the result. Returns early when the app doesn't confirm receipt; gives up on slow work after `timeout` (the app
    /// reloads the widgets itself when it finishes).
    public func send(_ action: WidgetRequest.Action, timeout: TimeInterval = 8) async throws {
        let request = WidgetRequest(date: Date(), action: action)
        try write(request)
        while true {
            try await Task.sleep(for: .milliseconds(60))
            let answer = snapshot()?.answer
            let received = answer?.requestID == request.id
            if received, answer?.finished == true { return }
            let waited = Date().timeIntervalSince(request.date)
            if waited >= (received ? timeout : WidgetRequest.receiptTimeout) { return }
        }
    }
}
