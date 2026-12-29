//
//  LocationReconnectIntent.swift
//  StikDebug
//
//  For a Shortcut that repairs the link on cellular. iOS refuses a new link to the iPhone's own
//  developer service while cellular data carries the traffic. An app can't turn cellular data off
//  for a moment, but a Shortcut can. This tells the Shortcut whether that's needed.
//

import AppIntents

/// The two intent types let iOS keep StikDebug running if this had to start it in the background.
struct LocationNeedsReconnectingIntent: LiveActivityIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Location Needs Reconnecting"
    static let description = IntentDescription(
        "Checks whether StikDebug should be holding a location but has lost its connection. If so, turn cellular data off for 20 seconds and StikDebug reconnects by itself.",
        categoryName: "StikDebug"
    )
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: await LocationLinkCheck.needsReconnecting(RemoteControl.shared))
    }
}
