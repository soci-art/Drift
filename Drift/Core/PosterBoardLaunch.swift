import Foundation
import UIKit
import Darwin

/// Bring PosterBoard to the foreground after a write, so the user can end it
/// from the app switcher and have the wallpaper store reloaded.
///
/// PosterBoard only — no fallback to the Settings wallpaper page. The local
/// channel has been opening PosterBoard successfully on the same builds, so a
/// failure here is about which launch API reached it, not about the system
/// forbidding the launch outright.
///
/// The old implementation asked `LSApplicationWorkspace` once and returned its
/// Boolean. On a real device that request is routinely refused — the call is a
/// SpringBoard-internal one — and the Boolean means "request accepted", not
/// "now in front", so the app could claim 已打开 while nothing moved. This
/// version walks a short list of launch paths and, after each request that is
/// accepted, checks whether Drift itself actually left the foreground (public
/// API, so it cannot lie about who is in front).
enum PosterBoardLaunch {
    static let bundleID = "com.apple.PosterBoard"

    /// What the last attempt achieved, for the caller's wording.
    struct Outcome {
        /// A launch request was accepted and the switch was observed (or, when
        /// it could not be observed, the request went out on a path that has
        /// been seen to work).
        let opened: Bool
        /// One line for the log.
        let detail: String
    }

    private struct LaunchPath {
        let name: String
        let run: @MainActor () -> Bool
    }

    /// The launch path that last visibly took Drift out of the foreground
    /// on this device, persisted across launches. Which path works is a
    /// property of the device + system build, not of the call: on Grace's
    /// iPhone (iOS 27.2 beta 2, log of 2026-12-03) the SpringBoardServices
    /// request was accepted every time yet never once performed the
    /// switch, while LaunchServices worked every time — the old order
    /// burned two 1.2 s waits on the dead path before reaching the working
    /// one, and the management page's old fire-and-forget `open()` stopped
    /// at the first "accepted" and never switched at all. Trying the
    /// remembered winner first makes repeat opens take a single check;
    /// the full order still runs whenever it fails, and a new winner
    /// overwrites the stored one, so a system update that changes which
    /// path works costs one slow open and then self-heals. (First cut of
    /// this kept the memory in-process only; Grace pointed out that an
    /// app restart lost it and the wait came back, 2026-12-03.)
    private static let workingPathKey = "DriftPosterBoardLaunchWorkingPath"
    private static var lastWorkingPathName: String? {
        get { UserDefaults.standard.string(forKey: workingPathKey) }
        set { UserDefaults.standard.set(newValue, forKey: workingPathKey) }
    }

    // MARK: - Call sites

    /// Try every launch path until one visibly takes Drift out of the
    /// foreground. `false` is reserved for "no path even accepted the
    /// request", which is the only case where the caller must tell the user to
    /// do it by hand.
    @MainActor
    static func bringToFront() async -> Outcome {
        var accepted: String?

        for path in orderedLaunchPaths() {
            let requested = path.run()
            DriftEngine.shared.log("[打开] \(path.name)：\(requested ? "请求已发出" : "被拒绝")")
            guard requested else { continue }
            if accepted == nil { accepted = path.name }

            // Give SpringBoard a moment to perform the switch before deciding
            // this path did not work.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if leftForeground() {
                lastWorkingPathName = path.name
                DriftEngine.shared.log("[打开] 已离开前台（\(path.name)），PosterBoard 应在前台")
                return Outcome(opened: true, detail: "\(path.name)：已切到前台")
            }
            // A refused switch is sometimes a dropped first XPC request; ask
            // the same API once more before moving on.
            DriftEngine.shared.log("[打开] \(path.name) 请求被接受，但 Drift 仍在前台，重试一次")
            if path.run() {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if leftForeground() {
                    lastWorkingPathName = path.name
                    DriftEngine.shared.log("[打开] 重试后已离开前台（\(path.name)）")
                    return Outcome(opened: true, detail: "\(path.name)：重试后已切到前台")
                }
            }
            DriftEngine.shared.log("[打开] \(path.name) 重试后 Drift 仍在前台")
        }

