import Foundation
import Hotd0g

/// 0day直刷's escape: the hotd0g chain, driven from inside this app.
///
/// ## What it is
///
/// `siriactionsd` vends `com.apple.siri.VoiceShortcuts.xpc` and exports
/// `-resolveBookmarkData:completion:` **without** the `VCAccessSpecifier` check
/// every sibling method performs, and it resolves the FileProvider identifier
/// without verifying its blob. Point that at `PhotosFileProvider` with an item
/// that climbs out of the provider's own tree and the daemon hands back a
/// wrapper whose scope covers the real path — including paths this process
/// cannot `lstat`, which is exactly what a container we have never touched
/// looks like.
///
/// The published range is iOS 15.0 – 27.3 (RC). The bridge (`Hotd0g`) does the
/// XPC round trip and the bookmark rebuild; this type owns the policy:
///
///  * a version gate, so an obviously-patched system is refused before any
///    attempt;
///  * a cached **runtime probe** — connect, then one real grant on the
///    containers root — because a version number cannot prove a 0day is still
///    there (a Rapid Security Response patches the component and leaves the
///    version alone);
///  * the error wording, so a failed handshake reads as the layer that failed
///    instead of "刷入失败".
///
/// ## What it is not
///
/// It is not a jailbreak and it adds no entitlement: the escape runs as
/// `mobile`, exactly as this app does, and every write still goes through the
/// same store layout and the same activation step as 本机直刷. It is also not
/// stable — a 0day is a countdown — which is why nothing caches "available"
/// across a failure and why the channel re-probes immediately before writing.
enum ZeroDayEscape {
    /// The mach service the chain talks to.
    static let serviceName = "com.apple.siri.VoiceShortcuts.xpc"

    /// The bridge's own name for the chain, for log lines.
    static let chainName = "hotd0g"

    /// The range the chain was published for: iOS 15.0 up to the 27.3 RC.
    static let floorVersion = "15.0"
    static let ceilingVersion = "27.3"

    // MARK: - Reports

    /// What one probe found, in the words a log reader needs.
    struct Report: Sendable {
        let ok: Bool
        /// `connect` / `carrier` / `forge` / `resolve` / `consume` / `done`.
        let stage: String
        let detail: String
        let tokenClass: String
        let entries: Int
        let milliseconds: Double
        let date: Date

        var summary: String {
            let state = ok ? "可用" : "不可用（\(stage)）"
            return "\(state) · 令牌 \(tokenClass) · 容器枚举 \(entries >= 0 ? "\(entries) 项" : "未读到")"
                + String(format: " · %.0f ms", milliseconds)
        }
    }

    enum Failure: LocalizedError {
        /// The running system is outside the published range.
        case unsupportedSystem(String)
        /// The probe never passed — the chain is gone, or the daemon refused.
        case probeFailed(Report)
        /// One grant failed, with the bridge's own stage and message.
        case refused(stage: String, message: String)

        var errorDescription: String? {
            switch self {
            case .unsupportedSystem(let version):
                return "0day直刷只支持 iOS \(floorVersion)–\(ceilingVersion)；这台设备报告的是 "
                    + (version.isEmpty ? "未知系统" : "iOS \(version)") + "。"
                    + "这条链是公开的 0day，系统一旦更新就没了——更新后的版本请改用别的刷入方式。"
            case .probeFailed(let report):
                let hint = report.detail.contains("registered")
                    ? "服务名在、系统也允许查询（可达性 registered），但连接一建立就被断开——"
                        + "这条链在这个系统构建上走不通，不是签名或沙盒查询的问题。"
                    : "这条通道依赖 VoiceShortcuts 的越权解析；探测失败就不会再往下写，"
                        + "也不会自动改走别的通道。"
                return "0day直刷的运行时探测没通过（\(report.stage)）：\(report.detail)。\(hint)"
            case .refused(let stage, let message):
                return "0day直刷授权失败（\(stage)）：\(message)"
            }
        }
    }

    // MARK: - State

    private static let lock = NSLock()
    private static var cachedReport: Report?
    private static var loggerInstalled = false

    /// The last probe this process ran, if any.
    static var lastReport: Report? {
        lock.lock()
        defer { lock.unlock() }
        return cachedReport
    }

    // MARK: - Version gate

    static var processVersion: String { WorseQueryEscape.processVersion }
    static var processBuildVersion: String { WorseQueryEscape.processBuildVersion }

