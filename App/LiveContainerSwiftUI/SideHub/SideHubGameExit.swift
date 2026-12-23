//
//  SideHubGameExit.swift
//  SideHub
//
//  Ways back to SideHub from a full-screen app that don't depend on touches reaching SideHub
//  (the app runs in its own process, so its touches go straight to it):
//  - Home Screen quick actions: long-press the SideHub icon ▸ "Back to SideHub" / "Close <app>"
//  - sidehub://home (Shortcuts, Back Tap, Siri)
//  Tapping a running app's tile in SideHub brings it back with JIT still on.
//

import Combine
import SideHubJIT
import UIKit

@available(iOS 16.0, *)
@MainActor
enum SideHubGameExit {
    static let homeType = "sidehub.home"
    static let closeType = "sidehub.close"
    private static var watcher: AnyCancellable?

    /// Keeps the Home Screen quick actions in step with the running apps.
    static func start() {
        guard watcher == nil else { return }
        watcher = MultitaskDockManager.shared.$apps
            .receive(on: DispatchQueue.main)
            .sink { apps in updateQuickActions(apps) }
    }

    private static func updateQuickActions(_ apps: [DockAppModel]) {
        guard !apps.isEmpty else {
            UIApplication.shared.shortcutItems = nil
            return
        }
        var items = [UIApplicationShortcutItem(type: homeType, localizedTitle: "Back to SideHub",
                                               localizedSubtitle: apps.count == 1 ? "\(apps[0].appName) keeps running" : "Apps keep running",
                                               icon: UIApplicationShortcutIcon(systemImageName: "square.grid.2x2"))]
        for app in apps.prefix(3) {
            items.append(UIApplicationShortcutItem(type: closeType, localizedTitle: "Close \(app.appName)",
                                                   localizedSubtitle: "Its data stays in SideHub",
                                                   icon: UIApplicationShortcutIcon(systemImageName: "xmark.circle"),
                                                   userInfo: ["uuid": app.appUUID as NSString]))
        }
        UIApplication.shared.shortcutItems = items
    }

    /// Returns true if the quick action was one of SideHub's.
    @discardableResult
    static func handle(_ item: UIApplicationShortcutItem) -> Bool {
        switch item.type {
        case homeType:
            showSideHub(reason: "Home Screen quick action")
            return true
        case closeType:
            guard let uuid = item.userInfo?["uuid"] as? String else { return true }
            close(uuid: uuid)
            return true
        default:
            return false
        }
    }

    /// Hides every app window (they keep running, JIT included) so SideHub's own screens show.
    static func showSideHub(reason: String) {
        let manager = MultitaskDockManager.shared
        guard !manager.apps.isEmpty else { return }
        SideHubLog.log("apps", "Back to SideHub (\(reason)); \(manager.apps.map(\.appName).joined(separator: ", ")) keep running")
        manager.minimizeAllWindows()
    }

    static func close(uuid: String) {
        guard let app = MultitaskDockManager.shared.apps.first(where: { $0.appUUID == uuid }),
              let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController else { return }
        SideHubLog.log("apps", "Closing \(app.appName) (Home Screen quick action)")
        vc.closeWindow()
    }
}

/// Quick actions arrive here while SideHub is running, and in the connection options on a cold start.
@available(iOS 16.0, *)
extension SceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(SideHubGameExit.handle(shortcutItem))
    }
}
