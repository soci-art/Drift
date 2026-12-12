import Foundation

/// The app's own version numbers, read from the bundle in exactly
/// one place (#315 cleanup: the assembly used to be written out in
/// four places — the update checker, the announcement, diagnostics
/// and the About page — each with a different fallback for a missing
/// key, so the same screen could disagree with itself in the edge
/// case and every reader had to re-derive the same two values).
///
/// The keys are always present in a built app; the "0" fallbacks only
/// keep a malformed bundle from crashing a reader.
enum AppVersion {
    /// "3.2.0"
    static var marketing: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// "51"
    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var buildNumber: Int { Int(build) ?? 0 }

    /// "3.5.1(1)" — the user-facing form (Grace, 2026-12-05:
    /// the build rides right after the version in half-width
    /// parentheses, with no 「构建」word).
    static var display: String { "\(marketing)(\(buildNumber))" }

    /// "3.2.0 (51)" — the compact id form (announcement seen-keys).
    static var id: String { "\(marketing) (\(build))" }

    /// Which release line this build belongs to (Grace, 2026-11-16;
    /// three lines since 2026-12-13: each checks only its own line's
    /// updates, never another's). Stamped at build time — the
    /// workflow sets DRIFT_CHANNEL and project.yml defaults it to
    /// the release line — and read back from the bundle's
    /// DriftChannel key. Anything unrecognised is the release line,
    /// so unstamped and older builds keep watching formal only.
    enum Channel { case release, nightly, alpha }

    static var channel: Channel {
        switch Bundle.main.object(forInfoDictionaryKey: "DriftChannel") as? String {
        case "nightly": return .nightly
        case "alpha": return .alpha
        default: return .release
        }
    }
}
