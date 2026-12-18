import UIKit

// MARK: - EventsScreen (mirrors ui/screens/EventsScreen.kt)
//
// Card list of recorded events: camera id, LOCAL datetime formatted
// "MMM d  HH:mm:ss" (Java pattern with TWO spaces before the time — kept
// verbatim), a kind badge colored manual=#4DD0B1 / motion=#FF8A80 /
// anything else gray, duration "%.1fs", and score "%.1f%%" shown only
// when > 0. Loading spinner / centered error / "No events recorded" empty
// states, back bar like the detail screen.
//
// Timestamp parsing: the server writes Java `Instant.parse` strings
// ("2026-12-13T21:40:56Z", possibly with fractional seconds). Both
// ISO-8601 variants are tried; on failure the raw string is shown (the
// Kotlin try/catch did exactly that).

public final class EventsScreenViewController: UIViewController {

    private let serverUrl: String
    private let token: String
    private let api: ApiClientProtocol

    private var events: [EventInfo] = []
    private var errorText: String?

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private let emptyLabel = UILabel()
    private lazy var tableView: UITableView = {
        let tv = UITableView(frame: .zero, style: .plain)
        tv.backgroundColor = .clear
        tv.separatorStyle = .none
        tv.register(EventCell.self, forCellReuseIdentifier: EventCell.reuseID)
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.isHidden = true
        return tv
    }()

    private lazy var dateFormatter: DateFormatter = {
        // Java: DateTimeFormatter.ofPattern("MMM d  HH:mm:ss")
        // .withZone(ZoneId.systemDefault()) — note the double space.
        let f = DateFormatter()
        f.locale = .current
        f.timeZone = .current
        f.dateFormat = "MMM d  HH:mm:ss"
        return f
    }()

    public init(serverUrl: String, token: String, api: ApiClientProtocol) {
        self.serverUrl = serverUrl
        self.token = token
        self.api = api
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = SentinelTheme.background
        buildUI()
        tableView.dataSource = self
        tableView.delegate = self
        load()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }
    private func buildUI() {
        let back = UIButton(type: .system)
        back.setTitle("← Back", for: .normal)
        back.titleLabel?.font = SentinelTheme.body
        back.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: back)
        navigationItem.title = "Events"
        navigationItem.largeTitleDisplayMode = .never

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

        emptyLabel.text = "No events recorded"
        emptyLabel.font = SentinelTheme.body
        emptyLabel.textColor = SentinelTheme.onBackground
        emptyLabel.textAlignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            errorLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            tableView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func load() {
        spinner.startAnimating()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Default limit 50 (Android parity).
                self.events = try await self.api.events(
                    serverUrl: self.serverUrl, token: self.token, limit: 50)
            } catch {
                self.errorText = error.localizedDescription
                self.errorLabel.text = self.errorText
                self.errorLabel.isHidden = false
            }
            self.spinner.stopAnimating()
            let showTable = self.errorText == nil && !self.events.isEmpty
            self.tableView.isHidden = !showTable
            self.emptyLabel.isHidden = (showTable || self.errorText != nil)
        }
    }

    fileprivate func formatTimestamp(_ startUtc: String) -> String {
        // Instant.parse parity: Z-suffixed ISO-8601, optional fraction.
        for pattern in ["yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = pattern
            if let date = f.date(from: startUtc) {
                return dateFormatter.string(from: date)
            }
        }
        return startUtc   // unparseable: show the raw string, like Kotlin
    }

    @objc private func backTapped() {
        _ = navigationController?.popViewController(animated: true)
    }
}
// MARK: - Table

extension EventsScreenViewController: UITableViewDataSource, UITableViewDelegate {
    public func tableView(_ t: UITableView, numberOfRowsInSection section: Int) -> Int {
        events.count
    }

    public func tableView(_ t: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = t.dequeueReusableCell(
            withIdentifier: EventCell.reuseID, for: indexPath) as! EventCell
        let ev = events[indexPath.item]
        let whenText = formatTimestamp(ev.startUtc)
        let kindColor: UIColor = switch ev.kind {
            case "manual": SentinelTheme.eventManual
            case "motion": SentinelTheme.eventMotion
            default: SentinelTheme.eventOther
        }
        cell.configure(
            cameraId: ev.cameraId,
            whenText: whenText,
            kind: ev.kind,
            kindColor: kindColor,
            durationText: String(format: "%.1fs", ev.durationS),
            scoreText: ev.score > 0 ? String(format: "%.1f%%", ev.score) : nil)
        return cell
    }
}

// MARK: - EventCell

/// EventRow card: left column (camera id / datetime), right column
/// (kind label / duration / score) — SpaceBetween, 12 pt padding.
final class EventCell: UITableViewCell {
    static let reuseID = "EventCell"

    private let card = UIView()
    private let cameraLabel = UILabel()
    private let whenLabel = UILabel()
    private let kindLabel = UILabel()
    private let durationLabel = UILabel()
    private let scoreLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.layoutMargins = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)

        card.backgroundColor = SentinelTheme.surface
        card.layer.cornerRadius = 12
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        cameraLabel.font = SentinelTheme.titleSmall
        cameraLabel.textColor = SentinelTheme.onSurface
        whenLabel.font = SentinelTheme.body
        whenLabel.textColor = SentinelTheme.onSurface60
        kindLabel.font = SentinelTheme.labelSmall
        kindLabel.textAlignment = .right
        durationLabel.font = SentinelTheme.body
        durationLabel.textColor = SentinelTheme.onSurface
        durationLabel.textAlignment = .right
        scoreLabel.font = SentinelTheme.labelSmall
        scoreLabel.textColor = SentinelTheme.onSurface50
        scoreLabel.textAlignment = .right
        for l in [cameraLabel, whenLabel, kindLabel, durationLabel, scoreLabel] {
            l.translatesAutoresizingMaskIntoConstraints = false
        }

        let left = UIStackView(arrangedSubviews: [cameraLabel, whenLabel])
        left.axis = .vertical
        left.spacing = 2
        left.translatesAutoresizingMaskIntoConstraints = false
        let right = UIStackView(arrangedSubviews: [kindLabel, durationLabel, scoreLabel])
        right.axis = .vertical
        right.spacing = 2
        right.alignment = .trailing
        right.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(left)
        card.addSubview(right)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            card.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
            card.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),

            left.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            left.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            left.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            right.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            right.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            right.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(cameraId: String, whenText: String, kind: String,
                   kindColor: UIColor, durationText: String, scoreText: String?) {
        cameraLabel.text = cameraId
        whenLabel.text = whenText
        kindLabel.text = kind
        kindLabel.textColor = kindColor
        durationLabel.text = durationText
        scoreLabel.text = scoreText
        scoreLabel.isHidden = (scoreText == nil)
    }
}