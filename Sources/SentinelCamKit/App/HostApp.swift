import Foundation

// MARK: - HostApp wiring notes (doc-style; the compiled copies live in
// ../../HostApp/ and are NOT part of the package)
//
// The package ships no Info.plist and no AppDelegate — the host app target
// is two files of wiring plus plist keys. This file is the in-package
// reference for what the host must do; ios/README.md has the same content
// with the Xcode click-path.
//
// ---------------------------------------------------------------------------
// 1. HOST TARGET SHAPE
//
//    Xcode 15/16 ▸ New iOS App "SentinelCam" (UIKit lifecycle, no
//    storyboards) ▸ File ▸ Add Package Dependencies… ▸ Add Local… ▸
//    ios/Package.swift ▸ link SentinelCamKit ▸ replace the generated scene
//    code with HostApp/'s two files ▸ bundle id com.sentinelcam.app ▸
//    run on a PHYSICAL device (HEVC decode + LAN sockets are the target;
//    simulator WS/decoder behavior is not evidence).
//
// 2. APPDELEGATE (HostApp/AppDelegate.swift)
//
//    Plain NSObject UIApplicationDelegate; configurationForConnecting
//    returns a UISceneConfiguration with delegateClass = SceneDelegate.
//    No UIApplicationMain customization beyond the default scene manifest.
//
// 3. SCENEDELEGATE (HostApp/SceneDelegate.swift)
//
//    - Builds the root:
//        SentinelCamApp(prefs: UserDefaultsPrefs(), api: ApiClient())
//      where ApiClient is the streams team's concrete
//      ApiClientProtocol conformance (Data/ApiClientProtocol.swift).
//    - INJECTS THE ENGINE FACTORY — the single construction seam:
//        app.streamEngineFactory = { serverUrl, cameraId, token, muted, res in
//            LiveStreamFactory.make(serverUrl: serverUrl, cameraId: cameraId,
//                                   token: token, res: res,
//                                   muted: muted, feeder: .resourceLoader)
//        }
//      res comes from the caller too, per surface: grid tiles ask the 360 rung
//      (LiveResAsk.grid), the maximized detail screen asks 1080. The hub builds
//      one shared tap per camera for the largest ask among its viewers and
//      re-inits it for everyone when that ask changes, so pinning every surface
//      to 1080 made a tablet's grid flip all seven cameras (and flip back 6 s
//      after it left). The SUB feed stays off-limits: its fragments are cut
//      without clean IDR boundaries — PLAN §17, the 2026-12-13 starved-decoder
//      lesson. muted comes from the caller: grid tiles true, detail false.
//    - KEEP-SCREEN-ON (the MainActivity FLAG_KEEP_SCREEN_ON lesson): the
//      2026-12-13 stall debugging kept losing the phone to the 10-minute
//      screen timeout — screencaps came back as lock screens / black
//      frames. sceneDidBecomeActive sets
//      UIApplication.shared.isIdleTimerDisabled = true; resign clears it.
//      The wall-mounted viewer sits on a charger anyway.
//    - Resume policy note (boundary D7): foreground assumption — no
//      background WebSocket tasks. On resume-to-active each engine either
//      self-heals or the screens' appear/disappear lifecycle reconnects;
//      the engine's stall watchdog covers the quiet-wire case.
//
// 4. INFO.PLIST KEYS (HostApp/Info.plist)
//
//    CFBundleIdentifier                 com.sentinelcam.app
//    NSLocalNetworkUsageDescription     "SentinelCam connects to your
//        SentinelCam server on the local network to stream live camera
//        views."   (mandatory iOS 14+ LAN gate — without it the first
//        connection is refused by the system, silently)
//    NSAppTransportSecurity
//      NSAllowsArbitraryLoads  true     (cleartext http/ws to a USER-TYPED
//        LAN host — per-host NSExceptionDomains cannot be enumerated;
//        NSAllowsLocalNetworking covers mDNS/link-local only, NOT typed
//        RFC1918 IPs)
//    UILaunchScreen                     (empty dict — storyboardless launch)
//    UISupportedInterfaceOrientations   Portrait (+ iPad variants)
//    UIApplicationSupportsIndirectInputEvents  n/a — not needed.
//
// 5. WHY THE FACTORY IS A CLOSURE, NOT A DIRECT CALL
//
//    SentinelCamKit must compile and render (and be screenshot-testable)
//    WITHOUT the streaming implementation landing first: screens take the
//    closure, default to UnavailableLiveStreamEngine when the host injects
//    nothing, and the streams team's factory slots in at the seam without
//    the UI layer knowing the feeder (resourceLoader vs writerRemux) or
//    even that an AVPlayer exists behind it.