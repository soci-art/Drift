import Foundation
import Darwin

/// On-device PosterBoard descriptor writer for the iOS 17/18 3106 kernel backend.
///
/// The preflight proves create/write/read/delete access inside the real
/// PosterBoard store. This writer stages each descriptor beside its final
/// destination, verifies copied file and byte counts, fsyncs staged files,
/// then atomically renames the directory into place.
///
/// It intentionally does not call WorseQueryEscape, request an App Group,
/// use a pairing tunnel, or refresh PosterBoard.
enum KernelDirectWriter {
    struct Outcome {
        let verification: PosterStoreVerification
        let installedCount: Int
        /// What was placed, for the receipt journal (#334).
        let placed: [Placed]
        /// iOS 17.0 uses PosterBoard's own descriptor import path.
        let systemImportOnly: Bool
    }

    /// The database committed and the descriptor folders are on disk, but the
    /// delayed recheck could not confirm them. This is deliberately distinct
    /// from "the write failed": the caller must still journal what actually
    /// landed, otherwise the store holds an invisible copy that the next run
    /// will duplicate. `confirmed` is the subset present in both the database
    /// and the store at recheck time.
    struct PartialWriteFailure: LocalizedError {
        let message: String
        let placed: [Placed]
        let confirmed: Set<String>
        var errorDescription: String? { message }
    }

    private struct Source {
        let name: String
        let url: URL
        let defaultExtension: String
        let plannedDescriptors: Int
        let extract: (URL) throws -> Void
    }

    struct Placed {
        let extensionID: String
        let folderName: String
        let parent: String
        let key: String
        /// Source pack name and the randomized numeric id, kept for
        /// the receipt journal (#334).
        let pack: String
        let numericID: Int
        /// 原样写兜底落下的条目带这一行说明；普通写入是 nil。
        var note: String? = nil
    }

    private struct PreparedDescriptor {
        let pack: String
        let folder: URL
        let extensionID: String
        let numericID: Int
        let folderName: String
    }

    /// A copied and fsynced hidden folder, ready for one final atomic rename.
    private struct PendingDescriptor {
        let pack: String
        let extensionID: String
        let folderName: String
        let numericID: Int
        let parent: String
        let stagingPath: String
        let destination: String
        let files: Int
        let bytes: Int64

        var key: String { "\(extensionID)/\(folderName)" }
    }

