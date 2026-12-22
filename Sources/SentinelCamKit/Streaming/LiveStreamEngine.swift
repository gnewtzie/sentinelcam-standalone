import AVFoundation
import Foundation

// MARK: - The streaming seam (shared contract with the streams team)
//
// THIS IS THE CONTRACT, NOT AN IMPLEMENTATION. The streams team (task_0002)
// owns LiveStreamImpl (URLSessionWebSocketTask client: generation guard,
// stall watchdog, mid-stream ftyp restart, JSON control frames), FragmentBuffer,
// SentinelStreamLoader (AVAssetResourceLoaderDelegate) and LivePlayerFactory.
// The UIKit screens consume ONLY what is declared here plus one injected
// factory closure — a tile never knows whether the feeder is the
// AVAssetResourceLoader pipeline or the named AVAssetWriter-remux fallback.
//
// Contract addenda (boundary_analysis.md §4.2 — proposed there, adopted
// here; none of it forks the brief's contract):
//
//  1. THREAD: every `LiveStreamListener` callback is delivered on the MAIN
//     thread (the engine marshals internally from its WS queue). Screens
//     update UI directly inside listener methods — no DispatchQueue.hop on
//     the UI side. (Android delivered on OkHttp's reader thread and Compose
//     state absorbed it; UIKit does not.)
//
//  2. RESTART IS ENGINE-INTERNAL: on `engineDidRestartStream` the ENGINE
//     re-prepares its own player (stop → fresh item → play); screens only
//     reset status text. The Android PlayerHolder + onStreamRestarted
//     re-prepare block (stop() FIRST — a re-prepare landing while the
//     player is wedged mid-load can stay IDLE forever, 2026-12-13) is
//     absorbed here, one implementation instead of two. Screens NEVER
//     touch `player.currentItem`, never re-prepare, never seek.
//
//  3. `muted` IS A FACTORY PARAMETER (see LiveStreamEngineFactory), not
//     listener state: grid tiles muted (7 overlapping audio decoders =
//     chaos), detail screen unmuted.
//
//  4. `state` is exposed for the tile status line and resume policy;
//     screens may derive the same text from listener callbacks (they do —
//     Android parity) but the engine exposes it regardless.
//
// Lifecycle contract the screens rely on:
//  - One engine per tile/detail; created by the factory on the main thread,
//    `listener` set immediately, `connect()` next.
//  - `connect()` after `disconnect()` must fully re-establish (fresh WS,
//    fresh init segment replay) — the screens disconnect on disappear and
//    reconnect on reappear exactly where Android's DisposableEffect did.
//  - `disconnect()` is idempotent (safe on an already-idle engine) and
//    stops the internal watchdog + guard/telemetry timers.
//  - `reconnect()` forces a socket cycle (resume-to-active policy: the
//     engine may also self-heal; this is the screen-side hammer).

/// Engine lifecycle, as visible to the screens (addendum 4).
public enum LiveStreamState: Equatable, Sendable {
    case idle
    case connecting
    case running
    case offline
}

/// Control-frame notifications from one engine. ALL callbacks fire on the
/// main thread (addendum 1). Method shapes are the shared contract from
/// the mission brief — keying on the engine object (`_ e: LiveStreamEngine`)
/// because a screen maps engines to cameras itself.
public protocol LiveStreamListener: AnyObject {
    /// First control frame of a connection: `status = "\(codec) \(w)x\(h)" +
    /// (transcoded ? " · trans" : " · copy")` — the debug-log quirk the
    /// whole team kept (e.g. "hevc 1920x1080 · trans").
    func engine(_ e: LiveStreamEngine, didHello w: Int, h: Int, codec: String, transcoded: Bool)
    /// Motion control frame. `score` is 0...100; tiles show the red dot on
    /// `active` and may show the score.
    func engine(_ e: LiveStreamEngine, didMotion active: Bool, score: Double)
    /// Server log line forwarded over the WS (camera-scoped debug channel).
    func engine(_ e: LiveStreamEngine, didLog cameraId: String, msg: String)
    /// Server said the camera's recorder is down.
    func engineDidGoOffline(_ e: LiveStreamEngine)
    /// Capture control frame. `state` is "start" | "stop"; tiles show the
    /// amber border while `state == "start"`.
    func engine(_ e: LiveStreamEngine, didCapture state: String, kind: String)
    /// Socket closed/failed with no reconnect scheduled (user teardown or
    /// terminal failure).
    func engineDidDisconnect(_ e: LiveStreamEngine)
    /// Terminal: the hub rejected the credential (HTTP 401 on the WS
    /// handshake). The engine stops its watchdog and will NOT reconnect;
    /// the grid routes to ConnectScreen immediately — it must not wait for
    /// the 60 s REST refresh to discover the same thing.
    func engineDidFailAuth(_ e: LiveStreamEngine)
    /// The stall watchdog reconnected and a FRESH init segment is on its
    /// way: the engine re-prepares internally (addendum 2); screens reset
    /// status text only.
    func engineDidRestartStream(_ e: LiveStreamEngine)
}

