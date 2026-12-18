import Foundation

// MARK: - Prefs seam
//
// Counterpart of Prefs.kt: a tiny key/value credential store. The screens
// and AppRoot only — nothing else touches UserDefaults. THE STREAMS TEAM /
// HOST: your concrete `Prefs` class (or the included `UserDefaultsPrefs`)
// must conform. Keys match the Android SharedPreferences file name/values
// so a migrated device could keep its credential: suite "sentinelcam",
// keys server_url / token / username / remember_days / remember_expiry.

public protocol PrefsProtocol: AnyObject {
    /// Prefilled default: "http://192.168.2.50:8129" (the shipped box).
    var serverUrl: String { get set }
    /// Bearer JWT. Blank = not connected (MainActivity gates on
    /// `prefs.token.isNotBlank()`). 12 h server-issued lifetime.
    var token: String { get set }
    /// Kept across logout? No — `clear()` removes it. Kept across
    /// AUTH-EXPIRY? YES: the expiry path only blanks `token`, because
    /// clearing via `clear()` would wipe the username too and the user
    /// would retype it every 12 h.
    var username: String { get set }
    /// Remember-me window in days (default 30; picker offers 1/7/30/90/365).
    var rememberDays: Int { get set }
    /// Wall-clock millis since epoch until which this device stays signed
    /// in (Android: System.currentTimeMillis() + days * 86400000). Kept in
    /// the same unit so the value migrates cleanly.
    var rememberExpiry: Int64 { get set }
    /// Logout: removes token + username + remember_expiry, KEEPS server_url
    /// (Prefs.kt clear()).
    func clear()
}

/// Default UserDefaults-backed implementation. Suite name "sentinelcam"
/// mirrors the Android `getSharedPreferences("sentinelcam")` file.
public final class UserDefaultsPrefs: PrefsProtocol {
    private let defaults: UserDefaults

    private enum Key {
        static let serverUrl = "server_url"
        static let token = "token"
        static let username = "username"
        static let rememberDays = "remember_days"
        static let rememberExpiry = "remember_expiry"
    }

    public init(suiteName: String = "sentinelcam") {
        // UserDefaults(suiteName:) falls back to standard when the suite
        // can't be created (e.g. App Groups sandbox quirk); same leniency
        // as Android's getSharedPreferences.
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    public var serverUrl: String {
        get { defaults.string(forKey: Key.serverUrl) ?? "http://192.168.2.50:8129" }
        set { defaults.set(newValue, forKey: Key.serverUrl) }
    }

    public var token: String {
        get { defaults.string(forKey: Key.token) ?? "" }
        set { defaults.set(newValue, forKey: Key.token) }
    }

    public var username: String {
        get { defaults.string(forKey: Key.username) ?? "" }
        set { defaults.set(newValue, forKey: Key.username) }
    }

    public var rememberDays: Int {
        get {
            defaults.object(forKey: Key.rememberDays) == nil
                ? 30 : defaults.integer(forKey: Key.rememberDays)
        }
        set { defaults.set(newValue, forKey: Key.rememberDays) }
    }

    public var rememberExpiry: Int64 {
        get {
            // UserDefaults has no `int64(forKey:)` — only `integer(forKey:)`.
            // The setter stores an NSNumber, so `integer` reads it back
            // exactly (iOS is 64-bit throughout; the epoch-ms value fits).
            defaults.object(forKey: Key.rememberExpiry) == nil
                ? 0 : Int64(defaults.integer(forKey: Key.rememberExpiry))
        }
        set { defaults.set(newValue, forKey: Key.rememberExpiry) }
    }

    public func clear() {
        defaults.removeObject(forKey: Key.token)
        defaults.removeObject(forKey: Key.username)
        defaults.removeObject(forKey: Key.rememberExpiry)
    }
}