import Foundation
import Minimuxer

/// Drift's engine facade.
///
/// What changed in the swap, and what deliberately did not:
///
/// * **Gone**: the whole GoldenNugget apply pipeline — tweak compilation,
///   skip-setup, status bar, community templates/presets, and the
///   `deliver()` tail that synthesised a backup on the host and restored
///   it (the mechanism behind feedback #42's phantom tweak payloads and
///   the MBErrorDomain 211 that failed otherwise-clean wallpaper runs).
///   There is no backup/restore code behind this facade at all; the
///   restore mode is refused as unavailable (`DriftRestoreGate`).
/// * **Kept, behaviour-identical**: the three wallpaper transports and
///   their pre-flight checks, moved here from the old engine — the
///   in-process route (a thin call into the frozen `PosterBoardLocal`),
///   the direct transaction (`PosterBoardDirect`) and the AirLift
///   injection (`PosterBoardAirlift`) — plus the logging / cancellation /
///   progress facades the session and the views already use.
/// * **Simplified, on purpose**: the old `prepareRun()` also ran the
///   hot-load tweak-policy gate and the backup-encryption preflight.
///   Both protected the restore path only; the tunnel transports never
///   restore, so the facade keeps just the minimuxer-readiness third of
///   it. The version used for mode resolution and for the route checks
///   is the single fresh identity read (`modeVersion`), where the old
///   engine threaded two reads of the same value.
///
/// The facade's one entry point is `applyWallpapers(selection:mode:deviceVersion:)`.
/// Drift's only caller passes an empty tweak/status-bar/template selection
/// by construction — there is no such surface in this app — so the facade
/// takes the wallpaper selection alone.
final class DriftEngine {
    static let shared = DriftEngine()

    private init() {}

    // MARK: - Logging facade

    /// Route engine log lines into the UI list.
    var onLog: ((String) -> Void)? {
        didSet { AppLog.shared.setUIHandler(onLog) }
    }

    func log(_ msg: String) {
        AppLog.shared.log(msg)
    }