    /// Whether the running system is inside the published range.
    ///
    /// Judged on the three-part version, not the build: unlike the worse_query
    /// range there is no build-specific exception here, and 27.3.1 / 27.4 are
    /// past the ceiling on their own.
    static func isSupported(version: String) -> Bool {
        guard let low = PosterBoard.compareVersion(version, floorVersion),
              let high = PosterBoard.compareVersion(version, ceilingVersion) else {
            return false
        }
        return low >= 0 && high <= 0
    }

    static var isSupportedOnThisDevice: Bool {
        isSupported(version: processVersion)
    }

    /// Whether a run may use this route right now.
    ///
    /// Optimistic before the first probe (the range says it should work, and
    /// the engine probes before it writes), pessimistic after a failure: one
    /// refused handshake is enough to stand the channel down until the next
    /// explicit probe.
    static var isAvailable: Bool {
        guard isSupportedOnThisDevice else { return false }
        if let report = lastReport { return report.ok }
        // Before this process has probed: a recent failure on the same build is
        // the answer, and reading it here keeps the card from saying 可用 for the
        // second between launch and the probe.
        if let failure = storedFailure(),
           failure.version == processVersion,
           failure.build == processBuildVersion,
           Date().timeIntervalSince(failure.date) < failureCooldown {
            return false
        }
        return true
    }

    /// Why the route is unavailable, or `""` when it is available. One wording
    /// for the judgement card, the engine's check and the row's disabled state.
    static var unavailableReason: String {
        if !isSupportedOnThisDevice {
            return "0day直刷只支持 iOS \(floorVersion)–\(ceilingVersion)，"
                + "这台设备报告的是 iOS \(processVersion)。"
        }
        if let report = lastReport, !report.ok {
            return "0day直刷的探测没通过（\(report.stage)）：\(report.detail)"
        }
        if let failure = storedFailure(),
           failure.version == processVersion,
           failure.build == processBuildVersion,
           Date().timeIntervalSince(failure.date) < failureCooldown {
            return "0day直刷上次探测没通过（\(failure.stage)）：\(failure.detail)"
        }
        return ""
    }

    // MARK: - Probe

