import Foundation

// What the app and its widgets tell each other (W1). The widget extension is a separate, sandboxed process, so both
// sides go through small JSON files in one folder (`WidgetStore`). The app writes the snapshot and the listening log;
// the widgets write nothing but the request (a button press).

/// Identifiers of the widgets, shared by the extension (which declares them) and the app (which reloads them).
public enum WidgetKind: String, CaseIterable, Sendable {
    case correction = "com.roomtone.app.widgets.correction"
    case target = "com.roomtone.app.widgets.target"
    case balance = "com.roomtone.app.widgets.balance"
    case listening = "com.roomtone.app.widgets.listening"
}

/// The app's state as the widgets draw it.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case correcting, bypassed, starting, failed
        /// The first-run explanation was never acknowledged.
        case needsSetup
        /// The app quit.
        case notRunning
    }

    public struct Item: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var isActive: Bool
        /// Switching needs a refit of the stored measurement (targets only): takes a moment.
        public var needsRefit: Bool
        public init(id: String, name: String, isActive: Bool, needsRefit: Bool = false) {
            self.id = id; self.name = name; self.isActive = isActive; self.needsRefit = needsRefit
        }
    }

    /// Levels in dB on one shared, ascending frequency grid.
    public struct Curves: Codable, Equatable, Sendable {
        public var frequencies: [Double]
        public var levels: [Double]
        /// Same grid; nil when there is no target to compare with.
        public var target: [Double]?
        public init(frequencies: [Double], levels: [Double], target: [Double]? = nil) {
            self.frequencies = frequencies; self.levels = levels; self.target = target
        }
    }

    /// Average spectrum of recent playback, level-aligned with the target.
    public struct Balance: Codable, Equatable, Sendable {
        public var curves: Curves
        /// When the newest playback in the average was heard.
        public var measuredAt: Date
        public init(curves: Curves, measuredAt: Date) { self.curves = curves; self.measuredAt = measuredAt }
    }

    /// The app's answer to a widget's request.
    public struct Answer: Codable, Equatable, Sendable {
        public var requestID: UUID
        public var finished: Bool
        /// Why it could not be done.
        public var problem: String?
        public init(requestID: UUID, finished: Bool, problem: String? = nil) {
            self.requestID = requestID; self.finished = finished; self.problem = problem
        }
    }

    public var state: State
    public var outputName: String?
    public var profileID: String?
    public var profileName: String?
    /// Profiles offered for the current output, the active one marked.
    public var profiles: [Item] = []
    /// Targets the active profile can switch to.
    public var targets: [Item] = []
    /// Expected response of the active profile and its target.
    public var response: Curves?
    public var balance: Balance?
    public var answer: Answer?

    public init(state: State) { self.state = state }

    /// Whether widget `kind` would look different with `other` (balance and listening are reloaded on their own
    /// schedule, so only what changes at once counts here).
    public func differs(from other: WidgetSnapshot, for kind: WidgetKind) -> Bool {
        if (state == .notRunning) != (other.state == .notRunning) { return true }
        switch kind {
        case .correction:
            return state != other.state || outputName != other.outputName || profiles != other.profiles
                || profileName != other.profileName || answer?.problem != other.answer?.problem
        case .target:
            return profileName != other.profileName || targets != other.targets || response != other.response
                || answer?.problem != other.answer?.problem
        case .balance: return profileName != other.profileName
        case .listening: return false
        }
    }
}

/// A button press in a widget.
public struct WidgetRequest: Codable, Equatable, Sendable {
    public enum Action: Codable, Equatable, Sendable {
        case setCorrection(Bool)
        case setProfile(id: String)
        /// `profileID` guards against the profile having changed since the widget was drawn.
        case setTarget(id: String, profileID: String)
        /// Publish the tonal balance now.
        case refreshBalance
    }

    /// The app ignores older requests: a press while it was not running must not take effect at the next launch.
    public static let lifetime: TimeInterval = 10
    /// The app confirms receipt well within this; after it, the widget says that Roomtone isn't running.
    public static let receiptTimeout: TimeInterval = 2

    public var id: UUID
    public var date: Date
    public var action: Action

    public init(id: UUID = UUID(), date: Date, action: Action) { self.id = id; self.date = date; self.action = action }

    public func isExpired(at now: Date) -> Bool { abs(now.timeIntervalSince(date)) > Self.lifetime }
}
