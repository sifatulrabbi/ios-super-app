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
    init() {
        // Set before launch finishes, so a notification arriving while the app is open is presented by the shell.
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
