import UIKit

// MARK: - ConnectScreen (mirrors ui/screens/ConnectScreen.kt)
//
// Server URL + Username (optional) + Password, a remember-me row with a
// days picker (1/7/30/90/365, default 30), Sign In with busy state, and
// the LoginException error text. Plus the notice label the auth-expired
// path routes back with ("Session expired — sign in again.").
//
// THE BoxWithConstraints LESSON (ConnectScreen.kt header): the card is
// CENTERED when it fits the viewport (portrait) and TOP-ALIGNED +
// scrollable when it doesn't (landscape/keyboard). Arrangement.Center on a
// verticalScroll Column is the classic trap: when content exceeds the
// viewport, centering pushes the overflow above the scroll origin and the
// top fields become unreachable. Android gated on `maxHeight > 560.dp`
// (~title+3 fields+button+error); viewDidLayoutSubviews() below mirrors
// that gate and additionally clamps `top >= 24` so a viewport that passes
// the gate but is shorter than the actual card still top-aligns.
//
// Field styling: OutlinedTextField → OutlinedField (1 pt border container,
// label above the text field, surface container color per the Kotlin
// colors{} block). No floating-label animation — the label is always
// visible; deliberate simplification, values/behavior unchanged.
//
// Days picker: DropdownMenu → UIAlertController action sheet (the brief
// allowed the uikit lead's call; identical option set and labels —
// "1 year" when d >= 365, else "<d> days").
//
// ---------------------------------------------------------------------------
// THE 2026-12-16 IPAD PASS (three symptoms → three real defects)
//
// 1. BOX SIZING. OutlinedField pinned the CONTAINER to 60 pt and hung the
//    UITextField off `label.bottom + 2 … bottom - 8`, which left the FIELD
//    itself 25 pt tall (60 − 8 − ~13 − 2 − 8): under half the 44 pt HIG
//    minimum, and the only arranged subview in the outer stack with no
//    required height of its own — so any stack that had to grow ate the
//    field instead of the box. Inverted now: the FIELD is pinned (34 pt,
//    required) and the container DERIVES from it. See OutlinedField below.
//
// 2. KEYBOARD. `keyboardChanged` set `contentInset.bottom` and stopped there.
//    A bottom inset shrinks the VISIBLE BAND; it never touches `contentOffset`.
//    On a landscape iPad (~820 pt) with a ~430 pt keyboard, ~390 pt is left
//    while the card measures ~470 pt — so the lower fields and Sign In stayed
//    behind the keys no matter what the inset claimed. Two more bugs rode
//    along: the notification's frame is in SCREEN coordinates while
//    `view.bounds` is in VIEW coordinates (a SwiftUI host window, Split View
//    or Stage Manager all put the window at a non-zero origin, skewing the
//    comparison), and only `keyboardWillChangeFrame` was observed — so a
//    rotation or a QuickType-bar correction never re-revealed the field.
//    Fixed: convert, observe Will + Did, and scroll the focused field into
//    the band (revealFocusedField).
//
// 3. "THE 2.50 ADDRESS ISN'T ACCESSIBLE." Prefs defaults the server to
//    "http://192.168.2.50:8129" (PrefsProtocol.swift) and signInTapped went
//    STRAIGHT to api.login, so a dead box and a typo'd password landed in the
//    SAME catch and read identically. The protocol already documents the fix:
//    `GET /api/v1/auth/status` is the one endpoint answered WITHOUT a token,
//    making it a pure reachability probe. The form now probes it — Check
//    button, Return in the address field, and as step 1 of Sign In — and
//    reports "reachable" separately from the credentials. ApiClient had to
//    grow the transport wrapping login() already had; see
//    Data/ApiClient.swift `unreachableMessage`.

public final class ConnectScreenViewController: UIViewController {

    private let prefs: PrefsProtocol
    private let api: ApiClientProtocol
    private let notice: String?
    private let onConnected: (String, String) -> Void   // (serverUrl, token)

