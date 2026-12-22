//
//  RefreshAppsIntent.swift
//  LaunchAppExtension
//
//  Siri / Shortcuts: "Refresh my apps in SideHub". Opens SideHub's refresh link, which re-signs
//  every app and shows progress on the Status tab.
//

import AppIntents
import Foundation

struct RefreshMyAppsIntent: AppIntent {
    static var title: LocalizedStringResource { "Refresh My Apps" }
    static var description: IntentDescription {
        IntentDescription("Re-signs all your apps in SideHub so they keep opening.")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await LaunchAppIntent.openThroughShareExtension(URL(string: "sidehub://refresh")!)
        return .result(dialog: "Refreshing your apps in SideHub.")
    }
}

struct SideHubShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshMyAppsIntent(),
            phrases: [
                "Refresh my apps in \(.applicationName)",
                "Refresh my \(.applicationName) apps",
                "Refresh my apps with \(.applicationName)",
                "Refresh \(.applicationName)",
            ],
            shortTitle: "Refresh My Apps",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }

    static var shortcutTileColor: ShortcutTileColor { .purple }
}
