import UIKit
import AVFoundation

// MARK: - LiveScreen (mirrors ui/screens/LiveScreen.kt)
//
// Adaptive camera grid (min tile 320 pt, 8 pt spacing) with a top bar
// (Live title, Events + Logout actions), loading spinner / error states,
// the 60 s refresh loop, filterLive (managed-only), and per-camera
// engines built through the injected LiveStreamEngineFactory.
//
// ENGINE LIFECYCLE (the hard part):
//  - One engine per ONLINE camera, created by the factory (muted: true —
//    7 tiles x audio decoders is chaos; the detail screen is the unmuted
//    one). Offline cameras get NO engine: "an ExoPlayer here is a black
//    rectangle stuck buffering forever (driveway2, 2026-12-13)" — they
//    show the offline placeholder, and the 60 s refresh flips the tile
//    back to a player when the camera returns.
//  - The 60 s refresh diffs by `CameraInfo.streamKey` (id|online|codec):
//    Compose kept equal CameraInfo values on the same grid key so
//    unchanged tiles were not recomposed and STREAMS WERE NOT RECONNECTED.
//    Equal key → keep the engine and just re-render; changed/disappeared
//    → disconnect + rebuild.
//  - viewWillAppear/viewDidDisappear mirror Compose's LaunchedEffect +
//    DisposableEffect lifetimes: entering the screen (re)connects the
//    online engines and starts the refresh loop; leaving it (push detail/
//    events) cancels the loop and disconnects every engine, exactly as
//    NavHost dropping the "live" composition did. `connect()` after
//    `disconnect()` re-establishes (contract: Streaming/LiveStreamEngine.swift).
//  - Per-camera UI state (status text, motion dot, capture border) lives
//    in dictionaries keyed by camera id — the Compose `remember {}` inside
//    the tile survived recomposition, so status must survive cell reuse
//    and grid reloads too.
//
// res=360 NOTE (was 1080, carried from LiveScreen.kt until 2026-12-23): grid
// tiles ask for the hub's SMALL main-channel rung (LiveResAsk.grid).
//  - The hub builds ONE tap per camera for the largest ask among that camera's
//    viewers, and every change re-inits the tap for every viewer on it. Seven
//    tiles pinned at 1080 meant the web grid re-joined seven times every time
//    this screen came up — and seven more times when it went away.
//  - v13 measured the 1080 ask at ~3x the battery drain of 360.
// The sub-stream is still NOT the answer: its fragments are cut without clean
// IDR boundaries — "Error constructing the frame RPS" — and the hardware HEVC
// decoder starves after ~11 frames (2026-12-13, PLAN §17). 360 here is the
// main-channel transcode, not the sub feed.

public final class LiveScreenViewController: UIViewController {

    private let serverUrl: String
    private let token: String
    private let api: ApiClientProtocol
    private let engineFactory: LiveStreamEngineFactory?
    private let onCameraClick: (String) -> Void
    private let onEventsClick: () -> Void
    private let onLogout: () -> Void
    private let onAuthExpired: () -> Void

    private var cameras: [CameraInfo] = []
    private var loading = true
    private var hasLoaded = false
    private var errorText: String?
    private var refreshTask: Task<Void, Never>?
    /// One-shot guard: the first engine to observe the 401 handshake bounces
    /// to Connect; the rest (one per tile) must not stack duplicate swaps.
    private var didAuthBounce = false

    /// Per-camera UI state — the tile's `remember { mutableStateOf(...) }`
    /// block, hoisted so it survives cell reuse and 60 s reloads.
    private var statusByCamera: [String: String] = [:]
    private var motionByCamera: [String: Bool] = [:]
    private var capturingByCamera: [String: Bool] = [:]

    /// Engine registry. `keyByCamera` records the streamKey an engine was
    /// built for, so the refresh diff can reuse vs. rebuild.
    private var engineByCamera: [String: LiveStreamEngine] = [:]
    private var keyByCamera: [String: String] = [:]
    private var cameraByEngineID: [ObjectIdentifier: String] = [:]

    private let header = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private lazy var collectionView: UICollectionView = {
        let cv = UICollectionView(
            frame: .zero, collectionViewLayout: CameraGridLayout())
        cv.backgroundColor = .clear
        cv.alwaysBounceVertical = true
        cv.register(CameraTileCell.self, forCellWithReuseIdentifier: CameraTileCell.reuseID)
        cv.translatesAutoresizingMaskIntoConstraints = false
        cv.isHidden = true
        return cv
    }()