    static func apply(
        selection: PosterBoardSelection,
        containerPath: String,
        storePath: String,
        structureVersions: [Int],
        deviceVersion: String,
        generatedVideoDirectory: URL? = nil,
        log: @escaping @Sendable (String) -> Void,
        progress: @escaping (Double) -> Void
    ) throws -> Outcome {
        guard !selection.tendies.isEmpty || generatedVideoDirectory != nil else {
            throw DriftError("内核直刷需要先选择至少一个 .tendies 壁纸包或提供已生成的视频目录。")
        }
        guard selection.video == nil,
              selection.preGeneratedVideoDirectory == nil,
              !selection.fullReset,
              selection.resetModes.isEmpty else {
            throw DriftError("内核直刷当前只处理已选的 .tendies 描述文件，不处理视频或重置任务。")
        }
        guard selection.tendies.allSatisfy({ !$0.isContainer && !$0.isUnsafeContainer }) else {
            throw DriftError("内核直刷当前只写入描述文件，不接受包含整个商店容器或数据库的包。")
        }

        // Keep the exact path spelling returned by the kernel probe.
        // URL.standardizedFileURL may strip the existing "/private" alias.
        let canonicalContainer = containerPath.hasSuffix("/")
            ? String(containerPath.dropLast())
            : containerPath
        let components = canonicalContainer.split(separator: "/", omittingEmptySubsequences: true)
        let hasSafeComponents = !components.contains(".") && !components.contains("..")
        let hasExpectedRoot = canonicalContainer.hasPrefix(
            "/private/var/mobile/Containers/Data/Application/"
        )
        let hasContainerUUID = UUID(
            uuidString: (canonicalContainer as NSString).lastPathComponent
        ) != nil
        let expectedStore = canonicalContainer + PosterBoard.storeRoot
        let storePathMatches = storePath == expectedStore
        var storeIsDirectory: ObjCBool = false
        let storeExists = FileManager.default.fileExists(
            atPath: storePath,
            isDirectory: &storeIsDirectory
        ) && storeIsDirectory.boolValue

        log("[内核写入] 路径校验：根路径=\(hasExpectedRoot)，容器 UUID=\(hasContainerUUID)，"
            + "路径组件安全=\(hasSafeComponents)，Store 路径匹配=\(storePathMatches)，"
            + "Store 目录存在=\(storeExists)")
        guard hasExpectedRoot, hasContainerUUID, hasSafeComponents,
              storePathMatches, storeExists else {
            throw DriftError(
                "PosterBoard 容器路径未通过校验，拒绝写入。"
                + "（根路径：\(hasExpectedRoot)，容器 UUID：\(hasContainerUUID)，"
                + "路径安全：\(hasSafeComponents)，Store 匹配：\(storePathMatches)，"
                + "目录存在：\(storeExists)）"
            )
        }

        var sources = selection.tendies.map { pack in
            Source(name: pack.name, url: pack.url,
                   defaultExtension: pack.posterType.extensionBundleID,
                   plannedDescriptors: PosterBoardAirlift.countDescriptors(inArchiveAt: pack.url)) { stage in
                try pack.extract(to: stage)
                if PosterBoard.shouldConvertLegacy(pack: pack,
                                                    deviceVersion: deviceVersion,
                                                    log: log) {
                    PosterBoard.convertLegacyPack(pack.name, at: stage, log: log)
                }
            }
        }

        if let generatedVideoDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: generatedVideoDirectory.path, isDirectory: &isDirectory
            ), isDirectory.boolValue else {
                throw DriftError("生成的视频目录不存在或不是目录：\(generatedVideoDirectory.path)")
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: generatedVideoDirectory, includingPropertiesForKeys: nil
            )
            guard !children.isEmpty else {
                throw DriftError("生成的视频目录为空，未找到可导入的描述符。")
            }
            sources.append(Source(
                name: "视频：\(selection.videoDisplayName ?? "Video")",
                url: generatedVideoDirectory,
                defaultExtension: PosterBoardPosterType.collections.extensionBundleID,
                plannedDescriptors: 1
            ) { stage in
                for child in children {
                    try FileManager.default.copyItem(
                        at: child,
                        to: stage.appendingPathComponent(child.lastPathComponent, isDirectory: true)
                    )
                }
            })
        }

        let manager = FileManager.default
        var sourceStages: [URL] = []
        defer {
            for stage in sourceStages { try? manager.removeItem(at: stage) }
        }

        // Unpack first, then select a generation from the providers actually
        // declared by the descriptor trees, not from the pack's default type.
        let planned = max(1, sources.reduce(0) { $0 + $1.plannedDescriptors })
        log("[内核写入] 计划统计：\(sources.count) 个包，预计 \(planned) 个描述符")
        var prepared: [PreparedDescriptor] = []
        /// 描述符枚举为 0 的包，等代际选定后再对齐落点。
        var rawSources: [(name: String, stage: URL, defaultExtension: String)] = []

        for (sourceIndex, source) in sources.enumerated() {
            log("[内核写入] [\(sourceIndex + 1)/\(sources.count)] \(source.name)")
            let stage = PosterBoard.workDirectory
                .appendingPathComponent("kernel-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: true)
            sourceStages.append(stage)

            let extractStarted = Date()
            log("[内核写入] 解包开始：\(source.name)")
            try source.extract(stage)
            log(String(format: "[内核写入] 解包完成：\(source.name)，耗时 %.2f 秒",
                       Date().timeIntervalSince(extractStarted)))

            let discoveryStarted = Date()
            let descriptors = PosterBoardAirlift.findDescriptors(
                in: stage,
                defaultExtension: source.defaultExtension,
                log: { log("[内核写入] " + $0) }
            )
            log(String(format: "[内核写入] 描述符枚举完成：\(source.name)，找到 %d 个，耗时 %.2f 秒",
                       descriptors.count, Date().timeIntervalSince(discoveryStarted)))
            if descriptors.isEmpty {
                // 原样写兜底（施工单 2026-12-02）：五种找法全落空时不再
                // 报错，先记住这一包的暂存树——落点要用到商店里真实的代际
                // 目录，所以等代际选定后再对齐。
                rawSources.append((name: source.name, stage: stage,
                                   defaultExtension: source.defaultExtension))
                continue
            }

            for (index, descriptor) in descriptors.enumerated() {
                guard PosterBoard.managedProviders.contains(descriptor.extensionID) else {
                    if descriptor.extensionID == PosterBoardPosterType.container.extensionBundleID {
                        throw DriftError("「\(source.name)」是『容器』类型的包，这类包内核直刷写不了。"
                            + "请到壁纸包页把它的出现位置改回『自动』，再刷一次。")
                    }
                    throw DriftError("不支持的 PosterBoard provider：\(descriptor.extensionID)")
                }
                let numericID = Int.random(in: PosterBoard.identifierRange)
                let folderName: String
                if descriptor.extensionID == PosterBoardLocal.mercuryExtensionID {
                    folderName = descriptor.url.lastPathComponent
                } else {
                    folderName = UUID().uuidString.uppercased()
                }
                guard !folderName.isEmpty,
                      folderName != "." && folderName != "..",
                      !folderName.hasPrefix(".") else {
                    throw DriftError("描述符目录名不安全，拒绝写入。")
                }

                try PosterBoardAirlift.randomizeIdentifiers(
                    in: descriptor.url,
                    numericID: numericID,
                    extensionID: descriptor.extensionID
                )
                try ensureRoleIdentifier(in: descriptor.url)
                prepared.append(PreparedDescriptor(
                    pack: source.name,
                    folder: descriptor.url,
                    extensionID: descriptor.extensionID,
                    numericID: numericID,
                    folderName: folderName
                ))
                log("[内核写入] 已准备描述符：\(index + 1)/\(descriptors.count) "
                    + "\(descriptor.extensionID)/\(folderName)")
            }
        }

        guard !prepared.isEmpty || !rawSources.isEmpty else {
            throw DriftError("没有找到可安装的 PosterBoard 描述符。")
        }

        let requiredProviders = Set(prepared.map(\.extensionID))
            .union(rawSources.map(\.defaultExtension))
        let generations = (structureVersions.isEmpty
            ? generationDirectories(in: storePath)
            : structureVersions)
            .filter { $0 > 0 }
            .sorted(by: >)
        let chosenGeneration: Int?
        if let existing = chooseGeneration(
            generations, required: requiredProviders, storePath: storePath) {
            chosenGeneration = existing
        } else if !rawSources.isEmpty, let newest = generations.first {
            // 原样写的扩展归属可能本来就不在商店里；兜底路允许按需建目录，
            // 但把这件事明写进日志，不让「新建 provider 目录」静默发生。
            chosenGeneration = newest
            log("[内核写入] 原样写兜底：商店没有同时包含 "
                + requiredProviders.sorted().joined(separator: "、")
                + " 的代际，改用最新代际 \(newest)；缺失的扩展目录由原样写按需新建")
        } else {
            chosenGeneration = nil
        }
        guard let generation = chosenGeneration else {
            throw DriftError("设备商店没有同时包含本轮所需 provider 的结构版本："
                + requiredProviders.sorted().joined(separator: "、")
                + "。拒绝创建虚假的 provider 目录。")
        }

        let databaseURL = URL(fileURLWithPath:
            storePath + "/\(generation)/" + PosterBoard.databaseFileName)
        let systemImportOnly = usesSystemImportOnly(deviceVersion: deviceVersion)
        if systemImportOnly {
            log("[系统导入] iOS \(deviceVersion)：只发布描述符，不写数据库登记，交给 PosterBoard 自行扫描导入")
        } else if !prepared.isEmpty {
            var databaseIsDirectory: ObjCBool = false
            guard manager.fileExists(atPath: databaseURL.path, isDirectory: &databaseIsDirectory),
                  !databaseIsDirectory.boolValue else {
                throw DriftError("结构版本 \(generation) 中不存在设备现有数据库：\(databaseURL.path)")
            }
        } else {
            log("[内核写入] 本轮只有原样写条目：不写数据库登记，交给系统自行扫描收录")
        }

        log("[内核写入] PosterBoard 容器：\(canonicalContainer)")
        log("[内核写入] 商店目录：\(storePath)")
        log("[内核写入] 采用结构版本：\(generation)")
        log("[内核写入] 实际 provider：\(requiredProviders.sorted().joined(separator: "、"))")
        if !systemImportOnly, !prepared.isEmpty {
            log("[内核数据库] 目标：\(databaseURL.path)")
        }

        // 原样写：对交代际、对齐落点。标识保留包自带，不随机化。
        var rawPrepared: [(pack: String, unit: PosterBoardRawWrite.Unit)] = []
        for raw in rawSources {
            let plan = try PosterBoardRawWrite.plan(
                root: raw.stage, packName: raw.name,
                defaultExtension: raw.defaultExtension,
                container: canonicalContainer, generation: generation,
                log: { log("[内核写入] " + $0) })
            for unit in plan.units {
                // 施工补单 1（Grace 2026-12-02）：兜底路拆掉 provider 名单门——
                // 名单外的扩展也照原样写，与原始工具（3105/3106）以及本机/隧道
                // 两条兜底路的现行行为一致。正常路（枚举有结果）的拒绝保持不变。
                if !PosterBoard.managedProviders.contains(unit.extensionID) {
                    log("[内核写入] 原样写兜底：扩展 \(unit.extensionID) 不在内核受支持名单内，"
                        + "按 Grace 定的口径照常原样写")
                }
                rawPrepared.append((pack: raw.name, unit: unit))
            }
        }

        // Copy and fsync hidden staging folders before opening the DB transaction.
        // The final UUID path is published only after BEGIN IMMEDIATE has locked
        // the current WAL database; COMMIT follows the last publish immediately.
        var pending: [PendingDescriptor] = []
        defer {
            for item in pending where manager.fileExists(atPath: item.stagingPath) {
                try? manager.removeItem(atPath: item.stagingPath)
                fsyncDirectory(item.parent)
            }
        }
        for item in prepared {
            let parent = PosterBoard.descriptorsParentPath(
                container: canonicalContainer,
                structureVersion: generation,
                extensionID: item.extensionID
            )
            let staged = try stageDescriptor(
                folder: item.folder, parent: parent, name: item.folderName,
                pack: item.pack, extensionID: item.extensionID,
                numericID: item.numericID
            )
            pending.append(staged)
        }

        // 原样写条目：parent 就是对齐算好的落点，不经过 provider 构造函数；
        // 目录名与标识都保留包自带的。
        var rawKeys: Set<String> = []
        for item in rawPrepared {
            guard !manager.fileExists(atPath: item.unit.path) else {
                log("[内核写入] 原样写：\(item.unit.key) 已经在商店里，跳过（防重复刷）")
                continue
            }
            do {
                let staged = try stageDescriptor(
                    folder: item.unit.source, parent: item.unit.parent,
                    name: item.unit.name, pack: item.pack,
                    extensionID: item.unit.extensionID,
                    numericID: item.unit.numericID)
                pending.append(staged)
                rawKeys.insert(staged.key)
            } catch {
                throw DriftError("原样写暂存失败（\(item.unit.key)）："
                    + error.localizedDescription)
            }
        }
        log("[内核写入] 隐藏暂存完成：\(pending.count) 个目录，尚未发布最终 UUID 目录"
            + (rawKeys.isEmpty ? "" : "（其中原样写 \(rawKeys.count) 个）"))

        var placed: [Placed] = []
        var completed = 0
        var lastPublishedAt = Date.distantPast
        func publishPending() throws {
            for item in pending {
                lastPublishedAt = try publish(item, log: log)
                placed.append(Placed(
                    extensionID: item.extensionID,
                    folderName: item.folderName,
                    parent: item.parent,
                    key: item.key,
                    pack: item.pack,
                    numericID: item.numericID,
                    note: rawKeys.contains(item.key) ? "原样写" : nil
                ))
                completed += 1
                progress(Double(completed) / Double(max(1, pending.count)) * 100)
            }
        }
        func rollBackPublished() {
            for item in placed.reversed() {
                try? manager.removeItem(atPath: item.parent + "/" + item.folderName)
                fsyncDirectory(item.parent)
            }
        }

        if systemImportOnly {
            do {
                try publishPending()
            } catch {
                log("[系统导入] 描述符发布失败：\(error.localizedDescription)")
                rollBackPublished()
                throw error
            }
            let expected = Set(pending.map(\.key))
            var present: Set<String> = []
            for item in pending {
                if let stats = try? treeStats(item.destination), stats.files > 0 {
                    present.insert(item.key)
                }
            }
            let missing = expected.subtracting(present)
            guard missing.isEmpty else {
                rollBackPublished()
                throw DriftError("系统导入路径发布后目录核验未通过：" + missing.sorted().joined(separator: "、"))
            }
            log("[系统导入] 目录核验通过 \(present.count)/\(expected.count)；未写数据库行，等待 PosterBoard 自行扫描")
            PosterBoardRawWrite.logRecheck(rawKeys: rawKeys, confirmed: present, log: log)
            let providers = Set(placed.map(\.extensionID))
            let verification = PosterStoreVerification(
                structureVersion: generation,
                structureVersionSource: "iOS 17.0 系统导入：仅发布描述符，未写 SQLite 登记",
                providersSeen: providers,
                expected: expected,
                confirmed: present,
                enumeratedAfter: true
            )
            progress(100)
            return Outcome(verification: verification,
                           installedCount: placed.count,
                           placed: placed,
                           systemImportOnly: true)
        }

        // A kernel registration only adds the wallpaper to the picker. It must
        // never change the user's currently selected wallpaper.
        // 原样写条目没有可登记的身份，不进数据库事务；文件照常发布。
        let registrationItems = pending.filter { !rawKeys.contains($0.key) }.map {
            PosterBoardConfigItem(
                uuid: $0.folderName,
                extensionID: $0.extensionID,
                setSelected: false
            )
        }

        if registrationItems.isEmpty && !pending.isEmpty {
            // 整轮都是原样写：只发布文件，不碰数据库（施工单二.4：复查口径
            // 数不到就如实写明，不误报成写入失败，也不假报在册）。
            do {
                try publishPending()
            } catch {
                log("[内核写入] 原样写发布失败：\(error.localizedDescription)")
                rollBackPublished()
                throw error
            }
            let expected = Set(pending.map(\.key))
            var present: Set<String> = []
            for item in pending {
                if let stats = try? treeStats(item.destination), stats.files > 0 {
                    present.insert(item.key)
                }
            }
            let missing = expected.subtracting(present)
            guard missing.isEmpty else {
                rollBackPublished()
                throw DriftError("原样写发布后目录核验未通过："
                    + missing.sorted().joined(separator: "、"))
            }
            log("[内核写入] 原样写发布核验通过 \(present.count)/\(expected.count)：文件都在盘上")
            PosterBoardRawWrite.logRecheck(rawKeys: rawKeys, confirmed: present, log: log)
            let providers = Set(placed.map(\.extensionID))
            let verification = PosterStoreVerification(
                structureVersion: generation,
                structureVersionSource: "内核直刷·原样写：只发布文件，未写 SQLite 登记，交给系统自行收录",
                providersSeen: providers,
                expected: expected,
                confirmed: present,
                enumeratedAfter: true)
            progress(100)
            return Outcome(verification: verification,
                           installedCount: placed.count,
                           placed: placed,
                           systemImportOnly: true)
        }

        let registration: PosterBoardStore.InPlaceRegistration
        do {
            registration = try PosterBoardStore.registerInPlace(
                database: databaseURL,
                items: registrationItems,
                backupRoot: PosterBoard.workDirectory.deletingLastPathComponent()
                    .appendingPathComponent("KernelDirectDatabaseBackups", isDirectory: true),
                installFiles: {
                    try publishPending()
                    return lastPublishedAt
                },
                log: { log("[内核数据库] " + $0) }
            )
        } catch {
            log("[内核写入] 文件发布/数据库事务失败：\(error.localizedDescription)")
            rollBackPublished()
            throw error
        }

        log("[内核数据库] 原始数据库备份：\(registration.backupDirectory)")
        let pruned = KernelDirectBackups.prune()
        if pruned > 0 {
            log("[内核数据库] 旧备份清理：移除 \(pruned) 份，保留最近 \(KernelDirectBackups.keepCount) 份")
        }

        log("[内核数据库] COMMIT 后完整性：\(registration.integrityCheck)")
        log("[内核数据库] COMMIT 后立即行核验：\(registration.registeredKeys.count)/\(registrationItems.count)")
        if registration.integrityCheck != "ok" {
            throw PartialWriteFailure(
                message: "SQLite 已提交，但 integrity_check 异常：\(registration.integrityCheck)。"
                    + "已保留文件与数据库现场，请勿重复刷入。",
                placed: placed,
                confirmed: Set(pending.map(\.key)))
        }

        log("[内核写入] 文件发布和数据库提交完成，等待 5 秒确认系统没有回滚…")
        Thread.sleep(forTimeInterval: 5.0)

        let registered: Set<String>
        do {
            registered = try PosterBoardStore.verifyRegisteredItems(
                database: databaseURL,
                items: registrationItems,
                log: { log("[内核数据库] " + $0) }
            )
        } catch {
            log("[② 数据库事务/延迟复查失败] \(error.localizedDescription)")
            throw DriftError("② 数据库登记无法持续确认：\(error.localizedDescription)")
        }

        var directoriesPresent: Set<String> = []
        for item in pending {
            if let stats = try? treeStats(item.destination), stats.files > 0 {
                directoriesPresent.insert(item.key)
            }
        }

        let expected = Set(pending.map(\.key))
        // 原样写没有数据库行，登记复查只针对正常描述符；原样写按盘上目录算。
        let expectedRegistered = Set(registrationItems.map { "\($0.extensionID)/\($0.uuid)" })
        let missingRegistration = expectedRegistered.subtracting(registered)
        let missingDirectories = expected.subtracting(directoriesPresent)

        for key in missingRegistration.sorted() {
            if missingDirectories.contains(key) {
                log("[① 文件被系统清除且登记未确认] \(key)")
            } else {
                log("[② 数据库行未持续存在] \(key)")
            }
        }
        for key in missingDirectories.subtracting(missingRegistration).sorted() {
            log("[③ 数据库登记仍在、描述符目录已消失] \(key)")
        }

        guard missingRegistration.isEmpty, missingDirectories.isEmpty else {
            throw PartialWriteFailure(
                message: "5 秒延迟复查未通过：数据库登记 \(registered.count)/\(expected.count)，"
                    + "描述符目录 \(directoriesPresent.count)/\(expected.count)。"
                    + "请查看日志中的 ①/②/③ 分类；本次没有报告刷入成功。",
                placed: placed,
                confirmed: registered.intersection(directoriesPresent))
        }

        log("[④ 文件与登记均持续存在] 若系统壁纸列表仍不显示，再检查 descriptor/WallpaperKit 内容兼容。")
        PosterBoardRawWrite.logRecheck(rawKeys: rawKeys, confirmed: registered, log: log)

        let providers = Set(placed.map(\.extensionID))
        let verification = PosterStoreVerification(
            structureVersion: generation,
            structureVersionSource: "内核直刷：实际 provider 选取代际；SQLite 原位事务登记；5 秒后目录与数据库行复查",
            providersSeen: providers,
            expected: expected,
            confirmed: expected,
            enumeratedAfter: true
        )
        progress(100)
        return Outcome(
            verification: verification,
            installedCount: placed.count,
            placed: placed,
            systemImportOnly: false
        )
    }

    struct StoreEntry {
        let provider: String
        let uuid: String
        let name: String
        let packageName: String
        let generation: Int
        /// `configurations`（已安装的壁纸）或 `descriptors`（画廊条目）。
        let channel: String
    }

    /// 商店里壁纸出现的两条通道，扫描和删除都必须同时认。
    ///
    /// 2026-11-30 的 iOS 18.5 个案：系统把在册壁纸归在 `configurations`，
    /// 而这里的扫描只数 `descriptors`，于是商店里明明还有 21 张在册，
    /// 管理页却报「0 个描述符」，用户连删都删不掉。
    static let storeChannels = ["configurations", "descriptors"]

    /// Read the live PosterBoard store after the caller has completed the
    /// kernel probe. This is deliberately a plain filesystem enumeration:
    /// no second probe, WorseQuery call, or tunnel operation belongs here.
    static func enumerateStore(
        storePath: String,
        log: @escaping @Sendable (String) -> Void
    ) -> [StoreEntry] {
        let normalizedStorePath = storePath.hasSuffix("/")
            ? String(storePath.dropLast())
            : storePath
        let manager = FileManager.default
        var entries: [StoreEntry] = []

        // 三态计数：可读 / 不存在 / 读不到。「读不到」必须是独立的失败，
        // 不能再和「空了」压成同一个 0——2026-11-30 那次就是这样连扫 36 次
        // 全报 0、日志里一行错都没有。
        var channelsReadable = 0
        var channelsMissing = 0
        var channelsUnreadable = 0

        for generation in generationDirectories(in: normalizedStorePath) {
            let extensionsPath = normalizedStorePath + "/\(generation)/Extensions"
            let providers: [String]
            do {
                providers = try manager.contentsOfDirectory(atPath: extensionsPath)
            } catch {
                log("[内核管理] 商店扫描：\(extensionsPath) 读不到（\(error.localizedDescription)）")
                channelsUnreadable += 1
                continue
            }
            for provider in providers where PosterBoard.managedProviders.contains(provider) {
                for channel in storeChannels {
                    let channelPath = extensionsPath + "/\(provider)/\(channel)"
                    var isDir: ObjCBool = false
                    guard manager.fileExists(atPath: channelPath, isDirectory: &isDir) else {
                        channelsMissing += 1
                        continue
                    }
                    let uuids: [String]
                    do {
                        uuids = try manager.contentsOfDirectory(atPath: channelPath)
                        channelsReadable += 1
                    } catch {
                        log("[内核管理] 商店扫描：\(channelPath) 读不到（\(error.localizedDescription)）")
                        channelsUnreadable += 1
                        continue
                    }
                    for uuid in uuids {
                        let entryPath = channelPath + "/" + uuid
                        var isDirectory: ObjCBool = false
                        guard manager.fileExists(atPath: entryPath, isDirectory: &isDirectory),
                              isDirectory.boolValue else {
                            continue
                        }

                        var packageName = ""
                        let versionsPath = entryPath + "/versions"
                        if let versions = try? manager.contentsOfDirectory(atPath: versionsPath) {
                            for version in versions {
                                let contentsPath = versionsPath + "/\(version)/contents"
                                if let contents = try? manager.contentsOfDirectory(atPath: contentsPath),
                                   let wallpaper = contents.first(where: { $0.hasSuffix(".wallpaper") }) {
                                    packageName = String(wallpaper.dropLast(".wallpaper".count))
                                    break
                                }
                            }
                        }
                        let name = packageName.isEmpty ? String(uuid.prefix(8)) : packageName
                        entries.append(StoreEntry(
                            provider: provider,
                            uuid: uuid,
                            name: name,
                            packageName: packageName,
                            generation: generation,
                            channel: channel
                        ))
                    }
                }
            }
        }

        let configurations = entries.filter { $0.channel == "configurations" }.count
        let descriptors = entries.count - configurations
        log("[内核管理] 商店扫描：\(entries.count) 个条目（configurations \(configurations)，descriptors \(descriptors)；"
            + "通道 可读 \(channelsReadable)、不存在 \(channelsMissing)、读不到 \(channelsUnreadable)）。")
        if entries.isEmpty && channelsUnreadable > 0 {
            log("[内核管理] 商店扫描：有 \(channelsUnreadable) 条通道读不到，这次的 0 不代表商店是空的——"
                + "失败路径见上面几行。")
        }
        return entries
    }

    /// Remove only the descriptor folder. PosterBoard reconciles its own
    /// database registration; this operation must never edit SQLite rows.
    ///
    /// `channel` 决定删 `configurations`（已安装）还是 `descriptors`
    /// （画廊）下那一份——两条通道各有一份目录，删错通道等于什么都没做。
    /// 默认 `descriptors`：老回执里没有记录通道，按历史行为走。
    static func deleteDescriptor(
        storePath: String,
        provider: String,
        uuid: String,
        generation: Int,
        channel: String = "descriptors",
        log: @escaping @Sendable (String) -> Void
    ) throws {
        let normalizedStorePath = storePath.hasSuffix("/")
            ? String(storePath.dropLast())
            : storePath
        let path = normalizedStorePath
            + "/\(generation)/Extensions/\(provider)/\(channel)/\(uuid)"
        let parent = (path as NSString).deletingLastPathComponent

        guard generation > 0,
              PosterBoard.managedProviders.contains(provider),
              storeChannels.contains(channel),
              !uuid.isEmpty, uuid != ".", uuid != "..",
              !uuid.contains("/"),
              path.hasPrefix(normalizedStorePath + "/"),
              path.contains(PosterBoard.storeDirectoryName) else {
            throw DriftError("路径不在 PosterBoard 的商店目录里，拒绝删除。")
        }

        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: path, isDirectory: &isDirectory) else {
            log("[内核管理] 目录已经不在商店里：\(provider)/\(channel)/\(uuid)")
            return
        }
        guard isDirectory.boolValue else {
            throw DriftError("目标描述符不是目录，拒绝删除：\(path)")
        }

        try manager.removeItem(atPath: path)
        fsyncDirectory(parent)
        guard !manager.fileExists(atPath: path) else {
            throw DriftError("内核删除后仍然能看到描述符目录，没有确认删除。")
        }
        log("[内核管理] 删除后核验：目录已不在商店（\(provider)/\(channel)/\(uuid)）。")
    }

    private static func generationDirectories(in storePath: String) -> [Int] {
        (try? FileManager.default.contentsOfDirectory(atPath: storePath))?
            .compactMap(Int.init)
            .filter { $0 > 0 }
            .sorted(by: >) ?? []
    }

    private static func chooseGeneration(_ generations: [Int],
                                         required: Set<String>,
                                         storePath: String) -> Int? {
        for generation in generations {
            let extensionRoot = storePath + "/\(generation)/Extensions"
            let hasProviders = required.allSatisfy {
                FileManager.default.fileExists(atPath: extensionRoot + "/\($0)")
            }
            if hasProviders { return generation }
        }
        return nil
    }

    /// iOS 17.0.x uses descriptor-only publication; other versions keep
    /// the normal SQLite registration path.
    static func usesSystemImportOnly(deviceVersion: String) -> Bool {
        let parts = deviceVersion.split(separator: ".")
        guard parts.count >= 2 else { return false }
        return parts[0] == "17" && parts[1] == "0"
    }

    private static func ensureRoleIdentifier(in folder: URL) throws {
        let roleURL = folder.appendingPathComponent("com.apple.posterkit.role.identifier")
        guard !FileManager.default.fileExists(atPath: roleURL.path) else { return }
        try Data("PRPosterRoleLockScreen".utf8).write(to: roleURL, options: .atomic)
    }

    private static func stageDescriptor(
        folder: URL,
        parent: String,
        name: String,
        pack: String,
        extensionID: String,
        numericID: Int
    ) throws -> PendingDescriptor {
        let manager = FileManager.default
        try manager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        // A killed process leaves `.drift-kernel-staging-*` behind: the defer
        // that removes it only runs on a normal return. Clean this run's
        // provider directory before adding another, so they cannot pile up.
        for stale in (try? manager.contentsOfDirectory(atPath: parent)) ?? [] {
            guard stale.hasPrefix(".drift-kernel-staging-") else { continue }
            try? manager.removeItem(atPath: parent + "/" + stale)
        }
        let destination = parent + "/" + name
        guard !manager.fileExists(atPath: destination) else {
            throw DriftError("目标描述符目录已存在，拒绝覆盖：\(destination)")
        }
        let staging = parent + "/.drift-kernel-staging-\(UUID().uuidString)"
        do {
            try manager.copyItem(at: folder, to: URL(fileURLWithPath: staging))
            let sourceStats = try treeStats(folder.path)
            let stagedStats = try treeStats(staging)
            guard sourceStats.files == stagedStats.files,
                  sourceStats.bytes == stagedStats.bytes,
                  stagedStats.files > 0 else {
                throw DriftError("暂存校验失败：源文件与目标文件数或字节数不一致。")
            }
            try fsyncTree(staging)
            return PendingDescriptor(
                pack: pack,
                extensionID: extensionID,
                folderName: name,
                numericID: numericID,
                parent: parent,
                stagingPath: staging,
                destination: destination,
                files: stagedStats.files,
                bytes: stagedStats.bytes
            )
        } catch {
            try? manager.removeItem(atPath: staging)
            throw error
        }
    }

    /// This is the only final-path publication inside the DB transaction.
    private static func publish(
        _ item: PendingDescriptor,
        log: @escaping @Sendable (String) -> Void
    ) throws -> Date {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: item.destination) else {
            throw DriftError("目标描述符目录已存在，拒绝覆盖：\(item.destination)")
        }
        let result = item.stagingPath.withCString { source in
            item.destination.withCString { target in rename(source, target) }
        }
        guard result == 0 else {
            throw DriftError("原子改名失败：\(String(cString: strerror(errno)))")
        }
        let publishedAt = Date()
        fsyncDirectory(item.parent)

        let finalStats = try treeStats(item.destination)
        guard finalStats.files == item.files,
              finalStats.bytes == item.bytes else {
            try? manager.removeItem(atPath: item.destination)
            fsyncDirectory(item.parent)
            throw DriftError("落盘后复核失败：目标目录与暂存内容不一致。")
        }
        log("[内核写入] 发布：\(item.key)（\(finalStats.files) 个文件 / \(finalStats.bytes) 字节）")
        return publishedAt
    }

    private static func treeStats(_ root: String) throws -> (files: Int, bytes: Int64) {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root, isDirectory: &isDirectory) else {
            throw DriftError("待写入目录不存在：\(root)")
        }
        guard isDirectory.boolValue else {
            let attributes = try manager.attributesOfItem(atPath: root)
            return (1, (attributes[.size] as? NSNumber)?.int64Value ?? 0)
        }
        guard let enumerator = manager.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true),
            includingPropertiesForKeys: [
                .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw DriftError("无法枚举待写入目录：\(root)")
        }
        var files = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey
            ])
            guard values.isSymbolicLink != true else {
                throw DriftError("描述文件包含符号链接，拒绝写入：\(url.path)")
            }
            if values.isRegularFile == true {
                files += 1
                bytes += Int64(values.fileSize ?? 0)
            } else if values.isDirectory != true {
                throw DriftError("描述文件包含不支持的文件类型：\(url.path)")
            }
        }
        return (files, bytes)
    }

    private static func fsyncTree(_ root: String) throws {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw DriftError("无法同步暂存目录：\(root)")
        }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey
            ])
            guard values.isSymbolicLink != true else {
                throw DriftError("暂存目录包含符号链接：\(url.path)")
            }
            guard values.isRegularFile == true else { continue }
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else {
                throw DriftError("无法打开暂存文件进行同步：\(url.path)")
            }
            let result = fsync(fd)
            close(fd)
            guard result == 0 else {
                throw DriftError("暂存文件 fsync 失败：\(url.path)")
            }
        }
        fsyncDirectory(root)
    }

    private static func fsyncDirectory(_ path: String) {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        close(fd)
    }
}
