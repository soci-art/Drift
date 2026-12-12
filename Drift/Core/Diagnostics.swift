import Foundation
import Minimuxer
import ZIPFoundation

/// The failure dump, and the device preconditions that gate a run.
///
/// Every line answers one question the layers below cannot: which layer stopped
/// first.  Order matters — each line is a strictly deeper layer than the previous
/// one, and the Rust evidence is snapshotted BEFORE the probes below (those
/// probes drive their own RSD + lockdown traffic into the very same log, which is
/// what made the first dump contain nothing but the probe's own lines).
enum Diagnostics {
    /// One-block snapshot of every layer a channel drop can come from, so the app
    /// log alone tells us where the failure lives.
    /// The machine string (e.g. iPhone15,3), for the report header.
    private static var machineName: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? ""
            }
        }
    }

    static func report() async -> String {
        let minimuxer = Minimuxer.shared()
        var lines: [String] = ["── diagnostics ──"]

        // Collection #144 (Grace, 2026-11-11): the facts a reader needs
        // first, in one place — previously a log package recorded neither
        // the device system nor the App version at all.
        let appShort = AppVersion.marketing
        let appBuild = AppVersion.build
        lines.append("  App: Drift \(appShort) (\(appBuild))")
        lines.append("  设备: \(machineName) · iOS \(WorseQueryEscape.processVersion) (\(WorseQueryEscape.processBuildVersion))")
        let identity = DeviceIdentityMonitor.shared.current
        lines.append(identity.version.isEmpty
            ? "  隧道读到的设备: 未读到"
            : "  隧道读到的设备: iOS \(identity.version) (\(identity.buildVersion))")
        let localBackend = WorseQueryEscape.backend(
            deviceVersion: WorseQueryEscape.processVersion,
            buildVersion: WorseQueryEscape.processBuildVersion).rawValue
        let discoveredGroup = WorseQueryEscape.discoveredGroupIdentifier ?? "未发现可用组"
        lines.append("  本机直刷后端: \(localBackend)；发现的组: \(discoveredGroup)")
        // Hotd0g直刷 reports its range and its probe separately: the range is a
        // string comparison, the probe is the only evidence the chain is still
        // there on this build.
        let zeroDayRange = ZeroDayEscape.isSupportedOnThisDevice
            ? "在范围内（官方 \(ZeroDayEscape.floorVersion)–\(ZeroDayEscape.ceilingVersion)）"
            : "不在范围内"
        let zeroDayProbe = ZeroDayEscape.lastReport.map { report in
            report.ok ? report.summary : "\(report.summary) — \(report.detail)"
        } ?? "本进程还没探测"
        lines.append("  Hotd0g直刷: \(zeroDayRange)；探测: \(zeroDayProbe)")
        // The signing facts, always: a re-signed build whose bundle id is not its
        // App ID is the first suspect when the system service refuses, and this
        // line is what tells the two apart without another round trip.
        lines.append("  签名: \(ZeroDayEscape.signing().summary)")
        let tunnelReady = await TunnelMonitor.shared.status == .ready
        let judged = DriftJudge.judge(identity: identity,
                                      selection: PosterBoardSelection(),
                                      pick: .auto,
                                      tunnelReady: tunnelReady)
        lines.append("  方式判断（打开 App 这一刻）: \(judged.reason)")
        for option in judged.options {
            let state = option.available ? "可用" : (option.sealed ? "不可选（签名无可用组）" : "不可用")
            lines.append("    \(option.mode.shortTitle): \(state) — \(option.reason)")
        }
        // The kernel channel has no mode row in the judgement — it is
        // not a PosterBoardApplyMode — so its standing is stated from
        // its own premise, on one line like the channels above.
        let kernelPremise = KernelDirectPremise.evaluate(version: WorseQueryEscape.processVersion)
        let kernelState = kernelPremise.ready ? "可用" : "不可用 — \(kernelPremise.reason)"
        lines.append("    内核直刷: \(kernelState)")

        // Snapshot the Rust evidence FIRST.
        let logStatus = RustLog.status()
        let excerpt = RustLog.excerpt()
        let tail = RustLog.tail(30, since: RustLog.mark)

        lines.append("  tunnel: \(Tunnel.describe())")
        // The one field a user gets wrong, with the value that fixes it.  A dump
        // that says "tunnel not detected" and nothing else sends the reader to
        // the VPN app, where the rejection they get back ("only allows a prefix
        // length from 0 to 32") does not name the field or the expected value.
        lines.append("  tunnel requires: \(Tunnel.requirements)")
        // What the library itself resolved, when it said anything: the app's
        // probe and the Rust connection manager have to be looking at the same
        // pair of addresses, and before this was recorded nothing in a dump
        // could show whether they were.
        if let resolved = Tunnel.reported.line {
            lines.append("  \(resolved)")
        }
        lines.append("  peer \(Tunnel.peerIP):\(Tunnel.servicePort) reachable: \(Tunnel.probePeer())")
        if let gw = minimuxer.ideviceGateway {
            lines.append("  gateway endpoint IP: \(gw.deviceEndpointIp ?? "nil")")
        } else {
            lines.append("  gateway: not IdeviceGateway")
        }
        lines.append("  pairing type: \(minimuxer.core.getPairingFileType())")
        // Proves whether RSD itself survived: if this works while mobilebackup2
        // keeps dying, the drop is mobilebackup2-specific (device side), not
        // the tunnel.
        //
        // Feedback #23: each probe carries a deadline and a miss is written
        // into the report as a miss. These calls used to run unbounded, so
        // with the core held by an abandoned run the report simply never
        // finished and the settings button looked dead; now the report
        // always comes back, saying which facts it could not get.
        let udid = await AsyncRacing.withDeadline(seconds: 5, fallback: { nil }) {
            (try? await minimuxer.core.fetchUDID()) ?? nil
        }
        lines.append("  lockdown fetchUDID: \(udid ?? "unavailable (probe failed or timed out)")")
        let readyLine = await AsyncRacing.withDeadline(
            seconds: 6, fallback: { "  isReady: unavailable (probe timed out)" }) {
            switch await minimuxer.core.isReady(withNetworkCheck: true) {
            case .success(let ready):
                return "  isReady: \(ready)"
            case .failure(let error):
                return "  isReady: FAILED — \(minimuxer.core.describeError(error))"
            }
        }
        lines.append(readyLine)
        lines.append("  rust log: \(logStatus)")
        // Wire liveness: how many DeviceLink messages this run actually moved.
        // A run that "hung at N %" is one number away from being diagnosable —
        // zero messages means the device never engaged, thousands means it was
        // working and the silence came later.
        lines.append("  wire: \(WireCensus.healthLine())")
        let encrypt = await AsyncRacing.withDeadline(seconds: 6, fallback: { nil }) {
            await backupEncryptionEnabled()
        }
        lines.append("  backup encryption (com.apple.mobile.backup/WillEncrypt): "
            + (encrypt.map { $0 ? "ON — premise broken (encrypted Manifest.db)" : "off" }
                ?? "unknown (probe timed out or the device could not be asked)"))
        // Keyword slice first (the actual evidence), raw tail last (proves the
        // sink is live and shows an unclassified failure).  Both were captured
        // before the probes above wrote a single line.
        lines.append(excerpt)
        lines.append("  rust log raw tail (last 30 lines):\n\(tail)")
        // The host-side half of the story only exists in the app log: which
        // files the filter kept, the commit/move accounting, the staging-tree
        // verdict.  Without it a shared diagnostics.txt cannot distinguish "the
        // device refused" from "we refused the device".
        let memory = AppLog.shared.memory
        lines.append("  app log tail (last 80 of \(memory.count) lines, full file: drift.log):\n"
            + memory.tail(80))
        lines.append("── end diagnostics ──")

        let block = lines.joined(separator: "\n")
        // Persist next to the log so it can be shared as a FILE (AirDrop / Save
        // to Files) instead of hand-selecting text in the app's log list.
        try? block.write(to: AppPaths.diagnostics, atomically: true, encoding: .utf8)
        return block
    }

    /// Out-of-band liveness check, used while a DeviceLink stream has gone quiet.
    ///
    /// Answers the one question the stream itself cannot: is the device (and the
    /// tunnel) still there?  A wedged mobilebackup2 daemon still answers
    /// lockdown — that is precisely why this is worth asking: "quiet but alive"
    /// deserves patience, "quiet and gone" does not.
    ///
    /// Two constraints shaped this:
    ///   - it must not use the gateway's ordinary service path, because a failed
    ///     connect there calls `invalidateConnection()` and frees the RSD adapter
    ///     the parked mobilebackup2 call is still using (see
    ///     `IdeviceGateway.probeLockdownAlive()`);
    ///   - it must never hang the guard, hence the deadline and the "inconclusive
    ///     means alive" default: nobody should lose a live run because a probe
    ///     could not answer.
    static func deviceLivenessProbe() async -> (alive: Bool, detail: String) {
        guard let gateway = Minimuxer.shared().ideviceGateway else {
            return (true, "no gateway to probe with — treating the device as alive")
        }
        let answer: Bool? = await AsyncRacing.withDeadline(seconds: 8, fallback: { nil }) {
            await Task.detached(priority: .utility) { gateway.probeLockdownAlive() }.value
        }
        switch answer {
        case .some(true):
            return (true, "lockdown answered on the existing RSD session — device and tunnel are alive")
        case .some(false):
            return (false, "lockdown did not answer on the existing RSD session — the device or tunnel is gone")
        case .none:
            return (true, "the lockdown probe did not answer within 8s — inconclusive, so the run is kept alive")
        }
    }

    // MARK: - Backup-encryption precondition

    /// Reads `com.apple.mobile.backup / WillEncrypt` from the device.
    ///
    /// This is the one precondition that silently breaks the whole app and the
    /// one we could not read before: the gateway's `getLockdownValue(key:)`
    /// passes a NULL domain (so this domain-scoped key is invisible) and reads
    /// through `plist_get_string_val` (a no-op on a boolean node).  Hence
    /// `getLockdownBool(key:domain:)`.
    ///
    /// With "Encrypted Local Backup" enabled the device hands the host an
    /// ENCRYPTED Manifest.db, while the prune and the inject rewrite it with bare
    /// sqlite3 — pymobiledevice3's path decrypts with the password, prunes, then
    /// re-encrypts.  There is no encrypt/keybag handling anywhere in the vendored
    /// Rust lib either, so the premise breaks at both ends.
    ///
    /// - Returns: `true`/`false`, or `nil` when the device could not be asked.
    static func backupEncryptionEnabled() async -> Bool? {
        guard let gateway = Minimuxer.shared().ideviceGateway else { return nil }
        return try? await gateway.getLockdownBool(key: "WillEncrypt",
                                                 domain: "com.apple.mobile.backup")
    }

    /// Fail fast when the device would hand us an encrypted Manifest.db.
    static func preflightBackupEncryption() async throws {
        switch await backupEncryptionEnabled() {
        case .some(true):
            throw DriftError("""
                This device has "Encrypt local backup" turned on (lockdown \
                com.apple.mobile.backup / WillEncrypt = true).
                GoldenNugget's premise is a plaintext Manifest.db: prune and inject rewrite it \
                through bare sqlite3, and the vendored Rust library has no encrypt/keybag handling \
                at all (pymobiledevice3's path decrypts first, prunes, then re-encrypts).
                Turn "Encrypt local backup" off in Settings → [your name] → iCloud → Device \
                Backup, or clear it on the device page in Finder/iTunes, then run again.
                """)
        case .some(false):
            AppLog.write("preflight: encrypted local backup = OFF (plaintext Manifest.db, "
                         + "premise holds)")
        case .none:
            AppLog.write("preflight: WillEncrypt could not be read (domain/key unavailable) "
                         + "— continuing, but note that an encrypted backup breaks prune/inject")
        }
    }
}

