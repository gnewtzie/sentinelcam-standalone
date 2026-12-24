import Foundation
import Network

// MARK: - ApiClient (port of ApiClient.kt)
//
// Thin REST client over the SentinelCam embedded API. Conforms to the
// uikit-owned `ApiClientProtocol` (Data/ApiClientProtocol.swift) and
// returns the canonical models from Data/Models.swift — nothing is
// re-declared here.
//
// JSON strategy (documented choice): MANUAL parsing via JSONSerialization,
// not Codable. Rationale, mirroring ApiClient.kt field-for-field: the
// Kotlin client reads every field with org.json `optString/optInt/
// optBoolean` lenient defaults (`expires_in` 43200, `remember_days` 30,
// `role` "admin", username falls back to the typed value, ...). Codable
// would either force throws on every missing key or require a pile of
// optional-wrapped DTOs; the lenient casts below are the exact
// counterpart of `optXxx(key, default)` and keep the 401-before-parse
// rule (the 2026-12-13 org.json-leak lesson) in one place.
//
// Transport mapping: OkHttp connect 10 s / read 30 s →
// `timeoutIntervalForRequest = 10` / `timeoutIntervalForResource = 30`
// on a dedicated ephemeral session config (boundary_analysis §6).

// MARK: - PathDiagnostics (PASS #15, v16)
//
// Thread-safe holder for the two verdicts ConnectScreen renders on screen:
//
//   warm: status=<1 satisfied|2 UNSATISFIED|3 requiresConn> ifaces=[…] wifi=… n=… @HH:mm:ss
//   tcp : <result of the fresh NWConnection probe>
//
// WHY ON SCREEN (PASS #15 finding, 15:00–15:12 window of
// v4_syslog_full.log): the capture carries ZERO lines from the dev-run app
// process — the app logs as "SentinelCam{UIKitCore}[pid]" (seen in the
// separate _trace capture at 13:14:12) and that process name never appears
// in the full capture even while the nwpath error was visibly on screen.
// So v14/v15's "zero pathwarm lines" verdicts were UNDECIDABLE, not
// negative: stale binary, no-delivery, and capture-blindness were all
// consistent with the data. v16 stops depending on the capture: the panel
// proves (a) the binary is v16, (b) what NWPathMonitor reports, and (c)
// what a FRESH NWConnection reports — the pass #13 finding says each
// connection reuses a cached path evaluator, so a brand-new NWConnection
// is exactly the lever that can re-read the verdict.
public final class PathDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var _status = 0          // numeric path status (1/2/3, nw_path_status_t numbering); 0 = none yet
    private var _ifaces = "-"
    private var _wifi = false
    private var _updates = 0
    private var _lastAt: Date?
    private var _tcp = "not run"

    public func record(status: Int, ifaces: String, wifi: Bool) {
        lock.lock(); defer { lock.unlock() }
        _status = status
        _ifaces = ifaces
        _wifi = wifi
        _updates += 1
        _lastAt = Date()
    }

    public func recordTCP(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        _tcp = line
    }

    public var snapshot: (status: Int, ifaces: String, wifi: Bool,
                          updates: Int, lastAt: Date?, tcp: String) {
        lock.lock(); defer { lock.unlock() }
        return (_status, _ifaces, _wifi, _updates, _lastAt, _tcp)
    }
}

public final class ApiClient: ApiClientProtocol {

    private let http: URLSession

    /// PASS #12 (v13): process-lifetime path monitor — rationale in `init()`.
    /// Stored properties so it is retained (and never deinit'd mid-evaluation);
    /// `warmQueue` is the serial queue its handlers run on.
    private let warmMonitor: NWPathMonitor
    private let warmQueue: DispatchQueue

    /// PASS #15 (v16): process-lifetime diagnostics holder. Rendered on
    /// screen by ConnectScreen's timer — see the class comment below.
    public static let diag = PathDiagnostics()

    /// PASS #19 (v20): the process-lifetime persistent connection. Created
    /// the moment a probe succeeds (inside the provisional window) and
    /// reused for login — class comment on PersistentLink for the evidence.
    public static let link = PersistentLink()

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10     // OkHttp connectTimeout
        config.timeoutIntervalForResource = 30    // OkHttp readTimeout
        // PASS #11 (2026-12-17 iPad, v4_syslog_full.log): hold the task until
        // a path actually arrives. iOS Local Network privacy hands its verdict
        // back asynchronously — nehelper's "Draining … allowed: 1" lands
        // 15-30 ms after flow start — and a plain config starts the connection
        // instantly: the resolver child's one-shot path evaluation reads
        // "unsatisfied (Local network prohibited)", fails terminally, and the
        // whole task is -1009 [1:50] ~13 ms later. The grant then drains to
        // already-dead flows (syslog shows "Displayed prompt" logged AFTER the
        // task's "finished with error", and a probe 5 s after tapping Allow
        // dying identically — the drain never persists into the app's NECP
        // state, so re-tapping can never win the race). Waiting for
        // connectivity keeps the task alive across the verdict window instead
        // of racing it; worst case a dead box now costs the timeout instead
        // of the 15 ms death.
        config.waitsForConnectivity = true
        http = URLSession(configuration: config)

