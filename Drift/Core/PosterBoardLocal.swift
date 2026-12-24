import Foundation
import Darwin

/// PosterBoard wallpapers written from inside the app, through `worse_query`.
///
/// ## Why a separate channel exists
///
/// The two tunnel channels need a pairing record, LocalDevVPN, an unlocked
/// phone and a system in their range. `worse_query` gives this process a
/// sandbox extension for PosterBoard's own data container, so descriptors can
/// be copied in directly: no pairing, no tunnel, no backup. This channel owns
/// its whole flow — container discovery, layout scan, transactional write,
/// identifier rewrite and the receipt — and never calls the tunnel channels'
/// write or effect code.
///
/// ## How the write lands
///
/// Ported from the 3106 on-device installer's approach:
///
///  * find PosterBoard's data container (runtime App Group discovery, the
///    same rule 1.3.0 introduced);
///  * scan the store's **real** numeric generation directories and prefer the
///    one that already contains every provider this pack needs, with the
///    newest generation as the fallback;
///  * take the destination from the descriptor's own self-reported
///    `extensionBundleIdentifier` — there is no remap table;
///  * stage the folder beside its destination, verify file count and byte
///    count, fsync, then atomically rename it into place;
///  * rewrite the numeric identifier in its three places (the identifier
///    sidecar, `wallpaperRepresentingIdentifier` in the contents userInfo,
///    and `Wallpaper.plist`). Mercury keeps its own folder name and its
///    identifiers, as 3106 measured.
///
/// It deliberately does **not** write preferences, `PendingDescriptorUpdates`
/// or sqlite, exactly like the reference: the bet is "real directory +
/// self-consistent identifiers → the system ingests it".
///
/// ## How it takes effect
///
/// Nothing automatic. After the write this channel tells the user to open the
/// app switcher and swipe PosterBoard closed; when the system relaunches
/// PosterBoard it re-reads the store and the wallpaper appears. It never
/// borrows the tunnel to restart PosterBoard and never resprings.
enum PosterBoardEffectKind: String, Sendable {
    /// The local channel wrote the wallpaper; the user closes PosterBoard from
    /// the app switcher to make the system re-read the store.
    case closePosterBoard

    /// The short text the apply history stores and the settings list shows.
    var historyLabel: String {
        switch self {
        case .closePosterBoard: return "写入后关闭 PosterBoard"
        }
    }
}

struct PosterBoardEffect: Equatable, Sendable {
    let kind: PosterBoardEffectKind
    /// One line for the completion prompt and the history record.
    let headline: String
    /// Why, in the user's terms.
    let detail: String

    /// The short text the apply history stores and the settings list shows.
    var historyLabel: String { kind.historyLabel }
}

/// What one finished local write produced: the store read-back and the effect
/// the user has to perform.
struct PosterBoardLocalOutcome {
    let verification: PosterStoreVerification
    let effect: PosterBoardEffect
}

enum PosterBoardLocal {
    /// The bundle whose container holds the store.
    static let bundleID = "com.apple.PosterBoard"

    /// Mercury descriptors keep their own folder name and identifiers.
    static let mercuryExtensionID = "com.apple.MercuryPoster"

    /// Where app data containers live.
    ///
    /// `/private/var` rather than `/var`: that is the canonical path
    /// containermanagerd and `fsgetpath` report, and the escape's link target
    /// has to be the path the kernel will resolve.
    private static let applicationsRoot = PosterBoardContainerLocator.applicationsRoot

    /// The same root the normal path enumerates, exposed only to the
    /// probe build's timing page.
    static var pathleakProbeDirectory: String { applicationsRoot }

    /// Cached container path. A cache, not a fact: re-verified against the
    /// container's own identifier before it is trusted, and cleared on failure.
    private static let containerKey = "PosterBoardLocalContainer"

    static var cachedContainer: String {
        get { UserDefaults.standard.string(forKey: containerKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: containerKey) }
    }

    // MARK: - Warm location

    /// Locate PosterBoard in the background once per process launch, after the
    /// first frame, whenever the in-process route is usable. A cached path is
    /// still verified through the same `openContainer` the apply flow uses;
    /// this method deliberately never writes, flashes or changes selection.
    static func startPrewarmIfNeeded() {
        guard WorseQueryEscape.isAvailable(deviceVersion: WorseQueryEscape.processVersion,
                                           buildVersion: WorseQueryEscape.processBuildVersion) else {
            return
        }

        locationCondition.lock()
        if prewarmStarted {
            locationCondition.unlock()
            return
        }
        prewarmStarted = true
        let cacheState = cachedContainer.isEmpty ? "缓存为空" : "先验证已有缓存"
        locationCondition.unlock()

        AppLog.write("预热定位：开始（\(cacheState)）")
        let started = DispatchTime.now()
        Task.detached(priority: .utility) {
            do {
                let opened = try openContainerForPrewarm(log: { AppLog.write($0) })
                WorseQueryEscape.release(opened.handle)
                AppLog.write(String(format: "预热定位：完成（总耗时 %.0f ms，缓存已写入）",
                                    millis(since: started)))
            } catch {
                AppLog.write("预热定位：失败（\(error.localizedDescription)）")
            }
        }
    }

    // MARK: - Kernel-line cold-start preheat

    private static let kernelPrewarmLock = NSLock()
    private static var kernelPrewarmStarted = false

    /// Cold-start preheat for 内核直刷, without touching the kernel chain.
    ///
    /// Only sources that need no kernel access are consulted: the tunnel's
    /// cached container and the container paths recorded in receipt journals.
    /// The path goes into the same cache the kernel probe reads first, so a
    /// later locate can hit it before pathleak. Nothing is scanned, the probe's
    /// order and deadlines are untouched, and no file outside UserDefaults is
    /// written. When neither source holds a path — a first cold start — the
    /// negative is logged instead of inventing one.
    static func startKernelPrewarmIfNeeded() {
        guard KernelDirectPremise.evaluate(version: WorseQueryEscape.processVersion).ready else {
            return
        }
        guard cachedContainer.isEmpty else { return }

        kernelPrewarmLock.lock()
        if kernelPrewarmStarted {
            kernelPrewarmLock.unlock()
            return
        }
        kernelPrewarmStarted = true
        kernelPrewarmLock.unlock()

        var source = ""
        var path = ""
        let tunnel = PosterBoardAirlift.cachedContainer
        if isApplicationContainerPath(tunnel) {
            path = normalizedContainerPath(tunnel)
            source = "隧道缓存"
        } else {
            for receipt in PosterBoardLocalReceipts.load() {
                guard let container = PosterBoardManagement.containerPath(from: receipt.parent),
                      isApplicationContainerPath(container) else { continue }
                path = normalizedContainerPath(container)
                source = "旧回执"
                break
            }
        }

        if !path.isEmpty {
            cachedContainer = path
            AppLog.write("冷启动预热：从\(source)写入容器缓存 \(path)（未跑内核链、未扫描）")
            return
        }

        // The last source that needs no kernel chain: the tunnel's own
        // app-container lookup. It needs the pairing record and the external
        // tunnel. iOS 17.0 refused this query before, which is exactly what
        // this attempt reports — the result is logged either way.
        guard FileManager.default.fileExists(atPath: AppPaths.pairingFile.path) else {
            AppLog.write("冷启动预热：没有不依赖内核链的容器路径来源（隧道缓存为空、无旧回执、无配对文件）；首次定位仍由内核探针完成")
            return
        }
        AppLog.write("冷启动预热：隧道缓存与旧回执都没有路径，改问配对隧道（不跑内核链）")
        Task.detached(priority: .utility) {
            let started = DispatchTime.now()
            do {
                let container = try await PosterBoardAirlift.resolveContainer(
                    pairingPath: AppPaths.pairingFile.path)
                let normalized = normalizedContainerPath(container)
                guard isApplicationContainerPath(normalized) else {
                    AppLog.write("冷启动预热：隧道返回的路径不是应用容器，丢弃：\(container)")
                    return
                }
                cachedContainer = normalized
                AppLog.write(String(format: "冷启动预热：隧道查询命中 %@（耗时 %.0f ms，未跑内核链）",
                                    normalized, millis(since: started)))
            } catch {
                AppLog.write("冷启动预热：隧道查询失败（\(error.localizedDescription)），没有缓存路径；首次定位仍由内核探针完成")
            }
        }
    }