    /// Connect, then do one real grant on the containers root.
    ///
    /// The grant is the point: a connect that answers only proves the daemon is
    /// up, while a scope for a path this process could not open proves the
    /// chain still works. The result is cached; `force` re-runs it.
    @discardableResult
    static func probe(force: Bool = false, log: ((String) -> Void)? = nil) -> Report {
        lock.lock()
        if !force, let cached = cachedReport {
            lock.unlock()
            return cached
        }
        lock.unlock()

        installLoggerIfNeeded()
        if force {
            // A forced probe means "ask again for real": a reused corpse would
            // answer with the previous failure and prove nothing.
            disconnect()
        } else if let failure = storedFailure(),
                  failure.version == processVersion,
                  failure.build == processBuildVersion,
                  Date().timeIntervalSince(failure.date) < failureCooldown {
            // Same build, recent failure: reuse the verdict instead of spending
            // two XPC waits on an answer that cannot have changed. A manual
            // apply forces a real probe, and a system update changes the key.
            let report = Report(ok: false, stage: failure.stage, detail: failure.detail,
                                tokenClass: "none", entries: -1, milliseconds: 0,
                                date: failure.date)
            lock.lock()
            cachedReport = report
            lock.unlock()
            let line = "0day 探测：沿用上次失败结论（\(failure.stage)），不重复握手"
            log?(line)
            AppLog.write(line)
            return report
        }
        let started = Date()
        let raw = hd_probe()
        let ok = (raw["ok"] as? NSNumber)?.boolValue ?? false
        let stage = (raw["stage"] as? String) ?? "connect"
        let tokenClass = (raw["tokenClass"] as? String) ?? "none"
        let entries = (raw["entries"] as? NSNumber)?.intValue ?? -1
        let milliseconds = (raw["ms"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince(started) * 1000
        var detail = (raw["error"] as? String)
            ?? (raw["control"] as? String)
            ?? (ok ? "VoiceShortcuts 握手与容器授权都通过" : "没有回应")
        var extra: [String: String] = ["stage": stage, "token": tokenClass,
                                       "entries": String(entries)]
        let attempts = (raw["attempts"] as? [[String: Any]]) ?? []
        if !attempts.isEmpty {
            extra["attempts"] = attempts.map { row in
                let index = (row["attempt"] as? NSNumber)?.intValue ?? 0
                let passed = (row["ok"] as? NSNumber)?.boolValue ?? false
                let control = (row["control"] as? String) ?? ""
                return "\(index):\(passed ? "ok" : "fail")\(control.isEmpty ? "" : "(\(control))")"
            }.joined(separator: " ")
            extra["protocolReal"] = String((attempts.first?["protocolReal"] as? NSNumber)?.boolValue ?? false)
        }
        if !ok {
            // The one fact a 4097 withholds: did launchd refuse the lookup, or
            // was the socket handed over and the failure is above it? Recorded
            // with the failure so the next log package answers it.
            let rows = reachability()
            if !rows.isEmpty {
                let text = rows.map { row in
                    row.raw.isEmpty
                        ? "\(row.name)=\(row.state)"
                        : "\(row.name)=\(row.state)（裸连接 \(row.raw)）"
                }.joined(separator: " ")
                extra["reachability"] = text
                detail += "；可达性：\(text)"
            }
            // A dead connection must not be reused by the next attempt.
            disconnect()
        }

        let report = Report(ok: ok, stage: stage, detail: detail, tokenClass: tokenClass,
                            entries: entries, milliseconds: milliseconds, date: Date())
        lock.lock()
        cachedReport = report
        lock.unlock()
        // A pass clears the memory; a failure records it, so the next launch on
        // this same build starts from the answer instead of paying for it again.
        if ok { clearFailure() } else { remember(failure: report) }

        let line = "0day 探测：\(report.summary)"
        log?(line)
        AppLog.write(line)
        ChannelJournal.shared.record(channel: "0day直刷", step: "probe",
                                     path: "/private/var/mobile/Containers",
                                     detail: detail,
                                     milliseconds: milliseconds,
                                     extra: extra)
        return report
    }

    /// Drop the bridge's XPC connection so the next attempt builds a new one.
    ///
    /// A connection the system already tore down still answers "cached" to the
    /// bridge's reuse check, and every later call then reports the same 4097
    /// without ever reaching the daemon. Both the failure path here and the
    /// failure path of a run call this.
    static func disconnect() {
        hd_disconnect()
    }

    private static var cachedReachability: [(name: String, state: String, raw: String)]?

    // MARK: - Failure memory

    /// The last failed probe, kept across launches.
    ///
    /// A dead chain fails the same way every time, and each attempt costs two
    /// XPC waits — at launch that is pure delay for an answer that cannot change
    /// until the system does. The record is keyed to the running version *and*
    /// build, so an update (which is exactly when the answer could change)
    /// re-arms the probe, and a manual apply always probes for real.
    private struct StoredFailure: Codable {
        var date: Date
        var stage: String
        var detail: String
        var version: String
        var build: String
    }

    private static let failureKey = "drift.zeroDay.probeFailure"
    private static let failureCooldown: TimeInterval = 6 * 60 * 60

    private static func storedFailure() -> StoredFailure? {
        guard let data = UserDefaults.standard.data(forKey: failureKey) else { return nil }
        return try? JSONDecoder().decode(StoredFailure.self, from: data)
    }

    private static func remember(failure report: Report) {
        let record = StoredFailure(date: Date(), stage: report.stage, detail: report.detail,
                                   version: processVersion, build: processBuildVersion)
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: failureKey)
        }
    }

    private static func clearFailure() {
        UserDefaults.standard.removeObject(forKey: failureKey)
    }