    public init(serverUrl: String, token: String, api: ApiClientProtocol,
                engineFactory: LiveStreamEngineFactory?,
                onCameraClick: @escaping (String) -> Void,
                onEventsClick: @escaping () -> Void,
                onLogout: @escaping () -> Void,
                onAuthExpired: @escaping () -> Void) {
        self.serverUrl = serverUrl
        self.token = token
        self.api = api
        self.engineFactory = engineFactory
        self.onCameraClick = onCameraClick
        self.onEventsClick = onEventsClick
        self.onLogout = onLogout
        self.onAuthExpired = onAuthExpired
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = SentinelTheme.background
        buildUI()
        collectionView.dataSource = self
        collectionView.delegate = self
    }
    // MARK: - UI construction

    private func buildUI() {
        // Top bar: Live title + Events/Logout actions (Scaffold topBar).
        header.translatesAutoresizingMaskIntoConstraints = false
        header.backgroundColor = SentinelTheme.background
        view.addSubview(header)

        let title = UILabel()
        title.text = "Live"
        title.font = SentinelTheme.topBarTitle
        title.textColor = SentinelTheme.onBackground
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        let eventsButton = makeBarButton("Events")
        eventsButton.addTarget(self, action: #selector(eventsTapped), for: .touchUpInside)
        let logoutButton = makeBarButton("Logout")
        logoutButton.addTarget(self, action: #selector(logoutTapped), for: .touchUpInside)
        header.addSubview(eventsButton)
        header.addSubview(logoutButton)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 52),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            logoutButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            logoutButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            eventsButton.trailingAnchor.constraint(equalTo: logoutButton.leadingAnchor, constant: -20),
            eventsButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        errorLabel.font = SentinelTheme.body
        errorLabel.textColor = SentinelTheme.onBackground
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)

        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            errorLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
            collectionView.topAnchor.constraint(equalTo: header.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func makeBarButton(_ title: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = SentinelTheme.body
        b.setTitleColor(SentinelTheme.primary, for: .normal)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    @objc private func eventsTapped() { onEventsClick() }
    @objc private func logoutTapped() { onLogout() }

    // MARK: - Appearance lifecycle (LaunchedEffect/DisposableEffect parity)

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
        if hasLoaded {
            // Re-appeared after a push: engines were torn down on
            // disappear (NavHost disposed the composition) — rebuild them
            // against the (possibly stale) camera list; the refresh loop
            // will correct it within 60 s.
            syncEngines()
            startRefreshLoop()
        } else {
            loadInitial()
        }
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        refreshTask?.cancel()
        refreshTask = nil
        disconnectAllEngines()
    }
    // MARK: - Data load + 60 s refresh

    /// LaunchedEffect(Unit): first fetch, spinner, then the infinite
    /// 60 s refresh loop. AuthExpired at ANY point routes back to
    /// ConnectScreen with a notice — the 2026-12-13 lesson: the 401 error
    /// body went straight into JSONArray() and the org.json parse message
    /// became the UI.
    private func loadInitial() {
        loading = true
        didAuthBounce = false
        errorLabel.isHidden = true
        collectionView.isHidden = true
        spinner.startAnimating()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.cameras = try await self.api.cameras(
                    serverUrl: self.serverUrl, token: self.token).filterLive()
            } catch let e as ApiError where Self.isAuthExpired(e) {
                self.loading = false
                self.spinner.stopAnimating()
                self.onAuthExpired()
                return
            } catch {
                self.errorText = error.localizedDescription
                self.errorLabel.text = self.errorText
                self.errorLabel.isHidden = false
            }
            self.loading = false
            self.hasLoaded = true
            self.spinner.stopAnimating()
            self.errorLabel.isHidden = self.errorText == nil
            self.collectionView.isHidden = self.errorText != nil
            self.syncEngines()
            self.startRefreshLoop()
        }
    }

