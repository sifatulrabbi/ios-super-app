//
//  iossuperappApp.swift
//  iossuperapp
//
//  Created by Sifatul on 9/26/26.
//

import SwiftUI
import UserNotifications

@main
struct iossuperappApp: App {
    /// The one presenter iOS calls. Held here because the notification center keeps its delegate weakly.
    private let notifications = NotificationPresenter(routes: PendingNotificationRoute())
    /// The blank window the app switcher shows instead of the app (ISA-91). Held here, for the app's whole life.
    private let appSwitcherCover = AppSwitcherCover()

    init() {
        // Set before launch finishes, so a notification arriving while the app is open is presented by the shell.
        UNUserNotificationCenter.current().delegate = notifications
    }

    var body: some Scene {
        WindowGroup {
            ContentView(notifications: notifications)
        }
    }
}