    /// Whether launchd lets this process reach the service at all, per name.
    ///
    /// A 4097 cannot say *where* the failure is; this can. Read-only, no state
    /// change, and cached for the process: the lookup itself is one warp call
    /// per name, but the answer cannot change while the app runs.
    static func reachability() -> [(name: String, state: String, raw: String)] {
        lock.lock()
        if let cached = cachedReachability {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let raw = hd_reachability()
        let rows = (raw["services"] as? [[String: Any]]) ?? []
        let parsed: [(name: String, state: String, raw: String)] = rows.compactMap { row in
            guard let name = row["name"] as? String,
                  let state = row["state"] as? String else { return nil }
            return (name, state, (row["raw"] as? String) ?? "")
        }
        lock.lock()
        if !parsed.isEmpty { cachedReachability = parsed }
        lock.unlock()
        return parsed
    }

    /// Throw the cached verdict away, so the next read asks again instead of
    /// repeating a stale answer. `probe(force: true)` re-runs the whole thing
    /// and is what the channel uses at the head of every apply; this is for a
    /// caller that wants the *next* availability read to be a fresh attempt.
    static func invalidate() {
        lock.lock()
        cachedReport = nil
        lock.unlock()
    }

    // MARK: - Extensions

    /// Consume a read-write extension for `path` and return its handle.
    ///
    /// - Parameters:
    ///   - path: an absolute canonical path (`/private/var/…`). The traversal
    ///     route is computed from it, so a `/var/…` spelling is normalised by
    ///     the bridge.
    ///   - createDirectory: accepted for parity with `WorseQueryEscape`; the
    ///     chain issues one extension per path and does not care whether the
    ///     directory exists yet.
    static func consume(path: String, createDirectory: Bool = false) throws -> Int64 {
        guard isSupportedOnThisDevice else {
            throw Failure.unsupportedSystem(processVersion)
        }
        if let report = lastReport, !report.ok {
            throw Failure.probeFailed(report)
        }
        installLoggerIfNeeded()

        let started = Date()
        let raw = hd_grant(path)
        let handle = (raw["handle"] as? NSNumber)?.int64Value ?? -1
        let stage = (raw["stage"] as? String) ?? "grant"
        let route = (raw["route"] as? String) ?? ""
        let tokenClass = (raw["tokenClass"] as? String) ?? "none"
        let resolved = (raw["resolvedPath"] as? String) ?? ""
        let willCreate = createDirectory
        let milliseconds = Date().timeIntervalSince(started) * 1000

        guard (raw["ok"] as? NSNumber)?.boolValue ?? false, handle > 0 else {
            let message = (raw["error"] as? String) ?? "没有拿到扩展句柄"
            ChannelJournal.shared.record(channel: "0day直刷", step: "grant",
                                         path: path,
                                         detail: "\(stage)：\(message)",
                                         milliseconds: milliseconds,
                                         extra: ["route": route, "resolved": resolved,
                                                 "createDirectory": String(willCreate)])
            // A refused grant is stored, not erased. Erasing it would make the
            // next `isAvailable` read "unknown" and answer 可用 again — the
            // opposite of standing the channel down — and the settings block
            // would forget the refusal it just showed. A genuine retry goes
            // through `probe(force: true)`, which the channel runs at the head
            // of every apply anyway.
            lock.lock()
            cachedReport = Report(ok: false, stage: stage, detail: message,
                                  tokenClass: "none", entries: -1,
                                  milliseconds: milliseconds, date: Date())
            lock.unlock()
            // A grant that failed at the transport level leaves a connection
            // that will never answer again; drop it so the next run's probe
            // starts from a fresh socket.
            if stage == "connect" || stage == "resolve" {
                disconnect()
            }
            throw Failure.refused(stage: stage, message: message)
        }

        ChannelJournal.shared.record(channel: "0day直刷", step: "grant",
                                     path: path,
                                     detail: "handle \(handle) · \(tokenClass) · \(route)",
                                     milliseconds: milliseconds,
                                     extra: ["resolved": resolved,
                                             "entries": String((raw["entries"] as? NSNumber)?.intValue ?? -1),
                                             "createDirectory": String(willCreate)])
        AppLog.write("0day：consume path=\(path) route=\(route) → handle \(handle)")
        return handle
    }

    /// Release a handle `consume` returned.
    static func release(_ handle: Int64) {
        guard handle > 0 else { return }
        _ = hd_release(handle)
    }

    // MARK: - Bridge plumbing

    /// Route the bridge's own lines into the app log, once per process. The
    /// bridge is silent otherwise, which would make a failed handshake
    /// indistinguishable from a failed write.
    private static func installLoggerIfNeeded() {
        lock.lock()
        let already = loggerInstalled
        loggerInstalled = true
        lock.unlock()
        guard !already else { return }
        hd_set_logger { line in
            AppLog.write("[0day] \(line)")
        }
    }

    // MARK: - Inode → path

    /// The real path of an inode on the volume `volume` is on, or `nil`.
    ///
    /// `fsgetpath` is what makes a `fid=<inode>` line in a log readable: the
    /// escape reports targets by inode, and a diagnostic that says "unknown
    /// file" is worth nothing. Read-only and best effort — a refusal is not an
    /// error anywhere in the app.
    static func path(forInode inode: UInt64, volume: String = "/private/var/mobile") -> String? {
        guard inode > 0 else { return nil }
        return hd_path_for_inode(volume, inode)
    }
}
