import UIKit

// MARK: - Root routing (mirrors MainActivity.kt + ui/AppNav.kt)
//
// Android had two layers:
//   MainActivity  — theme + `connected` flag + notice; ConnectScreen when
//                   !connected else AppNav.
//   AppNav        — NavHost { "live" → LiveScreen, "events" → EventsScreen,
//                   "camera/{id}" → CameraDetailScreen }.
//
// UIKit equivalent, both in this file:
//   SentinelCamApp (UIViewController)  — the connected/auth-expired router.
//     Swaps ONE child: ConnectScreenViewController ⇄ the main nav stack.
//   makeMainNavController()           — a UINavigationController whose root
//     is LiveScreenViewController; detail + events PUSH onto it (back =
//     swipe / back button), exactly the NavHost's back stack.
//
// The two routing quirks worth keeping (MainActivity.kt comments):
//   - Logout: `prefs.clear()` (token+username+expiry; server_url stays) and
//     drop to ConnectScreen with no notice.
//   - Auth-expired: the stored JWT is dead (12 h expiry) and the password
//     is NOT stored: drop to ConnectScreen with a notice, keeping server
//     URL + username prefilled. `prefs.clear()` would wipe the username
//     too — so the expiry path blanks ONLY `prefs.token`.
//
// Host wiring: see App/HostApp.swift (doc) and ../../HostApp/SceneDelegate.swift.
// The host sets `streamEngineFactory` (the streams team's LiveStreamFactory
// wrapped in the LiveStreamEngineFactory closure); when nil, tiles fall
// back to UnavailableLiveStreamEngine so the UI still renders.

public final class SentinelCamApp: UIViewController {

    private let prefs: PrefsProtocol
    private let api: ApiClientProtocol

    /// The streams team's engine factory, injected by the host app. Grid
    /// tiles and the detail screen receive it and build one engine per
    /// camera; `muted` is passed true (tiles) / false (detail), and so is the
    /// resolution ask: LiveResAsk.grid (360) for tiles, LiveResAsk.detail
    /// (1080) for the maximized screen.
    public var streamEngineFactory: LiveStreamEngineFactory?

    /// ConnectScreen notice ("Session expired — sign in again."); error-
    /// colored, centered, above the form. nil on a fresh install.
    private var notice: String?
    private var serverUrl: String

    /// The live nav stack (root LiveScreen). Rebuilt on every showMain()
    /// so a post-login/re-login cycle picks up the fresh token exactly
    /// like Compose recomposed AppNav with new parameters.
    private var mainNav: UINavigationController?

    public init(prefs: PrefsProtocol, api: ApiClientProtocol) {
        self.prefs = prefs
        self.api = api
        self.serverUrl = prefs.serverUrl
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = SentinelTheme.background
        // MainActivity: `var connected by remember { mutableStateOf(prefs.token.isNotBlank()) }`
        if !prefs.token.isEmpty {
            showMain()
        } else {
            showConnect(notice: nil)
        }
    }

    // MARK: - Root swap

    private func showConnect(notice: String?) {
        self.notice = notice
        let connect = ConnectScreenViewController(
            prefs: prefs,
            api: api,
            notice: notice
        ) { [weak self] url, _token in
            // ConnectScreen persisted everything into prefs already; the
            // closure carries (serverUrl, token) like MainActivity's
            // onConnected(url, token).
            guard let self else { return }
            self.serverUrl = url
            self.notice = nil
            self.showMain()
        }
        setRootChild(connect)
    }

    private func showMain() {
        let nav = makeMainNavController()
        mainNav = nav
        setRootChild(nav)
    }

    /// AppNav counterpart: live grid at the root; events + camera detail
    /// pushed (NavHost routes "events" / "camera/{id}" → push + pop).
    private func makeMainNavController() -> UINavigationController {
        let live = LiveScreenViewController(
            serverUrl: serverUrl,
            token: prefs.token,
            api: api,
            engineFactory: streamEngineFactory,
            onCameraClick: { [weak self] cameraId in
                // "camera/{id}" route — push detail. The engine factory is
                // shared; the detail screen builds its OWN engine (unmuted,
                // with controls) and disconnects it on pop, so the grid
                // tile's engine survives underneath untouched.
                //
                // `guard let self` (not `self?.`) because this closure has
                // an explicit [weak self] capture list: every other member
                // it touches must then be written `self.`, otherwise Swift
                // rejects the implicit capture as ambiguous ("requires
                // explicit use of 'self'"). Same shape as onLogout below.
                guard let self else { return }
                let detail = CameraDetailScreenViewController(
                    serverUrl: self.serverUrl,
                    token: self.prefs.token,
                    cameraId: cameraId,
                    api: self.api,
                    engineFactory: self.streamEngineFactory
                )
                self.mainNav?.pushViewController(detail, animated: true)
            },
            onEventsClick: { [weak self] in
                guard let self else { return }
                let events = EventsScreenViewController(
                    serverUrl: self.serverUrl,
                    token: self.prefs.token,
                    api: self.api
                )
                self.mainNav?.pushViewController(events, animated: true)
            },
            onLogout: { [weak self] in
                // MainActivity onLogout: prefs.clear() → ConnectScreen, no notice.
                guard let self else { return }
                self.prefs.clear()
                self.showConnect(notice: nil)
            },
            onAuthExpired: { [weak self] in
                // MainActivity onAuthExpired: blank ONLY the token (keep
                // server URL + username prefilled) → ConnectScreen + notice.
                guard let self else { return }
                self.prefs.token = ""
                self.showConnect(notice: "Session expired — sign in again.")
            }
        )
        let nav = UINavigationController(rootViewController: live)
        // Android's Scaffold top bar lives INSIDE the screens (title +
        // actions), not in nav chrome — the live root hides the bar and
        // draws its own; pushed screens (detail/events) un-hide it in
        // viewWillAppear with a "← Back" left item (Compose's TextButton
        // counterpart; the swipe-back gesture stays live).
        return nav
    }

    /// Child swap with a short cross-fade (Compose nav animation stand-in).
    private func setRootChild(_ next: UIViewController) {
        let previous = children.first
        next.view.frame = view.bounds
        next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(next)
        view.addSubview(next.view)
        next.didMove(toParent: self)
        guard let previous, previous !== next else { return }
        previous.view.alpha = 1
        next.view.alpha = 0
        UIView.animate(withDuration: 0.2, animations: {
            previous.view.alpha = 0
            next.view.alpha = 1
        }, completion: { _ in
            // Canonical container teardown (Apple, "Container View
            // Controllers"). The first build wrote
            // `previous.view.removeFromParent()` — two bugs in one line:
            // `.view` is a UIView, which has no `removeFromParent()`, and
            // the VC-level removal was missing altogether, so `previous`
            // would have stayed in `children` and been picked up as the
            // NEXT swap's `previous` (fading a view that was no longer in
            // the hierarchy). Both steps, in the documented order.
            previous.willMove(toParent: nil)
            previous.view.removeFromSuperview()
            previous.removeFromParent()
            previous.didMove(toParent: nil)
        })
    }
}