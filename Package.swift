// swift-tools-version: 5.9
//
// SentinelCam — Swift Playgrounds app project (the iPad build path).
//
// Format: the *.swiftpm bundle Swift Playgrounds (iPad, v4+) opens directly
// from the Files app. The manifest below follows the Playgrounds-generated
// shape (AppleProductTypes / iOSApplication) — verified against the
// community-documented structure (alemohamad/swift-playground-app-structure):
//
//   - `.iOSApplication` product + an executable "AppModule" target that
//     depends on the SentinelCamKit library target (same library+app-module
//     pattern as the reference repo's ExampleKit + AppModule).
//   - `additionalInfoPlistContentFilePath: "AppInfo.plist"` — Playgrounds
//     MERGES that file's keys into the generated Info.plist, which is the
//     only supported way to inject NSAppTransportSecurity / the local-network
//     usage string (App Settings alone exposes no ATS surface).
//   - `teamIdentifier` is intentionally omitted: Playgrounds fills it when
//     you sign in with a (free) Apple ID and build.
//
// Layout — SPM canonical, i.e. the reference repo's REAL git tree rather than
// its README prose:
//
//   SentinelCam.swiftpm/Package.swift
//   SentinelCam.swiftpm/AppInfo.plist
//   SentinelCam.swiftpm/Sources/AppModule/       <- executable target
//   SentinelCam.swiftpm/Sources/SentinelCamKit/  <- library target
//
// Both target folders used to sit at the bundle root next to each other, and
// SPM looked for them under Sources/ — see the targets: comment below.
// SentinelCamKit/ is also consumed by the Mac/Xcode library manifest, so any
// external reference to it by folder path needs the Sources/ prefix too.
//
// If Swift Playgrounds complains about the iOS 16.0 platform floor, bump to
// "17.0" (the iPad's iPadOS is what matters at runtime; the kit needs 16).

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "SentinelCam",
    defaultLocalization: "en",
    platforms: [
        // 17.0 floor: matches the Swift-Playgrounds-generated reference manifest
        // (alemohamad/swift-playground-app-structure). A 16.0 floor produced
        // PackageLoadFailure Code=2 / "Failed to resolve package graph" during
        // manifest evaluation on iPadOS 18 (iPad7,11) — the iOS 16 floor is the
        // one divergence from the known-good generated manifest.
        .iOS("17.0")
    ],
    products: [
        .library(
            name: "SentinelCamKit",
            targets: ["SentinelCamKit"]
        ),
        .iOSApplication(
            name: "SentinelCam",
            targets: ["AppModule"],
            bundleIdentifier: "com.sentinelcam.app",
            displayVersion: "0.1.0",
            bundleVersion: "1",
            // `.video` is an **AppCategory**, not a PlaceholderIcon. The two
            // lists sit adjacent in the reference docs and this got cross-wired,
            // producing:
            //   Type 'ProductSetting.IOSAppInfo.AppIcon.PlaceholderIcon'
            //       has no member 'video'
            // and, through it, manifest evaluation failing outright:
            //   FailedToEvaluateManifest(description: "Build failed because the
            //     Mach-O file couldn't be generated.")
            //   Document could not preparse manifest / Failed to resolve package graph
            // PlaceholderIcon has exactly 54 cases (.camera, .movieReel, .tv,
            // .mic, .cloud, …); `.video` appears only in the AppCategory list.
            // Verified against the toolchain's AppleProductTypes.swiftinterface.
            appIcon: .placeholder(icon: .camera),
            accentColor: .presetColor(.green),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ],
            // Pass #8 (FIXLEDGER): Playgrounds regenerates the app
            // configuration at build time and DROPS
            // additionalInfoPlistContentFilePath (Apple FB9824864 — the
            // built bundle carried no NSLocalNetworkUsageDescription, so
            // the Local Network privacy gate denied every LAN socket
            // pre-connect (-1009), no prompt, and no Settings ▸ Privacy &
            // Security ▸ Local Network row; the row is keyed on the
            // re-minted dev-run bundle id anyway). `capabilities:` is the
            // surface the Playgrounds App Settings ▸ Capabilities ▸ + UI
            // itself writes into this manifest, so a purpose string
            // declared here is the one that survives the regeneration:
            //   .localNetwork        -> NSLocalNetworkUsageDescription
            //                           (the iOS 14+ LAN gate; without it
            //                           the first LAN attempt is dropped
            //                           silently and no TCC record/row is
            //                           ever created)
            //   .appTransportSecurity-> the ATS half of AppInfo.plist.
            //                           NOTE: AppTransportSecurityConfiguration
            //                           has NO plain allowsArbitraryLoads
            //                           field (verified in
            //                           AppleProductTypes.swiftinterface);
            //                           the arbitrary-loads key still rides
            //                           on AppInfo.plist for builds where
            //                           the merge survives, so keep that
            //                           argument in place as well.
            capabilities: [
                .localNetwork(
                    purposeString: "SentinelCam connects to your SentinelCam server on the local network to stream live camera views."
                ),
                .appTransportSecurity(
                    configuration: .init(
                        allowsArbitraryLoadsForMedia: true,
                        allowsLocalNetworking: true
                    )
                )
            ],
            appCategory: .utilities,
            additionalInfoPlistContentFilePath: "AppInfo.plist"
        )
    ],
    targets: [
        // Sources MUST live under Sources/<TargetName> unless `path:` says
        // otherwise. That default is what the iPad build was failing on:
        //
        //   Source files for target AppModule should be located under
        //   'Sources/AppModule', or a custom sources path can be set with the
        //   'path' property in Package.swift
        //
        // AppModule/ and SentinelCamKit/ sat at the *bundle root*, so SPM
        // resolved both to Sources/<name>, found nothing, and produced no
        // Mach-O — the same 3-item "Loading failed" navigator the PlaceholderIcon
        // bug produced. One missing directory, three navigator entries.
        //
        // The reference repo needs no `path:` only because its tree is canonical
        // (YouTube.swiftpm/Sources/AppModule + Sources/ExampleKit, confirmed in
        // its git tree: Sources/AppModule/MyApp.swift, Sources/ExampleKit/Person.swift).
        // Its README *prose* says "ExampleKit/ + AppModule/ subfolders with no
        // path: declarations", and that misreading is exactly what the earlier
        // `path:` removal was justified by.
        //
        // Fixed in both directions on purpose: the folders moved to the
        // canonical Sources/ layout, AND `path:` now states it explicitly so
        // resolution survives Playgrounds regenerating this manifest (it warns
        // the file is automatically generated). build_app.py's layout guard
        // asserts each target's source dir exists and holds >=1 .swift file.
        .executableTarget(
            name: "AppModule",
            dependencies: ["SentinelCamKit"],
            path: "Sources/AppModule"
        ),
        .target(
            name: "SentinelCamKit",
            path: "Sources/SentinelCamKit"
        )
    ]
)