        // PASS #12 (2026-12-17 12:52:13 tap, pid 3574 — v12 field verdict):
        // waitsForConnectivity stopped the 13 ms death — C1 SURVIVED its
        // child's failure (reset_mode → "waiting parent-flow") and waited —
        // but the task still ended -1001 at the 30 s resource timeout, and a
        // re-tap 32 s later (C2) died IDENTICALLY. The verdict isn't even
        // the prompt's anymore: nehelper answered "Local network allowed by
        // preference" (the 11:25 Allow carried across dev-run bundle ids via
        // the code-signature binding registered at import time — "Populating
        // the cache with 1 UUID(s) for …hfiadgs…SentinelCam") and "Drained 2
        // local network replies" ~36 ms after flow start. The drain keeps
        // losing to the resolver child, which dies terminally 7 ms in
        // ("failed path (unsatisfied (Local network prohibited))"), so the
        // replies are never consumed, the verdict cache never warms, and
        // EVERY new flow — however late — re-arms the same race. The waiting
        // parent never re-requests (30 s of total silence on C1).
        //
        // The lever: a LIVING CONSUMER. This monitor runs the same
        // nw_path_necp_check_for_updates → nehelper request as any flow's
        // evaluation, but its consumer outlives the whole app — so when the
        // drain lands (~30 ms after app launch) it is absorbed instead of
        // dropped, and by the time the user taps, the verdict should already
        // be cached. If the reply turns out to be strictly per-flow, this is
        // a no-op: one idle queue, no traffic, no timers.
        warmQueue = DispatchQueue(label: "sentinelcam.pathwarm")
        warmMonitor = NWPathMonitor()
        warmMonitor.pathUpdateHandler = { path in
            // PASS #13 diagnostic (2026-12-17 14:09 tap, pid 3644): the
            // v12+v13 dissections proved nehelper computes the verdict and
            // DRAINS it (7 replies across three drains) while every flow
            // still evaluates "unsatisfied (Local network prohibited)" —
            // and C2 REUSED C1's cached path evaluator (uuid 65C60392,
            // alloc'd 14:09:48.647, dealloc'd 14:10:59.816) 31 s later
            // without ever re-reading the verdict. One reply even drained
            // onto C2's LIVE parent waiter (Drained 1, C2.1.1 already dead)
            // and the path never flipped. So the reply delivery target is
            // no longer in doubt — the broken link is the app-side path
            // cache. The monitor is the only consumer whose lifetime spans
            // the drain; if its handler ever fires .satisfied where the
            // connection-level path says prohibited, monitors DO receive
            // the verdict and only the flow-evaluator cache is stale.
            // Numeric status WITHOUT touching NWPath.Status.rawValue: that
            // member does not exist on the field SDK (confirmed on-device,
            // PASS #18: "NWPath.Status has no member 'rawValue'"), and NWPath
            // never hands us the underlying nw_path_t, so nw_path_get_status()
            // is not reachable from this handler either. An explicit case
            // switch is compile-safe and keeps the numbering identical to
            // nw_path_status_t and to every previous capture:
            // 1=satisfied 2=unsatisfied 3=requiresConnection
            // FIELD SDK FACT (v18 error, line 162): Status also has NO
            // .unspecified case — only the three above. Plain default (NOT
            // @unknown default: valid on frozen and non-frozen surfaces alike)
            // maps anything else to -1.
            let statusNum: Int
            switch path.status {
            case .satisfied:          statusNum = 1
            case .unsatisfied:        statusNum = 2
            case .requiresConnection: statusNum = 3
            default:                  statusNum = -1
            }
            NSLog("pathwarm: cb status=%ld", statusNum)
            let ifaces = path.availableInterfaces.map { $0.name }.joined(separator: ",")
            let wifi = path.usesInterfaceType(.wifi)
            NSLog("pathwarm: ifaces=[%@] wifi=%d",
                  ifaces, wifi ? 1 : 0)
            // PASS #15 (v16): also publish to the ON-SCREEN panel. The
            // v4_syslog capture has never carried a single line from the
            // dev-run app process ("SentinelCam{...}" lines exist only in the
            // separate _trace capture from 13:14), so marker-absence in that
            // file proved nothing about which binary ran. The screen is now
            // the evidence channel.
            ApiClient.diag.record(status: statusNum,
                                  ifaces: ifaces, wifi: wifi)
        }
        warmMonitor.start(queue: warmQueue)
        // Proof-of-construction: if THIS line is missing from the capture, the
        // running binary predates v15 (stale document / failed import) or
        // ApiClient was never constructed — not a monitor-delivery problem.
        NSLog("pathwarm: monitor started")
    }

    // MARK: URL normalization

    /// Normalize a user-supplied server URL: ensure a scheme, strip
    /// trailing slashes. "192.168.1.65:8129" → "http://192.168.1.65:8129".
    /// URLSession treats a scheme-less "host:port" as a relative URL and
    /// fails to connect, so the scheme must be present before any request.
    /// (Verbatim port of ApiClient.normalizeUrl; also used by
    /// LiveStreamImpl to build the ws:// URL from an http/https base.)
    static func normalizeUrl(_ url: String) -> String {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        if u.isEmpty { return u }
        if !u.hasPrefix("http://") && !u.hasPrefix("https://") &&
            !u.hasPrefix("ws://") && !u.hasPrefix("wss://") {
            u = "http://\(u)"
        }
        return u
    }

    /// The one "cannot reach" sentence, shared by `login()` and the connect
    /// form's `authStatus()` reachability probe so the two can never drift.
    /// Verbatim from the literal that used to be inlined in `login()`.
    private static func unreachableMessage(base: String, kind: String) -> String {
        "Cannot reach \(base) (\(kind)). Check the address/port, that this device is on the same network as the server, and that the server firewall allows the port (iOS: Settings ▸ Privacy & Security ▸ Local Network must allow SentinelCam)."
    }

    // MARK: Low-level request

    private enum HTTPError: Error { case transport(String) }

    /// Returns (body, statusCode). `body` is empty when the response has
    /// no body; `statusCode` is -1 when the response is not an
    /// HTTPURLResponse (never observed in practice; keeps the 401 checks
    /// total). A socket-level failure (no HTTP response at all) throws
    /// `HTTPError.transport` — login() is the only caller that wraps it.
    private func request(_ url: String, method: String = "GET",
                         body: String? = nil, token: String = "") async throws -> (Data, Int) {
        guard let u = URL(string: url) else { throw ApiError.generic("Bad URL: \(url)") }
        var req = URLRequest(url: u)
        req.httpMethod = body != nil ? "POST" : method
        if !token.trimmingCharacters(in: .whitespaces).isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body.utf8)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await http.data(for: req)
        } catch {
            // THE `kind` STRING IS A CODE, NOT A CLASS NAME (2026-12-17 iPad pass #5).
            // `type(of:)` on a URLSession failure reports the ObjC BRIDGE class, so the
            // status line read "(NSURLError)" with no code at all - and the code IS the
            // whole diagnosis: -1009 = nothing answered (wrong subnet / Local Network
            // denied), -1001 = it answered eventually (timeout), -1003 = the name
            // resolved but nothing is listening. Unwrap the NSError and name it.
            //
            // NOTE: plain NSError, NOT `URLError.Code`. The first attempt here used
            // `URLError.Code(rawValue:)` + `.localizedDescription` and the macOS
            // runner rejected both halves: that initializer is NON-FAILABLE (so
            // `let c = ...` cannot conditionally bind) and `Code` has no
            // `localizedDescription` member at all -- only `description`. The NSError
            // carries the actual sentence, which is what the status line needs.
            let ns = error as NSError
            let kind: String
            if ns.domain == NSURLErrorDomain {
                kind = "URLError \(ns.code) (\(ns.localizedDescription))"
            } else {
                kind = String(describing: type(of: error))
            }
            throw HTTPError.transport(kind)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (data, status)
    }

    /// 401 -> the canonical `ApiError.authExpired` carrying the server's
    /// `error` text. Without the status check BEFORE parsing, an array
    /// decode over an error object leaks the raw parser message into the
    /// UI ("Value {"error":"missing or invalid credentials"} ... cannot
    /// be converted" — the 2026-12-13 org.json leak).
    private func authExpired(body: Data) -> ApiError {
        let detail = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String ?? ""
        return .authExpired(serverDetail: detail)
    }

    private func getJson(_ url: String, token: String) async throws -> [String: Any] {
        let (body, status) = try await request(url, token: token)
        if status == 401 { throw authExpired(body: body) }
        let raw = body.isEmpty ? Data("{}".utf8) : body
        guard let j = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            throw ApiError.generic("Value \(String(data: body, encoding: .utf8) ?? "?") cannot be converted to JSONObject")
        }
        return j
    }

    private func getArray(_ url: String, token: String) async throws -> [[String: Any]] {
        let (body, status) = try await request(url, token: token)
        if status == 401 { throw authExpired(body: body) }
        let raw = body.isEmpty ? Data("[]".utf8) : body
        guard let arr = (try? JSONSerialization.jsonObject(with: raw)) as? [Any] else {
            throw ApiError.generic("Value \(String(data: body, encoding: .utf8) ?? "?") cannot be converted to JSONArray")
        }
        return arr.compactMap { $0 as? [String: Any] }
    }

    // MARK: ApiClientProtocol

    public func login(serverUrl: String, username: String, password: String) async throws -> LoginResult {
        let base = ApiClient.normalizeUrl(serverUrl)
        var payload: [String: Any] = ["password": password]
        // Username key OMITTED when blank — legacy single-password servers
        // ignore it (ApiClient.kt put it only when isNotBlank).
        if !username.trimmingCharacters(in: .whitespaces).isEmpty {
            payload["username"] = username
        }
        let body = String(data: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8),
                          encoding: .utf8) ?? "{}"

        // A transport-level failure here means no HTTP response at all:
        // wrong address/subnet (classic trap: the server box has several
        // adapters and the typed IP is not on this device's network),
        // server down, a firewall drop, or — iOS-only — the local-network
        // permission denied (Settings ▸ Privacy ▸ Local Network). OkHttp's
        // raw message ("Failed to connect to /192.168.1.65:8129") was
        // cryptic; the server's own startup log prints the right
        // candidates — the local-network hint joins the guidance (R2).
        // PASS #19 (v20): the persistent-link transport FIRST. The 18:23–18:26
        // v19 field run proved fresh flows are gated ~11 s after the first
        // success (ENETDOWN/WAITING on new NWConnections, -1001 on URLSession
        // tasks; the one wire-visible connection WAS the first flow). Login no
        // longer mints a flow: if the link established during the probe's
        // success window is still alive, the POST rides over it. ANY link
        // failure (not ready / socket / deadline) falls through to the
        // original URLSession path unchanged — v20 can never be worse than v19.
        if let r = try? await ApiClient.link.httpPOST(url: "\(base)/api/v1/auth/login",
                                                      body: body) {
            NSLog("loginNW: over persistent link status=%ld len=%ld",
                  r.1, r.0.count)
            let (nwData, nwStatus) = r
            if nwStatus < 200 || nwStatus >= 300 {
                let err = ((try? JSONSerialization.jsonObject(
                    with: nwData.isEmpty ? Data() : nwData) as? [String: Any])?["error"]
                    as? String) ?? "HTTP \(nwStatus)"
                throw ApiError.login(message: err)
            }
            let raw = nwData.isEmpty ? Data("{}".utf8) : nwData
            let j = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
            return LoginResult(
                token: j["token"] as? String ?? "",
                username: j["username"] as? String ?? username,
                role: j["role"] as? String ?? "admin")
        }
        NSLog("loginNW: link unavailable or failed — falling back to URLSession")

        let resp: (Data, Int)
        do {
            resp = try await request("\(base)/api/v1/auth/login", body: body)
        } catch HTTPError.transport(let kind) {
            throw ApiError.login(
                message: ApiClient.unreachableMessage(base: base, kind: kind))
        }
        let (data, status) = resp
        if status < 200 || status >= 300 {
            let err = ((try? JSONSerialization.jsonObject(with: data.isEmpty ? Data() : data) as? [String: Any])?["error"] as? String) ?? "HTTP \(status)"
            throw ApiError.login(message: err)
        }
        let raw = data.isEmpty ? Data("{}".utf8) : data
        let j = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        return LoginResult(
            token: j["token"] as? String ?? "",
            username: j["username"] as? String ?? username,
            role: j["role"] as? String ?? "admin")
    }

    public func authStatus(serverUrl: String) async throws -> AuthStatus {
        let base = ApiClient.normalizeUrl(serverUrl)
        // Transport wrapping, same as login(). Without it a probe against a
        // dead box throws `HTTPError.transport` — a PRIVATE enum with no
        // LocalizedError conformance — which the only thing that can render it
        // is "The operation could not be completed." The connect form's
        // reachability probe needs the real sentence, so it gets the same
        // wrapping, delivered as ApiError.generic: that adds NO new case to
        // the public enum, so it ripples into no other switch.
        let j: [String: Any]
        do {
            j = try await getJson("\(base)/api/v1/auth/status", token: "")
        } catch HTTPError.transport(let kind) {
            throw ApiError.generic(
                ApiClient.unreachableMessage(base: base, kind: kind))
        }
        return AuthStatus(
            passwordSet: j["password_set"] as? Bool ?? false,
            tokenAuth: j["token_auth"] as? Bool ?? false,
            expiresIn: j["expires_in"] as? Int ?? 43200,
            usersCount: j["users_count"] as? Int ?? 0,
            rememberDays: j["remember_days"] as? Int ?? 30)
    }

    public func cameras(serverUrl: String, token: String) async throws -> [CameraInfo] {
        let arr = try await getArray("\(ApiClient.normalizeUrl(serverUrl))/api/v1/cameras", token: token)
        return arr.map { j in
            CameraInfo(
                id: j["id"] as? String ?? "",
                online: j["online"] as? Bool ?? false,
                codec: j["codec"] as? String ?? "",
                width: j["width"] as? Int ?? 0,
                height: j["height"] as? Int ?? 0,
                sub: j["sub"] as? Bool ?? false,
                // `managed` default false — index-only ghosts land here and
                // the live grid's filterLive() keeps them off the tiles.
                managed: j["managed"] as? Bool ?? false)
        }
    }

    public func events(serverUrl: String, token: String, limit: Int = 50) async throws -> [EventInfo] {
        let arr = try await getArray("\(ApiClient.normalizeUrl(serverUrl))/api/v1/events?limit=\(limit)", token: token)
        return arr.map { j in
            EventInfo(
                clipId: j["clip_id"] as? String ?? "",
                cameraId: j["camera_id"] as? String ?? "",
                kind: j["kind"] as? String ?? "",
                startUtc: j["start_utc"] as? String ?? "",
                endUtc: j["end_utc"] as? String ?? "",
                durationS: j["duration_s"] as? Double ?? 0.0,
                score: j["score"] as? Double ?? 0.0,
                path: j["path"] as? String ?? "")
        }
    }

    /// Fire a clip capture: POST {base}/api/v1/cameras/{id}/capture body
    /// "{}". Response ignored (best-effort, Android parity) — the button
    /// state is driven by the WS `didCapture` control frame, not this call.
    public func capture(serverUrl: String, cameraId: String, token: String) async throws {
        let enc = cameraId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cameraId
        _ = try await postJson(url: "\(ApiClient.normalizeUrl(serverUrl))/api/v1/cameras/\(enc)/capture",
                               body: "{}", token: token)
    }

    /// Generic authenticated POST (parity with ApiClient.postJson). Note
    /// Kotlin's postJson does NOT do the 401 check — mirrored exactly (the
    /// capture path is fire-and-forget; the grid's auth-expired bounce
    /// rides the GETs).
    public func postJson(url: String, body: String, token: String) async throws -> [String: Any] {
        let (data, _) = try await request(url, method: "POST", body: body, token: token)
        let raw = data.isEmpty ? Data("{}".utf8) : data
        return (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    // MARK: Extra (ApiClient.kt parity, not in the protocol)

    /// GET {base}/api/v1/system/status — unauthenticated system JSON.
    func systemStatus(serverUrl: String) async throws -> [String: Any] {
        try await getJson("\(ApiClient.normalizeUrl(serverUrl))/api/v1/system/status", token: "")
    }

    // MARK: PASS #15 (v16) — the fix lever, rendered on screen

    /// ONE fresh TCP connection to host:port via NWConnection, returning a
    /// human-readable verdict line for the ConnectScreen diagnostics panel.
    ///
    /// WHY THIS EXISTS (pass #13 dissection): every URLSession flow reuses a
    /// cached path evaluator that read "unsatisfied (Local network
    /// prohibited)" once and never re-read the verdict — nehelper drains the
    /// allow-reply onto dead children. A brand-new NWConnection creates a
    /// brand-new path evaluator, so this probe is the minimal experiment
    /// that can observe a fresh verdict from inside this process:
    ///   - "OK in N ms"  → the server IS reachable from this process; the
    ///                     prohibition is a per-flow cache artifact and the
    ///                     transport can be moved to NWConnection.
    ///   - "WAITING e"   → the fresh evaluator ALSO saw a blocked path
    ///                     (typically the Local-Network gate re-arming);
    ///                     prohibition is process-real, not just cached.
    ///   - "FAILED e"    → the evaluator actively rejected (e carries the
    ///                     POSIX/NW error: 61 = connect refused, 65 = no
    ///                     route, -995-ish NW errors name the gate).
    ///   - "TIMEOUT"     → evaluator never returned a state (gate stuck).
    /// Static: uses no instance state, so it stays callable even if the
    /// protocol never grows this method.
    public static func tcpProbe(host: String, port: UInt16,
                                timeout: TimeInterval = 5) async -> String {
        // Single-resume guard: the state handler, the timeout, and a
        // .cancelled callback can all race for the continuation.
        final class Once {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = Once()
        return await withCheckedContinuation {
            (cont: CheckedContinuation<String, Never>) in
            let queue = DispatchQueue(label: "sentinelcam.tcpprobe")
            // NOTE: NWEndpoint.Host auto-converts string LITERALS (via
            // ExpressibleByStringLiteral) but a String VARIABLE constructor is
            // not guaranteed across SDK revisions — so the endpoint is built
            // from a URL instead. NWEndpoint.url(URL) and
            // NWConnection(to:using:) are stable documented API. `host` came
            // out of URLComponents/URL parsing upstream (ConnectScreen), so
            // it is IPv4-clean here; anything unparseable lands in the guard.
            guard let u = URL(string: "http://\(host):\(port)") else {
                cont.resume(returning: "tcp \(host):\(port) BAD HOST/PORT")
                return
            }
            let conn = NWConnection(to: .url(u), using: .tcp)
            let started = Date()
            func finish(_ verdict: String) {
                guard once.claim() else { return }
                conn.cancel()
                cont.resume(returning: verdict)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    finish("OK in \(ms) ms — server reachable from this process")
                case .waiting(let e):
                    finish("WAITING (\(e)) — fresh evaluator also sees the path blocked")
                case .failed(let e):
                    finish("FAILED (\(e))")
                default:
                    break  // .setup / .preparing — wait
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish("TIMEOUT after \(Int(timeout)) s — evaluator never returned a state")
            }
        }
    }
}

// MARK: - PersistentLink (PASS #19, v20)
//
// ONE long-lived NWConnection to the server, established the moment a
// probe succeeds — i.e. INSIDE the provisional window in which fresh
// flows still pass — and reused for the process lifetime. Login rides
// over THIS flow instead of minting a new one.
//
// FIELD EVIDENCE (2026-12-17 18:23–18:26, v19; syslog section S3 + the PC
// netstat watcher):
//   18:23:59  probe: ok users=2 + tcpprobe: OK in 4 ms — first flow PASSES
//   18:24:10  tcpprobe: WAITING (POSIX 50 Network is down) — fresh flows BLOCKED
//   18:24:41  URLError -1001 after 30 s; 18:25:20 identical; re-tap identical.
//   Watcher: the 18:23:59 connection is the ONLY tuple that ever reached the
//   wire (272 TIME_WAIT samples of 192.168.2.143:55282, nothing else), while
//   the app's own monitor kept reporting satisfied/en0/wifi throughout.
// So the gate re-arms per FRESH flow ~11 s after the first success. v20 bets
// that an ALREADY-ESTABLISHED flow is not retroactively killed: it is opened
// inside the window and reused. Its survival IS the experiment — the panel's
// `link :` line reports the flow's state and traffic counters over time, and
// login falls back to the old URLSession path on any link failure, so v20 can
// never be worse than v19.
public final class PersistentLink: @unchecked Sendable {

    enum LinkError: Error {
        case notReady            // no live flow — caller falls back to URLSession
        case bad(String)         // malformed URL / request / response
        case io(String)          // socket error or deadline hit
        case eof                 // server closed mid-response
    }

    /// Single-resume guard: NWConnection callbacks, the deadline block, and a
    /// .cancelled state can all race for one continuation (same shape as
    /// tcpProbe's `Once`).
    private final class LinkOnce {
        private let lk = NSLock()
        private var done = false
        func claim() -> Bool {
            lk.lock(); defer { lk.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private let lock = NSLock()
    private var conn: NWConnection?
    private var ready = false
    private var busy = false
    private var host = ""
    private var port: UInt16 = 0
    private var readySince: Date?
    // diag-panel state line parts (all mutated under `lock`)
    private var stateWord = "not established"
    private var stamp = "-"
    private var sentCount = 0
    private var recvCount = 0

    private static let stampFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// One-line verdict for the ConnectScreen panel: state + last-change
    /// time + traffic counters. Cheap, lock-guarded, always renderable.
    public func line() -> String {
        lock.lock(); defer { lock.unlock() }
        return "\(stateWord) @\(stamp) sent=\(sentCount) recv=\(recvCount)"
    }

    private func mark(_ word: String) {
        lock.lock()
        stateWord = word
        stamp = Self.stampFmt.string(from: Date())
        lock.unlock()
    }

    private func bumpTraffic(sent: Int, recv: Int) {
        lock.lock()
        sentCount += sent
        recvCount += recv
        lock.unlock()
    }

    private func currentConn() -> NWConnection? {
        lock.lock(); defer { lock.unlock() }
        return conn
    }
    /// Establish (or report) the persistent connection. Safe to call any
    /// number of times: an existing READY connection to the SAME target is
    /// reported and reused, never churned — churning would mint a fresh
    /// flow, exactly what the gate blocks.
    public func establish(host: String, port: UInt16) async -> String {
        lock.lock()
        if ready, conn != nil, self.host == host, self.port == port {
            let age = readySince.map { Int(Date().timeIntervalSince($0)) } ?? -1
            lock.unlock()
            return "already ready, age \(age)s — reusing established flow"
        }
        let stale = conn
        conn = nil; ready = false; busy = false
        lock.unlock()
        stale?.cancel()   // its handler fires .cancelled — ignored below

        guard let u = URL(string: "http://\(host):\(port)") else {
            mark("BAD HOST/PORT")
            return line()
        }
        return await connectAwait(u, host: host, port: port)
    }

    private func connectAwait(_ u: URL, host: String, port: UInt16) async -> String {
        let once = LinkOnce()
        let c = NWConnection(to: .url(u), using: .tcp)
        let started = Date()
        return await withCheckedContinuation {
            (cont: CheckedContinuation<String, Never>) in
            let q = DispatchQueue(label: "sentinelcam.link")
            c.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard once.claim() else { return }
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    self?.lock.lock()
                    self?.conn = c
                    self?.ready = true
                    self?.busy = false
                    self?.host = host
                    self?.port = port
                    self?.readySince = Date()
                    self?.lock.unlock()
                    self?.mark("ready in \(ms) ms")
                    cont.resume(returning:
                        "established in \(ms) ms — flow kept open for login")
                case .waiting(let e):
                    guard once.claim() else { return }
                    self?.mark("WAITING (\(e))")
                    c.cancel()
                    cont.resume(returning:
                        "WAITING (\(e)) — gate still blocking fresh flows")
                case .failed(let e):
                    guard once.claim() else { return }
                    self?.mark("FAILED (\(e))")
                    cont.resume(returning: "FAILED (\(e))")
                default:
                    break  // .setup / .preparing / .cancelled — wait
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 5) { [weak self] in
                if once.claim() {
                    c.cancel()
                    self?.mark("TIMEOUT")
                    cont.resume(returning:
                        "TIMEOUT after 5 s — evaluator never returned a state")
                }
            }
        }
    }
    /// POST one HTTP/1.1 request over the established flow. Throws
    /// LinkError.notReady when no live flow to THIS host:port exists (login
    /// then falls back to the URLSession path), LinkError.io on socket
    /// errors or the 10 s read deadline, LinkError.bad on malformed input.
    public func httpPOST(url: String, body: String) async throws -> (Data, Int) {
        guard let u = URL(string: url), let h = u.host, !h.isEmpty else {
            throw LinkError.bad("bad url \(url)")
        }
        let p = UInt16(u.port ?? 80)
        lock.lock()
        let live = ready && conn != nil && host == h && port == p && !busy
        if live { busy = true }
        lock.unlock()
        guard live, let c = currentConn() else { throw LinkError.notReady }
        defer {
            lock.lock(); busy = false; lock.unlock()
        }

        let target = u.path.isEmpty ? "/" : u.path + (u.query.map { "?\($0)" } ?? "")
        let bodyData = Data(body.utf8)
        var req = "POST \(target) HTTP/1.1\r\n"
        req += "Host: \(h):\(p)\r\n"
        req += "Content-Type: application/json\r\n"
        req += "Content-Length: \(bodyData.count)\r\n"
        req += "Connection: keep-alive\r\n"
        req += "User-Agent: SentinelCam-iOS/0.1\r\n"
        req += "\r\n"
        var wire = Data(req.utf8)
        wire.append(bodyData)

        try await Self.sendAll(c, wire)
        bumpTraffic(sent: wire.count, recv: 0)
        mark("request sent")

        let resp = try await Self.readResponse(c)
        bumpTraffic(sent: 0, recv: resp.2)
        mark("resp \(resp.1) len \(resp.0.count)")
        // `Connection: close` → the flow is spent; drop it so the next
        // establish() opens a fresh one (ideally still inside a working
        // window). Otherwise the flow stays up for the next request.
        if resp.3 {
            lock.lock()
            ready = false
            let spent = conn
            lock.unlock()
            spent?.cancel()
            mark("closed by server")
        }
        return (resp.0, resp.1)
    }
    private static func sendAll(_ c: NWConnection, _ data: Data) async throws {
        let once = LinkOnce()
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Void, Error>) in
            c.send(content: data, completion: .contentProcessed { error in
                if once.claim() {
                    if let error { cont.resume(throwing: LinkError.io("\(error)")) }
                    else { cont.resume() }
                }
            })
        }
    }

    /// ONE receive call. Empty data / isComplete = EOF (server closed) →
    /// LinkError.eof, which callers treat as a body terminator or a failure
    /// depending on where they are in the response.
    private static func recvOnce(_ c: NWConnection) async throws -> Data {
        let once = LinkOnce()
        return try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Data, Error>) in
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                data, _, isComplete, error in
                if once.claim() {
                    if let error {
                        cont.resume(throwing: LinkError.io("\(error)"))
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else {
                        cont.resume(throwing: LinkError.eof)
                    }
                }
            }
        }
    }
    /// Reads one full HTTP/1.1 response off `c`. Returns
    /// (body, statusCode, wireBytesConsumed, serverWantsClose).
    /// Handles Content-Length, Transfer-Encoding: chunked, and
    /// close-delimited bodies. 10 s overall deadline.
    private static func readResponse(_ c: NWConnection) async throws
        -> (Data, Int, Int, Bool) {
        let deadline = Date().addingTimeInterval(10)
        let sep = Data("\r\n\r\n".utf8)
        var buf = Data()
        var headEnd = buf.range(of: sep)
        while headEnd == nil {
            buf.append(try await recvOnce(c))
            if Date() > deadline {
                throw LinkError.io("read deadline (10 s) — flow answered nothing")
            }
            headEnd = buf.range(of: sep)
        }
        let he = headEnd!.lowerBound
        let head = String(data: buf.subdata(in: 0..<he), encoding: .isoLatin1) ?? ""
        let lines = head.components(separatedBy: "\r\n")
        var status = -1
        if let first = lines.first {
            let parts = first.split(separator: " ")
            if parts.count >= 2, let n = Int(parts[1]) { status = n }
        }
        var contentLength = -1
        var chunked = false
        var closeIt = false
        for ln in lines.dropFirst() {
            let kv = ln.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let v = kv[1].trimmingCharacters(in: .whitespaces).lowercased()
            if k == "content-length", let n = Int(v) { contentLength = n }
            else if k == "transfer-encoding", v.contains("chunked") { chunked = true }
            else if k == "connection", v.contains("close") { closeIt = true }
        }
        let bodyStart = he + 4
        if chunked {
            var raw = buf.subdata(in: bodyStart..<buf.count)
            let term = Data("0\r\n\r\n".utf8)
            while raw.range(of: term) == nil {
                let chunk = try await recvOnce(c)
                raw.append(chunk)
                if Date() > deadline { throw LinkError.io("chunked read deadline") }
            }
            guard let body = decodeChunked(raw) else {
                throw LinkError.bad("chunked decode")
            }
            return (body, status, raw.count, closeIt)
        }
        if contentLength >= 0 {
            let need = bodyStart + contentLength
            while buf.count < need {
                let chunk = try await recvOnce(c)
                buf.append(chunk)
                if Date() > deadline { throw LinkError.io("body read deadline") }
            }
            return (buf.subdata(in: bodyStart..<need), status, need, closeIt)
        }
        // No length, not chunked: the body ends at EOF (server closes).
        while true {
            let chunk: Data
            do {
                chunk = try await recvOnce(c)
            } catch {
                break   // eof / socket closed IS the body terminator here
            }
            buf.append(chunk)
            if Date() > deadline { throw LinkError.io("eof read deadline") }
        }
        return (buf.subdata(in: bodyStart..<buf.count), status, buf.count, true)
    }

    /// RFC 7230 chunked decoding. Returns nil on any structural surprise
    /// (caller surfaces LinkError.bad instead of trusting partial data).
    private static func decodeChunked(_ raw: Data) -> Data? {
        var out = Data()
        var i = 0
        let crlf = Data("\r\n".utf8)
        while i < raw.count {
            guard let nl = raw.range(of: crlf, in: i..<raw.count) else { return nil }
            let sizeStr = String(data: raw.subdata(in: i..<nl.lowerBound),
                                 encoding: .isoLatin1) ?? ""
            let hexPart = sizeStr.components(separatedBy: ";").first ?? ""
            guard let n = Int(hexPart.trimmingCharacters(in: .whitespaces),
                              radix: 16) else { return nil }
            i = nl.upperBound
            if n == 0 { return out }
            guard i + n <= raw.count else { return nil }
            out.append(raw.subdata(in: i..<(i + n)))
            i += n + 2   // skip the chunk-terminating CRLF
        }
        return nil
    }
}

// MARK: - URL Conversion Helpers

extension ApiClient {
    /// Convert HTTP/HTTPS base URL to WebSocket URL (ws/wss).
    /// "http://192.168.1.65:8129" → "ws://192.168.1.65:8129"
    /// "https://..." → "wss://..."
    /// Already-ws/wss URLs pass through unchanged.
    static func toWebSocketUrl(_ url: String) -> String {
        if url.hasPrefix("wss://") || url.hasPrefix("ws://") {
            return url
        }
        if url.hasPrefix("https://") {
            return "wss://" + url.dropFirst("https://".count)
        }
        if url.hasPrefix("http://") {
            return "ws://" + url.dropFirst("http://".count)
        }
        // Fallback: assume http and convert
        return "ws://" + url
    }
}