    private func startRefreshLoop() {
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Keep the online flag fresh so a tile can flip between
                // player and offline placeholder without a screen reload.
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self else { return }
                do {
                    self.cameras = try await self.api.cameras(
                        serverUrl: self.serverUrl, token: self.token).filterLive()
                    self.syncEngines()   // diff: equal keys keep engines
                } catch let e as ApiError where Self.isAuthExpired(e) {
                    self.onAuthExpired()
                    return
                } catch {
                    // Transient refresh failure: keep the old grid.
                }
            }
        }
    }

    private static func isAuthExpired(_ e: ApiError) -> Bool {
        if case .authExpired = e { return true }
        return false
    }

    // MARK: - Engine sync (the diff)

    /// Reconcile engines against `cameras`. Equal streamKey (id|online|
    /// codec) → REUSE the engine (streams must not reconnect on a plain
    /// refresh). New/changed/online-flipped → disconnect + rebuild. Gone
    /// or offline → disconnect + drop.
    private func syncEngines() {
        var liveIDs = Set<String>()
        for cam in cameras where cam.online {
            liveIDs.insert(cam.id)
            // (No `if let existing = …` binding: the engine is only tested
            // for presence, never used, and the unused binding was a
            // Swift-Playgrounds issue-navigator warning.)
            if engineByCamera[cam.id] != nil,
               keyByCamera[cam.id] == cam.streamKey {
                continue   // unchanged: engine + player layer stay attached
            }
            if let old = engineByCamera[cam.id] {
                cameraByEngineID[ObjectIdentifier(old)] = nil
                old.disconnect()
                engineByCamera[cam.id] = nil
                detachPlayerIfAttached(for: cam.id)
            }
            let factory = engineFactory
            // muted: true (7 overlapping audio decoders = chaos), res: the
            // small rung — see the res=360 NOTE above.
            let engine: LiveStreamEngine = factory.map {
                $0(serverUrl, cam.id, token, true, LiveResAsk.grid)
            } ?? UnavailableLiveStreamEngine()
            engine.listener = self
            cameraByEngineID[ObjectIdentifier(engine)] = cam.id
            engineByCamera[cam.id] = engine
            keyByCamera[cam.id] = cam.streamKey
            if statusByCamera[cam.id] == nil {
                statusByCamera[cam.id] = "connecting…"
            }
            engine.connect()
        }
        // Cameras that vanished or flipped offline: tear their engines down.
        for (id, engine) in engineByCamera where !liveIDs.contains(id) {
            cameraByEngineID[ObjectIdentifier(engine)] = nil
            engine.disconnect()
            engineByCamera[id] = nil
            keyByCamera[id] = nil
            detachPlayerIfAttached(for: id)
        }
        collectionView.reloadData()
    }

    private func disconnectAllEngines() {
        for (_, engine) in engineByCamera { engine.disconnect() }
        engineByCamera.removeAll()
        keyByCamera.removeAll()
        cameraByEngineID.removeAll()
    }

    private func detachPlayerIfAttached(for cameraId: String) {
        for cell in collectionView.visibleCells {
            guard let tile = cell as? CameraTileCell,
                  tile.attachedCameraID == cameraId else { continue }
            tile.detachPlayer()
        }
    }

    // MARK: - LiveStreamListener (all callbacks are main-thread; §4.2 add. 1)

    private func cameraID(for engine: LiveStreamEngine) -> String? {
        cameraByEngineID[ObjectIdentifier(engine)]
    }

    /// Push updated chrome into the visible cell for `cameraId`, if any.
    private func updateVisibleCell(for cameraId: String) {
        guard let idx = cameras.firstIndex(where: { $0.id == cameraId }),
              let cell = collectionView.cellForItem(
                  at: IndexPath(item: idx, section: 0)) as? CameraTileCell
        else { return }
        cell.applyState(
            status: statusByCamera[cameraId] ?? "connecting…",
            motionActive: motionByCamera[cameraId] ?? false,
            capturing: capturingByCamera[cameraId] ?? false)
    }
}

extension LiveScreenViewController: LiveStreamListener {
    // MARK: LiveStreamListener witnesses
    //
    // `public` on every method: LiveScreenViewController is a public type
    // in the SentinelCamKit library target and LiveStreamListener is a
    // public protocol (LiveStreamEngine.swift:62), so each witness needs
    // matching access ("instance method must be declared public because
    // it matches a requirement in public protocol"). The bodies keep
    // using the internal members — only the signatures need the level.
    // (CameraDetailScreen's `private final class DetailListener` needs
    // none of this: a private conformer witnesses with private.)

    public func engine(_ e: LiveStreamEngine, didHello w: Int, h: Int,
                       codec: String, transcoded: Bool) {
        guard let id = cameraID(for: e) else { return }
        // The debug-log quirk, kept verbatim: "hevc 1920x1080 · trans".
        statusByCamera[id] = "\(codec) \(w)x\(h)" + (transcoded ? " · trans" : " · copy")
        updateVisibleCell(for: id)
    }

    public func engine(_ e: LiveStreamEngine, didMotion active: Bool, score: Double) {
        guard let id = cameraID(for: e) else { return }
        motionByCamera[id] = active
        updateVisibleCell(for: id)
    }