/// Everything a bug report needs, in one shareable zip (feedback #23,
/// upgraded at Grace's 21:42 instruction: the old flow exported three files
/// one by one and scattered them across testers). Building a package first
/// writes a FRESH diagnostics report — with the deadline-bounded probes
/// above — then zips it together with both logs. A log that does not exist
/// is named in a note file inside the package; the package is produced
/// either way.
enum LogPackage {
    static func build() async throws -> URL {
        // The file sink buffers (cleanup round, 2026-11-13): push the
        // tail out before anything reads the log file for the package.
        AppLog.shared.flushFile()
        _ = await Diagnostics.report()

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Drift记录-\(formatter.string(from: Date())).zip"
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)

        let archive = try Archive(url: url, accessMode: .create)
        var missing: [String] = []
        var truncated: [String] = []
        // Next-version batch (Grace, 2026-11-15): the settings upload
        // door caps a package at 20 MB and used to fail outright when
        // the logs outgrew it. A log file past the per-file cap now
        // rides along as its recent tail instead, declared in the
        // note — the same degrade the record bundles already use.
        let tailCap = 6 * 1024 * 1024
        for file in [AppPaths.diagnostics, AppPaths.appLog, AppPaths.rustLog] {
            guard FileManager.default.fileExists(atPath: file.path) else {
                missing.append(file.lastPathComponent)
                continue
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
            if size > tailCap, let tail = recentTail(of: file, maxBytes: tailCap) {
                truncated.append("\(file.lastPathComponent)（原约 \(size / 1024 / 1024) MB，只带最近的一部分）")
                try archive.addEntry(with: file.lastPathComponent, type: .file,
                                     uncompressedSize: Int64(tail.count)) { position, size in
                    tail.subdata(in: Int(position)..<(Int(position) + size))
                }
            } else {
                try archive.addEntry(with: file.lastPathComponent, fileURL: file)
            }
        }
        // 内核数据库备份：`Documents/PosterBoard/KernelDirectDatabaseBackups`
        // 里是此前每次写库留的副本、最多 3 份（每份 sqlite＋wal＋shm，约 290 KB）。
        // 现在内核直刷不再写库，不会再产生新的备份。这是内核直刷
        // 唯一留下的商店原样副本，卸载 App 就没了，而它过去既不在「打包分享」里、
        // 也只能靠「文件」App 翻容器才拿得到。记录包里带上它，用户点一次就能交出来。
        var backupFiles = 0
        for directory in KernelDirectBackups.directories() {
            let folder = "PosterBoard/KernelDirectDatabaseBackups/\(directory.lastPathComponent)"
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                let path = directory.path + "/" + name
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                      !isDirectory.boolValue else { continue }
                try archive.addEntry(with: "\(folder)/\(name)",
                                     fileURL: URL(fileURLWithPath: path))
                backupFiles += 1
            }
        }
        if backupFiles == 0 {
            missing.append("PosterBoard/KernelDirectDatabaseBackups（这台机器没有内核数据库备份）")
        }