    // Form state (the `remember { mutableStateOf(...) }` block).
    private var serverUrl: String
    private var username: String
    private var rememberMe = true
    private var rememberDays = 30
    private var busy = false
    private var errorText: String?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var stackTop: NSLayoutConstraint!
    private let serverField = OutlinedField(placeholder: "Server URL")
    private let usernameField = OutlinedField(placeholder: "Username (optional)")
    private let passwordField = OutlinedField(placeholder: "Password", secure: true)
    private let rememberCheck = UIButton(type: .system)
    private let daysButton = UIButton(type: .system)
    private let signInButton = UIButton(type: .system)
    private let noticeLabel = UILabel()
    private let errorLabel = UILabel()

    // Reachability probe (header §3).
    private let serverStatusLabel = UILabel()
    private let checkButton = UIButton(type: .system)
    /// Keeps the Check button and the Sign In probe from stacking up.
    private var probing = false

    // PASS #15 (v16): on-screen diagnostics panel. The syslog capture is
    // blind to the dev-run app process, so the screen is the evidence
    // channel: warm-monitor verdict + fresh NWConnection TCP verdict.
    private let diagLabel = UILabel()
    private var diagTimer: Timer?

    // Keyboard avoidance (header §2).
    /// Where the caret is; `revealFocusedField()` scrolls it clear of the keys.
    /// Weak only because the VC already retains it through OutlinedField.
    private weak var focusedField: UITextField?
    /// Last measured keyboard overlap, in VIEW points. 0 while hidden.
    private var keyboardOverlap: CGFloat = 0

    public init(prefs: PrefsProtocol, api: ApiClientProtocol, notice: String?,
                onConnected: @escaping (String, String) -> Void) {
        self.prefs = prefs
        self.api = api
        self.notice = notice
        self.onConnected = onConnected
        // Prefilled from prefs — server URL default "http://192.168.2.50:8129"
        // (Prefs.kt). Username: wiped by logout's clear(), kept by the
        // AUTH-EXPIRED path (that's the point of blanking only the token).
        self.serverUrl = prefs.serverUrl
        self.username = prefs.username
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { diagTimer?.invalidate() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = SentinelTheme.background
        buildUI()
        // Poll the diagnostics holder (mutated from the monitor queue and
        // the probe task) on the main run loop — no cross-thread UIKit.
        diagTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshDiag()
        }
    }
    // MARK: - UI construction

