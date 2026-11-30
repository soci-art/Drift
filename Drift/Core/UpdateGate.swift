import Foundation

/// The pre-release line's forced-update gate (Grace, 2026-11-30):
/// a nightly build may only be used once it has confirmed, against
/// its own line, that it IS the latest build.
///
/// - Launch and every return to the foreground run the check (the
///   root view calls `evaluate()` on both).
/// - A newer build on the line locks the whole app; the only page
///   the lock lets through is the update page.
/// - A check that cannot complete locks too. Grace was offered
///   "let it through when the check fails" and chose the strict
///   side: a nightly that cannot prove it is current does not run.
/// - Only a confirmed-latest verdict opens the gate.
///
/// Nightly-only by construction: the gate reads the bundle's
/// channel stamp through `AppVersion`, and on the release line —
/// where alpha-stamped packages also land — it never engages at
/// all, so the formal and alpha lines keep their historical
/// behaviour even though this code ships in every line.
@MainActor
final class UpdateGate: ObservableObject {
    static let shared = UpdateGate()

    enum State: Equatable {
        /// Nightly build, no verdict yet for this foreground pass.
        case checking
        /// Confirmed latest — the app is usable.
        case open
        /// The line has a newer build.
        case lockedUpdateAvailable
        /// The check could not complete (no network, line down).
        case lockedCheckFailed
        /// Not a nightly build: the gate never engages.
        case inactive
    }

    @Published private(set) var state: State

    private var evaluating = false

    init() {
        state = AppVersion.channel == .nightly ? .checking : .inactive
    }

    /// The lock cover stands whenever a nightly build has no
    /// confirmed-latest verdict — while checking, and in both
    /// locked states.
    var coversApp: Bool { state != .open && state != .inactive }

    /// One check pass: ask the shared checker for this line's
    /// latest and turn its answer into a verdict. Single-flight —
    /// a call that arrives while one is running rides that check
    /// instead of starting a second fetch.
    func evaluate() async {
        guard AppVersion.channel == .nightly else { return }
        guard !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        state = .checking
        let checker = AppUpdateChecker.shared
        await checker.refresh()
        if checker.checkError != nil {
            state = .lockedCheckFailed
            AppLog.warn("强制更新锁：版本检查没完成，预发行版保持锁定")
        } else if checker.updateAvailable, let latest = checker.latest {
            state = .lockedUpdateAvailable
            AppLog.warn("强制更新锁：预发行线上有新版 \(latest.displayVersion)，已锁定")
        } else if checker.latest != nil {
            state = .open
            AppLog.info("强制更新锁：已确认是最新版（\(AppVersion.display)），放行")
        } else {
            state = .lockedCheckFailed
            AppLog.warn("强制更新锁：版本检查没拿到结果，预发行版保持锁定")
        }
    }
}
