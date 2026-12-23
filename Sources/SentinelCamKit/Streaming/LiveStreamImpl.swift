import AVFoundation
import Foundation
import UIKit
import os

// MARK: - LiveStreamImpl (port of LiveStream.kt + WsDataSource/LivePlayer glue)
//
// Live fMP4-over-WebSocket stream client: URLSessionWebSocketTask to
// {base}/api/v1/cameras/{id}/live/ws?token=&res=<what this surface asked for>
// (LiveResAsk.grid / LiveResAsk.detail — see LiveStreamEngineFactory for why the
// hub cares), JSON control
// frames (hello, motion, log, offline, capture) and binary fMP4 frames
// fed into FragmentBuffer, drained by SentinelStreamLoader into the
// engine-owned AVPlayer. Conforms to the shared LiveStreamEngine
// contract (Streaming/LiveStreamEngine.swift) + the §4.2 addenda:
// listener callbacks on MAIN, engine-internal re-prepare on restart,
// muted set at construction, `state` exposed.
//
// Recovery (debugged 2026-12-13, Android — every lesson carries over):
// the server's per-connection writer thread can pin against a stalled
// phone socket for minutes — the tile freezes on its first frame while
// the hub's 256-chunk queue refills behind the stuck writer, and the
// hub finally kicks the "slow consumer" ~4 minutes later. Both ends
// still show the socket ESTABLISHED the whole time, so nothing recovers
// on its own: the client is the only party that can tell "connected but
// silent" from healthy. Every binary frame stamps lastFrameMs; the
// watchdog reconnects when the wire has been quiet for 30 s, and a
// socket failure/close reconnects after 3 s. A reconnect resets the
// FragmentBuffer, re-prepares the player against the fresh init segment
// the server sends on the new connection, and fires
// engineDidRestartStream so screens reset status text.
//
// Threading (boundary_analysis §4.3):
//  - wsQueue  (bound to the URLSession delegateQueue below): socket
//    receive loop, 401 check, lastFrameMs, frameCount, generation,
//    watchdog + ping DispatchSourceTimers, JSON parsing, buffer writes,
//    ftyp sniff, starvation check, listener marshal-out. Never touches
//    UI/AVPlayer directly (the starvation check's player reads hop via
//    main). URLSession's delegateQueue is an OperationQueue, so the
//    session binds a serial OperationQueue whose underlyingQueue is
//    wsQueue: every session callback still lands on this same serial
//    lane, and the timer sources keep their DispatchQueue.
//  - loaderQueue: SentinelStreamLoader (its own file).
//  - main: engine create/disconnect, replaceCurrentItem, player.rate
//    (guard), KVO, listener callbacks.

final class LiveStreamImpl: LiveStreamEngine {

    // MARK: Construction inputs

    private let serverUrl: String
    private let cameraId: String
    private let token: String
    /// Stream channel. Pinned "1080" at the wiring site (PLAN §17: the
    /// sub-feed's fragments are cut without clean IDR boundaries and the
    /// hardware decoder starves on them).
    private let res: String

    // MARK: Pipeline parts (built here, player handed in by the factory)

    let buffer = FragmentBuffer()
    let player: AVPlayer
    private let loader: SentinelStreamLoader
    private let streamURL: URL

    // MARK: Threading

