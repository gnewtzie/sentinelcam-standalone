import SwiftUI
import UIKit
import os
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
        logBuildIdentity()
        UIApplication.shared.isIdleTimerDisabled = true
        return SentinelCamApp.makeConfigured()
    }

    /// v37: every shipped IPA carried `0.1.0 (1)`, so a device run could not
    /// say which build was installed — and the whole point of a device run is
    /// attributing the syslog to a commit. Print the version, and print the
    /// idiom: in iPhone-compatibility mode an iPad reports `.phone`, so this
    /// one line answers "is the iPad packaging fix live on this device?" from
    /// `capture_live_syslog.ps1` output, without anyone opening Settings.
    private func logBuildIdentity() {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let idiom: String
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: idiom = "pad"
        case .phone: idiom = "phone"
        default: idiom = "other"
        }
        bootLog.info("launch version=\(short, privacy: .public)+\(build, privacy: .public) idiom=\(idiom, privacy: .public)")
    }

    func updateUIViewController(_ uiViewController: UIViewController,
                                context: Context) {}
}

/// Same subsystem/category as the streaming logs, so the filtered capture
/// (`capture_live_syslog.ps1`, which matches `SentinelCam{SentinelCam}`) sees it.
private let bootLog = Logger(subsystem: "SentinelCam", category: "SentinelCam")
