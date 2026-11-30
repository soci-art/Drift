import Foundation

/// The forced-update gate (Grace, 2026-11-30): a build may only
/// be used once it has confirmed, against its OWN release line,
/// that it IS the latest build on that line. Set up for the
/// pre-release line first and extended to all three lines the
/// same day, on her word.
///
/// - Launch and every return to the foreground run the check (the
///   root view calls `evaluate()` on both).
/// - A newer build on the line locks the whole app; the only page
///   the lock lets through is the update page.
/// - A check that cannot complete locks too. Grace was offered
///   "let it through when the check fails" and chose the strict
///   side: a build that cannot prove it is current does not run.
/// - Only a confirmed-latest verdict opens the gate.
///
/// Follow-up (Grace, 2026-11-30, later the same day): once a
/// build HAS confirmed it is the latest, the confirming screen
/// does not keep coming back on every foreground return. The
/// confirmed build identity (version + build, `AppVersion
/// .display`) is kept in UserDefaults; a build with a matching
/// record starts open, and its later passes re-check quietly —
/// the cover returns only when a quiet pass actually finds a
/// newer build, and a quiet pass that cannot complete changes
/// nothing (the earlier confirmation stands). A build with no
/// matching record — first run, or any build change — goes
/// through the full covered check above, fail-closed as before.
///
/// The verdict always comes from the shared update checker, which
/// already routes by the bundle's channel stamp — formal builds
/// watch the formal releases, nightly builds the nightly
/// pre-release, alpha builds the alpha pre-release — so this gate
/// needs no line logic of its own and behaves the same in every
/// line's code.
@MainActor
final class UpdateGate: ObservableObject {
    static let shared = UpdateGate()

    enum State: Equatable {
        /// No verdict yet for this foreground pass.
        case checking
        /// Confirmed latest — the app is usable.
        case open
        /// The line has a newer build.
        case lockedUpdateAvailable
        /// The check could not complete (no network, line down).
        case lockedCheckFailed
    }

    @Published private(set) var state: State

    private var evaluating = false

    /// UserDefaults key holding the `AppVersion.display` of the
    /// build last confirmed latest on this device.
    private static let confirmedBuildKey = "DriftUpdateGateConfirmedBuild"

    private init() {
        // A build already confirmed latest on an earlier run
        // starts open; its passes re-check quietly (see header).
        state = UserDefaults.standard.string(forKey: Self.confirmedBuildKey) == AppVersion.display
            ? .open
            : .checking
    }

    /// The lock cover stands whenever the build has no
    /// confirmed-latest verdict — while checking, and in both
    /// locked states.
    var coversApp: Bool { state != .open }

    /// One check pass: ask the shared checker for this line's
    /// latest and turn its answer into a verdict. Single-flight —
    /// a call that arrives while one is running rides that check
    /// instead of starting a second fetch.
    ///
    /// A pass that starts from `.open` (this build already
    /// confirmed latest) is quiet: it never drops the cover back
    /// over the app for the check itself, and a failed quiet pass
    /// keeps the earlier confirmation instead of locking.
    func evaluate() async {
        guard !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        let quiet = state == .open
        if !quiet {
            state = .checking
        }
        let checker = AppUpdateChecker.shared
        await checker.refresh()
        if checker.checkError != nil {
            if quiet {
                AppLog.warn("强制更新锁：已确认过的构建复查没完成，保持放行")
            } else {
                state = .lockedCheckFailed
                AppLog.warn("强制更新锁：版本检查没完成，保持锁定")
            }
        } else if checker.updateAvailable, let latest = checker.latest {
            UserDefaults.standard.removeObject(forKey: Self.confirmedBuildKey)
            state = .lockedUpdateAvailable
            AppLog.warn("强制更新锁：本线有新版 \(latest.displayVersion)，已锁定")
        } else if checker.latest != nil {
            UserDefaults.standard.set(AppVersion.display, forKey: Self.confirmedBuildKey)
            state = .open
            AppLog.info("强制更新锁：已确认是最新版（\(AppVersion.display)），放行")
        } else if quiet {
            AppLog.warn("强制更新锁：已确认过的构建复查没拿到结果，保持放行")
        } else {
            state = .lockedCheckFailed
            AppLog.warn("强制更新锁：版本检查没拿到结果，保持锁定")
        }
    }
}
