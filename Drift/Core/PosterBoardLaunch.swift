import Foundation
import UIKit
import Darwin

/// Bring PosterBoard to the foreground after a write, so the user can end it
/// from the app switcher and have the wallpaper store reloaded.
///
/// The old implementation asked `LSApplicationWorkspace` once and returned its
/// Boolean. On a real device that request is routinely refused — the call is a
/// SpringBoard-internal one — and the Boolean means "request accepted", not
/// "now in front", so the app could claim 已打开 while nothing moved. This
/// version walks a short list of launch paths, waits after each one that is
/// accepted, and checks whether Drift itself actually left the foreground
/// (public API, so it cannot lie about who is in front).
enum PosterBoardLaunch {
    static let bundleID = "com.apple.PosterBoard"

    /// What the last attempt achieved, for the caller's wording.
    struct Outcome {
        /// A launch request was accepted (or the switch was observed).
        let opened: Bool
        /// The only thing that opened was the system wallpaper page, not
        /// PosterBoard itself. The user still has to end PosterBoard.
        let viaSettingsOnly: Bool
        /// One line for the log.
        let detail: String
    }

    private struct LaunchPath {
        let name: String
        /// True when this path opens the system wallpaper page rather than
        /// the PosterBoard app.
        let opensSettings: Bool
        let run: @MainActor () -> Bool
    }

    // MARK: - Call sites

    /// Best-effort request without waiting for the switch. Kept for callers
    /// that only need to fire the request (the management page's activation
    /// prompt); the post-write flows use `bringToFront()`.
    @MainActor
    static func open() -> Bool {
        // App launches only: a caller that gets `true` here is being told a
        // launch request went out, and the settings page is not that.
        for path in launchPaths() where !path.opensSettings {
            if path.run() {
                DriftEngine.shared.log("[打开] \(path.name)：请求已发出")
                return true
            }
            DriftEngine.shared.log("[打开] \(path.name)：被拒绝")
        }
        DriftEngine.shared.log("[打开] 所有打开方式都被拒绝")
        return false
    }

    /// Try every launch path until one visibly takes Drift out of the
    /// foreground. A request that is accepted but cannot be confirmed still
    /// counts as opened with a note; `false` is reserved for "every path was
    /// refused", which is the only case where the caller must tell the user to
    /// do it by hand.
    @MainActor
    static func bringToFront() async -> Outcome {
        var acceptedApp: String?
        var acceptedSettings: String?

        for path in launchPaths() {
            // Once an app launch has been accepted, never fall through to the
            // settings page: opening it would put the wrong screen in front
            // of a PosterBoard that may already be there.
            if path.opensSettings, acceptedApp != nil { continue }

            let accepted = path.run()
            DriftEngine.shared.log("[打开] \(path.name)：\(accepted ? "请求已发出" : "被拒绝")")
            guard accepted else { continue }
            if path.opensSettings {
                if acceptedSettings == nil { acceptedSettings = path.name }
            } else if acceptedApp == nil {
                acceptedApp = path.name
            }

            // Give SpringBoard a moment to perform the switch before deciding
            // this path did not work.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if leftForeground() {
                DriftEngine.shared.log("[打开] 已离开前台（\(path.name)）"
                    + (path.opensSettings ? "，打开的是设置墙纸页" : "，PosterBoard 应在前台"))
                return Outcome(opened: true, viaSettingsOnly: path.opensSettings,
                               detail: "\(path.name)：已切到前台")
            }
            DriftEngine.shared.log("[打开] \(path.name) 请求被接受，但 Drift 仍在前台")
        }

        if let acceptedApp {
            return Outcome(opened: true, viaSettingsOnly: false,
                           detail: "\(acceptedApp)：请求被接受，未观察到前台切换")
        }
        if let acceptedSettings {
            return Outcome(opened: true, viaSettingsOnly: true,
                           detail: "\(acceptedSettings)：已请求打开设置墙纸页")
        }
        return Outcome(opened: false, viaSettingsOnly: false,
                       detail: "所有打开方式都被拒绝")
    }

    // MARK: - Launch paths

    @MainActor
    private static func launchPaths() -> [LaunchPath] {
        [
            // SpringBoard's own launch request. This is the one that actually
            // moves another app in front; the LaunchServices call below only
            // asks, and is refused for a third-party caller on modern builds.
            LaunchPath(name: "SpringBoardServices", opensSettings: false) {
                springBoardLaunch()
            },
            LaunchPath(name: "LaunchServices", opensSettings: false) {
                launchServicesOpen()
            },
            LaunchPath(name: "LaunchServices options", opensSettings: false) {
                launchServicesOpenWithOptions()
            },
            // In case PosterBoard registers a URL scheme of its own.
            LaunchPath(name: "posterboard://", opensSettings: false) {
                openURL("posterboard://")
            },
            // Last resort: the wallpaper page, which is what makes PosterBoard
            // reload its store anyway. Marked so the caller's wording says so.
            LaunchPath(name: "设置墙纸页", opensSettings: true) {
                openURL("App-prefs:root=Wallpaper")
            },
            LaunchPath(name: "设置墙纸页（旧 scheme）", opensSettings: true) {
                openURL("prefs:root=WALLPAPER")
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
    /// previous implementation: on some builds it is the one that works.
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
