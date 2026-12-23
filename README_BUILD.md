# SentinelCam standalone build (outside Swift Playgrounds)

This folder is a push-ready GitHub repository containing the **byte-identical
v20 sources** of `SentinelCam.swiftpm` (Package.swift, AppInfo.plist,
Sources/) plus a GitHub Actions workflow that builds them into an unsigned
device IPA on a macOS runner.

Goal: run the SAME code as a standalone, properly-signed app — a brand-new
permission identity untangled from the `swift-playgrounds-dev-run` wedge —
to separate "Playgrounds-specific Local-Network wedge" from "OS-level
evaluator bug on this iPad".

## 1. Create the GitHub repo and push

```powershell
cd D:\CameraSoftware\ios
git init -b main
git add .
git commit -m "SentinelCam v20 sources + IPA build workflow"
# create an empty repo on github.com (name: sentinelcam-standalone, any visibility)
git remote add origin https://github.com/<YOUR-USER>/sentinelcam-standalone.git
git push -u origin main
```

Tip: a **public** repo keeps Actions free (macOS runners burn minutes at a
10x multiplier on private repos; a build takes ~5-10 wall minutes). The
sources contain nothing secret.

## 2. Run the workflow

GitHub web → your repo → **Actions** tab → "Build SentinelCam IPA (unsigned,
device)" → **Run workflow** → wait for green.

Or from Windows, in one step (recommended — it also files the build where the
project keeps them):

```powershell
powershell -File D:\CameraSoftware\tools\get_ipa.ps1              # newest green build
powershell -File D:\CameraSoftware\tools\get_ipa.ps1 -RunId 51168150868
```

**Builds always land in `ios\_dist\vNN\`, never anywhere else:**

```
ios\_dist\v33\SentinelCam.ipa     <- the only name the file ever has
ios\_dist\v33\xcodebuild.log      <- build log artifact
ios\_dist\v33\BUILD-INFO.txt      <- run URL, commit, runner label, Xcode, sha256
ios\_dist\LATEST.txt              <- points at the newest fetch
```

`vNN` comes from the `vNN:` commit-subject convention (a `ci:`-only commit on
top of `v33:` still files under `v33`; pass `-Version` to override). The folder
is refused if it already exists unless you pass `-Force`, so a version number
always identifies exactly one binary — `_dist` is gitignored on purpose.

If it fails, download the **xcodebuild-log** artifact (or read the copy
`get_ipa.ps1` saved) and paste the tail.

## 3. Install on the iPad (Windows, no Mac needed)

Easiest: **Sideloadly** (https://sideloadly.io), Windows installer:

1. Install Sideloadly, connect the iPad by USB (trust prompt on device).
2. Drag `SentinelCam.ipa` into Sideloadly.
3. Enter your Apple ID (a free one is fine). Advanced options: you may leave
   the bundle id `com.sentinelcam.app` as-is; if signing complains, tick
   "Change bundle ID" and let it rewrite (e.g. `com.<you>.sentinelcam`).
4. Start. On first install iOS may ask to enable Developer Mode
   (Settings ▸ Privacy & Security ▸ Developer Mode) — enable, reboot if asked.
5. Trust the developer profile: Settings ▸ General ▸ VPN & Device
   Management ▸ your Apple ID ▸ Trust.

(AltServer/AltStore works too — install AltServer on Windows, AltStore on the
iPad, then open the IPA through AltStore.)

## 4. The experiment

1. Launch the standalone SentinelCam (green camera icon, not the Playgrounds one).
2. Go to Connect, tap **Check server**.
3. Expect the **Local Network prompt** — a genuinely NEW prompt for a NEW
   identity. Accept it.
4. Tap Check server again.

Scoring:

- **Connects** → the wedge was Playgrounds-identity-specific. The app works;
  keep using the standalone build (note: free Apple ID signing expires after
  7 days — re-sign with Sideloadly weekly, or enroll in the cheap Apple
  Developer Program for 1-year signing).
- **Same born-`prohibited` failure while nehelper says allowed** → OS-level
  evaluator bug on this iPad 7,11 / iPadOS 18.7.12; the v20 persistent-link
  experiment then needs the reboot-with-clean-state lever or an Apple bug report.

Report the tap time and what the diag panel shows — PC-side capture and the
:8129 watcher are running either way.

## 5. What `Standalone-Info.plist` owns (read this before blaming Package.swift)

The workflow builds the executable with `xcodebuild` and then assembles
`Payload/SentinelCam.app` by hand: the executable, `PkgInfo`, and
`Standalone-Info.plist` — nothing else. So the plist is the **only** thing the
device sees, and every `.iOSApplication` argument in `Package.swift`
(`supportedDeviceFamilies:`, `supportedInterfaceOrientations:`, `appIcon:`,
`displayVersion:`) is inert for this build path. Consequences learned the hard
way:

- **iPad looked like iPhone through v33.** The plist carried
  `UISupportedDeviceFamilies = [1,2]` — the manifest's argument *name*, not an
  Info.plist key — so iOS applied its iPhone-only default and every iPad ran
  the app in iPhone compatibility mode (phone-sized scene, grey letterbox
  border, 1x/2x zoom pill). The key iOS reads is `UIDeviceFamily`; v34 sets it.
  Orientations are the same story and already use the real keys
  (`UISupportedInterfaceOrientations`, `…~ipad`).
- No shipped IPA has ever carried `UILaunchStoryboardName` or `UILaunchScreen`
  (measured across v33–v35 with the script below). The app builds its window
  programmatically so it launches fine, but iOS has no iPad-sized launch surface
  to size the scene from — if an iPad still shows scaled/letterboxed presentation
  after `UIDeviceFamily` is fixed, this is the next thing to add, and it is a new
  variable, so change it alone.
- There is no `CFBundleIcons` and no asset catalog in the bundle, so the icon on
  the Home Screen is the generic one. Cosmetic, and a separate change (add a
  real `AppIcon60x2@2x.png` + `CFBundleIcons` and copy it in the `Package IPA`
  step).
- `CFBundleShortVersionString` is still static `0.1.0`, so the build on the
  device is identified by the `vNN:` commit subject and by
  `ios\_dist\vNN\BUILD-INFO.txt`, never by an on-screen version.

Verify what shipped instead of reasoning about it:

```
python -c "import zipfile,plistlib,sys; d=plistlib.loads(zipfile.ZipFile(sys.argv[1]).read('Payload/SentinelCam.app/Info.plist')); print(sorted(d)); print(d.get('UIDeviceFamily'))" _dist/v34/SentinelCam.ipa
```

Same check on Windows, across several archived builds at once (it parses
`<key>` elements — do not byte-search the XML, the explanatory comment names the
bogus key and produces a false positive):

```
powershell -File D:\CameraSoftware\tools\ios_evidence\inspect_ipa_plist.ps1 -Ipa _dist\v33\SentinelCam.ipa,_dist\v36\SentinelCam.ipa
```

## 6. Verifying a device run

`powershell -File D:\CameraSoftware\tools\ios_evidence\capture_live_syslog.ps1
-Seconds 240` takes the log (filtered on-device to the live-pipeline
signatures) and prints the counts. Since v34 the telemetry line is
`pos=…s buffered=…s latency=…s backlog=…KB state=1 rate=… ps=WxH empty=0
keepup=1` — all public, all previously `<private>`. Grading table for a run:
`D:\CameraSoftware\.setup\out\IOS-V34-RUN.md`.