        // The machine-readable half (2026-12-12): one JSON line per channel step
        // and the last PosterBoard store snapshot. Both are small, both answer
        // questions the prose log cannot without a regex — which step, which
        // path, which errno, how long; and what the store, its database and
        // PosterBoard's own preferences said about the descriptors afterwards.
        let machineReadable: [(url: URL, name: String)] = [
            (ChannelJournal.shared.fileURL, "channel-journal.jsonl"),
            (AppPaths.storeDiagnostics, "store-diagnostics.json"),
        ]
        for entry in machineReadable {
            guard FileManager.default.fileExists(atPath: entry.url.path) else {
                missing.append("\(entry.name)（这台机器上还没有）")
                continue
            }
            do {
                try archive.addEntry(with: entry.name, fileURL: entry.url)
            } catch {
                missing.append("\(entry.name)（打包失败：\(error.localizedDescription)）")
            }
        }

        if !missing.isEmpty || !truncated.isEmpty {
            var text = ""
            if !missing.isEmpty {
                text += "这份记录包缺少以下文件（打包时不存在）：\n"
                    + missing.joined(separator: "\n") + "\n"
            }
            if !truncated.isEmpty {
                text += "以下文件太大，只带了最近的一部分：\n"
                    + truncated.joined(separator: "\n") + "\n"
            }
            let note = Data(text.utf8)
            try archive.addEntry(with: "缺失说明.txt", type: .file,
                                 uncompressedSize: Int64(note.count)) { position, size in
                note.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return url
    }

    /// The last `maxBytes` of a file, aligned to a line start so the
    /// tail never begins mid-line or mid-character.
    private static func recentTail(of file: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            guard length > UInt64(maxBytes) else { return nil }
            try handle.seek(toOffset: length - UInt64(maxBytes))
            guard let data = try handle.readToEnd() else { return nil }
            if let newline = data.firstIndex(of: 0x0A), newline + 1 < data.count {
                return data.subdata(in: (newline + 1)..<data.count)
            }
            return data
        } catch {
            return nil
        }
    }
}