public extension LiveStreamListener {
    /// Default no-op so screens that don't own the token lifecycle (the
    /// detail screen's private proxy, tests) can ignore auth death; the
    /// grid overrides it with the ConnectScreen bounce.
    func engineDidFailAuth(_ e: LiveStreamEngine) {}
}

/// One live stream for one camera. The screens' ENTIRE view of the
/// streaming half — see the file header for the contract.
public protocol LiveStreamEngine: AnyObject {
    /// The fragment ring the WS writer fills and the AVAssetResourceLoader
    /// reader drains (telemetry reads `available`/backlog; screens never
    /// touch it). REQUIRES: `FragmentBuffer` exposes a public no-arg init
    /// (Android parity: LiveStream constructed it inline).
    var buffer: FragmentBuffer { get }
    /// The live-tuned player (automaticallyWaitsToMinimizeStalling false,
    /// volume per factory `muted`; preferredForwardBufferDuration 4.0 is
    /// set on each AVPlayerItem by the engine, since that property belongs
    /// to the item, not the player). Screens wrap it in ONE AVPlayerLayer
    /// (`.resizeAspect`) and never re-prepare it (addendum 2).
    var player: AVPlayer { get }
    /// Set once by the owning screen before `connect()`; strong or weak
    /// per the engine's preference (screens hold the engine, so weak is
    /// safe — declared `var ... { get set }` per the shared contract).
    var listener: LiveStreamListener? { get set }
    /// Addendum 4.
    var state: LiveStreamState { get }
    func connect()
    func disconnect()
    /// Forced socket cycle (stall recovery / resume policy).
    func reconnect()
}

/// Feeder selector — the architect's D1 named-fallback switch. Declared
/// here so the construction seam is fully visible; the screens never
/// branch on it.
public enum LiveStreamFeeder: Sendable {
    /// Primary: AVAssetResourceLoader serving FragmentBuffer over
    /// sentinelcam-live:// (boundary analysis D1).
    case resourceLoader
    /// Named fallback: AVAssetReader→AVAssetWriter remux to a growing file.
    case writerRemux
}

/// THE INJECTION SEAM (uikit side): a closure that builds one engine.
/// Parameters: normalized server URL, camera id, bearer token, muted flag
/// (addendum 3). `res` is NOT a parameter — both screens pin res=1080
/// (main-channel transcode) per PLAN §17: the sub-feed's fragments are cut
/// without clean IDR boundaries and the hardware HEVC decoder starves on
/// them ("Error constructing the frame RPS", 2026-12-13). The host wires
/// this closure to the streams team's factory, e.g.
/// `LiveStreamFactory.make(serverUrl:cameraId:token:res: "1080", muted:feeder:)`.
public typealias LiveStreamEngineFactory =
    (_ serverUrl: String, _ cameraId: String, _ token: String, _ muted: Bool) -> LiveStreamEngine

/// Last-resort engine used only when the host forgot to inject a factory
/// (screenshot runs, UI previews): a bare silent AVPlayer and no-op
/// lifecycle. Tiles still render their status/offline chrome; the wire is
/// simply absent. A real build ALWAYS injects the streams factory —
/// SentinelCamApp asserts this in debug.
public final class UnavailableLiveStreamEngine: LiveStreamEngine {
    private lazy var _buffer: FragmentBuffer = FragmentBuffer()
    public var buffer: FragmentBuffer { _buffer }
    public let player: AVPlayer = {
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = false
        p.volume = 0
        return p
    }()
    public var listener: LiveStreamListener?
    public private(set) var state: LiveStreamState = .idle

    public init() {}
    public func connect() { state = .idle }   // nothing to connect
    public func disconnect() { state = .idle }
    public func reconnect() {}
}