    public func engine(_ e: LiveStreamEngine, didLog cameraId: String, msg: String) {
        // Parity with LiveScreen.kt: the grid ignores log frames (the
        // streams side logs them via os.Logger telemetry).
    }

    public func engineDidGoOffline(_ e: LiveStreamEngine) {
        guard let id = cameraID(for: e) else { return }
        // The engine stays attached — the 60 s refresh is what flips the
        // tile to the offline placeholder (online flag comes from REST).
        statusByCamera[id] = "offline"
        updateVisibleCell(for: id)
    }

    public func engine(_ e: LiveStreamEngine, didCapture state: String, kind: String) {
        guard let id = cameraID(for: e) else { return }
        capturingByCamera[id] = (state == "start")
        updateVisibleCell(for: id)
    }

    public func engineDidDisconnect(_ e: LiveStreamEngine) {
        guard let id = cameraID(for: e) else { return }
        statusByCamera[id] = "disconnected"
        updateVisibleCell(for: id)
    }

    public func engineDidFailAuth(_ e: LiveStreamEngine) {
        // The engine saw the hub's 401 handshake on the wire: the token is
        // dead. Bounce NOW — the old policy (wait for the 60 s REST refresh
        // to notice) left the grid blank on dead tiles for 26 min in the
        // v28 run 2 because nothing observable owned the bounce.
        guard !didAuthBounce else { return }
        didAuthBounce = true
        onAuthExpired()
    }

    public func engineDidRestartStream(_ e: LiveStreamEngine) {
        // Android re-prepared the player here (stop → setMediaItem →
        // prepare). Addendum §4.2.2: the ENGINE does that internally now;
        // the screen only knows a fresh init segment is coming. Status
        // text keeps the last hello until the next one lands — exactly
        // what the Kotlin screen did (no status change).
    }
}
// MARK: - UICollectionViewDataSource / Delegate

extension LiveScreenViewController: UICollectionViewDataSource, UICollectionViewDelegate {
    public func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        cameras.count
    }

    public func collectionView(_ cv: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(
            withReuseIdentifier: CameraTileCell.reuseID, for: indexPath) as! CameraTileCell
        let cam = cameras[indexPath.item]
        cell.applyState(
            camera: cam,
            status: statusByCamera[cam.id] ?? (cam.online ? "connecting…" : "offline"),
            motionActive: motionByCamera[cam.id] ?? false,
            capturing: capturingByCamera[cam.id] ?? false)
        // Attach point for the engine's player — ONE AVPlayerLayer per
        // tile (the PlayerView/SurfaceView counterpart; resizeAspect =
        // letterboxed hardware-composited video). Re-attach only when the
        // player actually changed (cell reuse across a diff).
        if cam.online, let engine = engineByCamera[cam.id] {
            cell.attachPlayer(engine.player, cameraID: cam.id)
        } else {
            cell.detachPlayer()
        }
        return cell
    }

    public func collectionView(_ cv: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onCameraClick(cameras[indexPath.item].id)
    }
}

// MARK: - Adaptive grid layout

/// GridCells.Adaptive(320.dp) counterpart: as many columns of >= 320 pt
/// as fit, 8 pt spacing, 8 pt content padding, tile height = width * 9/16
/// + 44 pt footer row. Recomputed on every prepare() so rotation and
/// iPad split-view resize just work.
final class CameraGridLayout: UICollectionViewFlowLayout {
    static let minTileWidth: CGFloat = 320
    static let spacing: CGFloat = 8
    static let contentPadding: CGFloat = 8
    static let footerHeight: CGFloat = 44

    override func prepare() {
        super.prepare()
        guard let width = collectionView?.bounds.width, width > 0 else { return }
        let inset = Self.contentPadding
        let gap = Self.spacing
        let usable = width - inset * 2
        let columns = max(1, Int((usable + gap) / (Self.minTileWidth + gap)))
        let tileWidth = (usable - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let tileHeight = tileWidth * 9 / 16 + Self.footerHeight
        itemSize = CGSize(width: tileWidth, height: tileHeight)
        minimumLineSpacing = gap
        minimumInteritemSpacing = gap
        sectionInset = UIEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
    }
}

// MARK: - filterLive

extension Array where Element == CameraInfo {
    /// Live-grid entries only — ghosts (index-only clip owners, no
    /// recorder, live manifest 404s) stay OFF the grid; see CameraInfo's
    /// `managed` doc comment for the driveway2 story.
    func filterLive() -> [CameraInfo] { filter { $0.managed } }
}