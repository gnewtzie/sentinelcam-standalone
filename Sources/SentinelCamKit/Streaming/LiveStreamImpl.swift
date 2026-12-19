import AVFoundation
import Foundation
import UIKit
import os

// MARK: - LiveStreamImpl (port of LiveStream.kt + WsDataSource/LivePlayer glue)
//
// Live fMP4-over-WebSocket stream client: URLSessionWebSocketTask to
// {base}/api/v1/cameras/{id}/live/ws?token=&res=1080, JSON control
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
        item.preferredForwardBufferDuration = 1.0   // ≈ one fragment
        // Diagnostic: a failed item is otherwise invisible (black tile,
        // no SCLive line). Log status + error; observer is tied to the
        // item and invalidated when it is replaced/deallocated.
        statusObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let raw = it.status.rawValue
            if raw != 0 {
                SCLog.live.info("\(self?.cameraId ?? "?", privacy: .public) item status=\(raw) err=\((it.error?.localizedDescription ?? "nil"), privacy: .public)")
            }
        }
        player.replaceCurrentItem(with: item)    // RE-PREPARE vs fresh init
        player.play()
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
        let now = Self.nowMs()
        if frameCount > 1 && box == "ftyp" && now - lastRestartMs > Self.restartCooldownMs {
            lastRestartMs = now
            SCLog.live.info("\(self.cameraId, privacy: .public) mid-stream init: stream restart (#\(self.frameCount))")
            self.reconnectLocked(reason: "mid-stream init segment")
            return  // the fresh connection re-delivers the init
        }
        buffer.write(data)
        loader.feed()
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