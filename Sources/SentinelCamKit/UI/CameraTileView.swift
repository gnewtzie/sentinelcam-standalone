import UIKit
import AVFoundation

// MARK: - CameraTile (mirrors the CameraTile composable in LiveScreen.kt)
//
// Card: 16:9 media area + 44 pt footer row (camera id left, motion dot +
// status right).
//   - online  → AVPlayerLayer host (the engine's player; the
//               PlayerView/SurfaceView counterpart — zero-copy hardware
//               compositing for 3x 1440x1080 tiles; the TextureView detour
//               of 2026-12-13 was a red herring, the freeze was the
//               sub-feed's broken-RPS stream).
//   - offline → placeholder (#14181D bg, "camera offline" #8A94A6). No WS
//               data will ever arrive, so a player here is a black
//               rectangle stuck buffering forever (driveway2, 2026-12-13);
//               the 60 s refresh flips this tile back when the camera
//               returns.
//   - capturing → amber 2 pt border (BorderStroke(2.dp, #E7B90C)).
//   - motion → red "●" (#FF4444).
//   - tap → detail push (handled by the collection view's didSelect).
//
// The player layer ATTACHES only when the player identity changes, so a
// 60 s refresh that reuses an engine (equal streamKey) never rips the
// layer out of a live tile — prepareForReuse deliberately keeps the
// attachment and cellForItem re-attaches idempotently.

final class CameraTileCell: UICollectionViewCell {

    static let reuseID = "CameraTileCell"

    /// Camera whose player is currently attached (nil = detached/reused).
    private(set) var attachedCameraID: String?
    private(set) var attachedPlayer: AVPlayer?

    private let videoContainer = UIView()
    private let offlineContainer = UIView()
    private let idLabel = UILabel()
    private let motionDot = UILabel()
    private let statusLabel = UILabel()
    private var playerLayer: AVPlayerLayer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func buildUI() {
        // Card chrome (Material3 Card → rounded surface + optional capture border).
        contentView.backgroundColor = SentinelTheme.surface
        contentView.layer.cornerRadius = 12
        contentView.clipsToBounds = true

        videoContainer.backgroundColor = .black
        videoContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(videoContainer)

        offlineContainer.backgroundColor = SentinelTheme.offlineBackground
        offlineContainer.isHidden = true
        offlineContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(offlineContainer)
        let offlineLabel = UILabel()
        offlineLabel.text = "camera offline"
        offlineLabel.font = SentinelTheme.body
        offlineLabel.textColor = SentinelTheme.offlineText
        offlineLabel.translatesAutoresizingMaskIntoConstraints = false
        offlineContainer.addSubview(offlineLabel)
        NSLayoutConstraint.activate([
            offlineLabel.centerXAnchor.constraint(equalTo: offlineContainer.centerXAnchor),
            offlineLabel.centerYAnchor.constraint(equalTo: offlineContainer.centerYAnchor),
        ])

        idLabel.font = SentinelTheme.titleSmall
        idLabel.textColor = SentinelTheme.onSurface
        idLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(idLabel)

        motionDot.text = "●"
        motionDot.font = UIFont.systemFont(ofSize: 12)
        motionDot.textColor = SentinelTheme.motionDot
        motionDot.isHidden = true
        motionDot.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(motionDot)

        statusLabel.font = SentinelTheme.body
        statusLabel.textColor = SentinelTheme.onSurface60
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(statusLabel)

        let footer = CameraGridLayout.footerHeight
        NSLayoutConstraint.activate([
            videoContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
            videoContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            videoContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            videoContainer.heightAnchor.constraint(
                equalTo: videoContainer.widthAnchor, multiplier: 9.0 / 16.0),
            offlineContainer.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            offlineContainer.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            offlineContainer.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            offlineContainer.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),

            idLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            idLabel.topAnchor.constraint(equalTo: videoContainer.bottomAnchor, constant: 8),
            idLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            statusLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            statusLabel.centerYAnchor.constraint(equalTo: idLabel.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: idLabel.trailingAnchor, constant: 8),
            motionDot.trailingAnchor.constraint(equalTo: statusLabel.leadingAnchor, constant: -4),
            motionDot.centerYAnchor.constraint(equalTo: idLabel.centerYAnchor),
            // Footer band height is owned by the grid layout.
            videoContainer.bottomAnchor.constraint(
                lessThanOrEqualTo: contentView.bottomAnchor, constant: -footer),
        ])
    }
    // MARK: - State

    /// Full configure (fresh item). Text/motion/border + offline swap; the
    /// player attach happens right after via attachPlayer/detachPlayer.
    func applyState(camera: CameraInfo, status: String,
                    motionActive: Bool, capturing: Bool) {
        idLabel.text = camera.id
        videoContainer.isHidden = !camera.online
        offlineContainer.isHidden = camera.online
        statusLabel.text = camera.online ? status : "offline"
        motionDot.isHidden = !(camera.online && motionActive)
        applyBorder(capturing: capturing)
    }

    /// Chrome-only update (listener callback for the visible cell).
    func applyState(status: String, motionActive: Bool, capturing: Bool) {
        statusLabel.text = status
        motionDot.isHidden = !motionActive
        applyBorder(capturing: capturing)
    }

    private func applyBorder(capturing: Bool) {
        contentView.layer.borderWidth = capturing ? 2 : 0
        contentView.layer.borderColor = SentinelTheme.captureBorder.cgColor
    }

    // MARK: - Player attachment

    func attachPlayer(_ player: AVPlayer, cameraID: String) {
        guard attachedCameraID != cameraID || attachedPlayer !== player else { return }
        detachPlayer()
        attachedPlayer = player
        attachedCameraID = cameraID
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.frame = videoContainer.bounds
        // addSublayer, not addSubview -- and a sublayer does NOT inherit its
        // superlayer's autoresizing, because CALayer has no autoresizingMask
        // at all (that property is UIView's; CAAutoresizingMask's
        // .layerWidthSizable/.layerHeightSizable exist, but nothing on CALayer
        // consumes them). layoutSubviews below syncs the frame instead.
        videoContainer.layer.addSublayer(layer)
        playerLayer = layer
    }

    func detachPlayer() {
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        attachedPlayer = nil
        attachedCameraID = nil
    }

    /// A sublayer does not follow its superlayer's bounds, so sync the player
    /// layer on every layout pass. This also covers the attach-time case,
    /// where videoContainer.bounds is often still zero because the cell has
    /// not been laid out yet.
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer?.frame = videoContainer.bounds
    }

    // NOTE: prepareForReuse intentionally does NOT detach — the VC's
    // cellForItem re-attaches idempotently, and a reused cell showing the
    // same camera keeps its video layer (no black flash on 60 s reloads).
    override func prepareForReuse() {
        super.prepareForReuse()
        applyBorder(capturing: false)
        motionDot.isHidden = true
    }
}