import AppIntents
import Foundation

// The widgets' buttons. They run in the widget extension and hand the action to the app (`WidgetStore.send`). Hidden
// from Shortcuts, which has its own actions (RTAppKit's RoomtoneIntents.swift).

public struct WidgetSetCorrectionIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Correction from Widget"
    public static let isDiscoverable = false

    @Parameter(title: "On")
    public var on: Bool

    public init() {}
    public init(on: Bool) { self.on = on }

    public func perform() async throws -> some IntentResult {
        try await WidgetStore.shared.send(.setCorrection(on))
        return .result()
    }
}

public struct WidgetSetProfileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Profile from Widget"
    public static let isDiscoverable = false

    @Parameter(title: "Profile")
    public var profileID: String

    public init() {}
    public init(profileID: String) { self.profileID = profileID }

    public func perform() async throws -> some IntentResult {
        try await WidgetStore.shared.send(.setProfile(id: profileID))
        return .result()
    }
}

public struct WidgetSetTargetIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Target from Widget"
    public static let isDiscoverable = false

    @Parameter(title: "Target")
    public var targetID: String
    @Parameter(title: "Profile")
    public var profileID: String

    public init() {}
    public init(targetID: String, profileID: String) { self.targetID = targetID; self.profileID = profileID }

    public func perform() async throws -> some IntentResult {
        try await WidgetStore.shared.send(.setTarget(id: targetID, profileID: profileID))
        return .result()
    }
}

public struct WidgetRefreshBalanceIntent: AppIntent {
    public static let title: LocalizedStringResource = "Refresh Tonal Balance"
    public static let isDiscoverable = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        try await WidgetStore.shared.send(.refreshBalance)
        return .result()
    }
}

/// The App Intents package of this module, listed by the extension's own package.
public struct RTWidgetsIntentsPackage: AppIntentsPackage {}