    private func buildUI() {
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .onDrag
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        stackTop = stack.topAnchor.constraint(
            equalTo: scrollView.contentLayoutGuide.topAnchor)
        stackTop.priority = .defaultHigh
        NSLayoutConstraint.activate([            // THE CONTENT-LAYOUT-GUIDE WIDTH TRAP (2026-12-17 iPad pass #4).
            // `contentLayoutGuide.width` IS `contentSize.width`, and the two
            // pins below READ from that same guide - circular: the stack's
            // width determines the content size that determines the stack's
            // width. UIKit settles the loop at the content's INTRINSIC width,
            // so on a 1080 pt landscape iPad the card collapsed to 171.5 pt:
            // the intrinsic width of the prefilled address
            // "http://192.168.2.50:8129". The remaining ~84% of the panel sat
            // empty. The canonical UIKit idiom breaks the loop - pin the guide
            // to the FRAME guide (the scroll view's own bounds): content as
            // wide as the viewport, and never shorter than it (scrollable).
            scrollView.contentLayoutGuide.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor),
            scrollView.contentLayoutGuide.heightAnchor.constraint(
                greaterThanOrEqualTo: scrollView.frameLayoutGuide.heightAnchor),

            stack.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -24),
            stackTop,
            // Bottom pinned at >= so the stack can grow past the viewport
            // (scrollable) without being compressed.
            stack.bottomAnchor.constraint(
                greaterThanOrEqualTo: scrollView.contentLayoutGuide.bottomAnchor,
                constant: -24),
        ])

        let title = makeLabel("SentinelCam", font: SentinelTheme.headlineMedium)
        title.textAlignment = .center
        let subtitle = makeLabel("Sign in to continue", font: SentinelTheme.body)
        subtitle.textColor = SentinelTheme.onSurface60
        subtitle.textAlignment = .center

        noticeLabel.font = SentinelTheme.body
        noticeLabel.textColor = SentinelTheme.error
        noticeLabel.textAlignment = .center
        noticeLabel.numberOfLines = 0
        noticeLabel.isHidden = (notice == nil)
        noticeLabel.text = notice

        stack.addArrangedSubview(title)
        stack.setCustomSpacing(4, after: title)
        stack.addArrangedSubview(subtitle)
        // Order matters: setCustomSpacing REPLACES the previous value, so the
        // 32 has to go down BEFORE the notice-only 12 — the old order overwrote
        // the 12 back to 32 on the line beneath it.
        stack.setCustomSpacing(32, after: subtitle)
        if notice != nil { stack.setCustomSpacing(12, after: subtitle) }
        stack.addArrangedSubview(noticeLabel)

        serverField.field.textContentType = .URL
        serverField.field.keyboardType = .URL
        serverField.field.autocorrectionType = .no
        serverField.field.text = serverUrl
        serverField.field.returnKeyType = .next
        usernameField.field.textContentType = .username
        usernameField.field.autocorrectionType = .no
        usernameField.field.text = username
        usernameField.field.returnKeyType = .next
        // Username is ALWAYS shown (ConnectScreen.kt comment): named-user
        // servers require it, legacy single-password servers ignore it. No
        // async gate against /auth/status — the field must never blink
        // in/out while the endpoint resolves (or fails at composition time).
        // (The probe below is a different thing: user-initiated, reporting
        // into a status line, so it can never gate a field's visibility.)
        passwordField.field.textContentType = .password
        passwordField.field.returnKeyType = .go

        stack.addArrangedSubview(serverField)
        stack.setCustomSpacing(6, after: serverField)
        let statusRow = buildServerStatusRow()
        stack.addArrangedSubview(statusRow)
        stack.setCustomSpacing(12, after: statusRow)

        for field in [usernameField, passwordField] {
            stack.addArrangedSubview(field)
            stack.setCustomSpacing(12, after: field)
        }

        buildRememberRow()

        signInButton.setTitle("Sign In", for: .normal)
        signInButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        signInButton.setTitleColor(SentinelTheme.onPrimary, for: .normal)
        signInButton.backgroundColor = SentinelTheme.primary
        signInButton.layer.cornerRadius = 22
        signInButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        signInButton.addTarget(self, action: #selector(signInTapped), for: .touchUpInside)
        stack.addArrangedSubview(signInButton)
        stack.setCustomSpacing(12, after: signInButton)

        errorLabel.font = SentinelTheme.body
        errorLabel.textColor = SentinelTheme.error
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        stack.addArrangedSubview(errorLabel)
        stack.setCustomSpacing(16, after: errorLabel)

        // PASS #15 (v16): the diagnostics panel. First line proves the
        // running binary is v16 (on-screen, independent of any log capture);
        // subsequent lines carry the warm-monitor and fresh-TCP verdicts.
        diagLabel.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        diagLabel.textColor = SentinelTheme.onSurface60
        diagLabel.numberOfLines = 0
        diagLabel.text = "diag v20 — waiting for path monitor…"
        stack.addArrangedSubview(diagLabel)

        serverField.field.tag = 1
        usernameField.field.tag = 2
        serverField.field.addTarget(
            self, action: #selector(fieldEdited(_:)), for: .editingChanged)
        usernameField.field.addTarget(
            self, action: #selector(fieldEdited(_:)), for: .editingChanged)

        // Caret tracking + Return handling, via control events rather than
        // UITextFieldDelegate: no protocol to witness, so the access-level
        // rule for a public class conforming to a public protocol stays out
        // of the way entirely.
        for field in [serverField, usernameField, passwordField] {
            field.field.addTarget(
                self, action: #selector(fieldBeganEditing(_:)),
                for: .editingDidBegin)
        }
        serverField.field.addTarget(
            self, action: #selector(serverReturn), for: .primaryActionTriggered)
        passwordField.field.addTarget(
            self, action: #selector(signInTapped), for: .primaryActionTriggered)

        observeKeyboard()
    }

    private func buildRememberRow() {
        let row = UIView()
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.alignment = .center
        inner.spacing = 8
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 44),
            inner.centerXAnchor.constraint(equalTo: row.centerXAnchor),
            inner.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        updateRememberCheck()
        rememberCheck.addTarget(self, action: #selector(toggleRemember), for: .touchUpInside)
        let rememberLabel = makeLabel("Remember me for", font: SentinelTheme.body)
        rememberLabel.textColor = SentinelTheme.onSurface

        // Font/tint/title all live on the configuration + its update handler
        // (see below); assigning them here would be clobbered on the first
        // configuration pass.
        daysButton.layer.borderWidth = 1
        daysButton.layer.borderColor = SentinelTheme.onSurface60.cgColor
        daysButton.layer.cornerRadius = 16
        // iOS 15+: `contentEdgeInsets` is deprecated ("ignored when using
        // UIButtonConfiguration") and is one of the two warnings the real
        // toolchain still reports (ConnectScreen.swift:204). The chip keeps
        // its 1 pt border and 16 pt corner radius from the layer — the
        // configuration only supplies the 6/14 padding the insets used to, so
        // the rendered chip is unchanged. Font/tint move into the update
        // handler because a configured button re-asserts them every pass.
        var chip = UIButton.Configuration.plain()
        chip.contentInsets = NSDirectionalEdgeInsets(
            top: 6, leading: 14, bottom: 6, trailing: 14)
        chip.titleAlignment = .center
        // `.plain()` is documented as "a configuration for a button with a
        // transparent background", so the layer's border + corner radius stay
        // the only chrome — no backgroundColor/backgroundEffect juggling
        // needed. The TITLE rides the configuration too: once a button is
        // configuration-driven, setTitle(_:for:) is no longer what gets drawn,
        // so seeding the title here (and updating it through
        // configuration?.title in daysTapped) is what actually renders.
        chip.title = "\(rememberDays) d"
        daysButton.configuration = chip
        daysButton.configurationUpdateHandler = { button in
            button.titleLabel?.font = SentinelTheme.body
            button.setTitleColor(SentinelTheme.onSurface, for: .normal)
        }
        daysButton.addTarget(self, action: #selector(daysTapped), for: .touchUpInside)

        inner.addArrangedSubview(rememberCheck)
        inner.addArrangedSubview(rememberLabel)
        inner.addArrangedSubview(daysButton)
        stack.addArrangedSubview(row)
        stack.setCustomSpacing(20, after: row)
    }

    private func updateRememberCheck() {
        let image = UIImage(systemName: rememberMe ? "checkmark.square.fill" : "square")
        rememberCheck.setImage(image, for: .normal)
        rememberCheck.tintColor = rememberMe ? SentinelTheme.primary : SentinelTheme.onSurface60
    }

    // MARK: - Centering rule (the BoxWithConstraints lesson)

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let pad: CGFloat = 24
        let viewportH = view.bounds.height
        stack.layoutIfNeeded()
        let stackH = stack.systemLayoutSizeFitting(
            UIView.layoutFittingCompressedSize).height
        // Android gate: `contentFits = maxHeight > 560.dp`, then
        // Arrangement.Center vs Arrangement.Top. Extra clamp: even when
        // the viewport passes the gate, centering a stack TALLER than the
        // viewport would push its top above the scroll origin — the exact
        // unreachable-fields trap — so require the stack to actually fit.
        let fits = viewportH > 560 && stackH + 2 * pad <= viewportH
        stackTop.constant = fits ? max(pad, (viewportH - stackH) / 2) : pad
    }

    // MARK: - Actions

    @objc private func fieldEdited(_ sender: UITextField) {
        switch sender.tag {
        case 1: serverUrl = sender.text ?? ""
        case 2: username = sender.text ?? ""
        default: break
        }
    }

    @objc private func toggleRemember() {
        rememberMe.toggle()
        updateRememberCheck()
    }

    @objc private func daysTapped() {
        // DropdownMenu counterpart: same options + labels ("1 year" when
        // d >= 365). Action sheet because iPhone has no hover for menus.
        let sheet = UIAlertController(
            title: "Remember me for", message: nil, preferredStyle: .actionSheet)
        for d in [1, 7, 30, 90, 365] {
            sheet.addAction(.init(title: d >= 365 ? "1 year" : "\(d) days",
                                  style: .default) { [weak self] _ in
                guard let self else { return }
                self.rememberDays = d
                // Configuration-driven button: the title lives on the
                // configuration, not in the setTitle(_:for:) dictionary.
                self.daysButton.configuration?.title = "\(d) d"
            })
        }
        sheet.addAction(.init(title: "Cancel", style: .cancel))
        present(sheet, animated: true)
    }
    // MARK: - Server reachability (the "check the server" pass)

    /// Status line + Check button, directly under the address field.
    private func buildServerStatusRow() -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8

        serverStatusLabel.font = SentinelTheme.body
        serverStatusLabel.textColor = SentinelTheme.onSurface60
        serverStatusLabel.numberOfLines = 0
        // The label takes the slack and wraps; the button hugs its title.
        // Deliberately NEVER hidden: UIStackView collapses a hidden arranged
        // subview in BOTH size and spacing, so the button would sit at the
        // leading edge until the first probe result arrived and then jump to
        // the trailing edge. Left visible with empty text it still absorbs the
        // slack (low hugging) and the button holds the trailing edge.
        serverStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        serverStatusLabel.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        checkButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        checkButton.setContentCompressionResistancePriority(
            .defaultHigh, for: .horizontal)

        checkButton.titleLabel?.font =
            UIFont.systemFont(ofSize: 13, weight: .semibold)
        checkButton.setTitle("Check server", for: .normal)
        checkButton.setTitleColor(SentinelTheme.primary, for: .normal)
        checkButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        checkButton.addTarget(
            self, action: #selector(checkServer), for: .touchUpInside)

        row.addArrangedSubview(serverStatusLabel)
        row.addArrangedSubview(checkButton)
        return row
    }

    /// Result of one `GET /api/v1/auth/status` probe.
    private enum Probe {
        case reachable(AuthStatus)
        /// The message to show. `probe(_:)` has already written it to the
        /// status line, so callers only need it for the error label.
        case failed(String)
    }

    /// Probes through the ONE endpoint the server answers WITHOUT a token
    /// (`ApiClientProtocol.authStatus`), so a failure is unambiguously the
    /// address / the box / the firewall / the Local Network permission — never
    /// the credentials. Writes its own status line and returns the outcome.
    @MainActor
    private func probe(_ base: String) async -> Probe {
        // PASS #14 (v15): NSLog at entry + per attempt. The capture has never
        // recorded which URL a tap actually probes — endpoint tokens are opaque
        // hashes (IPv4#832662db:8129) and the {sentinelcam} subsystem has
        // emitted zero lines to date, so "which base was typed" stayed open
        // since v12 (7d61f3cc vs 832662db).
        NSLog("%@", "probe: begin base=\(base)")
        guard !base.isEmpty else {
            setServerStatus("Enter a server URL first.", tint: SentinelTheme.error)
            return .failed("Enter a server URL first.")
        }
        probing = true
        checkButton.isEnabled = false
        setServerStatus("Checking \(base) …", tint: SentinelTheme.onSurface60)

        // PASS #15 (v16): fire the FRESH-SOCKET verdict alongside the HTTP
        // probe. A new NWConnection builds a new path evaluator (pass #13:
        // URLSession reuses its cached evaluator forever), so this is the
        // minimal experiment that can observe a re-read verdict from inside
        // this process. Result lands in the diag panel via the timer.
        if let u = URL(string: base), let host = u.host, !host.isEmpty {
            let port = UInt16(u.port ?? (u.scheme == "https" ? 443 : 80))
            Task.detached(priority: .utility) {
                let line = await ApiClient.tcpProbe(host: host, port: port)
                NSLog("%@", "tcpprobe: \(line)")
                ApiClient.diag.recordTCP(line)
            }
        }

        let outcome: Probe
        var attempt = 0
        probeRetry: while true {
            attempt += 1
            NSLog("probe: attempt=%d base=%@", attempt, base)
            let started = Date()
            do {
                let status = try await api.authStatus(serverUrl: base)
                NSLog("%@", "probe: ok base=\(base) users=\(status.usersCount)")
                let users = status.usersCount == 1 ? "1 user" : "\(status.usersCount) users"
                setServerStatus(
                    "Reachable — \(users) · \(status.expiresIn / 60) min tokens"
                    + " · remember \(status.rememberDays) d",
                    tint: SentinelTheme.secondary)
                outcome = .reachable(status)
                // PASS #19 (v20): the probe just SUCCEEDED — we are inside
                // the window in which fresh flows still pass (v19 evidence:
                // the window closes ~11 s later). Establish the persistent
                // link NOW, so login can ride an already-open flow after
                // the window closes. Result lands in the diag panel's
                // `link :` line via the timer.
                if let lu = URL(string: base), let lh = lu.host, !lh.isEmpty {
                    let lp = UInt16(lu.port ?? (lu.scheme == "https" ? 443 : 80))
                    Task.detached(priority: .utility) {
                        let line = await ApiClient.link.establish(host: lh, port: lp)
                        NSLog("link: %@", line)
                    }
                }
                break probeRetry
            } catch {
                let message = serverCheckMessage(error, base: base)
                // PASS #11: retry on SPEED, not on the code string.
                // PASS #12 AMENDMENT: waitsForConnectivity changed the shape
                // of the race death — no longer a ~15 ms -1009 but a 30.5 s
                // -1001 at the resource timeout (12:52:43.546 task <1>: C1
                // waited the full window while nehelper's "allowed by
                // preference" drain fell on dead children). The <2.5 s guard
                // therefore NEVER retried; the C2 connection at 12:52:45.4
                // was the user's re-tap 1.85 s after the error displayed.
                // Retry BOTH shapes now: fast deaths (<2.5 s) keep the
                // original three chances; timeout deaths (>25 s) get ONE
                // extra attempt so a stuck-verdict run can self-recover
                // while a truly dead box costs ~61 s worst case, not ~92 s.
                let elapsed = Date().timeIntervalSince(started)
                if (attempt < 3 && elapsed < 2.5) || (elapsed > 25 && attempt < 2) {
                    NSLog("probe: retry attempt=%d elapsed=%.1f err=%@", attempt, elapsed, message)
                    setServerStatus("Checking \(base) … (attempt \(attempt + 1)/3)",
                                    tint: SentinelTheme.onSurface60)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue probeRetry
                }
                setServerStatus(message, tint: SentinelTheme.error)
                outcome = .failed(message)
                break probeRetry
            }
        }

        probing = false
        checkButton.isEnabled = true
        return outcome
    }

    /// Maps a probe failure to text. `ApiClient` now wraps transport errors on
    /// `authStatus` as `ApiError.generic`, so the common "nothing answered"
    /// case arrives already-composed; the other cases mean we DID get an HTTP
    /// response, i.e. the box is up and something else is wrong.
    private func serverCheckMessage(_ error: Error, base: String) -> String {
        guard let apiError = error as? ApiError else {
            return error.localizedDescription.isEmpty
                ? "Cannot reach \(base)." : error.localizedDescription
        }
        switch apiError {
        case .generic(let message):
            return message
        case .login(let message):
            return "Server answered, but rejected the login: \(message)"
        case .authExpired(let detail):
            return detail.isEmpty
                ? "Server answered /auth/status with HTTP 401."
                : "Server answered /auth/status with HTTP 401 — \(detail)"
        }
    }

    private func setServerStatus(_ text: String, tint: UIColor) {
        serverStatusLabel.text = text
        serverStatusLabel.textColor = tint
        // No isHidden toggle — see buildServerStatusRow(). Empty text gives the
        // label zero width anyway, and hiding it would collapse the arranged
        // subview and shove the Check button across the row.
    }

    // MARK: - PASS #15 (v16) diagnostics panel

    private static let diagTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// Renders the diagnostics holder (mutated on the monitor queue and the
    /// probe task) onto the panel — main-thread only, via the 0.5 s timer.
    private func refreshDiag() {
        let s = ApiClient.diag.snapshot
        let statusWord: String
        switch s.status {
        case 1: statusWord = "1 satisfied"
        case 2: statusWord = "2 UNSATISFIED"
        case 3: statusWord = "3 requiresConn"
        default: statusWord = "0 none yet"
        }
        let stamp = s.lastAt.map { Self.diagTime.string(from: $0) } ?? "-"
        diagLabel.text =
            "diag v20\n"
            + "warm: status=\(statusWord) ifaces=[\(s.ifaces)]"
            + " wifi=\(s.wifi ? 1 : 0) n=\(s.updates) @\(stamp)\n"
            + "tcp : \(s.tcp)\n"
            + "link: \(ApiClient.link.line())"
    }

    @objc private func checkServer() {
        guard !probing, !busy else { return }
        Task { @MainActor in
            _ = await self.probe(ApiClient.normalizeUrl(self.serverUrl))
        }
    }

    /// Return in the address field = "done typing it": step to the username
    /// and verify the address in one gesture.
    @objc private func serverReturn() {
        usernameField.field.becomeFirstResponder()
        checkServer()
    }

    @objc private func fieldBeganEditing(_ sender: UITextField) {
        focusedField = sender
    }

    private func endSignInBusy() {
        busy = false
        signInButton.isEnabled = true
        signInButton.setTitle("Sign In", for: .normal)
    }

    @objc private func signInTapped() {
        // `if (busy) return@Button; busy = true; error = null`
        guard !busy, !probing else { return }
        busy = true
        errorText = nil
        errorLabel.isHidden = true
        signInButton.isEnabled = false
        signInButton.setTitle("Signing in…", for: .normal)
        view.endEditing(true)

        // Normalize ONCE, up front: the probe, the login and what we persist
        // must all see the SAME base. ApiClient.normalizeUrl adds the missing
        // scheme and strips trailing slashes — URLSession otherwise reads a
        // scheme-less "host:port" as a relative URL and fails to connect.
        let base = ApiClient.normalizeUrl(serverUrl)
        serverUrl = base
        serverField.field.text = base

        let user = username
        let pass = passwordField.field.text ?? ""
        let days = rememberDays
        let remember = rememberMe

        Task { @MainActor in
            // Step 1 — reachability. /auth/status needs no token, so a failure
            // here is the address/box/firewall and NOT a credentials problem.
            // Probing first is what stops a dead 192.168.2.50 from reading
            // exactly like a typo'd password.
            let outcome = await self.probe(base)
            if case let .failed(message) = outcome {
                self.errorText = message
                self.errorLabel.text = message
                self.errorLabel.isHidden = false
                self.endSignInBusy()
                return
            }

            // Step 2 — credentials.
            do {
                let result = try await self.api.login(
                    serverUrl: base, username: user, password: pass)
                // Persist in the SAME order as ConnectScreen.kt: url, token,
                // username, then remember-me window (ms-since-epoch expiry,
                // 86400000 ms/day).
                self.prefs.serverUrl = base
                self.prefs.token = result.token
                self.prefs.username = result.username
                if remember {
                    self.prefs.rememberDays = days
                    self.prefs.rememberExpiry =
                        Int64(Date().timeIntervalSince1970 * 1000)
                        + Int64(days) * 86_400_000
                }
                self.onConnected(base, result.token)
                return
            } catch {
                // LoginException → its message; anything else → message or
                // "Connection failed".
                if let apiError = error as? ApiError {
                    self.errorText = apiError.errorDescription
                } else {
                    self.errorText = error.localizedDescription.isEmpty
                        ? "Connection failed" : error.localizedDescription
                }
            }
            self.endSignInBusy()
            self.errorLabel.text = self.errorText
            self.errorLabel.isHidden = (self.errorText == nil)
        }
    }

    // MARK: - Keyboard

    private func observeKeyboard() {
        // Will* drives the animation; Did* re-runs the reveal once the frame
        // settles, which is what a rotation or a QuickType-bar correction
        // needs (Will* has already fired by then).
        for name in [UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardDidChangeFrameNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyboardChanged(_:)),
                name: name, object: nil)
        }
    }

    @objc private func keyboardChanged(_ note: Notification) {
        guard let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval
        else { return }
        // The notification's frame is in SCREEN coordinates; view.bounds is in
        // the VIEW's. Convert first — a SwiftUI host window, Split View or
        // Stage Manager all put the window at a non-zero origin, which made
        // the raw comparison over- or under-shoot the overlap.
        let endInView = view.convert(endFrame, from: nil)
        let overlap = max(0, view.bounds.maxY - endInView.minY)
        keyboardOverlap = overlap
        let curveRaw = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 0
        let curve = UIView.AnimationOptions(rawValue: curveRaw << 3)

        UIView.animate(withDuration: duration, delay: 0,
                       options: [.beginFromCurrentState, curve],
                       animations: {
            self.scrollView.contentInset.bottom = overlap + 24
            self.scrollView.verticalScrollIndicatorInsets.bottom = overlap
        }, completion: { _ in
            // The inset only SHRINKS the visible band — it never scrolls.
            // Reveal in the completion, once the band is its final size.
            self.revealFocusedField()
        })
    }

    /// Nudges the content offset so `focusedField` clears the keyboard.
    ///
    /// A UIScrollView's coordinate system IS its content coordinate system, so
    /// converting the field into it yields content coordinates directly.
    private func revealFocusedField() {
        guard keyboardOverlap > 0, let field = focusedField else { return }
        let rect = field.convert(field.bounds, to: scrollView)
        let top = scrollView.contentInset.top
        let visibleTop = scrollView.contentOffset.y + top
        let visibleBottom = visibleTop + max(
            0, scrollView.bounds.height - top - scrollView.contentInset.bottom)

        var dy: CGFloat = 0
        if rect.maxY > visibleBottom { dy = rect.maxY - visibleBottom }
        else if rect.minY < visibleTop { dy = rect.minY - visibleTop }
        guard dy != 0 else { return }

        let maxY = max(0, scrollView.contentSize.height
                            + scrollView.contentInset.bottom - scrollView.bounds.height)
        let target = min(max(scrollView.contentOffset.y + dy, -top), maxY)
        guard abs(target - scrollView.contentOffset.y) > 0.5 else { return }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: target), animated: true)
    }

    private func makeLabel(_ text: String, font: UIFont) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = font
        return l
    }
}

