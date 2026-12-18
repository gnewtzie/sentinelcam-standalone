import Foundation

// MARK: - REST seam
//
// The screens consume the server through this protocol, NOT through the
// concrete client — same rationale as LiveStreamEngine for streaming:
// screens stay testable, and the streams team's port of ApiClient.kt plugs
// in without the UI knowing. THE STREAMS TEAM: declare your client as
//   final class ApiClient: ApiClientProtocol
// and throw the `ApiError` cases below (your `LoginException` /
// `AuthExpiredException` counterparts).

/// Thin REST client over the SentinelCam embedded API — port of ApiClient.kt.
///
/// Server facts (mirrored 1:1):
///  - `POST {base}/api/v1/auth/login` body `{"username"?: "...", "password": "..."}`
///    (username key OMITTED when blank — legacy single-password servers
///    ignore it) → `{token, username, role}`.
///  - `GET  {base}/api/v1/auth/status` → capability JSON (no auth needed).
///  - `GET  {base}/api/v1/cameras` → `[CameraInfo]`; also lists ghosts
///    (`managed == false`) the grid filters out.
///  - `GET  {base}/api/v1/events?limit=N` → `[EventInfo]`.
///  - `POST {base}/api/v1/cameras/{id}/capture` body `"{}"` → capture queued.
///  - Token: 12 h JWT, sent as `Authorization: Bearer <token>`; HTTP 401
///    means the session is dead (see `ApiError.authExpired`).
///  - URL normalization: user-typed server URLs may lack a scheme
///    ("192.168.2.50:8129"); the concrete client must ensure
///    `http://`/`https://` and strip trailing slashes BEFORE any request —
///    URLSession treats a scheme-less "host:port" as a relative URL and
///    fails to connect.
public protocol ApiClientProtocol: AnyObject {
    /// Login. Transport-level failure (no HTTP response at all: wrong
    /// address/subnet, server down, firewall drop) and non-2xx both surface
    /// as `ApiError.login(message:)` — the concrete client composes the
    /// friendly "Cannot reach <base> (…). Check the address/port, that this
    /// device is on the same network as the server, and that the server
    /// firewall allows the port." text for transport failures (OkHttp's raw
    /// message was cryptic; the server's startup log prints the right
    /// candidates).
    func login(serverUrl: String, username: String, password: String) async throws -> LoginResult

    /// Server capabilities (password_set / token_auth / expires_in /
    /// users_count / remember_days). Unauthenticated; lenient defaults:
    /// expires_in 43200, users_count 0, remember_days 30.
    func authStatus(serverUrl: String) async throws -> AuthStatus

    /// Camera index (ALL entries incl. ghosts — the live grid applies its
    /// own `filterLive` = `managed == true`, keeping the filter next to the
    /// screen exactly as LiveScreen.kt does). 401 → `.authExpired`.
    func cameras(serverUrl: String, token: String) async throws -> [CameraInfo]

    /// Event archive, newest first. Default limit 50 (Android parity).
    func events(serverUrl: String, token: String, limit: Int) async throws -> [EventInfo]

    /// Fire a clip capture: `POST {base}/api/v1/cameras/{cameraId}/capture`
    /// with body `"{}"`. CameraDetailScreen ignores the response body
    /// (Android did the same — best-effort with catch-throwaway) but the
    /// button state is driven by the WS `didCapture` control frame, not by
    /// this call's completion.
    func capture(serverUrl: String, cameraId: String, token: String) async throws

    /// Generic authenticated POST (parity with ApiClient.postJson; returns
    /// the parsed JSON object, empty dict when the body is empty).
    func postJson(url: String, body: String, token: String) async throws -> [String: Any]
}

/// Typed errors the screens switch on. The 2026-12-13 lesson lives here:
/// a 401 error body fed straight into `JSONArray()` leaked the raw org.json
/// parse message into the UI ("Value {"error":"missing or invalid
/// credentials"} ... cannot be converted to JSONArray"). The concrete
/// client MUST check the status code before parsing and raise
/// `.authExpired`, carrying the server's `error` text.
public enum ApiError: Error, LocalizedError {
    /// Login failure — transport (no response) or non-2xx HTTP with the
    /// server's `error` text (fallback "HTTP <code>").
    case login(message: String)
    /// Any authenticated GET answered 401: the 12 h JWT expired or the
    /// server re-keyed. `serverDetail` is the body's `error` string (may be
    /// empty). The password is NOT stored, so the app routes back to
    /// ConnectScreen instead of retrying — AppRoot composes
    /// "Session expired (server: <detail>)" / "Session expired (HTTP 401)"
    /// for the notice, mirroring ApiClient.authExpired().
    case authExpired(serverDetail: String)
    /// Anything else (decode failures, unexpected shapes).
    case generic(String)

    public var errorDescription: String? {
        switch self {
        case .login(let message): return message
        case .authExpired(let detail):
            return detail.isEmpty ? "Session expired (HTTP 401)"
                                  : "Session expired (server: \(detail))"
        case .generic(let message): return message
        }
    }
}