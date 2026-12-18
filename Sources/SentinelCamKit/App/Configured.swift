import UIKit

// MARK: - The composition root (shared by BOTH host paths)
//
// Everything the host had to wire by hand — prefs store, REST client, and
// the engine factory (res pinned "1080" per PLAN §17) — in one place, so:
//
//   - SentinelCam.swiftpm/AppModule (Swift Playgrounds, the iPad build) and
//   - HostApp/SceneDelegate.swift   (Xcode host target)
//
// call the SAME `SentinelCamApp.makeConfigured()` and cannot drift. The
// wiring was previously duplicated in SceneDelegate; this extension is the
// single source of truth (boundary_analysis §4.2's "one construction seam",
// one level up).

public extension SentinelCamApp {

    /// The production composition: UserDefaults credential store, the
    /// URLSession REST client, and the resource-loader streaming pipeline
    /// (D1). `muted` is decided per surface by the factory contract: grid
    /// tiles muted, the detail screen audible.
    static func makeConfigured() -> SentinelCamApp {
        let app = SentinelCamApp(prefs: UserDefaultsPrefs(), api: ApiClient())
        app.streamEngineFactory = { serverUrl, cameraId, token, muted in
            LiveStreamFactory.make(
                serverUrl: serverUrl,
                cameraId: cameraId,
                token: token,
                res: "1080",
                muted: muted,
                feeder: .resourceLoader)
        }
        return app
    }
}