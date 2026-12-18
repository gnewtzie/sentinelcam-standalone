import UIKit

// MARK: - Palette (mirrors ui/theme/Theme.kt)
//
// The app's native palette — mirrors the web UI's dark/light themes. The
// system dark setting picks the scheme (isSystemInDarkTheme() →
// UITraitCollection.userInterfaceStyle). Every color is a DYNAMIC UIColor:
// the traitHandler re-resolves automatically when the user flips the
// appearance, so no view has to re-tint on traitCollectionDidChange.
//
//   dark  : primary #33AA66 · secondary #4DD0B1 · bg #111111 ·
//           surface #181818 · on* #DDDDDD · onPrimary white
//   light : primary #1E8E4E · secondary #0E7A6E · bg #F2F3F5 ·
//           surface white     · on* #1B1D21
//
// Error colors are the Material3 dark/light defaults (Android screens
// pulled them from colorScheme.error). The hardcoded accent constants
// (#E7B90C capture border, #FF4444 motion dot, #14181D offline tile, ...)
// are literal Color(...) values in the Kotlin sources, not theme roles —
// they stay literal here too.

public enum SentinelTheme {

    // MARK: Core roles (dynamic)

    public static let primary = dynamic(dark: 0x33AA66, light: 0x1E8E4E)
    public static let onPrimary = UIColor.white
    public static let secondary = dynamic(dark: 0x4DD0B1, light: 0x0E7A6E)
    public static let background = dynamic(dark: 0x111111, light: 0xF2F3F5)
    public static let surface = dynamic(dark: 0x181818, light: 0xFFFFFF)
    public static let onBackground = dynamic(dark: 0xDDDDDD, light: 0x1B1D21)
    public static let onSurface = dynamic(dark: 0xDDDDDD, light: 0x1B1D21)
    /// Material3 darkColorScheme()/lightColorScheme() error defaults —
    /// ConnectScreen notice/error labels used colorScheme.error.
    public static let error = dynamic(dark: 0xCF6679, light: 0xB3261E)

    /// MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f) — the
    /// secondary text color used by every status line in the app.
    public static let onSurface60: UIColor = dynamicAlpha(0.6)
    /// ...copy(alpha = 0.5f) — detail-screen camera info line.
    public static let onSurface50: UIColor = dynamicAlpha(0.5)

    // MARK: Literal accents (same values as the Kotlin Color(...) sites)

    /// Capture-in-progress tile border (BorderStroke(2.dp, Color(0xFFE7B90C))).
    public static let captureBorder = UIColor(rgb: 0xE7B90C)
    /// Motion dot "●" (Color(0xFFFF4444)).
    public static let motionDot = UIColor(rgb: 0xFF4444)
    /// Offline tile placeholder background (Color(0xFF14181D)).
    public static let offlineBackground = UIColor(rgb: 0x14181D)
    /// "camera offline" text (Color(0xFF8A94A6)).
    public static let offlineText = UIColor(rgb: 0x8A94A6)
    /// Event kind badge colors (EventsScreen.kt): manual / motion / other.
    public static let eventManual = UIColor(rgb: 0x4DD0B1)
    public static let eventMotion = UIColor(rgb: 0xFF8A80)
    public static let eventOther = UIColor(rgb: 0x888888)

    // MARK: Typography (uikit-lead mapping of the Material3 scale)

    /// headlineMedium → 28 pt bold ("SentinelCam" connect title).
    public static let headlineMedium = UIFont.systemFont(ofSize: 28, weight: .bold)
    /// titleSmall → 15 pt semibold (camera ids, event camera ids).
    public static let titleSmall = UIFont.systemFont(ofSize: 15, weight: .semibold)
    /// bodyMedium/bodySmall → 13 pt regular (status lines, labels).
    public static let body = UIFont.systemFont(ofSize: 13)
    /// labelSmall → 11 pt regular (event kind, score).
    public static let labelSmall = UIFont.systemFont(ofSize: 11)
    /// Top bar / screen title.
    public static let topBarTitle = UIFont.systemFont(ofSize: 20, weight: .semibold)

    // MARK: Helpers

    private static func color(_ hex: UInt32) -> UIColor {
        UIColor(rgb: hex)
    }

    private static func dynamic(dark: UInt32, light: UInt32) -> UIColor {
        UIColor { tc in
            tc.userInterfaceStyle == .dark ? color(dark) : color(light)
        }
    }

    /// onSurface at a fixed alpha — dynamic so it tracks the trait change.
    private static func dynamicAlpha(_ alpha: CGFloat) -> UIColor {
        UIColor { tc in
            let base: UIColor = tc.userInterfaceStyle == .dark
                ? color(0xDDDDDD) : color(0x1B1D21)
            return base.withAlphaComponent(alpha)
        }
    }
}

extension UIColor {
    /// 0xRRGGBB literal, Android `Color(0xFFAARRGGBB)`-style call sites.
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0)
    }
}