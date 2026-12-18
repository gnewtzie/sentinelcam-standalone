import Foundation

// MARK: - Shared wire models
//
// Counterparts of ApiClient.kt's `CameraInfo` / `EventInfo` / `LoginResult` /
// `AuthStatus`. THIS FILE IS THE CANONICAL DECLARATION: the streams team's
// concrete `ApiClient` must conform to `ApiClientProtocol` (ApiClientProtocol.swift)
// by returning these types — do not re-declare them in the streaming files.

/// One entry of `GET /api/v1/cameras`.
public struct CameraInfo: Equatable, Sendable {
    public let id: String
    public let online: Bool
    /// Codec of the live stream as reported by the index ("hevc", "h264", ...).
    public let codec: String
    public let width: Int
    public let height: Int
    /// True when the entry's live view serves the sub-feed.
    public let sub: Bool
    /// True on live entries (recorder + stream). The API also lists
    /// index-only GHOSTS — historical clip owners with no recorder, no sub
    /// URL, and a live manifest that 404s (e.g. "driveway2", legacy test
    /// footage in the archive index). The web UI keeps ghosts on the
    /// Events/Cameras pages but keeps them OUT of the live grid; without
    /// `filterLive()` the ghost claimed a permanent "camera offline" tile
    /// on the phone (LiveScreen.kt, filterLive lesson).
    public let managed: Bool

    public init(id: String, online: Bool, codec: String, width: Int, height: Int,
                sub: Bool, managed: Bool) {
        self.id = id
        self.online = online
        self.codec = codec
        self.width = width
        self.height = height
        self.sub = sub
        self.managed = managed
    }

    /// The 60 s grid-refresh diff key. A refresh re-fetches `/cameras` and
    /// must NOT rebuild streams for unchanged cameras: Compose kept equal
    /// CameraInfo values on the same grid key so unchanged tiles were not
    /// recomposed and streams were not reconnected. UIKit equivalent:
    /// reuse the engine when id + online + codec all match (boundary
    /// analysis §4.1). Codec is included because a codec flip means the
    /// player's next item is a different elementary stream — a real
    /// re-prepare, i.e. a new engine.
    public var streamKey: String { "\(id)|\(online)|\(codec)" }
}

/// One entry of `GET /api/v1/events?limit=N`.
public struct EventInfo: Equatable, Sendable {
    public let clipId: String
    public let cameraId: String
    /// "manual" | "motion" | whatever the server records; the Events screen
    /// colors manual=#4DD0B1, motion=#FF8A80, everything else gray.
    public let kind: String
    /// ISO-8601 UTC instants, e.g. "2026-12-13T21:40:56Z" (Java
    /// Instant.parse-compatible; the formatter may include fractional
    /// seconds). EventsScreen formats them to local "MMM d  HH:mm:ss".
    public let startUtc: String
    public let endUtc: String
    public let durationS: Double
    /// Motion score 0...100; shown only when > 0 (Android: `if (score > 0)`).
    public let score: Double
    public let path: String

    public init(clipId: String, cameraId: String, kind: String, startUtc: String,
                endUtc: String, durationS: Double, score: Double, path: String) {
        self.clipId = clipId
        self.cameraId = cameraId
        self.kind = kind
        self.startUtc = startUtc
        self.endUtc = endUtc
        self.durationS = durationS
        self.score = score
        self.path = path
    }
}

/// `POST /api/v1/auth/login` success payload. `username` falls back to the
/// typed username and `role` to "admin" when the server omits them.
public struct LoginResult: Equatable, Sendable {
    public let token: String
    public let username: String
    public let role: String

    public init(token: String, username: String, role: String) {
        self.token = token
        self.username = username
        self.role = role
    }
}

/// `GET /api/v1/auth/status` payload (server capabilities for the connect
/// form; the concrete client parses leniently with server defaults).
public struct AuthStatus: Equatable, Sendable {
    public let passwordSet: Bool
    public let tokenAuth: Bool
    /// JWT lifetime in seconds; the shipped server issues 12 h tokens
    /// (43200 s), which is why "session expired" is a first-class path.
    public let expiresIn: Int
    public let usersCount: Int
    /// Server-side default remember-me window in days (30 on the shipped box).
    public let rememberDays: Int

    public init(passwordSet: Bool, tokenAuth: Bool, expiresIn: Int,
                usersCount: Int, rememberDays: Int) {
        self.passwordSet = passwordSet
        self.tokenAuth = tokenAuth
        self.expiresIn = expiresIn
        self.usersCount = usersCount
        self.rememberDays = rememberDays
    }
}