import Foundation

// MARK: - Prefs (port of Prefs.kt)
//
// Prefs.kt is a SharedPreferences-backed credential store; the iOS
// counterpart suite "sentinelcam" with keys server_url / token /
// username / remember_days / remember_expiry ALREADY SHIPS as the
// canonical `UserDefaultsPrefs` in Data/PrefsProtocol.swift (uikit-owned,
// interface_proposal §1 merge rule: "Data/Prefs.swift (or reuses
// UserDefaultsPrefs)"). Rather than fork a second identical class, this
// file aliases the canonical implementation under the Android-mirroring
// name `Prefs` and documents the ported semantics:
//
//  - serverUrl   default "http://192.168.2.50:8129" (the shipped box)
//  - token       Bearer JWT; blank = not connected (MainActivity gate:
//                `prefs.token.isNotBlank()`)
//  - username    kept across AUTH-EXPIRY (the expiry path blanks `token`
//                ONLY — clearing via clear() would wipe the username and
//                the user would retype it every 12 h)
//  - rememberDays  default 30 (picker offers 1/7/30/90/365)
//  - rememberExpiry  wall-clock MILLIS since epoch (Android unit kept so a
//                migrated value stays valid; Int64 on the wire)
//  - clear()     removes token + username + remember_expiry, KEEPS
//                server_url (Prefs.kt clear())

/// The credential store, under its Android name. Use this or
/// `UserDefaultsPrefs` directly — they are the same type.
public typealias Prefs = UserDefaultsPrefs