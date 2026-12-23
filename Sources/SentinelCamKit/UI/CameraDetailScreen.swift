import UIKit
import AVFoundation

// MARK: - CameraDetailScreen (mirrors ui/screens/CameraDetailScreen.kt)
//
// Big 16:9 player (UNMUTED — the grid's mute is a factory parameter, this
// screen is the one you actually watch), a ⏺ Capture button (POST
// /api/v1/cameras/{id}/capture with "{}"; disabled while capturing;
// "capture queued" msg; "● REC" while the WS capture control frame says
// start), the status line ("hevc 1920x1080 · trans" — same quirk as the
// tiles) and a camera info line ("hevc 1920x1080 · sub · online").
//
// PlayerView(useController = true) → custom minimal controls: a
// play/pause overlay. A live scrubber is noise (boundary analysis R4e),
// so no seek bar. Engine lifecycle mirrors DisposableEffect(Unit):
// connect on appear, disconnect on disappear (pop), with deinit as a
// backstop. The grid tile underneath keeps ITS OWN engine — pushing
// detail does not steal it (the grid screen reconnects on pop).

public final class CameraDetailScreenViewController: UIViewController {

    private let serverUrl: String
    private let token: String
    private let cameraId: String
    private let api: ApiClientProtocol
    private let engineFactory: LiveStreamEngineFactory?

    private var engine: LiveStreamEngine?
    private var playerLayer: AVPlayerLayer?
    private var cam: CameraInfo?
    private var status = "connecting…"
    private var capturing = false
    private var captureMsg: String?
    private var rateObservation: NSKeyValueObservation?

    private let playerContainer = UIView()
    private let playButton = UIButton(type: .system)
    private let captureButton = UIButton(type: .system)
    private let captureMsgLabel = UILabel()
    private let statusLabel = UILabel()
    private let infoLabel = UILabel()

    /// Listener proxy: a separate object so the engine's (possibly strong)
    /// listener reference never forms a retain cycle through the VC — the
    /// VC owns the proxy; the proxy weakly owns the VC.
    private lazy var detailListenerProxy = DetailListener(owner: self)
    private var listenerDelegate: LiveStreamListener { detailListenerProxy }

    public init(serverUrl: String, token: String, cameraId: String,
                api: ApiClientProtocol, engineFactory: LiveStreamEngineFactory?) {
        self.serverUrl = serverUrl
        self.token = token
        self.cameraId = cameraId
        self.api = api
        self.engineFactory = engineFactory
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = SentinelTheme.background
        buildUI()
        loadCameraInfo()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        ensureEngine()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // DisposableEffect onDispose: the detail engine dies with the pop.
        rateObservation?.invalidate()
        rateObservation = nil
        engine?.disconnect()
        engine = nil
        detachPlayer()
    }

    deinit {
        engine?.disconnect()
    }
    // MARK: - UI

    private func buildUI() {
        // "← Back" TextButton (Compose) → nav-bar left item; the
        // interactive swipe-back gesture stays live.
        let back = UIButton(type: .system)
        back.setTitle("← Back", for: .normal)
        back.titleLabel?.font = SentinelTheme.body
        back.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: back)
        navigationItem.title = cameraId
        navigationItem.largeTitleDisplayMode = .never

