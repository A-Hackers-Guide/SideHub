//
//  SideHubNotifications.swift
//  SideHub
//
//  Shows SideHub's own notifications (JIT status, expiry alerts) as banners even while
//  SideHub, or an app running inside it, is on screen.
//

import Foundation
import UserNotifications

final class SideHubNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SideHubNotificationPresenter()

    static func install() {
        let center = UNUserNotificationCenter.current()
        if center.delegate == nil { center.delegate = shared }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