// MARK: - OutlinedField

/// OutlinedTextField stand-in: rounded 1 pt-border container, small label
/// on top, UITextField below. Container takes the Kotlin `surface` colors
/// (focused + unfocused), text takes `onSurface`.
///
/// SIZING RULE (2026-12-16): the field's height is the ONE required height in
/// the chain and the container DERIVES from it. The previous build pinned the
/// container to 60 pt and let the field take the remainder, which measured
/// 25 pt — under half the 44 pt HIG minimum — and left the box as the only
/// arranged subview in the outer stack with no required height of its own, so
/// any stretch the stack needed landed on the field instead of the box.
final class OutlinedField: UIView {
    let field = UITextField()
    let label = UILabel()

    /// Required text-field height. Container = 8 + label + 3 + 34 + 8 ≈ 66 pt.
    static let fieldHeight: CGFloat = 34

    init(placeholder: String, secure: Bool = false) {
        super.init(frame: .zero)
        layer.cornerRadius = 8
        layer.borderWidth = 1
        layer.borderColor = SentinelTheme.onSurface60.cgColor
        backgroundColor = SentinelTheme.surface

        label.text = placeholder
        label.font = SentinelTheme.labelSmall
        label.textColor = SentinelTheme.onSurface60
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        field.font = SentinelTheme.body
        field.textColor = SentinelTheme.onSurface
        field.tintColor = SentinelTheme.primary
        field.isSecureTextEntry = secure
        field.autocapitalizationType = .none
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)

        NSLayoutConstraint.activate([
            // Floor only — the real height comes from the chain below.
            heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            field.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 3),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            // REQUIRED, and the only height in the chain: the container is
            // DERIVED from the field, never the reverse.
            field.heightAnchor.constraint(equalToConstant: Self.fieldHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}