    /// Run `body` under `label`, writing a failure into the log before it escapes.
    private func loggedRun<T>(_ label: String,
                              _ body: () async throws -> T) async throws -> T {
        let runToken = try InFlightCall.shared.beginRun()
        defer { InFlightCall.shared.endRun(runToken) }
        do {
            return try await body()
        } catch let failure as TransportFailure where failure.isCancellation {
            log("\(label) stopped: \(failure.label)")
            throw failure
        } catch {
            log("\(label) failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Cancellation facade

    func requestCancel() { CancelFlag.shared.request() }

    func clearCancel() { CancelFlag.shared.clear() }

    // MARK: - Paths facade

    static var appLogURL: URL { AppPaths.appLog }
    static var rustLogURL: URL { AppPaths.rustLog }
    static var diagnosticsURL: URL { AppPaths.diagnostics }

    static func rustLogSize() -> UInt64 { RustLog.size() }
    static func appLogSize() -> UInt64 { AppLog.shared.file.size() }
    static func rustLogStatus() -> String { RustLog.status() }

    /// Remember the log offset so the next excerpt covers only THIS run.
    @discardableResult
    func markRustLog() -> UInt64 { RustLog.markStart() }

    // MARK: - Rust logging

    /// Point the Rust logger at `<Documents>/minimuxer.log` at DEBUG level.
    ///
    /// MUST run before `setLogging(true)` / `core.start()`: the Rust side
    /// latches on the first `idevice_init_logger` call for the whole process
    /// (`Once`), and the existing call site installs console=Error / file=OFF.
    /// Safe to call repeatedly — every call after the first returns -2
    /// without changing anything.
    @discardableResult
    func enableRustFileLogging() -> Int32 {
        if let cached = RustLog.initResult {
            return cached
        }

        let hygiene = PairingLogPrivacy.removeLegacyDumps(
            at: [AppPaths.rustLog, AppPaths.rustLogArchive, AppPaths.appLog]
        )
        if !hygiene.isEmpty {
            log("diagnostic logs reclaimed: \(hygiene.summary) — the backup volume needs this space")
        }
        let path = AppPaths.rustLog.path

        let rc: Int32
        if let gateway = Minimuxer.shared().ideviceGateway {
            rc = gateway.enableRustFileLogging(to: path)
        } else {
            rc = -99
        }
        RustLog.noteInitResult(rc)

        let meaning: String
        switch rc {
        case 0:   meaning = "file sink requested (DEBUG)"
        case -1:  meaning = "file error — path rejected by Rust"
        case -2:  meaning = "already initialized — a previous idevice_init_logger call won, Rust logs stay on console(Error) and never reach the file"
        case -3:  meaning = "invalid path string"
        case -99: meaning = "no ideviceGateway available"
        default:  meaning = "unknown"
        }
        log("rust log → \(path): rc=\(rc) (\(meaning))")

        if rc == 0 {
            let fm = FileManager.default
            let parent = URL.documents.path
            let parentExists = fm.fileExists(atPath: parent)
            log("rust log dir: \(parent) exists=\(parentExists) "
                + "(file appears with the first Rust line)")
            if !parentExists {
                log("⚠️ the Rust log directory does not exist — no Rust evidence will be "
                    + "written this session. This app is running somewhere its Documents "
                    + "path is not writable.")
            }
        }
        return rc
    }

    // MARK: - Diagnostics

    /// The failure dump; see `Diagnostics.report()`.
    func diagnostics() async -> String {
        await Diagnostics.report()
    }

    // MARK: - Progress facade

    /// Whole-percent progress of the run in flight, or nil when nothing has
    /// reported yet.
    private(set) var progress: Double?

    /// Route progress into the UI.
    var onProgress: ((Double) -> Void)?

    /// Route the remaining-time estimate into the UI with the same story as
    /// `onProgress`.
    var onEta: ((String) -> Void)?

    /// The last formatted remaining time (`""` before an estimate exists or
    /// while nothing is running).
    private(set) var etaText: String = ""

    /// How the last run's in-process write decided to take effect, if this run
    /// used that route. Reset at the start of every run; the session reads it
    /// after the run to word the completion prompt and the history record.
    private(set) var lastPosterBoardEffect: PosterBoardEffect?

    /// The last tunnel run's store verification (2.0.0): whether the
    /// descriptors the run wrote are actually in the device's store, read
    /// back over the tunnel. The session grades its success wording and
    /// the history record from this — a tunnel run may only say 完成 when
    /// the verification confirms every descriptor is in store.
    private(set) var lastVerification: PosterStoreVerification?

    /// The dry-run report of the latest restore run (Alpha line), read
    /// by the session funnel the way it reads `lastPosterBoardEffect`.
    private(set) var lastRestoreDryRun: RestoreDryRunReport?
    /// Retained so the confirmed write-back reaches the same prepared
    /// package the dry run audited; nil outside a pending dry run.
    private var restoreService: DriftRestoreService?

    /// The `eta.py` port.  Recreated per run so a new apply starts estimating
    /// from a clean slate even though the engine object is a singleton.
    private var etaEstimator = ProgressEta()

    private func reportProgress(_ percent: Double) {
        let clamped = percent < 0 ? 0 : min(percent, 100)
        progress = clamped
        onProgress?(clamped)
        let estimate = etaEstimator.update(clamped)
        etaText = estimate
        onEta?(estimate)
    }

    private func clearProgress() {
        progress = nil
        lastLoggedPercents.removeAll()
        etaEstimator.reset()
        etaText = ""
        onProgress?(Double.nan)
        onEta?("")
    }

    /// The last integer percent each progress stream wrote to the
    /// log. Progress callbacks fire per file — an unthrottled line
    /// per callback made a single restore dry run's log eleven
    /// thousand lines, and the lines that mattered scrolled away in
    /// it (field log, 2026-11-20). The bar still receives every
    /// callback; only the log is stepped, to one line per whole
    /// percent per stream (2026-11-21, same change as the Alpha line).
    private var lastLoggedPercents: [String: Int] = [:]

    /// Clamp and throttle a Rust progress callback down to whole percent.
    private func logProgress(_ prefix: String, _ overall: Double) {
        let pct = overall < 0 ? 0 : min(overall, 100)
        reportProgress(pct)
        let step = Int(pct)
        guard lastLoggedPercents[prefix] != step else { return }
        lastLoggedPercents[prefix] = step
        log(String(format: "\(prefix): %.0f%%", pct))
    }

    // MARK: - Run: apply a wallpaper selection

    /// Apply one wallpaper selection through the channel the judgement chose.
    ///
    /// The session decides the channel (auto order or an explicit pick) and
    /// hands it in; the engine does not re-resolve a stored preference. Each
    /// channel keeps its own write and effect flow, and a failure in one is
    /// never retried on another.
    func applyWallpapers(selection: PosterBoardSelection,
                         mode: PosterBoardApplyMode,
                         deviceVersion: String) async throws {
        try await loggedRun("apply") {
            try await applyWallpapersRun(selection: selection, mode: mode,
                                         deviceVersion: deviceVersion)
        }
    }

    private func applyWallpapersRun(selection: PosterBoardSelection,
                                    mode: PosterBoardApplyMode,
                                    deviceVersion: String) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        lastPosterBoardEffect = nil
        lastVerification = nil
        lastRestoreDryRun = nil
        let runStage = StageTimer("RUN apply")
        defer { runStage.done() }

        // A reset and a wallpaper selection cannot ride the same run: the
        // reset branch of the reference returns before it ever reads the
        // packs, so such a run would empty the store and install none of
        // the wallpapers the page still shows as selected. Refuse, and
        // name both halves. (Preserved from the old engine.)
        if selection.fullReset || !selection.resetModes.isEmpty {
            let carriesWallpapers = !selection.tendies.isEmpty || selection.video != nil
                || selection.preGeneratedVideoDirectory != nil
            if carriesWallpapers {
                throw DriftError("PosterBoard 页已有一个待执行的重置："
                    + "（\(selection.describe)），同时还选中了壁纸。重置运行"
                    + "不会安装任何壁纸——它会清空库，并在读取壁纸包之前就返回"
                    + "——所以这样应用会抹掉所有壁纸且不新增任何一张。请"
                    + "关闭重置来安装壁纸，或者取消选择壁纸来执行重置。")
            }
            log("PosterBoard: \(selection.describe) — this run clears the store and installs "
                + "nothing.")
        }

        guard selection.isActive || selection.fullReset || !selection.resetModes.isEmpty else {
            throw DriftError("没有可应用的内容：PosterBoard 页没有选择任何内容。")
        }

        // The tunnel channels read the device's own identity; the local
        // channel is the device, so it uses the process version and build.
        let modeIdentity = await DeviceIdentity.read()
        let modeVersion = modeIdentity.version.isEmpty
            ? (deviceVersion.isEmpty ? WorseQueryEscape.processVersion : deviceVersion)
            : modeIdentity.version

        switch mode {
        case .worseQuery:
            // The local channel: no tunnel to open, no pairing record to
            // consult. It carries wallpapers only.
            try checkLocalCanApply(
                posterBoard: selection,
                templates: [],
                hasOtherPayloads: false,
                deviceVersion: WorseQueryEscape.processVersion,
                buildVersion: WorseQueryEscape.processBuildVersion)
            log("PosterBoard: \(selection.describe) — on-device, no tunnel")
            // #251: container discovery is read-only and completes its own
            // bounded retry before this apply can write anything. A failed
            // lookup is therefore safe to offer as a user-triggered retry;
            // PosterBoardLocal performs at most three complete location rounds.
            let outcome = try await PosterBoardLocal.apply(
                selection: selection,
                templates: [],
                deviceVersion: WorseQueryEscape.processVersion,
                log: { AppLog.write($0) },
                progress: { overall in self.logProgress("posterboard local", overall) })
            lastPosterBoardEffect = outcome.effect
            lastVerification = outcome.verification
            log("Apply succeeded: the wallpapers are in PosterBoard's container; "
                + "effect — \(outcome.effect.headline). No pairing, no tunnel and no "
                + "backup were needed for the write.")
            return

        case .zeroDay:
            // Hotd0g直刷: the same on-device writer as 本机直刷, handed a
            // different escape. No tunnel to open, no pairing record to
            // consult, no App Group to find — the only premise is the chain's
            // own runtime probe, which the channel runs (and fails loudly) on
            // before it writes a single byte.
            try checkZeroDayCanApply(posterBoard: selection, templates: [],
                                     hasOtherPayloads: false)
            log("PosterBoard: \(selection.describe) — on-device through the hotd0g chain")
            let outcome = try await PosterBoardZeroDay.apply(
                selection: selection,
                templates: [],
                deviceVersion: deviceVersion,
                log: { AppLog.write($0) },
                progress: { overall in self.logProgress("posterboard hotd0g", overall) })
            lastPosterBoardEffect = outcome.effect
            lastVerification = outcome.verification
            log("Apply succeeded: the wallpapers are in PosterBoard's container; "
                + "effect — \(outcome.effect.headline). The write used the on-device sandbox "
                + "escape, so no pairing, no tunnel, no kernel chain and no App Group were needed.")
            return

        case .direct, .airlift:
            // The tunnel transports need the core up (the old prepareRun's
            // readiness third). The backup-only thirds of prepareRun — the
            // hot-load policy gate and the encryption preflight — do not
            // apply: these routes never take or restore a backup.
            let minimuxer = Minimuxer.shared()
            guard await testReady(minimuxer) else {
                throw DriftError("核心还没就绪。请确保 Wi-Fi 可用，并打开 LocalDevVPN 连上隧道，然后选择配对文件。")
            }
            // Everything after this byte offset is this run's Rust output.
            markRustLog()
            if mode == .direct {
                log("PosterBoard: \(selection.describe) — direct over the pairing tunnel, no backup")
                try checkDirectCanApply(selection: selection, templates: [],
                                        deviceVersion: modeVersion,
                                        buildVersion: modeIdentity.buildVersion)
                let outcome = try await applyPosterBoardOverDirect(selection: selection,
                                                                   templates: [],
                                                                   deviceVersion: modeVersion,
                                                                   buildVersion: modeIdentity.buildVersion)
                lastVerification = outcome.verification
                lastPosterBoardEffect = outcome.effect
            } else {
                try checkAirliftCanApply(posterBoard: selection, templates: [],
                                         deviceVersion: modeVersion,
                                         buildVersion: modeIdentity.buildVersion)
                log("PosterBoard: \(selection.describe) — over AirLift, no backup")
                let verification = try await applyPosterBoardOverAirlift(selection: selection,
                                                                         templates: [],
                                                                         deviceVersion: modeVersion,
                                                                         buildVersion: modeIdentity.buildVersion)
                lastVerification = verification
                lastPosterBoardEffect = PosterBoardEffect(
                    kind: .respring,
                    headline: "刷入完成，设备将注销生效",
                    detail: "描述符已经写入设备商店；注销后 PosterBoard 会重新读取商店。")
            }
            log("Apply succeeded: the wallpapers are in PosterBoard's container.")
            return

        case .backup:
            // The restore route (feedback #30): the session funnel
            // refuses this mode while the gate is closed, and this is
            // the second, engine-side refusal with the same notice.
            // The gate opens only on the Alpha research line
            // (DriftRestoreGate), and there a run in this mode is the
            // one-flow apply: this dry run (pull, compile, prune,
            // inject, audit, fingerprint) first, then the session
            // funnels straight into `writeBackRestore` below within
            // the same run (Grace, 2026-11-21). The dry run's report
            // rides back on `lastRestoreDryRun`, mirroring
            // `lastPosterBoardEffect`.
            guard DriftRestoreGate.isEnabled else {
                throw DriftError("暂不可用")
            }
            let minimuxer = Minimuxer.shared()
            guard await testReady(minimuxer) else {
                throw DriftError("核心还没就绪。请确保 Wi-Fi 可用，并打开 LocalDevVPN 连上隧道，然后选择配对文件。")
            }
            markRustLog()
            let service = DriftRestoreService()
            let report = try await service.dryRun(
                selection: selection,
                deviceVersion: modeVersion,
                buildVersion: modeIdentity.buildVersion,
                // One real bar for the whole one-flow run (Grace,
                // 2026-11-21): the dry run's device-reported pull
                // progress fills the first half, the write-back's
                // device-reported restore progress the second half
                // (see writeBackRestore). The local prepare between
                // them reports nothing, so the bar holds at halfway.
                onProgress: { overall in self.logProgress("restore dry run", overall / 2) })
            restoreService = service
            lastRestoreDryRun = report
            log("Restore dry run complete: \(report.payloadCount) payload(s) compiled, "
                + "package \(report.packageFileCount) file(s), fingerprint \(report.fingerprintShort)")
            return
        }
    }

    // MARK: - Readiness

    // MARK: - Restore write-back (Alpha line)

    /// Write back the package the latest restore dry run prepared.
    /// The service re-verifies the dry run's fingerprint first; a
    /// mismatch — or no dry run at all — refuses here.
    func writeBackRestore() async throws {
        guard let restoreService else {
            throw DriftError("还没有准备好的恢复包。")
        }
        do {
            // Second half of the run's one real bar (see the dry
            // run's mapping in applyWallpapersRun): the restore's own
            // device-reported progress, 50→100.
            try await restoreService.writeBack(
                onProgress: { overall in self.logProgress("restore write-back", 50 + overall / 2) })
        } catch {
            self.restoreService = nil
            lastRestoreDryRun = nil
            throw error
        }
        self.restoreService = nil
        lastRestoreDryRun = nil
    }

    /// Ask the device to restart itself through the diagnostics
    /// relay (Alpha line, Grace, 2026-11-21): the follow-up to a
    /// successful restore write-back, offered to the user as a
    /// choice — never automatic. The five restore switches are not
    /// involved; this is a separate, ordinary paired service.
    func restartDevice() async throws {
        guard let gateway = Minimuxer.shared().ideviceGateway else {
            throw DriftError("没有 idevice 网关——隧道通了吗？")
        }
        try await gateway.restartDevice()
        log("已请设备重启（诊断通道）")
    }

    /// Throw a prepared dry run away without writing it back.
    func discardRestoreDryRun() {
        restoreService?.discard()
        restoreService = nil
        lastRestoreDryRun = nil
    }

    private func testReady(_ minimuxer: Minimuxer) async -> Bool {
        if case .success(true) = await minimuxer.core.isReady() {
            return true
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        if case .success(true) = await minimuxer.core.isReady() {
            return true
        }
        return false
    }

    // MARK: - Route checks and appliers (moved from the old engine, unchanged)

    /// Refuse a selection the 免注销直刷 channel cannot carry.
    ///
    /// Same limits as 注销直刷: the transaction installs descriptor folders,
    /// so a reset, a video stage, a container template or any non-wallpaper
    /// payload cannot travel it. Unlike AirLift it also has its own closed
    /// version range (17.0–27.1, plus 27.2 beta 1/2), checked here rather than
    /// in the judge so a manual pick cannot bypass it.
    private func checkDirectCanApply(selection: PosterBoardSelection,
                                     templates: [TemplateFile],
                                     deviceVersion: String,
                                     buildVersion: String) throws {
        if templates.contains(where: \.isContainer) {
            throw DriftError("免注销直刷只安装模板描述文件。所选模板还带有容器文件，"
                + "这部分暂不可用。")
        }
        if selection.fullReset || !selection.resetModes.isEmpty {
            throw DriftError("免注销直刷无法重置 PosterBoard 库——它只会添加壁纸。")
        }
        if selection.tendies.contains(where: \.isUnsafeContainer) {
            throw DriftError("暂不可用")
        }
        let reason = PosterBoardDirect.unavailableReason(deviceVersion: deviceVersion,
                                                         buildVersion: buildVersion)
        guard reason.isEmpty else { throw DriftError(reason) }
        guard FileManager.default.fileExists(atPath: AppPaths.pairingFile.path) else {
            throw DriftError("免注销直刷需要一份配对记录，但还没有保存任何一份。"
                + "请先在首页导入一份。")
        }
    }

    /// Run the direct PosterBoard transaction, reporting through the run log.
    private func applyPosterBoardOverDirect(selection: PosterBoardSelection,
                                            templates: [TemplateFile] = [],
                                            deviceVersion: String,
                                            buildVersion: String) async throws -> PosterBoardDirectOutcome {
        let structureVersion = try PosterBoard.verifiedTunnelStructureVersion(
            deviceVersion: deviceVersion,
            buildVersion: buildVersion,
            log: { AppLog.write($0) })
        return try await PosterBoardDirect.apply(
            selection: selection,
            templates: templates,
            structureVersion: structureVersion,
            deviceVersion: deviceVersion,
            buildVersion: buildVersion,
            pairingPath: AppPaths.pairingFile.path,
            log: { AppLog.write($0) },
            progress: { overall in self.logProgress("posterboard direct", overall) }
        )
    }

    /// Refuse a selection the AirLift path cannot carry, before anything is opened.
    ///
    /// A reset is a store operation and the video stage's frames are computed for
    /// the restore, so neither can travel a container write. Saying so up front is
    /// the alternative to accepting the selection and quietly dropping half of it.
    private func checkAirliftCanApply(posterBoard: PosterBoardSelection,
                                     templates: [TemplateFile] = [], deviceVersion: String, buildVersion: String = "") throws {
        if templates.contains(where: \.isContainer) {
            throw DriftError("注销直刷只安装模板描述文件。所选模板"
                + "还带有容器文件，这部分暂不可用。")
        }
        if posterBoard.fullReset || !posterBoard.resetModes.isEmpty {
            throw DriftError("注销直刷无法重置 PosterBoard 库——它只会添加"
                + "壁纸。")
        }
        let reason = Airlift.unsupportedReason(deviceVersion: deviceVersion, buildVersion: buildVersion)
        guard reason.isEmpty else { throw DriftError(reason) }
        guard FileManager.default.fileExists(atPath: AppPaths.pairingFile.path) else {
            throw DriftError("注销直刷需要一份配对记录，但还没有保存任何一份。"
                + "请先在首页导入一份。")
        }
    }

    /// Refuse a selection the in-process route cannot carry.
    ///
    /// The route copies descriptor folders into PosterBoard's container. It has
    /// no manifest, so tweak/skip-setup/status-bar payloads in the same run would
    /// be dropped on the floor; a reset is a store operation it cannot express;
    /// and the video stage's frames are computed for the restore. Each is named
    /// instead of being silently ignored.
    private func checkLocalCanApply(posterBoard: PosterBoardSelection,
                                    templates: [TemplateFile],
                                    hasOtherPayloads: Bool,
                                    deviceVersion: String,
                                    buildVersion: String = "") throws {
        if hasOtherPayloads {
            throw DriftError("本机直刷只能写入壁纸：所选内容里还有调整、跳过设置、"
                + "状态栏或其他模板文件，它们不会通过这条路径送达。请只保留壁纸，"
                + "或改用其他刷入方式。")
        }
        if templates.contains(where: \.isContainer) {
            throw DriftError("本机直刷只安装模板描述文件。所选模板还带有容器文件，"
                + "这部分暂不可用。")
        }
        if posterBoard.fullReset || !posterBoard.resetModes.isEmpty {
            throw DriftError("本机直刷无法重置 PosterBoard 库——它只会添加壁纸。")
        }
        if posterBoard.tendies.contains(where: \.isUnsafeContainer) {
            throw DriftError("暂不可用")
        }
        let reason = InstallEnvironment.localReason(version: deviceVersion,
                                                    build: buildVersion)
        guard reason.isEmpty else { throw DriftError(reason) }
    }

    /// Refuse a selection Hotd0g直刷 cannot carry.
    ///
    /// The limits are 本机直刷's, because the writer is the same one: descriptor
    /// folders only, no reset, no container packs, no non-wallpaper templates.
    /// The premise is different — no App Group, no scope — so the reason line
    /// comes from the chain's own gate and probe instead.
    private func checkZeroDayCanApply(posterBoard: PosterBoardSelection,
                                      templates: [TemplateFile],
                                      hasOtherPayloads: Bool) throws {
        if hasOtherPayloads {
            throw DriftError("Hotd0g直刷只能写入壁纸：所选内容里还有调整、跳过设置、"
                + "状态栏或其他模板文件，它们不会通过这条路径送达。请只保留壁纸，"
                + "或改用其他刷入方式。")
        }
        if templates.contains(where: \.isContainer) {
            throw DriftError("Hotd0g直刷只安装模板描述文件。所选模板还带有容器文件，"
                + "这部分暂不可用。")
        }
        if posterBoard.fullReset || !posterBoard.resetModes.isEmpty {
            throw DriftError("Hotd0g直刷无法重置 PosterBoard 库——它只会添加壁纸。")
        }
        if posterBoard.tendies.contains(where: \.isUnsafeContainer) {
            throw DriftError("暂不可用")
        }
        // Only the version is a hard stop here. A failed probe is not: the run
        // probes again (twice) and reports what it measured, which is more useful
        // than refusing on a verdict from an earlier moment.
        guard ZeroDayEscape.isSupportedOnThisDevice else {
            throw DriftError(ZeroDayEscape.unavailableReason)
        }
    }

    /// Run the AirLift PosterBoard injection, reporting through the run log.
    private func applyPosterBoardOverAirlift(selection: PosterBoardSelection,
                                             templates: [TemplateFile] = [],
                                             deviceVersion: String,
                                             buildVersion: String) async throws -> PosterStoreVerification {
        let structureVersion = try PosterBoard.verifiedTunnelStructureVersion(
            deviceVersion: deviceVersion,
            buildVersion: buildVersion,
            log: { AppLog.write($0) })
        return try await PosterBoardAirlift.apply(
            selection: selection,
            templates: templates,
            structureVersion: structureVersion,
            deviceVersion: deviceVersion,
            pairingPath: AppPaths.pairingFile.path,
            log: { AppLog.write($0) },
            progress: { overall in self.logProgress("posterboard airlift", overall) }
        )
    }
}

// MARK: - Residual media store reclamation

extension DriftEngine {
    /// Empty the leftover AFC media store and return how many bytes were
    /// reclaimed (0 when there was nothing to reclaim or the removal failed).
    ///
    /// Moved here from the deleted `AfcMediaBackup` in the 2.0.0 swap: the
    /// device-side pull/push machinery is gone with the restore pipeline,
    /// but this launch-time cleanup is still live — older builds pulled the
    /// device's photos and videos into the container's media store partway
    /// through a flash (feedback #27 removed the step), and whatever is
    /// still parked there is a leftover copy with nothing pointing at it.
    /// Only this app's container copy is removed; the device's own library
    /// is never touched.
    @discardableResult
    static func reclaimResidualMediaStore() -> Int64 {
        let fm = FileManager.default
        let storeRoot = AppPaths.mediaStore
        guard fm.fileExists(atPath: storeRoot.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: storeRoot, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var files = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            files += 1
            bytes += Int64(values?.fileSize ?? 0)
        }
        guard files > 0 else { return 0 }
        try? fm.removeItem(at: storeRoot)
        return fm.fileExists(atPath: storeRoot.path) ? 0 : bytes
    }
}