    private static func normalizedContainerPath(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func isApplicationContainerPath(_ path: String) -> Bool {
        let normalized = normalizedContainerPath(path)
        guard normalized.hasPrefix(applicationsRoot + "/") else { return false }
        return UUID(uuidString: (normalized as NSString).lastPathComponent) != nil
    }

    // MARK: - Apply

    /// Inject the selected packs, then hand the user the activation step.
    @discardableResult
    static func apply(
        selection: PosterBoardSelection,
        templates: [TemplateFile] = [],
        deviceVersion: String,
        escape: any StoreEscape = WorseQueryStoreEscape(),
        log: @escaping @Sendable (String) -> Void,
        progress: @escaping (Double) -> Void
    ) async throws -> PosterBoardLocalOutcome {
        let reported: (Double) -> Void = { value in
            DispatchQueue.main.async { progress(value) }
        }
        var generatedVideoDirectory: URL?
        defer {
            if let generatedVideoDirectory {
                try? FileManager.default.removeItem(at: generatedVideoDirectory)
            }
        }
        if selection.plan != nil || selection.preGeneratedVideoDirectory != nil {
            let directory = PosterBoard.workDirectory
                .appendingPathComponent("local-video-\(UUID().uuidString)", isDirectory: true)
            generatedVideoDirectory = directory
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await PosterBoardVideo.generate(selection: selection, outputDirectory: directory, log: log)
        }
        let write = try await offMainActor {
            try inject(selection: selection, templates: templates,
                       generatedVideoDirectory: generatedVideoDirectory,
                       deviceVersion: deviceVersion, escape: escape,
                       log: log, progress: reported)
        }
        progress(99)
        let verification = verify(write, log: log)
        progress(100)
        // The store read-back above proves the folders are on disk. This
        // snapshot records what the store, its database and PosterBoard's own
        // preferences say about them — the difference between "wrote but never
        // enrolled" and "enrolled but not re-read" (see `StoreDiagnostics`).
        //
        // Detached on purpose: it takes three more grants (the container, the
        // preferences plist, the crash directory) and on the hotd0g route each
        // grant is a live XPC round trip, so running it inline would hold the
        // progress bar at 99 % for up to half a minute *after* the wallpaper is
        // already written. Read-only, never fatal, and its lines still land in
        // the log when they are done.
        Task.detached(priority: .utility) {
            StoreDiagnostics.captureAndRecord(escape: escape, container: write.container,
                                              channel: escape.channelName, log: log)
        }
        let effect = PosterBoardEffect(
            kind: .closePosterBoard,
            headline: "刷入完成，壁纸已写入",
            detail: "打开应用切换器，向上轻扫关闭 PosterBoard——系统重新拉起它时会重读商店，壁纸就生效了。")
        log("Injected \(write.placed.count) descriptor(s) locally. Effect: \(effect.headline)")
        return PosterBoardLocalOutcome(verification: verification, effect: effect)
    }

    /// Forget local receipts whose descriptor is verifiably gone
    /// from the store (Grace, 2026-11-23): a pack flashed more than
    /// once leaves one receipt per write; deleting the wallpaper
    /// forgets the live entry's receipt, but a superseded write's
    /// receipt points at a directory that no longer exists — it
    /// never shows in 本机壁纸管理 (which lists the store), yet it
    /// lingers in Settings' merged record list with nothing able
    /// to clear it. Only 本机直刷 receipts are pruned here: their
    /// store is reachable through this channel's container. Tunnel
    /// and kernel receipts are left alone — their stores cannot be
    /// read from a settings refresh. An unreachable channel prunes
    /// nothing: a receipt is dropped only on proof it is orphaned.
    static func pruneOrphanedLocalReceipts(
        escape: any StoreEscape = WorseQueryStoreEscape(),
        log: @escaping @Sendable (String) -> Void) async throws {
        // Both on-device channels share this store and one receipt journal, so
        // a pass with either escape can prove *any* on-device receipt orphaned.
        // Filtering by the escape that happens to be open would leave the other
        // channel's superseded rows in Settings for good.
        let candidates = PosterBoardLocalReceipts.load()
            .filter { $0.resolvedChannel == .local || $0.resolvedChannel == .zeroDay }
        guard !candidates.isEmpty else { return }
        // Throws when the store cannot be opened, so the caller can hand the job
        // to the other on-device channel instead of silently skipping the pass.
        try await offMainActor {
            let opened = try openContainer(escape: escape, log: log)
            defer { escape.release(opened.handle) }
            let container = opened.path
            let manager = FileManager.default
            for receipt in candidates {
                guard receipt.path.hasPrefix(container + "/"),
                      receipt.path.contains(PosterBoard.storeDirectoryName)
                else { continue }
                if !manager.fileExists(atPath: receipt.path) {
                    PosterBoardLocalReceipts.forget(id: receipt.id)
                    log("回执 \(receipt.id)（\(receipt.pack)）：目录已不在商店里，孤儿回执已清理。")
                }
            }
        }
    }

    /// Delete one descriptor this channel wrote, then read the store back to
    /// confirm it is gone. Driven by the receipt list in Settings.
    static func delete(receipt: PosterBoardLocalReceipt,
                       escape: any StoreEscape = WorseQueryStoreEscape(),
                       log: @escaping @Sendable (String) -> Void) async throws {
        try await offMainActor {
            let opened = try openContainer(escape: escape, log: log)
            defer { escape.release(opened.handle) }
            let container = opened.path
            guard receipt.path.hasPrefix(container + "/"),
                  receipt.path.contains(PosterBoard.storeDirectoryName) else {
                throw DriftError("回执路径不在 PosterBoard 的商店目录里，拒绝删除。")
            }
            let manager = FileManager.default
            guard manager.fileExists(atPath: receipt.path) else {
                PosterBoardLocalReceipts.forget(id: receipt.id)
                log("回执 \(receipt.id)：目录已经不在商店里，记录已清理。")
                return
            }
            log("按回执删除：\(receipt.extensionID)/\(receipt.folderName)（代际 \(receipt.generation)）")
            try manager.removeItem(atPath: receipt.path)
            fsyncDirectory((receipt.path as NSString).deletingLastPathComponent)
            if manager.fileExists(atPath: receipt.path) {
                throw DriftError("删除后仍然能看到这个目录，没有确认删除。")
            }
            PosterBoardLocalReceipts.forget(id: receipt.id)
            log("删除后核验：该描述符已不在商店里。")
        }
    }

    /// Which of these receipts still have their descriptor directory in the
    /// store. Opens the container once; throws when the local store cannot be
    /// read, so the caller can say "未核对" instead of guessing.
    static func existingReceiptIDs(_ receipts: [PosterBoardLocalReceipt],
                                   escape: any StoreEscape = WorseQueryStoreEscape(),
                                   log: @escaping @Sendable (String) -> Void) async throws -> Set<String> {
        try await offMainActor {
            let opened = try openContainer(escape: escape, log: log)
            defer { escape.release(opened.handle) }
            let manager = FileManager.default
            let found = receipts.filter { manager.fileExists(atPath: $0.path) }
            log("本机对账：\(found.count)/\(receipts.count) 条回执的描述符仍在商店目录里。")
            return Set(found.map(\.id))
        }
    }

    /// Enumerate the descriptors currently in the local store, scoped to the
    /// managed providers. Returns the container path plus one row per folder.
    ///
    /// Both channels are part of the store: `configurations` holds installed
    /// wallpapers and `descriptors` holds gallery entries. iOS 18.5 moved
    /// registered wallpapers into `configurations`; scanning only
    /// `descriptors` made a non-empty store look empty (the kernel scanner
    /// already reads both). The channel travels with each row so deletion
    /// removes the folder from the channel it was listed from.
    static func enumerateLocalStore(
        escape: any StoreEscape = WorseQueryStoreEscape(),
        log: @escaping @Sendable (String) -> Void
    ) async throws -> (container: String,
                      items: [(provider: String, uuid: String, name: String,
                               packageName: String, generation: Int,
                               channel: String, path: String,
                               appearedAt: Date?)]) {
        try await offMainActor {
            let opened = try openContainer(escape: escape, log: log)
            defer { escape.release(opened.handle) }
            let container = opened.path
            let root = container + PosterBoard.storeRoot
            let manager = FileManager.default
            var items: [(String, String, String, String, Int, String, String, Date?)] = []
            var channelCounts: [String: Int] = [:]
            for generation in generationDirectories(in: root) {
                let extRoot = root + "/\(generation)/Extensions"
                guard let providers = try? manager.contentsOfDirectory(atPath: extRoot) else { continue }
                for provider in providers where PosterBoard.managedProviders.contains(provider) {
                    for channel in ["configurations", "descriptors"] {
                        let channelDir = extRoot + "/\(provider)/\(channel)"
                        guard let uuids = try? manager.contentsOfDirectory(atPath: channelDir) else { continue }
                        for uuid in uuids {
                            let full = channelDir + "/\(uuid)"
                            var isDir: ObjCBool = false
                            guard manager.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
                            var packageName = ""
                            let versionsDir = full + "/versions"
                            if let versions = try? manager.contentsOfDirectory(atPath: versionsDir) {
                                for version in versions {
                                    let contentsDir = versionsDir + "/\(version)/contents"
                                    if let contents = try? manager.contentsOfDirectory(atPath: contentsDir),
                                       let pkg = contents.first(where: { $0.hasSuffix(".wallpaper") }) {
                                        packageName = String(pkg.dropLast(".wallpaper".count))
                                        break
                                    }
                                }
                            }
                            let name = packageName.isEmpty ? String(uuid.prefix(8)) : packageName
                            let attributes = try? manager.attributesOfItem(atPath: full)
                            let appearedAt = (attributes?[.creationDate] as? Date)
                                ?? (attributes?[.modificationDate] as? Date)
                            items.append((provider, uuid, name, packageName, generation,
                                          channel, full, appearedAt))
                            channelCounts[channel, default: 0] += 1
                        }
                    }
                }
            }
            log("本机商店扫描：\(items.count) 个条目（configurations \(channelCounts["configurations"] ?? 0)，"
                + "descriptors \(channelCounts["descriptors"] ?? 0)）。")
            return (container, items)
        }
    }

    /// Delete one descriptor folder the local channel can reach, with the
    /// same path guard as the receipt-based delete.
    static func deleteManagedDescriptor(provider: String,
                                        uuid: String,
                                        generation: Int,
                                        channel: String = "descriptors",
                                        escape: any StoreEscape = WorseQueryStoreEscape(),
                                        log: @escaping @Sendable (String) -> Void) async throws {
        try await offMainActor {
            let opened = try openContainer(escape: escape, log: log)
            defer { escape.release(opened.handle) }
            let container = opened.path
            let root = container + PosterBoard.storeRoot
            let path = root + "/\(generation)/Extensions/\(provider)/\(channel)/\(uuid)"
            guard ["configurations", "descriptors"].contains(channel),
                  path.hasPrefix(container + "/"),
                  path.contains(PosterBoard.storeDirectoryName) else {
                throw DriftError("路径不在 PosterBoard 的商店目录里，拒绝删除。")
            }
            let manager = FileManager.default
            guard manager.fileExists(atPath: path) else {
                log("描述符已经不在商店里。")
                return
            }
            try manager.removeItem(atPath: path)
            fsyncDirectory((path as NSString).deletingLastPathComponent)
            if manager.fileExists(atPath: path) {
                throw DriftError("删除后仍然能看到这个目录，没有确认删除。")
            }
            log("本机删除后核验：目录已不在商店。")
        }
    }
    // MARK: - Write

    /// What one local write produced, for the read-back and the receipts.
    struct LocalWrite {
        let container: String
        let storeVersion: Int
        let placed: [Placed]
        let providers: Set<String>
    }

    struct Placed {
        let parent: String
        let folderName: String
        let extensionID: String
        let numericID: Int
        let pack: String
        /// 原样写兜底落下的条目带这一行说明；普通写入是 nil。
        var note: String? = nil
        var path: String { parent + "/" + folderName }
        var key: String { "\(extensionID)/\(folderName)" }
    }

    private static func inject(
        selection: PosterBoardSelection,
        templates: [TemplateFile],
        generatedVideoDirectory: URL?,
        deviceVersion: String,
        escape: any StoreEscape,
        log: @escaping @Sendable (String) -> Void,
        progress: @escaping (Double) -> Void
    ) throws -> LocalWrite {
        struct Source {
            let name: String
            let url: URL
            let defaultExtension: String
            let plannedDescriptors: Int
            let extract: (URL) throws -> Void
        }
        var sources = selection.tendies.map { pack in
            Source(name: pack.name, url: pack.url,
                   defaultExtension: pack.posterType.extensionBundleID,
                   plannedDescriptors: PosterBoardAirlift.countDescriptors(inArchiveAt: pack.url)) { stage in
                try pack.extract(to: stage)
                if PosterBoard.shouldConvertLegacy(pack: pack, deviceVersion: deviceVersion, log: log) {
                    PosterBoard.convertLegacyPack(pack.name, at: stage, log: log)
                }
            }
        }
        sources += templates.map { template in
            Source(name: template.title, url: template.url,
                   defaultExtension: PosterBoardPosterType.collections.extensionBundleID,
                   plannedDescriptors: PosterBoardAirlift.countDescriptors(inArchiveAt: template.url)) { stage in
                try template.extract(to: stage)
                PosterBoard.convertLegacyPack(template.title, at: stage, log: log)
            }
        }
        if let generatedVideoDirectory {
            sources.append(Source(
                name: "视频：\(selection.videoDisplayName ?? "Video")",
                url: generatedVideoDirectory,
                defaultExtension: PosterBoardPosterType.collections.extensionBundleID,
                plannedDescriptors: 1
            ) { stage in
                let children = try FileManager.default.contentsOfDirectory(
                    at: generatedVideoDirectory, includingPropertiesForKeys: nil)
                for child in children {
                    let destination = stage.appendingPathComponent(
                        child.lastPathComponent, isDirectory: true)
                    try FileManager.default.copyItem(at: child, to: destination)
                }
            })
        }
        guard !sources.isEmpty else { throw DriftError("没有可注入的 PosterBoard 包、模板或视频。") }

        // One extension for the whole run: every copy below needs it live.
        let opened = try openContainer(escape: escape, log: log)
        defer { escape.release(opened.handle) }
        let container = opened.path
        log("PosterBoard container (\(escape.channelName)): \(container)")

        let root = container + PosterBoard.storeRoot
        let generations = generationDirectories(in: root)
        log("商店代际目录：\(generations.isEmpty ? "(无，按 \(PosterBoard.fallbackStructureVersion) 新建)" : generations.map(String.init).joined(separator: "、"))")

        let planned = sources.reduce(0) { $0 + $1.plannedDescriptors }
        var done = 0
        let overall = { (completed: Int) -> Double in
            guard planned > 0 else { return 0 }
            return min(100, Double(completed) / Double(planned) * 100)
        }
        progress(overall(done))

        var placed: [Placed] = []
        var storeVersion = generations.first ?? PosterBoard.fallbackStructureVersion

        for (index, source) in sources.enumerated() {
            log("[\(index + 1)/\(sources.count)] \(source.name)")
            do {
                let stage = PosterBoard.workDirectory
                    .appendingPathComponent("local-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: stage) }

                try source.extract(stage)
                let descriptors = PosterBoardAirlift.findDescriptors(
                    in: stage, defaultExtension: source.defaultExtension, log: log)
                if descriptors.isEmpty {
                    // 原样写兜底（施工单 2026-12-02）：五种找法全落空时不再
                    // 报错，整棵载荷树按它自带的结构放进商店当前代，系统
                    // 自己收录。写入纪律与上面完全相同（暂存→核对→fsync→
                    // 原子改名），标识保留包自带、不随机化。
                    let rawGeneration = chooseGeneration(
                        generations, required: [source.defaultExtension], root: root)
                    storeVersion = rawGeneration
                    let plan = try PosterBoardRawWrite.plan(
                        root: stage, packName: source.name,
                        defaultExtension: source.defaultExtension,
                        container: container, generation: rawGeneration, log: log)
                    for (position, unit) in plan.units.enumerated() {
                        guard !FileManager.default.fileExists(atPath: unit.path) else {
                            log("  原样写：\(unit.key) 已经在商店里，跳过（防重复刷）")
                            continue
                        }
                        do {
                            try install(folder: unit.source, parent: unit.parent,
                                        name: unit.name, log: log)
                            let entry = Placed(parent: unit.parent, folderName: unit.name,
                                               extensionID: unit.extensionID,
                                               numericID: unit.numericID,
                                               pack: source.name, note: "原样写")
                            placed.append(entry)
                            PosterBoardLocalReceipts.remember(entry,
                                                              channel: escape.receiptChannel)
                            done += 1
                            log("  原样写 ✅ \(position + 1)/\(plan.units.count) → \(unit.key)")
                            progress(overall(done))
                        } catch {
                            cachedContainer = ""
                            done += 1
                            progress(overall(done))
                            log("  ❌ 原样写 \(unit.key): \(error.localizedDescription)")
                        }
                    }
                    continue
                }
                log("  \(descriptors.count) descriptor(s)")

                // Prefer the generation that already holds every provider this
                // pack needs; the newest one is the fallback.
                let required = Set(descriptors.map(\.extensionID))
                let generation = chooseGeneration(generations, required: required, root: root)
                storeVersion = generation
                log("  写入代际：\(generation)")

                for (position, descriptor) in descriptors.enumerated() {
                    let numericID = Int.random(in: PosterBoard.identifierRange)
                    let parent = root + "/\(generation)/Extensions/\(descriptor.extensionID)/descriptors"
                    let folderName = targetFolderName(for: descriptor, in: parent)
                    do {
                        try PosterBoardAirlift.randomizeIdentifiers(
                            in: descriptor.url, numericID: numericID,
                            extensionID: descriptor.extensionID)
                        try install(folder: descriptor.url, parent: parent,
                                    name: folderName, log: log)
                        let entry = Placed(parent: parent, folderName: folderName,
                                           extensionID: descriptor.extensionID,
                                           numericID: numericID, pack: source.name)
                        placed.append(entry)
                        PosterBoardLocalReceipts.remember(entry,
                                                          channel: escape.receiptChannel)
                        done += 1
                        log("  ✅ \(position + 1)/\(descriptors.count) → \(descriptor.extensionID)")
                        progress(overall(done))
                    } catch {
                        // Most likely a container UUID that changed under the
                        // run. Drop the cache so the next attempt rescans; the
                        // failure is reported and the rest of the queue runs.
                        cachedContainer = ""
                        done += 1
                        progress(overall(done))
                        log("  ❌ \(descriptor.extensionID): \(error.localizedDescription)")
                    }
                }
            }
        }

        guard !placed.isEmpty else {
            throw DriftError("没有写入任何 PosterBoard 描述文件。请确认签名授予了可用的 App Group，"
                + "并且设备系统在本机直刷的支持范围内；缓存已过期的话，下一次会重新查找容器。")
        }
        let providers = Set(placed.map(\.extensionID))
        return LocalWrite(container: container, storeVersion: storeVersion,
                          placed: placed, providers: providers)
    }

    /// The store read-back for the local channel: the exact directories this
    /// run renamed into place, checked on disk afterwards.
    private static func verify(_ write: LocalWrite,
                               log: @escaping @Sendable (String) -> Void) -> PosterStoreVerification {
        let manager = FileManager.default
        let expected = Set(write.placed.map(\.key))
        var confirmed: Set<String> = []
        for entry in write.placed where manager.fileExists(atPath: entry.path) {
            confirmed.insert(entry.key)
        }
        log("写后核验（本机枚举）：在册 \(confirmed.count)/\(expected.count)。")
        for missing in expected.subtracting(confirmed).sorted() {
            log("写后核验：\(missing) 不在商店目录里——文件写了，但目录没有留下它。")
        }
        return PosterStoreVerification(
            structureVersion: write.storeVersion,
            structureVersionSource: "结构版本 \(write.storeVersion)：本机通道直接读取商店的实际代际目录",
            providersSeen: write.providers,
            expected: expected, confirmed: confirmed, enumeratedAfter: true)
    }

    // MARK: - Layout

    /// The store's real numeric generation directories, newest first.
    static func generationDirectories(in root: String) -> [Int] {
        (try? FileManager.default.contentsOfDirectory(atPath: root))?
            .compactMap { Int($0) }
            .filter { $0 > 0 }
            .sorted(by: >) ?? []
    }

    /// The generation a pack should land in: the newest one that already holds
    /// every provider the pack needs, else the newest at all, else a new
    /// `fallbackStructureVersion` directory.
    private static func chooseGeneration(_ generations: [Int],
                                         required: Set<String>,
                                         root: String) -> Int {
        let manager = FileManager.default
        for generation in generations {
            let holdsAll = required.allSatisfy {
                manager.fileExists(atPath: root + "/\(generation)/Extensions/\($0)")
            }
            if holdsAll { return generation }
        }
        return generations.first ?? PosterBoard.fallbackStructureVersion
    }

    /// Mercury keeps the folder name it shipped with; everything else gets a
    /// fresh uppercase UUID, avoiding a collision with an existing folder.
    private static func targetFolderName(for descriptor: PosterBoardAirlift.Descriptor,
                                         in parent: String) -> String {
        if descriptor.extensionID == mercuryExtensionID {
            return descriptor.url.lastPathComponent
        }
        let manager = FileManager.default
        var name = UUID().uuidString.uppercased()
        while manager.fileExists(atPath: parent + "/" + name) {
            name = UUID().uuidString.uppercased()
        }
        return name
    }

    // MARK: - Files

    /// Stage one descriptor folder beside its destination, verify it, fsync it
    /// and atomically rename it into place.
    private static func install(folder: URL, parent: String, name: String,
                                log: @escaping @Sendable (String) -> Void) throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let staging = parent + "/.drift-staging-\(UUID().uuidString)"
        try? manager.removeItem(atPath: staging)
        try manager.copyItem(at: folder, to: URL(fileURLWithPath: staging))
        defer { try? manager.removeItem(atPath: staging) }

        let staged = try treeStats(staging)
        let original = try treeStats(folder.path)
        guard staged.files == original.files, staged.bytes == original.bytes else {
            throw DriftError("暂存校验不通过：文件数/字节数与源不一致，已放弃写入。")
        }
        try fsyncTree(staging)

        let destination = parent + "/" + name
        if manager.fileExists(atPath: destination) {
            try manager.removeItem(atPath: destination)
        }
        let renamed = staging.withCString { source in
            destination.withCString { target in rename(source, target) }
        }
        guard renamed == 0 else {
            throw DriftError("原子改名失败：\(String(cString: strerror(errno)))")
        }
        fsyncDirectory(parent)
        log("  落点：\(name)（\(staged.files) 个文件 / \(staged.bytes) 字节，原子改名 + fsync）")
    }

    /// File count and byte count of a file or directory tree.
    private static func treeStats(_ path: String) throws -> (files: Int, bytes: Int) {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw DriftError("找不到待写入的描述文件：\(path)")
        }
        if !isDirectory.boolValue {
            let size = (try manager.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            return (1, size)
        }
        var files = 0
        var bytes = 0
        let walker = manager.enumerator(atPath: path)
        while let relative = walker?.nextObject() as? String {
            let full = path + "/" + relative
            var childIsDirectory: ObjCBool = false
            guard manager.fileExists(atPath: full, isDirectory: &childIsDirectory),
                  !childIsDirectory.boolValue else { continue }
            files += 1
            bytes += ((try? manager.attributesOfItem(atPath: full))?[.size] as? Int) ?? 0
        }
        return (files, bytes)
    }

    private static func fsyncTree(_ path: String) throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: path, isDirectory: &isDirectory) else { return }
        if !isDirectory.boolValue {
            fsyncFile(path)
            return
        }
        let walker = manager.enumerator(atPath: path)
        while let relative = walker?.nextObject() as? String {
            let full = path + "/" + relative
            var childIsDirectory: ObjCBool = false
            if manager.fileExists(atPath: full, isDirectory: &childIsDirectory), !childIsDirectory.boolValue {
                fsyncFile(full)
            }
        }
        fsyncDirectory(path)
    }

    private static func fsyncFile(_ path: String) {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    /// fsync a directory so the rename itself is durable. Best-effort: some
    /// filesystems reject `fsync` on a directory descriptor.
    private static func fsyncDirectory(_ path: String) {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    // MARK: - Container

    /// How many candidate probes run concurrently in the first pass. Refused
    /// paths are collected and re-asked serially after the complete inode scan.
    private static let probeConcurrency = 6

    /// One cold-location scan at a time. A prewarm and a formal caller share
    /// the same run: the later caller waits, then finds the cached result.
    private enum LocationPurpose { case formal, prewarm }

    /// A failed locate that knows whether the inode space was actually
    /// covered. A full scan is a definitive miss; retrying it in the same
    /// call only repeats the same walk.
    private struct LocateMiss: Error {
        let fullScan: Bool
    }

    private struct ProbeTotals {
        var candidates = 0
        var probed = 0
        var consumed = 0
        var identified = 0
        var refused = 0
    }
    private static let locationCondition = NSCondition()
    private static var locationRunning = false
    private static var prewarmResultPending = false
    private static var prewarmStarted = false

    private static func millis(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    /// Consume an extension for PosterBoard's container and return both.
    ///
    /// Order is chosen for the common cold-start case: a cached path, then the
    /// exact paths already known from the tunnel or old receipts, then a
    /// pathleak scan, and only then the root extension (an optional
    /// accelerator, never a gate). Locating must not depend on an extension for
    /// the applications root: on a real 27.2 device the kernel refuses it with
    /// -6, and the old order let that refusal kill the run before pathleak was
    /// reached (feedback #77–81).
    /// Open the container for a tool pass (诊断 / 修复 / 清理 / 对账).
    ///
    /// Not private: the management page's store tools keep the returned handle
    /// alive while they work — the sandbox extension is what lets plain POSIX
    /// and SQLite see the files on 26/27 — and release it when they are done.
    static func openContainer(escape: any StoreEscape,
                              log: @escaping @Sendable (String) -> Void) throws -> (path: String, handle: Int64) {
        try coordinatedContainer(purpose: .formal, escape: escape, log: log)
    }

    private static func openContainerForPrewarm(log: @escaping @Sendable (String) -> Void) throws -> (path: String, handle: Int64) {
        // Prewarm is 本机直刷's own optimisation: it walks the pathleak scan
        // ahead of time, which only that channel needs.
        try coordinatedContainer(purpose: .prewarm, escape: WorseQueryStoreEscape(), log: log)
    }

    /// Serialize location attempts. `openContainer`'s contract stays the same
    /// for every caller; this only stops a prewarm and an apply from running
    /// two pathleak scans at once.
    private static func coordinatedContainer(purpose: LocationPurpose,
                                             escape: any StoreEscape,
                                             log: @escaping @Sendable (String) -> Void) throws -> (path: String, handle: Int64) {
        locationCondition.lock()
        while locationRunning { locationCondition.wait() }
        if purpose == .formal, prewarmResultPending {
            if !cachedContainer.isEmpty { log("接上预热的定位结果") }
            prewarmResultPending = false
        }
        locationRunning = true
        locationCondition.unlock()

        var succeeded = false
        defer {
            locationCondition.lock()
            locationRunning = false
            if purpose == .prewarm, succeeded, !cachedContainer.isEmpty {
                prewarmResultPending = true
            }
            locationCondition.broadcast()
            locationCondition.unlock()
        }

        let result = try locateContainer(escape: escape, log: log)
        succeeded = true
        return result
    }

    private static func locateContainer(escape: any StoreEscape,
                                        log: @escaping @Sendable (String) -> Void) throws -> (path: String, handle: Int64) {
        var lastFailure: DriftError?
        let deadline = Date().addingTimeInterval(90)
        for round in 1...3 {
            guard Date() < deadline else {
                log("本机定位：达到 90 秒总时限，停止后续扫描轮次")
                break
            }
            do {
                let opened = try locateContainerOnce(escape: escape, deadline: deadline, log: log)
                if round > 1 { log("本机定位：第 \(round) 轮命中") }
                return opened
            } catch let miss as LocateMiss {
                lastFailure = DriftError("这次没找到壁纸商店。")
                if miss.fullScan {
                    log("本机定位：全盘已扫满，本次不再重开轮次")
                    break
                }
                if Date() >= deadline {
                    log("本机定位：达到 90 秒总时限，结束定位")
                    break
                }
                if round < 3 {
                    log("本机定位：第 \(round) 轮没有找到壁纸商店，自动开始第 \(round + 1) 轮（最多 3 轮）")
                }
            } catch let error as DriftError where error.message.hasPrefix("这次没找到壁纸商店") {
                lastFailure = error
                if Date() >= deadline {
                    log("本机定位：达到 90 秒总时限，结束定位")
                    break
                }
                if round < 3 {
                    log("本机定位：第 \(round) 轮没有找到壁纸商店，自动开始第 \(round + 1) 轮（最多 3 轮）")
                }
            }
        }
        throw lastFailure ?? DriftError("这次没找到壁纸商店。")
    }

    private static func locateContainerOnce(escape: any StoreEscape,
                                            deadline: Date,
                                            log: @escaping @Sendable (String) -> Void) throws -> (path: String, handle: Int64) {
        // The hotd0g channel does not need any of what follows: the chain hands
        // out an extension for the containers root, so the store is one
        // `readdir` away. Taking this branch first keeps the pathleak/CSStore
        // machinery untouched — it exists for a backend that cannot enumerate.
        if escape.locatesByEnumeration {
            return try locateByEnumeration(escape: escape, log: log)
        }
        let backendName = WorseQueryEscape.backend(
            deviceVersion: WorseQueryEscape.processVersion,
            buildVersion: WorseQueryEscape.processBuildVersion).rawValue
        log("本机通道后端：\(backendName)，App Group：\(WorseQueryEscape.discoveredGroupIdentifier ?? "没有可用的组")")
        let locateStart = DispatchTime.now()
        log("正在定位壁纸商店，第一次会慢一些")

        // 0. The cache is a precise address and the identity check is the
        // authority. A consume failure is often transient, so the cache is
        // kept; it is cleared only when consume succeeds and the content is
        // not PosterBoard.
        let cached = cachedContainer
        if !cached.isEmpty {
            log("consume 容器缓存：\(cached)（createDirectory: false，探测）")
            do {
                let probeHandle = try escape.consume(path: cached, createDirectory: false)
                if isPosterBoardContainer(atPath: cached) {
                    // The probe only needed to read. Drop it and re-consume
                    // with createDirectory:true for the write run, matching the
                    // known/CSStore paths instead of handing a read-probe
                    // extension to install().
                    escape.release(probeHandle)
                    let handle = try escape.consume(path: cached, createDirectory: true)
                    PosterBoardContainerLocator.clearProgress()
                    log(String(format: "PosterBoard container: cached path verified（总定位 %.0f ms）",
                               millis(since: locateStart)))
                    return (cached, handle)
                }
                escape.release(probeHandle)
                log("缓存 consume 成功但内容核对不是 PosterBoard——清掉缓存换路")
                cachedContainer = ""
            } catch {
                log("consume 缓存失败：\(cached) → \(error.localizedDescription)；保留缓存，下次仍先试它（内容核对兜底）")
            }
        }

        // 1. Exact paths already known: the tunnel's cached container and the
        // containers in old receipts. One or two probes instead of a scan.
        var known: [String] = []
        let tunnel = PosterBoardAirlift.cachedContainer
        if !tunnel.isEmpty {
            known.append(tunnel.hasSuffix("/") ? String(tunnel.dropLast()) : tunnel)
        }
        for receipt in PosterBoardLocalReceipts.load() {
            guard let container = PosterBoardManagement.containerPath(from: receipt.parent) else { continue }
            let trimmed = container.hasSuffix("/") ? String(container.dropLast()) : container
            if !known.contains(trimmed) { known.append(trimmed) }
        }
        if !known.isEmpty {
            log("已知容器路径：\(known.count) 个（隧道缓存 / 旧回执）")
            var ignoredRechecks: [String] = []
            var knownTotals = ProbeTotals()
            if let path = tryConsumePosterBoard(among: known, escape: escape, label: "已知路径",
                                                deferredRechecks: &ignoredRechecks,
                                                totals: &knownTotals, log: log) {
                let handle = try escape.consume(path: path, createDirectory: true)
                cachedContainer = path
                PosterBoardContainerLocator.clearProgress()
                log(String(format: "PosterBoard container resolved from a known path: %@（handle %lld，总定位 %.0f ms）",
                           path, handle, millis(since: locateStart)))
                return (path, handle)
            }
            _ = knownTotals
            log("已知容器路径核对失败：商店目录不存在或不是目录（已知路径本应正确，此行诊断价值最高）")
        }

        // 1.5 LaunchServices CSStore. It is a bounded cold-start source
        // between exact known paths and the inode scan. Keep main's consume /
        // content-identity validation and retain pathleak as the fallback.
        if Date() < deadline {
            log("尝试通过 LaunchServices CSStore 定位 PosterBoard 容器")
            let lookup = WorseQueryEscape.launchServicesContainerLookup(bundleID: "com.apple.PosterBoard")
            log("CSStore 查询结果：\(lookup.diagnostic)")
            if let container = lookup.path, isApplicationContainerPath(container) {
                log("CSStore 返回候选容器：\(container)，开始授权和商店目录身份核验")
                do {
                    let probeHandle = try escape.consume(path: container, createDirectory: false)
                    let identified = isPosterBoardContainer(atPath: container)
                    escape.release(probeHandle)
                    if identified {
                        do {
                            let handle = try escape.consume(path: container, createDirectory: true)
                            cachedContainer = container
                            PosterBoardContainerLocator.clearProgress()
                            log(String(format: "CSStore 命中 PosterBoard 容器：%@（handle %lld，总定位 %.0f ms）",
                                       container, handle, millis(since: locateStart)))
                            return (container, handle)
                        } catch {
                            log("CSStore 候选身份核验通过，但正式授权失败：\(error.localizedDescription)；回退 pathleak")
                        }
                    } else {
                        log("CSStore 候选未通过 PosterBoard 商店目录身份核验，回退 pathleak")
                    }
                } catch {
                    log("CSStore 候选授权失败：\(error.localizedDescription)，回退 pathleak")
                }
            } else {
                log("CSStore 未返回可用的 PosterBoard 应用容器（\(lookup.diagnostic)），回退 pathleak")
            }
            if Date() >= deadline {
                log("CSStore 检查耗尽本轮定位时限，停止本轮扫描")
                throw DriftError("这次没找到壁纸商店。")
            }
        }

        // 2. Shared pathleak scan. Only candidates whose first consume succeeded
        // but whose content identity check failed are eligible for a later ask.
        var recheckCandidates: [String] = []
        var periodicRecheckRounds = 0
        var nextPeriodicRecheck = Date().addingTimeInterval(8)
        var pathleakTotals = ProbeTotals()
        let pathleak = PosterBoardContainerLocator.scanPathleak(
            deadline: deadline,
            log: log
        ) { leaked, segment in
            if let found = tryConsumePosterBoard(among: leaked, escape: escape,
                                                 label: "pathleak 第 \(segment) 段",
                                                 deferredRechecks: &recheckCandidates,
                                                 totals: &pathleakTotals,
                                                 log: log) {
                return found
            }

            // A 2.7M-inode device is about 14 segments; leave that fast path
            // unchanged and begin periodic rechecks only on genuinely large scans.
            guard segment >= 20,
                  !recheckCandidates.isEmpty,
                  Date() >= nextPeriodicRecheck else {
                return nil
            }

            periodicRecheckRounds += 1
            let candidates = recheckCandidates
            var repeatedCandidates: [String] = []
            log("pathleak 周期补问：扫到第 \(segment) 段，按收集顺序复查 \(candidates.count) 个候选，第 \(periodicRecheckRounds) 轮")
            let found = tryConsumePosterBoard(among: candidates, escape: escape,
                                              label: "pathleak 周期补问第 \(periodicRecheckRounds) 轮（第 \(segment) 段后）",
                                              deferredRechecks: &repeatedCandidates,
                                              totals: &pathleakTotals,
                                              log: log)
            nextPeriodicRecheck = Date().addingTimeInterval(8)
            if let found {
                let index = (candidates.firstIndex(of: found) ?? 0) + 1
                log("pathleak 周期补问命中：第 \(segment) 段后、第 \(periodicRecheckRounds) 轮、第 \(index)/\(candidates.count) 个候选：\(found)")
            }
            return found
        }
        if pathleak.timedOut {
            log("pathleak 终局：达到本机定位 90 秒总时限，已停止扫描；继续尝试根目录扩展；周期补问 \(periodicRecheckRounds) 轮")
            // The root extension is the last cheap source before failing.
            // It used to be unreachable on a timeout because this branch
            // threw; on iOS 26.5 the log shows exactly that (no root-listing
            // line after segment 113). Fall through instead and let it try.
        }
        if let path = pathleak.foundPath {
            let handle = try escape.consume(path: path, createDirectory: true)
            cachedContainer = path
            log(String(format: "pathleak 命中：停在第 %d 段，实际扫过 %llu/%llu 个 inode，枚举耗时 %.0f ms",
                       pathleak.segments, pathleak.scannedInodes,
                       pathleak.maxInode, pathleak.enumerationMilliseconds))
            log(String(format: "PosterBoard container resolved by pathleak: %@（handle %lld，总定位 %.0f ms）",
                       path, handle, millis(since: locateStart)))
            return (path, handle)
        }
        if pathleak.available {
            log(String(format: "pathleak：在 %@ 下扫描 %llu 个 inode（%d 段），累计 %d 个路径（枚举耗时 %.0f ms）",
                       applicationsRoot, pathleak.scannedInodes, pathleak.segments,
                       pathleak.candidates, pathleak.enumerationMilliseconds))
        }

        // Keep the existing end-of-scan supplementary pass as the final round.
        // On a timeout the budget is already spent: this pass has no deadline
        // of its own and can run for minutes over every collected candidate,
        // so go straight to the cheap root-listing fallback instead.
        if pathleak.timedOut {
            log("pathleak 终局：已超时，跳过终局补问，直接尝试根目录扩展")
        } else if !recheckCandidates.isEmpty {
            let candidatesToRetry = recheckCandidates
            let finalRound = periodicRecheckRounds + 1
            log("pathleak 终局补问第 \(finalRound) 轮：全盘扫描结束，候选 \(candidatesToRetry.count) 个，按收集顺序逐个复查")
            for (index, candidate) in candidatesToRetry.enumerated() {
                log("pathleak 终局补问第 \(index + 1)/\(candidatesToRetry.count) 个：consume path=\(candidate) createDirectory=false")
                pathleakTotals.probed += 1
                let probeHandle: Int64
                do {
                    probeHandle = try escape.consume(path: candidate, createDirectory: false)
                } catch {
                    pathleakTotals.refused += 1
                    log("pathleak 终局补问结果：\(candidate) 本轮 consume 被拒（\(error.localizedDescription)）")
                    continue
                }

                pathleakTotals.consumed += 1
                let identified = isPosterBoardContainer(atPath: candidate)
                escape.release(probeHandle)
                guard identified else {
                    log("pathleak 终局补问结果：\(candidate) consume 成功，但身份核对未通过")
                    continue
                }
                pathleakTotals.identified += 1

                log("pathleak 终局补问命中：第 \(finalRound) 轮、第 \(index + 1)/\(candidatesToRetry.count) 个候选：\(candidate)")
                let handle = try escape.consume(path: candidate, createDirectory: true)
                cachedContainer = candidate
                log(String(format: "PosterBoard container resolved from final recheck: %@（handle %lld，总定位 %.0f ms）",
                           candidate, handle, millis(since: locateStart)))
                return (candidate, handle)
            }
            log("pathleak 终局失败：总补问轮数 \(finalRound)，候选均未通过身份核对")
        } else {
            log("pathleak 终局失败：没有 consume 成功但身份核对未通过的候选；周期补问 0 轮")
        }

        if pathleak.available {
            let percent = pathleak.coverage * 100
            log(String(format: "[pathleak] 汇总：已扫 %llu/%llu（%.1f%%），段 %d，候选 %d；本次 consume 成功 %d，身份通过 %d，被拒 %d；枚举 %.0f ms",
                       pathleak.scannedInodes, pathleak.maxInode, percent,
                       pathleak.segments, pathleak.candidates,
                       pathleakTotals.consumed, pathleakTotals.identified,
                       pathleakTotals.refused, pathleak.enumerationMilliseconds))
        } else {
            log("[pathleak] 汇总：inode 上限探测失败，未进行全盘扫")
        }

        // 3. The root extension is an optional accelerator, never a gate.
        // Getting -6 here is expected on the systems this fix targets; the
        // pathleak route above is the one that has to work.
        var rootFailure = ""
        do {
            let listed: [String] = try escape.withAccess(
                to: applicationsRoot, createDirectory: true) {
                let names = (try? FileManager.default.contentsOfDirectory(
                    atPath: applicationsRoot).sorted()) ?? []
                return names.map { applicationsRoot + "/" + $0 }
            }
            log("根目录扩展可用，\(listed.count) 个应用容器路径")
            if let path = firstPosterBoardContainer(among: listed) {
                let handle = try escape.consume(path: path, createDirectory: true)
                cachedContainer = path
                PosterBoardContainerLocator.clearProgress()
                log(String(format: "PosterBoard container resolved by root listing: %@（handle %lld，总定位 %.0f ms）",
                           path, handle, millis(since: locateStart)))
                return (path, handle)
            }
        } catch {
            rootFailure = error.localizedDescription
            log("根目录扩展不可用（\(rootFailure)）——pathleak 结果仍可继续使用")
        }

        if !pathleak.available {
            log("定位失败：inode 上限探测失败，未进行全盘扫；无法判断是否覆盖全盘")
        } else if pathleak.timedOut {
            log(String(format: "定位失败：预算耗尽，只扫了 %.1f%%（%llu/%llu），候选 %d（本次可探测 %d），consume 成功 %d，身份通过 %d，被拒 %d；不是全盘扫满",
                       pathleak.coverage * 100, pathleak.scannedInodes, pathleak.maxInode,
                       pathleak.candidates, pathleakTotals.candidates,
                       pathleakTotals.consumed, pathleakTotals.identified,
                       pathleakTotals.refused))
        } else if pathleak.coverage >= 0.999 {
            if pathleakTotals.consumed > 0 && pathleakTotals.identified == 0 {
                log("定位失败：全盘扫满 100%，候选 \(pathleak.candidates)（本次可探测 \(pathleakTotals.candidates)），consume 成功 \(pathleakTotals.consumed) 个但身份核对 0 个——扫到了但没认出（store 路径/权限），不是没扫到")
            } else if pathleakTotals.consumed == 0 {
                log("定位失败：全盘扫满 100%，候选 \(pathleak.candidates)（本次可探测 \(pathleakTotals.candidates)），没有任何 consume 成功的候选——更可能是目标不存在或扫描/权限没覆盖到")
            } else {
                log("定位失败：全盘扫满 100%，候选 \(pathleak.candidates)（本次可探测 \(pathleakTotals.candidates)），consume 成功 \(pathleakTotals.consumed)，身份通过 \(pathleakTotals.identified)，没有找到 PosterBoard 容器")
            }
        } else {
            log(String(format: "定位失败：扫描未完成，覆盖 %.1f%%（%llu/%llu），候选 %d，consume 成功 %d，身份通过 %d",
                       pathleak.coverage * 100, pathleak.scannedInodes, pathleak.maxInode,
                       pathleak.candidates, pathleakTotals.consumed, pathleakTotals.identified))
        }
        log(String(format: "容器定位失败：总耗时 %.0f ms", millis(since: locateStart)))
        throw LocateMiss(fullScan: pathleak.available && !pathleak.timedOut
            && pathleak.coverage >= 0.999)
    }

    /// Find the store by listing the containers root through `escape`.
    ///
    /// This is the hotd0g channel's whole location story: one extension for
    /// `/private/var/mobile/Containers/Data/Application` covers every app
    /// container beneath it, so the store is found by reading each container's
    /// own metadata instead of by scanning inode ranges. Two identifiers are
    /// accepted, because a container's metadata plist is the authority while
    /// the store directory is the fallback for a container whose plist the
    /// system will not hand over.
    private static func locateByEnumeration(escape: any StoreEscape,
                                            log: @escaping @Sendable (String) -> Void)
        throws -> (path: String, handle: Int64) {
        let started = DispatchTime.now()
        let root = applicationsRoot

        // A container found by an earlier run is a precise address: try it
        // first, with the same identity check the enumeration applies. The root
        // grant + readdir below is the expensive part (one XPC round trip and a
        // few hundred directory entries), and on a device that flashes twice in
        // a row the answer is almost always the same container.
        let cached = cachedContainer
        if !cached.isEmpty {
            do {
                let handle = try escape.consume(path: cached, createDirectory: true)
                if isPosterBoardContainer(atPath: cached) {
                    log("\(escape.channelName) 定位：沿用缓存容器（handle \(handle)）")
                    return (cached, handle)
                }
                escape.release(handle)
                cachedContainer = ""
                log("\(escape.channelName) 定位：缓存容器已经不是商店，清掉重找")
            } catch {
                cachedContainer = ""
                log("\(escape.channelName) 定位：缓存容器授权失败（\(error.localizedDescription)），改走枚举")
            }
        }

        do {
            // Everything happens while the root extension is live: the
            // identification below reads each container's metadata plist and
            // store directory, and those reads are exactly what the extension
            // buys. The container's own extension is consumed (and kept) before
            // this scope closes, so it outlives the root one.
            return try escape.withAccess(to: root, createDirectory: false) {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
                log("\(escape.channelName) 定位：容器根目录 \(names.count) 项")
                guard !names.isEmpty else { throw DriftError("这次没找到壁纸商店。") }

                // Two identifiers, in this order: the container's own metadata
                // is the authority; the store directory is the fallback for a
                // container whose metadata plist the system refuses to hand
                // over. A plist that names another app is neither — it is
                // proof that the container is not ours, so it is excluded here
                // rather than re-examined later. Either way it is one pass over
                // the root — no inode sweep and no LaunchServices query.
                var identified: [String] = []
                var byStore: [String] = []
                var excluded = 0
                for name in names {
                    let path = root + "/" + name
                    switch containerIdentity(at: path) {
                    case .posterBoard:
                        identified.append(path)
                    case .other:
                        excluded += 1
                    case .unidentified:
                        if hasStoreDirectory(atPath: path) { byStore.append(path) }
                    }
                }
                log("\(escape.channelName) 定位：按容器标识命中 \(identified.count) 个，元数据不可读而按商店目录命中 \(byStore.count) 个，按标识排除 \(excluded) 个")

                for candidate in identified + byStore {
                    do {
                        let handle = try escape.consume(path: candidate, createDirectory: true)
                        guard isPosterBoardContainer(atPath: candidate) else {
                            escape.release(handle)
                            log("\(escape.channelName) 定位：\(candidate) 授权成功但不是商店，跳过")
                            continue
                        }
                        cachedContainer = candidate
                        PosterBoardContainerLocator.clearProgress()
                        log(String(format: "PosterBoard container resolved by enumeration: %@（handle %lld，总定位 %.0f ms）",
                                   candidate, handle, millis(since: started)))
                        return (candidate, handle)
                    } catch {
                        log("\(escape.channelName) 定位：\(candidate) 授权失败（\(error.localizedDescription)）")
                    }
                }
                log(String(format: "\(escape.channelName) 定位失败：枚举了 %d 个容器，没有一个是 PosterBoard（耗时 %.0f ms）",
                           names.count, millis(since: started)))
                throw DriftError("这次没找到壁纸商店。")
            }
        } catch let error as DriftError {
            throw error
        } catch {
            log("\(escape.channelName) 定位：容器根目录读不到（\(error.localizedDescription)）")
            throw DriftError("这次没找到壁纸商店。")
        }
    }

    /// The bundle identifier a container's own metadata names, or nil.
    private static func containerIdentifier(at path: String) -> String? {
        guard let data = metadataPlist(at: path),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any] else { return nil }
        return dictionary["MCMMetadataIdentifier"] as? String
    }

    /// The container's metadata plist, read through POSIX rather than Foundation.
    ///
    /// The file name starts with a dot, and Foundation's directory enumerations
    /// skip dotted entries — reading it by name through `Data(contentsOf:)` has
    /// been observed to be the fragile step in this area (WCLab reads it with
    /// open/read for the same reason). `O_NOFOLLOW` because the file lives in
    /// another app's container: a link planted there must not be followed, and
    /// the name is a fixed one under a path the caller already authenticated.
    private static func metadataPlist(at path: String) -> Data? {
        let file = path + "/.com.apple.mobile_container_manager.metadata.plist"
        let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < 256 * 1024 {
            let got = chunk.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return read(descriptor, base, buffer.count)
            }
            if got < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if got == 0 { break }
            data.append(contentsOf: chunk[0..<got])
        }
        return data.isEmpty ? nil : data
    }

    /// Probe candidates in parallel once; retain successful consumes whose
    /// content identity check failed for a later bounded recheck.
    private static func tryConsumePosterBoard(among candidates: [String],
                                              escape: any StoreEscape,
                                              label: String,
                                              deferredRechecks: inout [String],
                                              totals: inout ProbeTotals,
                                              log: @escaping @Sendable (String) -> Void) -> String? {
        let started = DispatchTime.now()
        var unique: [String] = []
        var seen = Set<String>()
        for candidate in candidates where isDirectory(candidate) {
            if seen.insert(candidate).inserted { unique.append(candidate) }
        }

        let lock = NSLock()
        var found: String?
        var cancelled = false
        var consumed = 0
        var refused = 0
        var recheckPaths = Set<String>()
        var unidentifiedSamples: [String] = []
        var identified = 0
        var probed = 0
        let semaphore = DispatchSemaphore(value: probeConcurrency)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "drift.posterboard.probe",
                                  qos: .userInitiated, attributes: .concurrent)

        for candidate in unique {
            semaphore.wait()
            lock.lock()
            let stop = cancelled
            lock.unlock()
            if stop {
                semaphore.signal()
                continue
            }
            group.enter()
            queue.async {
                defer {
                    semaphore.signal()
                    group.leave()
                }
                lock.lock()
                let stopNow = cancelled
                if !stopNow { probed += 1 }
                lock.unlock()
                if stopNow { return }
                do {
                    let handle = try escape.consume(path: candidate, createDirectory: false)
                    lock.lock(); consumed += 1; lock.unlock()
                    let ok = isPosterBoardContainer(atPath: candidate)
                    escape.release(handle)
                    if ok {
                        lock.lock()
                        identified += 1
                        if found == nil {
                            found = candidate
                            cancelled = true
                        }
                        lock.unlock()
                    } else {
                        lock.lock()
                        recheckPaths.insert(candidate)
                        if unidentifiedSamples.count < 5 {
                            unidentifiedSamples.append(candidate)
                        }
                        lock.unlock()
                    }
                } catch {
                    lock.lock()
                    refused += 1
                    lock.unlock()
                }
            }
        }
        group.wait()

        // Preserve original inode/candidate order. Consume refusals are
        // deliberately excluded; only successful-but-unidentified paths re-ask.
        var seenDeferred = Set(deferredRechecks)
        for candidate in unique where recheckPaths.contains(candidate) {
            if seenDeferred.insert(candidate).inserted {
                deferredRechecks.append(candidate)
            }
        }

        totals.candidates += unique.count
        totals.probed += probed
        totals.consumed += consumed
        totals.identified += identified
        totals.refused += refused

        let elapsed = millis(since: started)
        let average = probed > 0 ? elapsed / Double(probed) : 0
        log(String(format: "%@：候选 %d 个，探测 %d 次（并发 %d），consume 成功 %d 个，身份核对通过 %d 个，扩展被拒 %d 个；平均 %.1f ms/次，探测耗时 %.0f ms",
                   label, unique.count, probed, probeConcurrency, consumed, identified, refused,
                   average, elapsed))
        if refused > 0 {
            log("\(label)：\(refused) 个候选容器扩展被拒绝，继续尝试其余路径")
        }
        if !unidentifiedSamples.isEmpty {
            log("\(label)：consume 成功但身份核对未通过的样例如下，用来判断是没扫到目标还是 store 路径/权限不符："
                + unidentifiedSamples.joined(separator: ", "))
        }
        return found
    }

    private static func firstPosterBoardContainer(among candidates: [String]) -> String? {
        for candidate in candidates {
            guard isDirectory(candidate) else { continue }
            if isPosterBoardContainer(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// What a candidate container's own metadata says it belongs to.
    ///
    /// Three cases on purpose: a container whose plist is readable and names
    /// another app is *proven* not to be ours, while one whose plist cannot be
    /// read is merely unproven — the store directory is then the only evidence
    /// available, and treating the two the same is what lets a wrong container
    /// through.
    private enum ContainerIdentity {
        /// The metadata names PosterBoard.
        case posterBoard
        /// The metadata names a different app.
        case other
        /// The metadata plist is missing or unreadable.
        case unidentified
    }

    private static func containerIdentity(at path: String) -> ContainerIdentity {
        guard let identifier = containerIdentifier(at: path) else { return .unidentified }
        return identifier == bundleID ? .posterBoard : .other
    }

    /// Whether `path` is PosterBoard's data container.
    ///
    /// The container's own metadata (`MCMMetadataIdentifier`) is the authority:
    /// it is what the container manager itself uses, it is readable through the
    /// same extension the enumeration already holds, and unlike the old
    /// `getxattr` name it does not depend on a 27.2 attribute rename. The store
    /// directory stays as the second opinion for a container whose plist the
    /// system will not hand over — but it can no longer override a plist that
    /// names a different app, which is the case that mattered: any app can
    /// contain a folder called `PRBPosterExtensionDataStore`, and only one
    /// container may be written to.
    private static func isPosterBoardContainer(atPath path: String) -> Bool {
        switch containerIdentity(at: path) {
        case .posterBoard:
            return true
        case .other:
            return false
        case .unidentified:
            return hasStoreDirectory(atPath: path)
        }
    }

    /// The content check on its own: the container holds the store directory.
    private static func hasStoreDirectory(atPath path: String) -> Bool {
        let storePath = path + "/Library/Application Support/" + PosterBoard.storeDirectoryName
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: storePath, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isDirectory(_ path: String) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
    }

    // MARK: - Threading

    private static func offMainActor<T>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}