    private let wsQueue: DispatchQueue
    private let loaderQueue: DispatchQueue
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        // WS tasks have no read timeout; resource timeout would otherwise
        // be 7 days of nothing — 24 h is past every wall-mount session and
        // still eventually reaps a truly orphaned task.
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        // PASS #11: the ws://…:8129 handshake dies the exact same
        // verdict-race -1009 (~13 ms) as the REST probe if the task starts
        // before nehelper's Local Network verdict lands. Same lever as
        // ApiClient.init — wait for connectivity instead of racing the gate.
        config.waitsForConnectivity = true
        // URLSession's delegateQueue is an OperationQueue; wsQueue is a
        // DispatchQ (the DispatchSourceTimers need one). Bind the two so
        // session callbacks stay on the wsQueue serial lane — the whole
        // receive-loop/generation/threading story above assumes it.
        let sessionQueue = OperationQueue()
        sessionQueue.maxConcurrentOperationCount = 1
        sessionQueue.underlyingQueue = wsQueue
        return URLSession(configuration: config, delegate: nil, delegateQueue: sessionQueue)
    }()

    // MARK: Socket state (ALL on wsQueue unless noted)

    private var wsTask: URLSessionWebSocketTask?
    private var lastFrameMs = 0
    private var intentionalClose = false
    /// Bumped by every reconnect/disconnect so a reconnect task scheduled
    /// by the PREVIOUS socket generation is a no-op when it fires.
    private var generation = 0
    /// Wire visibility: box type + size of the first frames of each
    /// connection (and every 30th after), so a stalled tile can be told
    /// apart from a corrupt stream without a host-side packet capture.
    private var frameCount = 0
    /// v27: whether THIS connection's init segment (ftyp+moov) has arrived.
    /// Frames before it are the hub's writer/init race (moof+mdat, mfra) and
    /// are dropped — browser parity (live.html drops until a SourceBuffer
    /// exists). Reset per connection in connectLocked.
    private var sawInit = false
    /// v28: per-track tfdt base captured at this connection's first moof.
    /// Sample times ride ABSOLUTE EPOCHS (backdoor's transcoder uptime,
    /// range's camera RTP clock — hours in video-timescale ticks), and
    /// AVFoundation's fragmented-MP4 reader maps a media-time seek to a
    /// byte offset ~1:1 for an un-indexed progressive source, so the
    /// epoch head lands as an absurd multi-GB byte request (see
    /// normalizeTfdt). Subtracting the per-connection, per-track base
    /// makes the timeline 0-based so the player starts at the first
    /// sample and never seeks. Keyed by track id (from tfhd). Reset per
    /// connection in connectLocked (a new connection's init segment
    /// re-bases the timeline — same contract as the mid-stream restart).
    private var tfdtBases: [UInt32: UInt64] = [:]
    private var lastRestartMs = 0
    private var watchdogTimer: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?

    /// §2.7 starvation watchdog: backlog > 512 KB with rate > 0 and a
    /// flat loadedTimeRanges end for 3 consecutive ticks → re-prepare.
    private var starveStaleTicks = 0
    private var lastStarvEnd = -1.0

    /// Set on the first connect() (main thread) — screens never prepare.
    private var hasPrepared = false
    private var resumeObserver: NSObjectProtocol?
    /// Diagnostic KVO on the current AVPlayerItem's status (main thread).
    private var statusObserver: NSKeyValueObservation?

    /// v40 (2026-12-23, `.setup/out/syslog-v39cold.log`): per-item
    /// diagnostics heartbeat, main thread. Until v40 the ONLY thing said
    /// about an item was its `status`, and the only timeline line
    /// (`latency`/`pos` telemetry) is gated on a loaded time range. A cold
    /// start that leaves 7 items at `status=0` with nothing buffered for
    /// four minutes therefore produced ZERO evidence about the items while
    /// the loader happily served 11 MB per camera. The heartbeat prints what
    /// AVFoundation itself thinks the item is doing, next to the loader's
    /// own accounting, so one capture is enough to tell "reader never
    /// produced samples" from "samples produced, player refused to start".
    private var itemDiagTimer: DispatchSourceTimer?
    private var itemDiagTokens: [NSObjectProtocol] = []
    private var itemDiagTicks = 0

    /// v34 (2026-12-22): item-failure recovery bookkeeping. `itemFailures`
    /// counts consecutive AVPlayerItem failures since the last readyToPlay;
    /// `failureRecoveryScheduled` keeps one recovery in flight per item
    /// generation. Both are wsQueue-only (the status observer hops there).
    private var itemFailures = 0
    private var failureRecoveryScheduled = false
    /// Consecutive failures that survive re-prepare → the init segment
    /// itself is the suspect, so escalate to a fresh socket (fresh init).
    private static let failureReconnectThreshold = 3

    // MARK: Contract surface

    weak var listener: LiveStreamListener?

    private let stateLock = NSLock()
    private var _state: LiveStreamState = .idle
    var state: LiveStreamState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }
    private func setState(_ s: LiveStreamState) {
        stateLock.lock(); _state = s; stateLock.unlock()
    }

    init(serverUrl: String, cameraId: String, token: String, res: String,
         muted: Bool, player: AVPlayer) {
        self.serverUrl = serverUrl
        self.cameraId = cameraId
        self.token = token
        self.res = res
        self.player = player
        self.wsQueue = DispatchQueue(label: "com.sentinelcam.ws.\(cameraId)")
        self.loaderQueue = DispatchQueue(label: "com.sentinelcam.loader.\(cameraId)")
        self.loader = SentinelStreamLoader(buffer: buffer, cameraId: cameraId, queue: loaderQueue)
        // Per-engine private addressing scheme — never touches ATS, same
        // role as Media3's "ws://live" placeholder URI (boundary §2.4).
        // v24 (2026-12-19): path MUST end in ".mp4" — AVAsset selects the
        // MP4 FormatReader partly by URL extension; a bare `/driveway`
        // path left the probe with no reader candidate and the extractor
        // bailed after the 2-byte sniff with -12847
        // (kFigFormatReaderError_FileNotRecognized → item "Cannot Open").
        // The loader keys streams by its cameraId init argument, never by
        // parsing this URL, so the extra path segment is inert.
        let enc = cameraId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cameraId
        self.streamURL = URL(string: "sentinelcam-live://stream/\(enc)/live.mp4")
            ?? URL(string: "sentinelcam-live://stream/unknown/live.mp4")!

        // Resume policy (D7): background sessions do not support WebSocket
        // tasks, so the socket dies on suspend. On resume-to-active, if
        // the wire has been quiet > 30 s while we believe we are running,
        // force a socket cycle. Short home-screen flips (< 30 s) may
        // survive on TCP keepalive and just resume.
        resumeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.wsQueue.async {
                guard self.wsTask != nil else { return }   // we think we should be running
                let quiet = Self.nowMs() - self.lastFrameMs
                if quiet > Self.stallReconnectMs {
                    SCLog.live.info("\(self.cameraId, privacy: .public) live reconnect: resumed from background (quiet \(quiet)ms)")
                    self.reconnectLocked(reason: "resumed from background")
                }
            }
        }
    }

    deinit {
        if let resumeObserver { NotificationCenter.default.removeObserver(resumeObserver) }
        watchdogTimer?.cancel()
        pingTimer?.cancel()
        session.invalidateAndCancel()
    }

    private static func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

    private static let stallReconnectMs = 30_000
    private static let watchdogPeriodMs = 10_000
    private static let reconnectDelayMs = 3_000
    private static let restartCooldownMs = 5_000
    private static let pingPeriodMs = 25_000
    private static let starvationBacklogBytes = 512 * 1024
    /// Paused-item window (memory pass 2026-12-17): rate == 0 gets 18
    /// ticks (3 min) instead of 3, so a deliberate pause on the detail
    /// screen isn't snapped back to the live edge, while an overflowing
    /// paused buffer can no longer grow unbounded.
    private static let pausedStarveTicks = 18

    // MARK: LiveStreamEngine lifecycle (contract; screens call on main)

    func connect() {
        // Checklist item 6: the engine owns the observability timers.
        LiveLatencyGuard.start(tag: cameraId, engine: self)
        LiveTelemetry.start(tag: cameraId, engine: self)
        // First prepare (subsequent re-prepares happen inside reconnect,
        // addendum 2). The loader serves a pending request until the init
        // segment lands — no chicken-and-egg with the socket.
        if !hasPrepared {
            hasPrepared = true
            DispatchQueue.main.async { [weak self] in self?.performRePrepare() }
        }
        wsQueue.async { [weak self] in self?.connectLocked() }
    }

    func disconnect() {
        LiveLatencyGuard.stop(engine: self)
        LiveTelemetry.stop(engine: self)
        wsQueue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.intentionalClose = true
            self.wsTask?.cancel(with: .goingAway, reason: nil)
            self.wsTask = nil
            self.stopTimersLocked()
            self.setState(.idle)
        }
    }

    /// Forced socket cycle (resume-to-active policy / screen-side hammer).
    func reconnect() {
        wsQueue.async { [weak self] in
            self?.reconnectLocked(reason: "forced reconnect")
        }
    }

    // MARK: Socket establishment (wsQueue)

    private func connectLocked() {
        // Same scheme ensure + trailing-slash strip as connect() in
        // LiveStream.kt (shared with ApiClient.normalizeUrl).
        let base = ApiClient.normalizeUrl(serverUrl)
        // v21 (2026-12-19 iPad crash SentinelCam-2026-12-19-103707.ips):
        // URLSessionWebSocketTask REQUIRES a ws:// or wss:// scheme and
        // THROWS an NSException (funnel selector
        // -[__NSURLSessionLocal _AVAssetDownloadTaskForURL:...]) on
        // http:// — SIGABRT the instant a camera tile's engine connects.
        // OkHttp never exposed this: Request.Builder().url(http...) +
        // WebSocket upgrade auto-derives ws from http, so the Kotlin
        // client could pass a plain http base. normalizeUrl's doc comment
        // even says "build the ws:// URL from an http/https base" — but
        // the conversion was never written. Latent since the first port;
        // unreachable until v20's persistent link made login succeed.
        let wsBase: String
        if base.hasPrefix("https://") {
            wsBase = "wss://" + base.dropFirst("https://".count)
        } else if base.hasPrefix("http://") {
            wsBase = "ws://" + base.dropFirst("http://".count)
        } else {
            wsBase = base   // already ws/wss or a bare host (never minted upstream)
        }
        let encId = cameraId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cameraId
        let encToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        guard let url = URL(string: wsBase + "/api/v1/cameras/" + encId + "/live/ws?token=" + encToken + "&res=" + res) else {
            SCLog.live.error("\(self.cameraId, privacy: .public) bad ws url (base=\(wsBase, privacy: .public))")
            return
        }
        intentionalClose = false
        lastFrameMs = Self.nowMs()
        // URLSession has no onOpen callback: the reset that Android did in
        // onOpen (frameCount = 0, buffer.reset()) happens here, before the
        // task starts — same effect, one code path, no first-frame race.
        frameCount = 0
        sawInit = false
        tfdtBases = [:]
        buffer.reset()
        loader.reset()
        setState(.connecting)
        startTimersLocked()
        let task = session.webSocketTask(with: url)
        wsTask = task
        task.resume()
        startReceiveLoop(task: task, gen: generation)
    }

    private func retired(_ gen: Int) -> Bool { gen != generation }

    private func scheduleReconnectLocked(gen: Int) {
        let g = gen
        wsQueue.asyncAfter(deadline: .now() + Double(Self.reconnectDelayMs) / 1000.0) { [weak self] in
            guard let self else { return }
            // Generation guard: a reconnect task scheduled by the
            // PREVIOUS socket generation is a no-op when it fires.
            guard self.generation == g, !self.intentionalClose, self.wsTask != nil else { return }
            SCLog.live.info("\(self.cameraId, privacy: .public) live reconnect: socket closed/failed")
            self.reconnectLocked(reason: "socket closed/failed")
        }
    }

    /// Tear down and re-connect: stale bytes are dropped so a re-prepare
    /// can never re-extract the dead stream's tail, the player re-prepares
    /// against the fresh init segment on the wire (addendum 2 — the
    /// Android screen-side PlayerHolder + stop-before-re-prepare block,
    /// absorbed engine-side), and the listener resets status text.
    /// wsQueue.
    private func reconnectLocked(reason: String) {
        generation += 1
        buffer.reset()
        loader.reset()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        starveStaleTicks = 0
        lastStarvEnd = -1.0
        connectLocked()
        // Observability: reconnects are otherwise invisible in SCLive (a
        // re-preparing player looks exactly like a stalled one).
        SCLog.live.info("\(self.cameraId, privacy: .public) live reconnect: \(reason, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.performRePrepare()
            self.listener?.engineDidRestartStream(self)
        }
    }

    /// Player (re-)prepare, MAIN thread only. The whole
    /// PlayerHolder + stop-before-re-prepare story (Android lesson 4):
    /// replaceCurrentItem(nil) is the synchronous STOP that kills the
    /// dying item's in-flight loader requests BEFORE the buffer reset
    /// lands — a re-prepare landing while the player is wedged mid-load
    /// can otherwise stay IDLE forever (2026-12-13).
    private func performRePrepare() {
        player.replaceCurrentItem(with: nil)     // STOP first
        loader.reset()                           // cursor 0, pending retired
        let asset = AVURLAsset(url: streamURL,
                               options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        asset.resourceLoader.setDelegate(loader, queue: loaderQueue)
        let item = AVPlayerItem(asset: asset)
        // preferredForwardBufferDuration is an AVPlayerItem member, NOT an
        // AVPlayer one (LivePlayerFactory's R9 first-build check). The
        // engine replaces currentItem on every re-prepare, so the tuning
        // has to travel with the item or it would be lost each time.
        //
        // 4.0 s, not 1.0 s (2026-12-22): the old value asked AVFoundation
        // to sit HALF a fragment behind the live edge. The tap cuts one
        // ~2 s fragment every ~2 s at media/wall ratio 1.00, so a 1 s
        // forward buffer means the first jittered arrival empties the item
        // and the tile buffers. This is the cushion the web client now
        // holds too (1.8/3.4 s band, tools/live.html), and it is the
        // ceiling LiveLatencyGuard's tiers are cut against: the guard can
        // only protect a cushion the player is allowed to hold. It is a
        // buffer-target hint, not a stall threshold, and
        // automaticallyWaitsToMinimizeStalling stays false, so first frame
        // does not wait for 4 s of data.
        item.preferredForwardBufferDuration = 4.0   // >= two 2 s fragments
        // Diagnostic: a failed item is otherwise invisible (black tile,
        // no SCLive line). Log status + error; observer is tied to the
        // item and invalidated when it is replaced/deallocated.
        statusObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let raw = it.status.rawValue
            let err = it.error as NSError?
            if raw != 0 {
                // domain + code, not just localizedDescription: through v33
                // the device log said `status=2 err=Cannot Open` for at least
                // three different failures (AVFoundationErrorDomain -11800 on
                // a dead item, MediaToolbox -16156 format-reader, -12847
                // FileNotRecognized). The domain/code pair is what separates
                // them.
                let desc: String = err?.localizedDescription ?? "nil"
                let dom: String = err?.domain ?? "nil"
                SCLog.live.info("\(self?.cameraId ?? "?", privacy: .public) item status=\(raw) err=\(desc, privacy: .public) errdom=\(dom, privacy: .public)/\(err?.code ?? 0)")
            }
            guard let self else { return }
            if raw == 1 {
                // readyToPlay: the failure streak is over, and no recovery is
                // in flight for this item any more — clear both so a later
                // failure in this engine's life is handled again.
                self.wsQueue.async {
                    self.itemFailures = 0
                    self.failureRecoveryScheduled = false
                }
            } else if raw == 2 {
                self.scheduleFailureRecovery(item)
            }
        }
        player.replaceCurrentItem(with: item)    // RE-PREPARE vs fresh init
        player.play()
        attachItemDiagnostics(item)
    }

    // MARK: Item diagnostics (v40, main thread)

    /// Observe the item AVFoundation is actually loading, for as long as it
    /// is the player's current item. Deliberately cheap and self-terminating:
    /// a 2 s heartbeat that goes quiet the moment the item has a loaded time
    /// range (telemetry takes the story from there), a hard stop after 2 min
    /// per item, an immediate stop when the item is replaced under us, plus
    /// the three terminal notifications (played-to-end / stalled /
    /// failed-to-play-to-end) that never reached syslog before.
    ///
    /// What the fields buy: `tcs` (timeControlStatus) separates "player
    /// paused" from "player waiting for media" from "player playing";
    /// `ranges`/`bufEnd` say whether the reader ever produced a timeline;
    /// `lkup`/`empty`/`full` say what the buffer states are; `pres` says
    /// whether a presentation exists at all. Together they decide between the
    /// two theories left for a black tile: the reader never produced samples,
    /// or it did and the player refused to start.
    private func attachItemDiagnostics(_ item: AVPlayerItem) {
        stopItemDiagnostics()
        let nc = NotificationCenter.default
        itemDiagTokens.append(nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                            object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            SCLog.live.info("\(self.cameraId, privacy: .public) item NOTIFY did-play-to-end \(self.itemDiagLine(item), privacy: .public)")
        })
        itemDiagTokens.append(nc.addObserver(forName: .AVPlayerItemPlaybackStalled,
                                            object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            SCLog.live.info("\(self.cameraId, privacy: .public) item NOTIFY playback-stalled \(self.itemDiagLine(item), privacy: .public)")
        })
        itemDiagTokens.append(nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                            object: item, queue: .main) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            SCLog.live.info("\(self.cameraId, privacy: .public) item NOTIFY failed-to-play-to-end err=\(err?.domain ?? "nil", privacy: .public)/\(err?.code ?? 0) \(self.itemDiagLine(item), privacy: .public)")
        })

        itemDiagTicks = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self, weak item] in
            guard let self, let item else { return }
            self.itemDiagTick(item)
        }
        itemDiagTimer = timer
        timer.resume()
    }

    private func stopItemDiagnostics() {
        itemDiagTimer?.cancel()
        itemDiagTimer = nil
        for token in itemDiagTokens { NotificationCenter.default.removeObserver(token) }
        itemDiagTokens.removeAll()
    }

    /// One heartbeat tick for the item that is (or was) the player's current
    /// item. Prints the opening trajectory, then only while the item still
    /// has nothing buffered, and never past 2 min per item — a permanently
    /// dead item must not fill syslog forever, and 7 tiles every 2 s is
    /// already about as much as one build should spend on one question.
    private func itemDiagTick(_ item: AVPlayerItem) {
        guard player.currentItem === item else { stopItemDiagnostics(); return }
        itemDiagTicks += 1
        let hasMedia = bufferedEnd(of: player) != nil
        if itemDiagTicks > 3 && hasMedia { return }
        let last = itemDiagTicks >= 60
        SCLog.live.info("\(self.cameraId, privacy: .public) item diag#\(self.itemDiagTicks) \(self.itemDiagLine(item), privacy: .public)")
        if !hasMedia {
            // Nothing buffered while the wire keeps delivering: the only
            // thing that explains it is which request the reader is sitting
            // on and how much of it the loader has answered.
            let tick = itemDiagTicks
            loader.sampleDiagnostics { [weak self] d in
                guard let self else { return }
                let pend = d.hasPending
                    ? "\(d.pendingDelivered)/\(d.pendingLength)\(d.pendingIsProbe ? " probe" : "")"
                    : "none"
                SCLog.live.info("\(self.cameraId, privacy: .public) loader diag#\(tick) pend=\(pend, privacy: .public) cursor=\(d.servedBytes) serves=\(d.serves) renewals=\(d.renewals) gen=\(d.generation)")
            }
        }
        if last { stopItemDiagnostics() }
    }

    /// AVFoundation's own account of the item, as one plain String. It is
    /// built as a String (not inline in the log literal) so the same line can
    /// serve the heartbeat and all three terminal notifications; every field
    /// is then logged `privacy: .public` by the caller, because `os_log` marks
    /// interpolated Swift strings private by default and a `<private>` field
    /// is a field that was never logged (v34 lesson).
    private func itemDiagLine(_ item: AVPlayerItem) -> String {
        let err = item.error as NSError?
        let errDesc = err.map { "\($0.domain)/\($0.code)" } ?? "nil"
        let ranges = (item.loadedTimeRanges as? [NSValue])?.count ?? 0
        let bufDesc = bufferedEnd(of: player).map { String(format: "%.2fs", $0) } ?? "nil"
        var posDesc = "nil"
        if player.currentItem === item {
            let p = CMTimeGetSeconds(player.currentTime())
            if !p.isNaN, p >= 0 { posDesc = String(format: "%.2fs", p) }
        }
        let dur = CMTimeGetSeconds(item.duration)
        let durDesc = dur.isNaN ? "nan" : String(format: "%.2fs", dur)
        let ps = item.presentationSize
        return "tcs=\(player.timeControlStatus.rawValue) rate=\(String(format: "%.2f", player.rate)) "
            + "st=\(item.status.rawValue) err=\(errDesc) pos=\(posDesc) bufEnd=\(bufDesc) "
            + "ranges=\(ranges) lkup=\(item.isPlaybackLikelyToKeepUp ? 1 : 0) "
            + "empty=\(item.isPlaybackBufferEmpty ? 1 : 0) full=\(item.isPlaybackBufferFull ? 1 : 0) "
            + "dur=\(durDesc) pres=\(Int(ps.width))x\(Int(ps.height)) backlogKB=\(buffer.available() / 1024)"
    }

    /// v34 (2026-12-22): a failed AVPlayerItem is TERMINAL — it renders
    /// nothing, forever, no matter how healthy the wire stays. Until now the
    /// only thing that could replace it was the starvation watchdog, which
    /// gates on backlog > 512 KB; a dead reader that keeps draining
    /// FragmentBuffer holds the backlog near zero, so the tile stayed black
    /// while WS frames and telemetry kept moving — exactly the "attached,
    /// frames arriving, no picture" state a device run reports. v32's device
    /// log (tools/ios_evidence/v32run.log) has 310 `item status` lines,
    /// including `status=2 err=Cannot Open` and `status=2 err=The operation
    /// could not be completed`, with no recovery path attached to any of
    /// them.
    ///
    /// Recovery ladder, deliberately bounded so a permanently-bad stream
    /// cannot storm: re-prepare against the current init with 2/4/8…30 s
    /// backoff, and after `failureReconnectThreshold` consecutive failures
    /// escalate to a full reconnect (fresh socket → the hub replays a fresh
    /// init segment), which is what a bad or mismatched init needs anyway.
    ///
    /// Known trade-off, identical to the existing starvation/reconnect paths:
    /// the re-prepare calls `player.play()`, so a detail screen the user
    /// paused resumes when its item dies. Pause state is owned by the screens
    /// (CameraDetailScreen toggles `player.pause()` directly), not the engine.
    ///
    /// KVO fires on main; the decision lands on wsQueue where the socket
    /// state lives, and the delayed re-prepare returns to main.
    private func scheduleFailureRecovery(_ item: AVPlayerItem) {
        wsQueue.async { [weak self] in
            guard let self else { return }
            guard !self.intentionalClose, self.wsTask != nil,
                  !self.failureRecoveryScheduled else { return }
            self.failureRecoveryScheduled = true
            self.itemFailures += 1
            let n = self.itemFailures
            if n >= Self.failureReconnectThreshold {
                self.itemFailures = 0
                self.failureRecoveryScheduled = false
                SCLog.live.info("\(self.cameraId, privacy: .public) item failed \(n)x in a row: reconnect for a fresh init segment")
                self.reconnectLocked(reason: "item failed \(n)x in a row")
                return
            }
            let delay = min(pow(2.0, Double(n)), 30.0)
            SCLog.live.info("\(self.cameraId, privacy: .public) item failed: re-prepare in \(String(format: "%.0f", delay), privacy: .public)s (failure #\(n))")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let replaced = self.player.currentItem !== item
                // Release the in-flight flag on BOTH paths. Leaving it set when
                // the item turned out to be replaced under us (a starvation
                // re-prepare or a mid-stream restart got there first) would
                // disable failure recovery for the rest of this engine's life,
                // which is the opposite of what the ladder is for.
                self.wsQueue.async { self.failureRecoveryScheduled = false }
                guard !replaced else {
                    SCLog.live.info("\(self.cameraId, privacy: .public) failure recovery: item already replaced, nothing to do")
                    return
                }
                self.performRePrepare()
            }
        }
    }

    // MARK: Receive loop (wsQueue)

    private func startReceiveLoop(task: URLSessionWebSocketTask, gen: Int) {
        task.receive(completionHandler: { [weak self] result in
            guard let self else { return }
            self.wsQueue.async {
                switch result {
                case .failure(let error):
                    self.onReceiveFailure(task: task, gen: gen, error: error)
                case .success(let message):
                    // Retired-socket guard: reconnect()/disconnect() bump
                    // the generation before closing, so callbacks from a
                    // superseded socket are ignored ENTIRELY -- no buffer
                    // writes, no notifications, and above all no reconnect
                    // scheduling. Without this the old socket's failure
                    // fires after reconnect() already installed the
                    // replacement and schedules a reconnect that kills the
                    // healthy new socket: a self-feeding 3 s storm
                    // (2026-12-14: frontdoor x95, range x53, shopbackyard
                    // x54, shopcam x47 -- every tile black and re-attaching
                    // forever off a single tap-rebuild init).
                    switch message {
                    case .string(let text):
                        if !self.retired(gen) { self.handleText(text) }
                    case .data(let data):
                        if !self.retired(gen) { self.handleData(data) }
                    // No .ping/.pong case here: URLSessionWebSocketTask.Message
                    // has exactly .string and .data. The task answers protocol
                    // pings itself and never surfaces them as messages.
                    @unknown default:
                        break
                    }
                    if !self.retired(gen) {
                        self.startReceiveLoop(task: task, gen: gen)
                    }
                }
            }
        })
    }

    /// Terminal receive completion: socket closed by the peer or failed.
    /// Merges Android's onClosing + onFailure into the one branch
    /// URLSessionWebSocketTask offers (a remote close surfaces as a
    /// failed receive once the task transitions to closing/completed).
    private func onReceiveFailure(task: URLSessionWebSocketTask, gen: Int, error: Error) {
        guard !retired(gen) else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? -1
        SCLog.live.info("\(self.cameraId, privacy: .public) ws receive error (HTTP \(status)): \(error.localizedDescription, privacy: .public)")
        // Echo the close (Android onClosing: w.close(1000, null)).
        task.cancel(with: .normalClosure, reason: nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.listener?.engineDidDisconnect(self)
        }
        // A 401 on the handshake means the token is dead: reconnecting
        // every 3 s would spin forever. The grid routes to ConnectScreen
        // via its REST call; the detail screen just shows "disconnected".
        if status == 401 {
            SCLog.live.info("\(self.cameraId, privacy: .public) ws handshake 401: token dead, no reconnect")
            // Kill the timers: with zero frames ever delivered, the stall
            // watchdog fired "no binary for ~40000ms" 40 s later and
            // reconnect()ed straight back into the dead-token handshake,
            // looping forever (v28 run 2: 401 cycle every ~40 s for 26 min,
            // the "no reconnect" rule silently defeated). The listener owns
            // the bounce now — engineDidFailAuth below.
            stopTimersLocked()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.listener?.engineDidFailAuth(self)
            }
            return
        }
        if !intentionalClose {
            scheduleReconnectLocked(gen: gen)
        }
    }

    // MARK: Frame handling (wsQueue)

    private func handleData(_ data: Data) {
        lastFrameMs = Self.nowMs()
        frameCount += 1
        if frameCount == 1 { setState(.running) }
        // Box type = bytes 4..8 (the ISO-BMFF box header's type field).
        let box: String
        if data.count >= 8 {
            box = String(decoding: data.subdata(in: 4..<8), as: UTF8.self)
        } else {
            box = "?"
        }
        if frameCount <= 6 || frameCount % 30 == 0 {
            SCLog.live.info("\(self.cameraId, privacy: .public) ws frame#\(self.frameCount) \(data.count)B box=\(box, privacy: .public)")
        }
        // Mid-stream ftyp = the capture session restarted (tap rebuild
        // after a grace-window teardown, epoch bump): the hub's protocol
        // contract says viewers must reset their buffer on it. Browsers
        // reset the SourceBuffer; without the equivalent here, the
        // extractor pairs the OLD moov with the NEW tap's fragments --
        // phantom timeline (observed 2026-12-13: 488 s of bufferedPosition
        // on a zero-sample stream), the latency guard seeks into the hole,
        // and the tile buffers forever.
        //
        // Why a full reconnect instead of an in-place reset: the dying
        // item's loader requests are still in flight, so a fresh init
        // written in place can be eaten by the OLD reader while the new
        // item opens against bare fragments. A new socket makes the server
        // re-subscribe (init replay) and the reset wipes any in-flight
        // tail before the fresh stream starts (D10).
        //
        // v27: the gate is sawInit, NOT frameCount > 1. The hub's init
        // replay races its own fragment writer, so a fresh connection's
        // init lands at frame #3+ (after pre-init garbage) — with the old
        // gate the FIRST connection's init was misread as a mid-stream
        // restart and every connection reconnect-looped into the same
        // garbage head.
        let now = Self.nowMs()
        if box == "ftyp" && sawInit && now - lastRestartMs > Self.restartCooldownMs {
            lastRestartMs = now
            SCLog.live.info("\(self.cameraId, privacy: .public) mid-stream init: stream restart (#\(self.frameCount))")
            // v32 (2026-12-21, v31run.log): restart IN PLACE on the SAME
            // socket instead of a full WS reconnect. The full reconnect
            // cancelled the subscription (hub unsubscribe → streaming
            // flap → tap keepalive churn) and paid a fresh handshake +
            // init replay on every source drop — the cameras drop RTSP
            // every ~35 s, so tiles flashed constantly. Here the
            // triggering init becomes byte 0 of a fresh buffer: reset
            // buffer/loader/tfdt bases on wsQueue, then STOP the dying
            // item and re-prepare against THIS init on main. sawInit
            // stays true — the fall-through below writes this frame.
            buffer.reset()
            loader.reset()
            tfdtBases = [:]
            starveStaleTicks = 0
            lastStarvEnd = -1.0
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.performRePrepare()
                self.listener?.engineDidRestartStream(self)
            }
        }
        // v27 (2026-12-17, black tile + -16156 after ~80 s): drop frames
        // until the first init segment — browser parity (live.html drops
        // until a SourceBuffer exists). The wire provably starts
        // [moof+mdat][mfra][ftyp+moov]... on every fresh connection
        // (ws-live-probe captures v26/v27, backdoor): written to byte zero
        // they put a moof with no moov — and an mfra, the file-END marker —
        // at the head of the loader's byte stream, the MOV reader opens on
        // garbage, never finds a track, and the item dies with
        // kFigFormatReaderError -16156 once the reader gives up. Skipping
        // whole frames is lossless for the byte stream: every WS frame
        // carries whole top-level boxes, so the box sequence the reader
        // walks simply starts at ftyp.
        if !sawInit {
            guard box == "ftyp" else {
                SCLog.live.info("\(self.cameraId, privacy: .public) dropped pre-init frame#\(self.frameCount) \(data.count)B box=\(box, privacy: .public)")
                return
            }
            sawInit = true
        } else if box == "mfra" {
            // mfra is the MOVIE-END random-access index; mid-stream it would
            // truncate the reader's view of everything after it.
            SCLog.live.info("\(self.cameraId, privacy: .public) dropped mid-stream mfra (#\(self.frameCount))")
            return
        }
        // v28: rewrite the frame's tfdt timestamps onto a 0-based,
        // per-track timeline BEFORE the buffer (see normalizeTfdt for why
        // the epoch timeline kills the item on iOS).
        var payload = data
        if box == "moof" {
            payload = normalizeTfdt(data)
        }
        buffer.write(payload)
        loader.feed()
    }

    // MARK: Timeline normalization (wsQueue)

    // ISO-BMFF type fields as big-endian u32 words ("moof" etc.).
    // Referenced via the explicit class name: 'Self' is covariant and
    // can't appear in a stored-property initializer.
    private static let moofType = LiveStreamImpl.fourCC("moof")
    private static let trafType = LiveStreamImpl.fourCC("traf")
    private static let tfhdType = LiveStreamImpl.fourCC("tfhd")
    private static let tfdtType = LiveStreamImpl.fourCC("tfdt")

    private static func fourCC(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for b in s.utf8.prefix(4) { v = (v << 8) | UInt32(b) }
        return v
    }

    // Byte-wise big-endian accessors/stores: box fields are not guaranteed
    // 4-aligned, and UnsafeRawPointer.load would trap on misalignment.
    private static func beU32(_ b: UnsafeMutablePointer<UInt8>, _ off: Int) -> UInt32 {
        (UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16)
            | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3])
    }
    private static func beU64(_ b: UnsafeMutablePointer<UInt8>, _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(b[off + i]) }
        return v
    }
    private static func beStore32(_ b: UnsafeMutablePointer<UInt8>, _ off: Int, _ v: UInt32) {
        for i in 0..<4 { b[off + i] = UInt8(truncatingIfNeeded: v >> (8 * (3 - i))) }
    }
    private static func beStore64(_ b: UnsafeMutablePointer<UInt8>, _ off: Int, _ v: UInt64) {
        for i in 0..<8 { b[off + i] = UInt8(truncatingIfNeeded: v >> (8 * (7 - i))) }
    }

    /// v28 (2026-12-19, "still blank" with a clean-init wire): rewrite
    /// every moof's tfdt baseMediaDecodeTime to a 0-based, per-track
    /// timeline. The wire's sample times ride ABSOLUTE EPOCHS (range's
    /// camera RTP clock ~25 h, backdoor's transcoder uptime ~7 h, in
    /// video-timescale ticks). With v27 the reader opens on a clean init
    /// and parses fragments fine — until AVPlayer, which starts at t=0
    /// while the asset's first sample sits at t₀ ≈ hours, performs its
    /// implicit seek to t₀. The fragmented-MP4 reader has no mfra index
    /// and no duration (mvhd duration=0), so its media-time → byte
    /// mapping degenerates to the IDENTITY: it cancels the sequential
    /// read and asks the loader for a byte range AT THE TICK VALUE
    /// (on-device 2026-12-19 16:07:46, backdoor: serve 2.5 MB → cancel →
    /// `off=382795776 len=1764687871 toEnd=true`; 382795776 = 24921.6 s
    /// × 15360 exactly; range the same shape at 1381892096 = 89966.9 s
    /// × 15360). The buffer can never fill a 383 MB gap, the request
    /// times out, the item fails → black tile. MSE/ExoPlayer never do
    /// this byte math (they snap to the first buffered sample), which is
    /// why only iOS breaks.
    ///
    /// Subtracting each track's FIRST tfdt of the connection makes t₀=0:
    /// the player starts at the first sample, no epoch-scale seek exists,
    /// and the latency guard / telemetry / loadedTimeRanges all see a
    /// sane small timeline. Runs on the wsQueue per moof frame, BEFORE
    /// the buffer, so the loader keeps serving pure bytes; the init
    /// segment passes through untouched. Every WS frame carries whole
    /// top-level boxes, so rewriting inside the frame is lossless.
    /// Defensive: any size/type inconsistency aborts the walk and the
    /// frame is written through UNCHANGED (worst case = pre-v28).
    private func normalizeTfdt(_ frame: Data) -> Data {
        var out = frame
        out.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let p = raw.baseAddress, raw.count >= 8 else { return }
            let bytes = p.assumingMemoryBound(to: UInt8.self)
            let n = raw.count
            var off = 0
            while off + 8 <= n {
                let size = Int(Self.beU32(bytes, off))
                guard size >= 8, off + size <= n else { return }
                if Self.beU32(bytes, off + 4) == Self.moofType {
                    // moof( mfhd, traf( tfhd, tfdt, trun… ) ) — walk every
                    // traf: multi-track streams (range = H.264+pcmu) carry
                    // one traf per track, each on its own epoch.
                    var c = off + 8
                    let moofEnd = off + size
                    while c + 8 <= moofEnd {
                        let cs = Int(Self.beU32(bytes, c))
                        guard cs >= 8, c + cs <= moofEnd else { return }
                        if Self.beU32(bytes, c + 4) == Self.trafType {
                            normalizeTraf(bytes: bytes, at: c + 8, end: c + cs, cameraId: cameraId)
                        }
                        c += cs
                    }
                }
                off += size
            }
        }
        return out
    }

    /// traf( tfhd, tfdt, … ) walker: capture the track's epoch base at the
    /// connection's first tfdt and rewrite every tfdt to (tfdt − base).
    private func normalizeTraf(bytes: UnsafeMutablePointer<UInt8>, at start: Int, end: Int, cameraId: String) {
        var t = start
        var track: UInt32 = 0
        while t + 8 <= end {
            let ts = Int(Self.beU32(bytes, t))
            guard ts >= 8, t + ts <= end else { return }
            let tt = Self.beU32(bytes, t + 4)
            if tt == Self.tfhdType && ts >= 12 {
                track = Self.beU32(bytes, t + 12)
            } else if tt == Self.tfdtType && track != 0 {
                let version = bytes[t + 8]
                if version == 1 && ts >= 20 {
                    let rawT = Self.beU64(bytes, t + 12)
                    let base: UInt64
                    if let b = self.tfdtBases[track] {
                        base = b
                    } else {
                        self.tfdtBases[track] = rawT
                        base = rawT
                        SCLog.live.info("\(cameraId, privacy: .public) tfdt normalized: track=\(track) epoch base=\(rawT) ticks → 0-based timeline")
                    }
                    Self.beStore64(bytes, t + 12, rawT >= base ? rawT - base : 0)
                } else if version == 0 && ts >= 16 {
                    let rawT = Self.beU32(bytes, t + 12)
                    let base: UInt32
                    if let b = self.tfdtBases[track] {
                        base = UInt32(truncatingIfNeeded: b)
                    } else {
                        self.tfdtBases[track] = UInt64(rawT)
                        base = rawT
                        SCLog.live.info("\(cameraId, privacy: .public) tfdt normalized: track=\(track) epoch base=\(rawT) ticks → 0-based timeline")
                    }
                    Self.beStore32(bytes, t + 12, rawT >= base ? rawT - base : 0)
                }
            }
            t += ts
        }
    }

    private func handleText(_ text: String) {
        guard let j = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let type = j["type"] as? String else { return }
        switch type {
        case "hello":
            let w = j["width"] as? Int ?? 0
            let h = j["height"] as? Int ?? 0
            let codec = j["codec"] as? String ?? ""
            let transcoded = j["transcoded"] as? Bool ?? false
            DispatchQueue.main.async { [weak self] in
                guard let self, let l = self.listener else { return }
                l.engine(self, didHello: w, h: h, codec: codec, transcoded: transcoded)
            }
        case "motion":
            let active = (j["state"] as? String ?? "") != "end"
            let score = j["score"] as? Double ?? 0.0
            DispatchQueue.main.async { [weak self] in
                guard let self, let l = self.listener else { return }
                l.engine(self, didMotion: active, score: score)
            }
        case "log":
            let camId = j["camera_id"] as? String ?? cameraId
            let msg = (j["msg"] as? String) ?? (j["event"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self, let l = self.listener else { return }
                l.engine(self, didLog: camId, msg: msg)
            }
        case "offline":
            DispatchQueue.main.async { [weak self] in
                guard let self, let l = self.listener else { return }
                self.setState(.offline)
                l.engineDidGoOffline(self)
            }
        case "capture":
            let state = j["state"] as? String ?? ""
            let kind = j["kind"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self, let l = self.listener else { return }
                l.engine(self, didCapture: state, kind: kind)
            }
        default:
            break
        }
    }

    // MARK: Timers (wsQueue)

    private func startTimersLocked() {
        guard watchdogTimer == nil else { return }
        let wd = DispatchSource.makeTimerSource(queue: wsQueue)
        wd.schedule(deadline: .now() + Double(Self.watchdogPeriodMs) / 1000.0,
                    repeating: Double(Self.watchdogPeriodMs) / 1000.0)
        wd.setEventHandler { [weak self] in self?.watchdogTick() }
        watchdogTimer = wd
        wd.resume()

        // OkHttpClient(pingInterval 30 s) counterpart: URLSession has no
        // built-in ping interval (it pongs the SERVER's pings but sends
        // none), so we self-send every 25 s — server pongs, and the
        // exchange keeps NAT/middleboxes honest.
        let ping = DispatchSource.makeTimerSource(queue: wsQueue)
        ping.schedule(deadline: .now() + Double(Self.pingPeriodMs) / 1000.0,
                      repeating: Double(Self.pingPeriodMs) / 1000.0)
        ping.setEventHandler { [weak self] in
            guard let self, let task = self.wsTask else { return }
            task.sendPing { _ in }   // pong or failure: either is fine
        }
        pingTimer = ping
        ping.resume()
    }

    private func stopTimersLocked() {
        watchdogTimer?.cancel(); watchdogTimer = nil
        pingTimer?.cancel(); pingTimer = nil
        // v40: the item heartbeat lives on main and belongs to the socket's
        // life, not the player's — a disconnected engine must not keep
        // printing diagnostics for an item nobody is watching any more.
        DispatchQueue.main.async { [weak self] in self?.stopItemDiagnostics() }
    }

    private func watchdogTick() {
        // 10 s period; reconnect when the wire has been quiet > 30 s
        // while a socket exists (Android: ws != null check).
        guard wsTask != nil else { return }
        let quiet = Self.nowMs() - lastFrameMs
        if quiet > Self.stallReconnectMs {
            self.reconnectLocked(reason: "no binary for \(quiet)ms")
            return
        }
        starvationCheck()
    }

    /// §2.7 buffer-starvation watchdog (iOS-specific: wire healthy,
    /// buffer filling, rate > 0, but AVPlayer not pulling — the iOS
    /// analogue of the Exynos decoder starvation class). Player getters
    /// are read on MAIN (§4.3), the verdict lands back on wsQueue.
    /// Memory pass 2026-12-17: the verdict is now TWO-TIERED — the
    /// original 3-tick window when playing, an 18-tick (3 min) window
    /// when rate == 0 (a paused detail screen, or a wedged item with the
    /// socket still streaming); before that the rate > 0 gate meant a
    /// paused buffer grew unbounded at line rate with nothing to reclaim.
    private func starvationCheck() {
        let backlog = buffer.available()
        guard backlog > Self.starvationBacklogBytes else {
            starveStaleTicks = 0
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let rate = self.player.rate
            let end = bufferedEnd(of: self.player) ?? -1.0
            self.wsQueue.async {
                if end > self.lastStarvEnd + 0.001 {
                    self.starveStaleTicks = 0
                    self.lastStarvEnd = end
                } else {
                    self.starveStaleTicks += 1
                }
                // Two tiers (memory pass 2026-12-17): PLAYING+starved keeps
                // the original 3-tick verdict; PAUSED (rate == 0) waits 18
                // ticks so a deliberate pause survives, and the re-prepare
                // returns the view to the live edge either way.
                let needed = rate > 0 ? 3 : Self.pausedStarveTicks
                guard self.starveStaleTicks >= needed else { return }
                SCLog.live.info("\(self.cameraId, privacy: .public) starvation re-prepare (backlog \(backlog / 1024)KB)")
                self.starveStaleTicks = 0
                DispatchQueue.main.async { self.performRePrepare() }
            }
        }
    }
}