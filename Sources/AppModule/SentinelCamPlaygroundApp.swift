import SwiftUI
import UIKit
import SentinelCamKit

// MARK: - Swift Playgrounds app entry (@main)
//
// The app-project counterpart of HostApp/SceneDelegate.swift (the Xcode
// path). Playgrounds app projects use the SwiftUI App lifecycle, so the
// UIKit root (SentinelCamApp, a UIViewController) rides in through a
// UIViewControllerRepresentable. ALL composition (prefs, API client, the
// LiveStreamFactory engine wiring) lives in SentinelCamApp.makeConfigured()
// inside the kit — one composition root shared by both host paths, so the
// Playgrounds build and the Xcode build can never drift.
//
// Keep-screen-on: set once here (the wall-mount duty from MainActivity's
// FLAG_KEEP_SCREEN_ON — the 2026-12-13 debugging kept losing the phone to
// the screen timeout). The Xcode host toggles it per scenePhase instead;
// the Playgrounds shell has no scene lifecycle of its own to hang that on,
// and a wall display never backgrounds anyway.

@main
struct SentinelCamPlaygroundApp: App {
    var body: some Scene {
        WindowGroup {
            SentinelCamRootView()
        }
    }
}

/// Hosts the UIKit root controller inside the SwiftUI scene.
private struct SentinelCamRootView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        UIApplication.shared.isIdleTimerDisabled = true
        return SentinelCamApp.makeConfigured()
    }

    func updateUIViewController(_ uiViewController: UIViewController,
                                context: Context) {}
}