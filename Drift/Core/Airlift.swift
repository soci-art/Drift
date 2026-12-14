import Foundation
import AirliftFFI

/// AirLift's AirTraffic sandbox escape, as a thin Swift face over the vendored C FFI.
///
/// ## What this is for
///
/// Everything else in this app writes preferences through a *backup*:
/// `ProtectiveBackup` → prune → inject → restore, so the device's own files are
/// what gets replaced and iOS reads them on its terms. That cannot reach inside
/// an app's container. Apple Wallet's card artwork lives in Passbook's caches
/// under the Wallet data container, and the passcode dialer's themes live in
/// `TelephonyUI`'s — there is no manifest domain for either, so there is nothing
/// to put in a backup and no way to make `mobilebackup2` carry it. AirLift is
/// the AirTraffic sandbox escape: it opens a tunnel over a pairing record and
/// writes files straight into those containers.
///
/// ## Why it is a separate connection, not a Minimuxer gateway
///
/// `AirliftFFI` takes a *pairing file path* and opens its own RSD tunnel. This
/// app already has a tunnel (minimuxer, via LocalDevVPN) for lockdown, AFC and
/// mobilebackup2. They are deliberately not unified: minimuxer holds a long-lived
/// lockdownd session that the whole app depends on, and every `al_exploit_*` call
/// blocks for as long as the operation takes. Sharing one connection would mean a
/// Wallet write can stall the backup the rest of the app is in the middle of.
/// Two tunnels, one pairing file, no shared state.
///
/// ## Availability
///
/// iOS 17.0 and newer — the floor the same-origin product ships at, decided
/// 2026-11-11. The vendored Rust carries no version check of its own, so this
/// application-layer bound is the only one: nothing in `exploit.rs` or `idevice`
/// ever looks at `ProductVersion`. It used to be 26.2 (GoldenNugget's
/// `is_supported_by_fork`); that history no longer describes this app's range.
///
/// The linkage is unconditional, so a device that never opens these pages pays
/// for the code and nothing else (the linker pulls only the objects whose
/// symbols are referenced, and this file references all of them).
enum Airlift {
    // MARK: - Logging

    /// Install the library's log sink, so its lines land in the run log.
    ///
    /// `al_log_init` returns 1 when a subscriber is already installed, which is
    /// not worth surfacing: it means the library is already logging somewhere, and
    /// the only sink we have is the one just installed.
    @discardableResult
    static func install() -> Bool {
        al_log_init(logTrampoline, nil) == 0
    }

    /// Whether this process can hand `airlift_ffi` a Grappa token.
    ///
    /// `airlift_ffi` resolves `ALGetGrappaToken` with `dlsym(RTLD_DEFAULT, …)`
    /// at write time, so a build that merely *defines* the function is not
    /// enough: the linker dead-strips any symbol nothing references, and the
    /// lookup then fails at runtime with
    /// `airlift: grappa: ALGetGrappaToken symbol not found` followed by an
    /// `ATC` `SyncFailed`. Calling it here is what pins the symbol into the
    /// export table, and running it at launch means a device that cannot produce
    /// a token says so in the log before a user presses Apply.
    @discardableResult
    static func installGrappaTokenProvider() -> Int32 {
        let status = GrappaToken.status()
        AppLog.write(status == 0
                     ? "airlift: Grappa token provider ready (\(GrappaToken.previewLength()) bytes)"
                     : "airlift: Grappa token provider unavailable (code \(status))")
        return status
    }

    /// The per-call sink, passed as `log_cb` with a `nil` context.
    ///
    /// The `ctx` slot exists in the FFI for callers that need to carry state into
    /// a C function pointer, which cannot capture. Nothing here does — the sink
    /// appends to `AppLog`'s singleton — so `nil` is passed rather than a
    /// fabricated global whose only purpose would be to be ignored.
    private static let logTrampoline: ALLogCallback = { _, msg in
        guard let msg else { return }
        AppLog.write(String(cString: msg))
    }

    /// Copy a heap string the FFI handed back, free it, and return the copy.
    ///
    /// Both `out_json` and `out_error` are malloc'd by the library and owned by
    /// the caller. The `String` is made *before* the free — reading freed memory
    /// is the bug this helper exists to make impossible to write twice.
    private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { al_string_free(pointer) }
        return String(cString: pointer)
    }




    /// Resolve an app's Data Application Container by bundle id.
    ///
    /// This is the lookup Wallet and PosterBoard both need, and the reason it is
    /// not hardcoded anywhere: the UUID changes on every reinstall and on some
    /// OS updates, so a stored path is a path to nothing.
    static func appContainer(pairingPath: String, bundleID: String) async throws -> String {
        return try await offMainActor {
            var outContainer: UnsafeMutablePointer<CChar>?
            var outError: UnsafeMutablePointer<CChar>?
            let rc = al_find_app_container(pairingPath, bundleID, logTrampoline, nil,
                                           &outContainer, &outError)
            let container = take(outContainer)
            let message = take(outError)
            guard rc == 0, let container else {
                throw DriftError(message ?? "找不到 \(bundleID) 的容器（代码 \(rc)）。")
            }
            return container
        }
    }





    /// Unpack a `.passthm` card-art archive locally — no device involved.
    ///
    /// A `.passthm` is what Passbook itself calls a card theme: a zip of scaled
    /// artwork for one card. Unpacking it on this side rather than on the device
    /// is what lets the Wallet page preview a card before anything is written.
    @discardableResult


    private struct PosterStoreListReply: Decodable {
        let items: [PosterStoreItem]
    }

    private struct PosterStoreGenerationsReply: Decodable {
        let generations: [Int]
    }



    /// Remove descriptors from the device store by id
    /// (`al_poster_store_delete`). The Rust side moves them out through an
    /// AirTraffic/Books sync into a quarantined copy under the container's
    /// Media directory and re-audits their absence on a fresh connection.
    /// Returns the per-target status JSON. No 2.0.0 surface calls this yet —
    /// it is the store-management primitive an enumeration-based reset will
    /// be built on.
    @discardableResult

    // MARK: - Plumbing

    /// Run a blocking FFI call off the main actor and rethrow what it threw.
    ///
    /// Every `al_*` call blocks on its own RSD tunnel — a handshake, a write, a
    /// response — so none of them may run on the main thread. One helper rather
    /// than a `DispatchQueue.async` plus a continuation per call, because the
    /// continuation is what made each of them look different when they are the
    /// same shape.
    private static func offMainActor<T>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }
}