        if let accepted {
            return Outcome(opened: true,
                           detail: "\(accepted)：请求被接受，未观察到前台切换")
        }
        return Outcome(opened: false, detail: "所有打开方式都被拒绝")
    }

    // MARK: - Launch paths

    /// The default order, with the path that last worked on this device
    /// moved to the front (see `lastWorkingPathName`).
    @MainActor
    private static func orderedLaunchPaths() -> [LaunchPath] {
        let paths = launchPaths()
        guard let winner = lastWorkingPathName,
              let index = paths.firstIndex(where: { $0.name == winner }),
              index != 0 else { return paths }
        var ordered = paths
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    @MainActor
    private static func launchPaths() -> [LaunchPath] {
        [
            // SpringBoard's own launch request. This is the one that actually
            // moves another app in front; the LaunchServices calls below only
            // ask, and are refused for a third-party caller on some builds.
            LaunchPath(name: "SpringBoardServices") {
                springBoardLaunch()
            },
            LaunchPath(name: "LaunchServices") {
                launchServicesOpen()
            },
            LaunchPath(name: "LaunchServices options") {
                launchServicesOpenWithOptions()
            },
            // In case PosterBoard registers a URL scheme of its own.
            LaunchPath(name: "posterboard://") {
                openURL("posterboard://")
            },
        ]
    }

    /// `Boolean SBSLaunchApplicationWithIdentifier(CFStringRef, Boolean)` from
    /// SpringBoardServices. Loaded with `dlsym` rather than linked, so a build
    /// where the framework or the symbol moved degrades to the next path
    /// instead of failing to launch.
    private static func springBoardLaunch() -> Bool {
        let handle = dlopen(
            "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
            RTLD_NOW)
        guard let handle,
              let symbol = dlsym(handle, "SBSLaunchApplicationWithIdentifier") else {
            return false
        }
        typealias LaunchFn = @convention(c) (CFString, UInt8) -> UInt8
        let launch = unsafeBitCast(symbol, to: LaunchFn.self)
        return launch(bundleID as CFString, 0) != 0
    }

    /// `-[LSApplicationWorkspace openApplicationWithBundleID:]`, kept from the
    /// previous implementation: it is the call the local channel has been
    /// opening PosterBoard with.
    @MainActor
    private static func launchServicesOpen() -> Bool {
        guard let workspace = launchServicesWorkspace() else { return false }
        let selector = NSSelectorFromString("openApplicationWithBundleID:")
        guard workspace.responds(to: selector) else { return false }
        typealias OpenFn = @convention(c) (AnyObject, Selector, NSString) -> Bool
        let open = unsafeBitCast(workspace.method(for: selector), to: OpenFn.self)
        return open(workspace, selector, bundleID as NSString)
    }

    /// The same call with an options dictionary; some builds ignore the
    /// two-argument form for a cross-app launch.
    @MainActor
    private static func launchServicesOpenWithOptions() -> Bool {
        guard let workspace = launchServicesWorkspace() else { return false }
        let selector = NSSelectorFromString("openApplicationWithBundleID:options:")
        guard workspace.responds(to: selector) else { return false }
        typealias OpenFn = @convention(c) (AnyObject, Selector, NSString, NSDictionary) -> Bool
        let open = unsafeBitCast(workspace.method(for: selector), to: OpenFn.self)
        return open(workspace, selector, bundleID as NSString, [:] as NSDictionary)
    }

    @MainActor
    private static func launchServicesWorkspace() -> AnyObject? {
        guard let cls = NSClassFromString("LSApplicationWorkspace") else { return nil }
        let selector = NSSelectorFromString("defaultWorkspace")
        guard cls.responds(to: selector) else { return nil }
        typealias DefaultWorkspaceFn = @convention(c) (AnyObject, Selector) -> AnyObject
        let defaultWorkspace = unsafeBitCast((cls as AnyObject).method(for: selector),
                                             to: DefaultWorkspaceFn.self)
        return defaultWorkspace(cls as AnyObject, selector)
    }

    @MainActor
    private static func openURL(_ string: String) -> Bool {
        guard let url = URL(string: string) else { return false }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        return true
    }

    // MARK: - Did it actually move?

    /// True when no scene of ours is frontmost any more. This is public API,
    /// so it reports the switch instead of echoing the request.
    @MainActor
    private static func leftForeground() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard !scenes.isEmpty else { return UIApplication.shared.applicationState != .active }
        return !scenes.contains { $0.activationState == .foregroundActive }
    }
}