        playerContainer.backgroundColor = .black
        playerContainer.layer.cornerRadius = 8
        playerContainer.clipsToBounds = true
        playerContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playerContainer)

        playButton.setTitle("⏸", for: .normal)
        playButton.titleLabel?.font = .systemFont(ofSize: 24)
        playButton.setTitleColor(.white, for: .normal)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        playerContainer.addSubview(playButton)

        captureButton.setTitle("⏺ Capture", for: .normal)
        captureButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        captureButton.setTitleColor(SentinelTheme.onPrimary, for: .normal)
        captureButton.backgroundColor = SentinelTheme.primary
        captureButton.layer.cornerRadius = 22
        captureButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        captureButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        captureButton.addTarget(self, action: #selector(captureTapped), for: .touchUpInside)
        captureButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(captureButton)

        captureMsgLabel.font = SentinelTheme.body
        captureMsgLabel.textColor = SentinelTheme.onSurface60
        captureMsgLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(captureMsgLabel)

        statusLabel.font = SentinelTheme.body
        statusLabel.textColor = SentinelTheme.onSurface60
        statusLabel.text = status
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.lineBreakMode = .byTruncatingTail
        view.addSubview(statusLabel)

        infoLabel.font = SentinelTheme.body
        infoLabel.textColor = SentinelTheme.onSurface50
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(infoLabel)

        NSLayoutConstraint.activate([
            playerContainer.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            playerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            playerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            playerContainer.heightAnchor.constraint(
                equalTo: playerContainer.widthAnchor, multiplier: 9.0 / 16.0),
            playButton.leadingAnchor.constraint(
                equalTo: playerContainer.leadingAnchor, constant: 12),
            playButton.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor, constant: -8),

            captureButton.topAnchor.constraint(equalTo: playerContainer.bottomAnchor, constant: 12),
            captureButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            captureMsgLabel.firstBaselineAnchor.constraint(
                equalTo: captureButton.firstBaselineAnchor),
            captureMsgLabel.leadingAnchor.constraint(
                equalTo: captureButton.trailingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            statusLabel.firstBaselineAnchor.constraint(
                equalTo: captureButton.firstBaselineAnchor),
            statusLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: captureMsgLabel.trailingAnchor, constant: 12),

            infoLabel.topAnchor.constraint(equalTo: captureButton.bottomAnchor, constant: 8),
            infoLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            infoLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
        ])
    }
    // MARK: - Engine

    private func ensureEngine() {
        guard engine == nil else {
            engine?.connect()
            return
        }
        let factory = engineFactory
        let e: LiveStreamEngine = factory.map {
            // muted: false — watch screen; res: the detail rung, so the ONE
            // camera you maximized is the ONE camera that flips to 1080.
            $0(serverUrl, cameraId, token, false, LiveResAsk.detail)
        } ?? UnavailableLiveStreamEngine()
        e.listener = listenerDelegate
        engine = e
        attachPlayer(e.player)
        e.connect()
        observeRate(e.player)
    }

    private func attachPlayer(_ player: AVPlayer) {
        detachPlayer()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.frame = playerContainer.bounds
        // insertSublayer at 0 keeps the video behind any overlay. A sublayer
        // does NOT inherit its superlayer's autoresizing -- CALayer has no
        // autoresizingMask at all -- so viewDidLayoutSubviews below syncs the
        // frame instead.
        playerContainer.layer.insertSublayer(layer, at: 0)
        playerLayer = layer
    }

    private func detachPlayer() {
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
    }

    /// Same reason as CameraTileCell.layoutSubviews: a sublayer does not
    /// follow its superlayer's bounds, so sync on every layout pass.
    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        playerLayer?.frame = playerContainer.bounds
    }

    /// Play/pause icon follows the actual playback rate (the
    /// useController stand-in; no scrubber — live edge, R4e).
    private func observeRate(_ player: AVPlayer) {
        rateObservation = player.observe(\.rate, options: [.new, .initial]) { [weak self] p, _ in
            DispatchQueue.main.async {
                self?.playButton.setTitle(p.rate > 0 ? "⏸" : "▶", for: .normal)
            }
        }
    }

    @objc private func togglePlay() {
        guard let player = engine?.player else { return }
        if player.rate > 0 { player.pause() } else { player.play() }
    }

    // MARK: - Capture

    @objc private func captureTapped() {
        guard !capturing else { return }
        // Android: clear msg, fire the POST (catch-throwaway — the button
        // STATE comes from the WS capture frame), then set the msg.
        captureMsg = nil
        updateCaptureUI()
        let url = serverUrl
        let id = cameraId
        let token = token
        Task { @MainActor [weak self] in
            _ = try? await self?.api.capture(serverUrl: url, cameraId: id, token: token)
        }
        captureMsg = "capture queued"
        updateCaptureUI()
    }

    private func updateCaptureUI() {
        captureButton.setTitle(capturing ? "● REC" : "⏺ Capture", for: .normal)
        captureButton.isEnabled = !capturing
        captureButton.alpha = capturing ? 0.7 : 1.0
        captureMsgLabel.text = captureMsg
        captureMsgLabel.isHidden = (captureMsg == nil)
    }

    // MARK: - Camera info line + back

    private func loadCameraInfo() {
        let url = serverUrl
        let token = token
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Best-effort (Android: catch {} — the info line just stays empty).
            guard let cams = try? await self.api.cameras(serverUrl: url, token: token)
            else { return }
            guard let c = cams.first(where: { $0.id == self.cameraId }) else { return }
            self.cam = c
            self.infoLabel.text = "\(c.codec) \(c.width)x\(c.height)" +
                (c.sub ? " · sub" : "") + (c.online ? " · online" : " · offline")
        }
    }

    @objc private func backTapped() {
        _ = navigationController?.popViewController(animated: true)
    }
}

// MARK: - Listener plumbing

extension CameraDetailScreenViewController {
    fileprivate func applyHello(_ w: Int, h: Int, codec: String, transcoded: Bool) {
        status = "\(codec) \(w)x\(h)" + (transcoded ? " · trans" : " · copy")
        statusLabel.text = status
    }

    fileprivate func applyCapture(_ state: String) {
        capturing = (state == "start")
        updateCaptureUI()
    }

    fileprivate func applyStatus(_ text: String) {
        status = text
        statusLabel.text = status
    }
}

/// Thin proxy: keeps the engine→screen reference one-way (the engine may
/// hold its listener strongly; the VC owns the proxy, not the reverse).
private final class DetailListener: LiveStreamListener {
    private weak var owner: CameraDetailScreenViewController?
    init(owner: CameraDetailScreenViewController) { self.owner = owner }

    func engine(_ e: LiveStreamEngine, didHello w: Int, h: Int,
                codec: String, transcoded: Bool) {
        owner?.applyHello(w, h: h, codec: codec, transcoded: transcoded)
    }
    func engine(_ e: LiveStreamEngine, didMotion active: Bool, score: Double) {}
    func engine(_ e: LiveStreamEngine, didLog cameraId: String, msg: String) {}
    func engineDidGoOffline(_ e: LiveStreamEngine) { owner?.applyStatus("offline") }
    func engine(_ e: LiveStreamEngine, didCapture state: String, kind: String) {
        owner?.applyCapture(state)
    }
    func engineDidDisconnect(_ e: LiveStreamEngine) { owner?.applyStatus("disconnected") }
    func engineDidRestartStream(_ e: LiveStreamEngine) {
        // Engine re-prepares internally (§4.2 add. 2); nothing to do.
    }
}