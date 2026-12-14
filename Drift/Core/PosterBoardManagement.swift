import Foundation

/// The state of one receipt against the device store. `unknown` is a real
/// answer — the premises for checking are not there — and must never be
/// rendered as "in store" or "gone".
enum PosterBoardReconcileState: Equatable {
    case inStore
    case absent
    case unsupported(String)
    case unknown(String)

    var label: String {
        switch self {
        case .inStore: return "在册"
        case .absent: return "已不在册"
        case .unsupported: return "暂不支持"
        case .unknown: return "未核对"
        }
    }

    var note: String {
        switch self {
        case .inStore: return ""
        case .absent: return "设备商店里已经找不到这张壁纸。"
        case .unsupported(let reason), .unknown(let reason): return reason
        }
    }
}

/// Collects the lines one deletion emits, so the deletion's history
/// record can carry that run's own log slice (collection #308,
/// Grace, 2026-11-13). A deletion record used to export with nothing
/// but its own text — no log slice, no pack — while a flash record
/// exports all three; the sink tees every line into this buffer and
/// forwards it to the caller's log unchanged.
final class DeletionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let forward: @Sendable (String) -> Void

    init(forward: @escaping @Sendable (String) -> Void) {
        self.forward = forward
    }

    var sink: @Sendable (String) -> Void {
        { line in
            self.lock.lock()
            self.lines.append(line)
            self.lock.unlock()
            self.forward(line)
        }
    }

    var text: String? {
        lock.lock()
        defer { lock.unlock() }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// What one management deletion established.
struct PosterBoardDeletionOutcome {
    /// True only when the deletion was verified: the local directory is gone,
    /// or the tunnel's fresh commit audit says the descriptor is absent.
    let confirmed: Bool
    let message: String
    let channel: PosterBoardReceiptChannel
}

/// Listing, reconciling and deleting the wallpapers Drift itself wrote.
///
/// The safety line is the receipt: only a descriptor in the journal is ever
/// listed or deleted. System wallpapers and wallpapers other tools wrote are
/// not ours to manage.
enum PosterBoardManagement {
    /// The Rust store primitives audit and delete only these two providers.
    /// Everything else is refused under the FFI, so the UI must say so rather
    /// than offer a button that cannot work.
    static let tunnelSupportedProviders: Set<String> = [
        "com.apple.WallpaperKit.CollectionsPoster",
        "com.apple.Posters.CollectionsPosterApp",
    ]

    static func tunnelSupports(_ extensionID: String) -> Bool {
        tunnelSupportedProviders.contains(extensionID)
    }

    /// The container path in a receipt's absolute parent directory.
    static func containerPath(from parent: String) -> String? {
        let marker = "/Library/Application Support/\(PosterBoard.storeDirectoryName)/"
        guard let range = parent.range(of: marker) else { return nil }
        var root = String(parent[..<range.lowerBound])
        if !root.hasSuffix("/") { root += "/" }
        return root
    }

    /// Re-establish the kernel access path for each management operation.
    /// The exploit's access proof is intentionally not cached between actions.
    private static func kernelStore(
        log: @escaping @Sendable (String) -> Void
    ) async -> (containerPath: String, storePath: String, structureVersions: [Int])? {
        let report = await KernelDirectProbe.run(log: log)
        guard report.passed else {
            let reason = report.failure ?? "未提供失败原因"
            log("[管理页内核] 探针未通过：\(reason)")
            return nil
        }
        guard let container = report.containerPath, !container.isEmpty,
              let store = report.storePath, !store.isEmpty else {
            log("[管理页内核] 探针虽通过，但没有返回容器路径或商店路径。")
            return nil
        }
        log("[管理页内核] 探针通过：容器=\(container)，商店=\(store)，结构版本=\(report.structureVersions.sorted())")
        return (container, store, report.structureVersions)
    }

    /// The on-device escape this page should open the store with.
    ///
    /// 本机直刷 stays first while it is usable: it is the older route and the
    /// one most receipts come from. Hotd0g直刷 takes over when it is not — the
    /// bands where `worse_query` is out of range or sealed by the signing are
    /// exactly the bands the hotd0g channel covers. Both write the same store, so
    /// a receipt from either channel can be listed and deleted through either
    /// escape; the receipt's own channel only decides the label.
    static func onDeviceEscapes() -> [any StoreEscape] {
        var escapes: [any StoreEscape] = []
        if WorseQueryEscape.isAvailable(
            deviceVersion: WorseQueryEscape.processVersion,
            buildVersion: WorseQueryEscape.processBuildVersion) {
            escapes.append(WorseQueryStoreEscape())
        }
        // Hotd0g直刷 is offered whenever the system is in range — a failed probe is
        // not a reason to hide it here: this page opens the store with the same
        // ladder the channel uses, and a probe that failed while the daemon was
        // starting says nothing about the next open.
        if ZeroDayEscape.isSupportedOnThisDevice {
            escapes.append(ZeroDayStoreEscape())
        }
        return escapes
    }

    /// The first on-device escape, for callers that only need "is there one".
    static func onDeviceEscape() -> (any StoreEscape)? { onDeviceEscapes().first }

    /// Clear superseded on-device receipts, through whichever escape can open
    /// the store. Both channels share the journal, so one successful pass is
    /// enough; a failure just hands the job to the other channel.
    static func pruneOrphanedOnDeviceReceipts(
        log: @escaping @Sendable (String) -> Void) async {
        let escapes = onDeviceEscapes()
        guard !escapes.isEmpty else { return }
        for escape in escapes {
            do {
                try await PosterBoardLocal.pruneOrphanedLocalReceipts(escape: escape, log: log)
                return
            } catch {
                log("[管理页] \(escape.channelName) 清理孤儿回执失败：\(error.localizedDescription)")
            }
        }
    }

    /// Compare every receipt with the store in its own channel. Local receipts
    /// are checked on disk; tunnel receipts by enumerating the device store
    /// when the tunnel premises are present.
    static func reconcile(_ receipts: [PosterBoardLocalReceipt],
                          tunnelReady: Bool,
                          log: @escaping @Sendable (String) -> Void) async -> [String: PosterBoardReconcileState] {
        var states: [String: PosterBoardReconcileState] = [:]
        // Both on-device channels share the store and the receipt journal, so
        // one pass covers them; only the label differs.
        let local = receipts.filter {
            $0.resolvedChannel == .local || $0.resolvedChannel == .zeroDay
        }
        let tunnel = receipts.filter { $0.resolvedChannel.isTunnel }

        let kernel = receipts.filter { $0.resolvedChannel == .kernel }
        if !kernel.isEmpty {
            if await kernelStore(log: log) != nil {
                for receipt in kernel {
                    states[receipt.id] = FileManager.default.fileExists(atPath: receipt.path)
                        ? .inStore : .absent
                }
                log("[管理页内核] 已按描述符目录逐条核对\(kernel.count) 条内核回执。")
            } else {
                for receipt in kernel {
                    states[receipt.id] = .unknown("内核探针未通过，详见管理页日志；本次未核对。")
                }
            }
        }

        if !local.isEmpty {
            let escapes = onDeviceEscapes()
            guard !escapes.isEmpty else {
                for receipt in local {
                    states[receipt.id] = .unknown("两条本机通道现在都不可用，这次没有核对。")
                }
                return states
            }
            var present: Set<String>?
            var lastError: Error?
            var lastEscape: (any StoreEscape)?
            for escape in escapes {
                lastEscape = escape
                do {
                    present = try await PosterBoardLocal.existingReceiptIDs(
                        local, escape: escape, log: log)
                    break
                } catch {
                    lastError = error
                    log("[管理页] \(escape.channelName) 对账失败：\(error.localizedDescription)；换下一条本机通道。")
                }
            }
            do {
                guard let present else { throw lastError ?? DriftError("本机商店打不开") }
                for receipt in local {
                    states[receipt.id] = present.contains(receipt.id) ? .inStore : .absent
                }
            } catch {
                for receipt in local {
                    states[receipt.id] = .unknown("\(lastEscape?.channelName ?? "本机")商店打不开：\(error.localizedDescription)")
                }
            }
        }

        guard !tunnel.isEmpty else { return states }
        guard tunnelReady else {
            for receipt in tunnel {
                states[receipt.id] = .unknown("需要配对文件、LocalDevVPN 和已连接的设备，隧道就绪后才能核对。")
            }
            return states
        }

        var groups: [String: [Int: [PosterBoardLocalReceipt]]] = [:]
        for receipt in tunnel {
            guard tunnelSupports(receipt.extensionID) else {
                states[receipt.id] = .unsupported(
                    "隧道管理目前只覆盖合集类壁纸；这条 \(receipt.channelLabel) 回执的 \(receipt.extensionID) 描述符暂不支持核对或删除。")
                continue
            }
            guard receipt.generation > 0,
                  let container = containerPath(from: receipt.parent) else {
                states[receipt.id] = .unknown("回执里缺少结构版本或容器路径，无法核对。")
                continue
            }
            var containerGroups = groups[container] ?? [:]
            var generationReceipts = containerGroups[receipt.generation] ?? []
            generationReceipts.append(receipt)
            containerGroups[receipt.generation] = generationReceipts
            groups[container] = containerGroups
        }

        // Read the root once per container; never ask store_list for a
        // generation absent from that root listing.
        for (container, generationGroups) in groups {
            let availableGenerations: Set<Int>
            do {
                availableGenerations = Set(try await Airlift.posterStoreGenerations(
                    pairingPath: AppPaths.pairingFile.path,
                    containerPath: container))
                log("管理页对账：商店根目录结构版本 \(availableGenerations.sorted())。")
            } catch {
                for group in generationGroups.values {
                    for receipt in group {
                        states[receipt.id] = .unknown("商店根目录枚举失败：\(error.localizedDescription)")
                    }
                }
                continue
            }

            for generation in generationGroups.keys.sorted() {
                guard let group = generationGroups[generation] else { continue }
                guard availableGenerations.contains(generation) else {
                    for receipt in group { states[receipt.id] = .absent }
                    log("管理页对账：结构版本 \(generation) 不在商店根目录中，跳过细问。")
                    continue
                }
                do {
                    let items = try await Airlift.posterStoreList(
                        pairingPath: AppPaths.pairingFile.path,
                        containerPath: container,
                        structureVersion: generation)
                    let present = Set(items.map { "\($0.extension)/\($0.uuid)" })
                    for receipt in group {
                        states[receipt.id] = present.contains(
                            "\(receipt.extensionID)/\(receipt.folderName)") ? .inStore : .absent
                    }
                    log("管理页对账：结构版本 \(generation) 枚举到 \(items.count) 个描述符。")
                } catch {
                    for receipt in group {
                        states[receipt.id] = .unknown("商店枚举失败：\(error.localizedDescription)")
                    }
                }
            }
        }
        return states
    }

    /// Delete one receipt's descriptor through the channel that wrote it.
    /// Never falls back to another channel.
    static func delete(_ receipt: PosterBoardLocalReceipt,
                       tunnelReady: Bool,
                       log: @escaping @Sendable (String) -> Void) async throws -> PosterBoardDeletionOutcome {
        // #308: the lines this deletion emits become its record's
        // log slice, like a flash run's.
        let collected = DeletionLog(forward: log)
        let log = collected.sink
        switch receipt.resolvedChannel {
        case .kernel:
            guard receipt.generation > 0 else {
                throw DriftError("内核回执缺少有效结构版本，无法定位描述符。")
            }
            guard let store = await kernelStore(log: log) else {
                throw DriftError("内核探针未通过，无法删除这条回执；请查看日志中的具体原因。")
            }
            try KernelDirectWriter.deleteDescriptor(
                storePath: store.storePath,
                provider: receipt.extensionID,
                uuid: receipt.folderName,
                generation: receipt.generation,
                log: log
            )
            guard !FileManager.default.fileExists(atPath: receipt.path) else {
                record(receipt, success: false,
                       verification: "内核删除后核验失败：目录仍在商店",
                       logSlice: collected.text)
                throw DriftError("内核删除后仍能看到描述符目录，回执保留。")
            }
            PosterBoardLocalReceipts.forget(id: receipt.id)
            record(receipt, success: true,
                   verification: "内核删除后：目录已不在商店",
                   logSlice: collected.text)
            return PosterBoardDeletionOutcome(
                confirmed: true,
                message: "已删除并核验不在册：\(receipt.pack) 的描述符已从商店移除。打开应用切换器，向上轻扫关闭 PosterBoard 后生效。",
                channel: .kernel)

        case .local, .zeroDay:
            let escapes = onDeviceEscapes()
            guard !escapes.isEmpty else {
                throw DriftError("两条本机通道现在都用不了：本机直刷不在支持范围或没有可用的 App Group，Hotd0g直刷也不在这个系统段内。")
            }
            var deleted = false
            var lastError: Error?
            for escape in escapes {
                do {
                    try await PosterBoardLocal.delete(receipt: receipt, escape: escape, log: log)
                    deleted = true
                    break
                } catch {
                    lastError = error
                    log("管理页删除：\(escape.channelName) 失败（\(error.localizedDescription)），换下一条本机通道")
                }
            }
            guard deleted else {
                throw lastError ?? DriftError("两条本机通道都没能删除这个描述符。")
            }
            record(receipt, success: true,
                   verification: "本机删除后：目录已不在商店",
                   logSlice: collected.text)
            return PosterBoardDeletionOutcome(
                confirmed: true,
                message: "已删除并在本机核验：\(receipt.pack) 的描述符已不在商店里。打开应用切换器，向上轻扫关闭 PosterBoard 后生效。",
                channel: .local)

        case .direct, .airlift:
            guard tunnelSupports(receipt.extensionID) else {
                throw DriftError("隧道管理目前只覆盖合集类壁纸；这条 \(receipt.channelLabel) 回执的 \(receipt.extensionID) 描述符暂不支持删除。")
            }
            guard tunnelReady else {
                throw DriftError("隧道没有就绪：需要配对文件、LocalDevVPN，并且能读到设备。隧道条目的删除不能改走本机通道。")
            }
            guard receipt.generation > 0,
                  let container = containerPath(from: receipt.parent) else {
                throw DriftError("回执里缺少结构版本或容器路径，无法定位这个描述符。")
            }
            log("管理页删除：\(receipt.channelLabel) · \(receipt.extensionID)/\(receipt.folderName)")
            let json = try await Airlift.posterStoreDelete(
                pairingPath: AppPaths.pairingFile.path,
                containerPath: container,
                structureVersion: receipt.generation,
                descriptorIDs: ["\(receipt.extensionID)/\(receipt.folderName)"])
            guard let data = json.data(using: .utf8),
                  let reply = try? JSONDecoder().decode(StoreDeleteReply.self, from: data) else {
                record(receipt, success: false,
                       verification: "删除返回无法解析",
                       logSlice: collected.text)
                throw DriftError("商店删除的返回无法解析，没有确认删除。")
            }
            guard let item = reply.results.first(where: { $0.uuid == receipt.folderName }),
                  item.ok else {
                record(receipt, success: false,
                       verification: "商店没有确认删除：\(reply.failed) 项失败",
                       logSlice: collected.text)
                throw DriftError("商店没有确认删除这个描述符（可能已不在册，请重新核对）。")
            }
            if reply.commitAudit {
                PosterBoardLocalReceipts.forget(id: receipt.id)
                record(receipt, success: true,
                       verification: "隧道删除后复核：描述符已不在册",
                       logSlice: collected.text)
                return PosterBoardDeletionOutcome(
                    confirmed: true,
                    message: "已删除并核验不在册：\(receipt.pack) 的描述符已从设备商店移除。可以点「刷新 PosterBoard」让它重新读取商店，或手动注销。",
                    channel: receipt.resolvedChannel)
            }
            record(receipt, success: false,
                   verification: "已删除、未确认：提交复核不可用，回执保留",
                   logSlice: collected.text)
            return PosterBoardDeletionOutcome(
                confirmed: false,
                message: "已删除、未确认：商店的提交复核没有完成，回执先保留，下次对账再确认。不要把它当成已确认删除。",
                channel: receipt.resolvedChannel)
        }
    }

    // MARK: - Enumeration-based management (store is the source of truth)

    // Collection #288 (Grace, 2026-11-13): the manager makes NO
    // judgement about who wrote a descriptor. The #275 experiment —
    // labelling entries 系统壁纸 / 刷入壁纸 — was tried in 3.0.13
    // and failed on her real store: on the local channel the contents
    // of every entry came back unreadable, so only the package name
    // was left to judge by, and it mislabelled five stock system
    // wallpapers (Clownfish, the iOS 17 default, Space Black, Stripe
    // Green, Multicolored — their "package name" is Apple's own asset
    // identifier) as flashed. Her call: no labels, no classification,
    // the page just lists what is in the store. The classification
    // machinery that briefly lived here is gone on purpose.

    struct ManagedEntry: Identifiable, Hashable {
        let id: String
        let provider: String
        let uuid: String
        let name: String
        let packageName: String
        let generation: Int
        let containerPath: String
        /// `configurations`（已安装）或 `descriptors`（画廊）。隧道/本机
        /// 两条通道目前只列 descriptors，所以默认值就是它；内核通道会把
        /// 真实通道带上来，删除时按同一条通道删。
        var channel: String = "descriptors"
    }

    /// Load the descriptors currently in the store, choosing the source by
    /// premise: tunnel first, then local. Returns entries plus a source label
    /// iOS 27.3 beta 2 (build 24C5049d, verified against Apple's
    /// developer release listing) and everything after it: the
    /// channels this page enumerates and deletes through are fixed
    /// there, only the restore route still writes, and the restore
    /// route deliberately carries no management surface (Grace,
    /// 2026-11-21). Judged by version AND build, the same discipline
    /// as the restore segment; an unreadable build does not block —
    /// the page then falls through to its normal channel attempts.
    /// Build number where iOS 27.3 sealed the query routes (27.3 beta 2).
    ///
    /// This is only half of the rule: the management page's block also asks
    /// `ZeroDayEscape`, because Hotd0g still reads and deletes on these systems.
    /// So the block only stands where Hotd0g is out of range as well, and that
    /// range — not this constant — is the single switch to turn when the chain
    /// finally dies.
    private static let sealedBuildThreshold = "24C5049d"

    static func restoreOnlySystem(version: String, build: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        guard let major = parts.first else { return false }
        if major != 27 { return major > 27 }
        let minor = parts.count > 1 ? parts[1] : 0
        if minor != 3 { return minor > 3 }
        guard !build.isEmpty else { return false }
        // Compared as fixed-width strings: a trimmed or partial build number
        // must not slide past the threshold just because it is shorter.
        let threshold = sealedBuildThreshold
        let normalized = build.count >= threshold.count
            ? String(build.prefix(threshold.count))
            : build + String(repeating: "0", count: threshold.count - build.count)
        return normalized.lowercased() >= threshold.lowercased()
    }

    /// 内核通道下的只读取证：商店树 + 布局 + 库内计数（2026-11-30 个案）。
    ///
    /// 扫描归零时唯一能定性的一步：树里 `descriptors` 和 `configurations`
    /// 各有几个条目、库里还剩多少行、有没有非 UUID 的标识。整条路径只读，
    /// 不写任何文件、不改任何行；探针没通过就只回报原因。
    static func diagnoseKernelStore(
        log: @escaping @Sendable (String) -> Void
    ) async -> (title: String, message: String) {
        guard let store = await kernelStore(log: log) else {
            return ("诊断没跑成",
                    "内核探针没有通过，商店路径拿不到。具体原因看管理页日志里 [管理页内核] 开头的行。")
        }
        let generation = store.structureVersions.sorted(by: >).first ?? 61
        let dump = KernelDirectStoreDump.runDiagnostic(container: store.containerPath,
                                                       store: store.storePath,
                                                       log: log)
        let summary = KernelDirectStoreInspection.summary(store: store.storePath,
                                                          generation: generation,
                                                          log: log)
        let exported = KernelDirectStoreInspection.copyDatabaseFamily(store: store.storePath,
                                                                      generation: generation,
                                                                      log: log)
        var lines: [String] = []
        lines.append("商店：\(store.storePath)")
        lines.append("结构版本：\(generation)")
        lines.append("文件树：\(dump.treeEntries) 条")
        if let summary {
            lines.append("库：poster \(summary.counts.posters) 行，integrity \(summary.integrity)")
            if summary.malformed.isEmpty {
                lines.append("登记：全部是合法 UUID")
            } else {
                lines.append("登记：\(summary.malformed.count) 个非 UUID 标识，可用「修复异常登记」清掉")
            }
        } else {
            lines.append("库：打不开，这次只留下文件树")
        }
        if exported != nil {
            lines.append("当前库已复制进 App 容器，点「打包分享记录」可以一起带走。")
        }
        lines.append("完整清单在日志里（[商店转储] / [商店诊断] 开头的行）。")
        return ("诊断完成", lines.joined(separator: "\n"))
    }

    /// 「修复异常登记」的结果：给弹窗用的一句话 + 本次清掉几条。
    struct KernelRepairOutcome {
        let title: String
        let message: String
        let removed: Int
    }

    /// 清掉商店库里结构性非法的登记（UUID 位置上不是 UUID 的行）。
    ///
    /// `dryRun` 只报数、不落盘：管理页先用它问用户"要不要清"，确认后再跑一次
    /// 真删。所有判断和事务边界都在 `KernelDirectStoreRepair` 里，这一层只负责
    /// 拿商店路径和把结果翻成人话。
    static func repairKernelStore(
        dryRun: Bool,
        log: @escaping @Sendable (String) -> Void
    ) async -> KernelRepairOutcome {
        guard let store = await kernelStore(log: log) else {
            return KernelRepairOutcome(title: "修复没跑成",
                                       message: "内核探针没有通过，商店路径拿不到。原因看日志里 [管理页内核] 开头的行。",
                                       removed: 0)
        }
        let generation = store.structureVersions.sorted(by: >).first ?? 61
        guard let report = KernelDirectStoreRepair.removeMalformedRegistrations(
            store: store.storePath,
            generation: generation,
            dryRun: dryRun,
            log: log
        ) else {
            return KernelRepairOutcome(title: "没有可清的登记",
                                       message: "库里没有非 UUID 的标识，或者这次修复被拒绝（原因在日志 [商店修复] 行里）。",
                                       removed: 0)
        }
        if dryRun {
            let names = report.removed.map { "「\($0)」" }.joined(separator: "、")
            return KernelRepairOutcome(title: "找到 \(report.removed.count) 个非法标识",
                                       message: names + "。清理只删这些标识在三张表里的行，不动任何正常壁纸。",
                                       removed: report.removed.count)
        }
        let lines = [
            "清掉 \(report.removed.count) 个非法标识。",
            "poster \(report.postersBefore) → \(report.postersAfter) 行，integrity_check=\(report.integrityAfter)。",
            "接下来：完全关掉 PosterBoard（或在应用切换器里上滑结束），再打开锁定屏幕壁纸选择器看是否恢复；在这之前不要再刷新包。",
        ]
        return KernelRepairOutcome(title: "已清理", message: lines.joined(separator: "\n"),
                                   removed: report.removed.count)
    }

    /// 商店健康一句话（只读）：登记 / 目录 / 失效登记 / 未登记。
    /// 管理页打开时挂在列表下面，用户不用等到"设置壁纸进不去"才发现商店坏了。
    static func kernelHealth(
        log: @escaping @Sendable (String) -> Void
    ) async -> String? {
        guard let store = await kernelStore(log: log) else { return nil }
        let generation = store.structureVersions.sorted(by: >).first ?? 61
        guard let result = KernelDirectStoreInspection.reconcile(
            store: store.storePath,
            generation: generation,
            log: log
        ) else { return nil }
        var line = "商店状态：登记 \(result.rows) 条 · 目录 \(result.files) 个"
        if result.rowsWithoutFiles > 0 {
            line += " · 失效登记 \(result.rowsWithoutFiles) 条（可清理）"
        }
        if result.filesWithoutRows > 0 {
            line += " · 未登记 \(result.filesWithoutRows) 个"
        }
        if result.rowsWithoutFiles == 0 && result.filesWithoutRows == 0 {
            line += " · 库与磁盘一致"
        }
        return line
    }

    /// 「清理失效登记」：库里还在、文件已经不在的壁纸记录。
    ///
    /// 判据是「数据库里的 UUID − 磁盘上的壁纸目录」。这类记录不是数据，
    /// 删除不丢任何东西；系统按行找目录，撞到缺失的就会整体失败，
    /// 所以清掉它们才可能让壁纸选择器重新打开。
    static func cleanKernelOrphans(
        dryRun: Bool,
        log: @escaping @Sendable (String) -> Void
    ) async -> KernelRepairOutcome {
        guard let store = await kernelStore(log: log) else {
            return KernelRepairOutcome(title: "清理没跑成",
                                       message: "内核探针没有通过，商店路径拿不到。原因看日志里 [管理页内核] 开头的行。",
                                       removed: 0)
        }
        let generation = store.structureVersions.sorted(by: >).first ?? 61
        guard let report = KernelDirectStoreRepair.removeOrphanRegistrations(
            store: store.storePath,
            generation: generation,
            dryRun: dryRun,
            log: log
        ) else {
            return KernelRepairOutcome(title: "没有可清的失效登记",
                                       message: "每一行都有对应的壁纸目录，或者这次清理被拒绝（原因在日志 [商店修复] 行里）。",
                                       removed: 0)
        }
        if dryRun {
            let sample = report.orphans.prefix(3).joined(separator: "、")
            let more = report.orphans.count > 3 ? "…" : ""
            return KernelRepairOutcome(title: "找到 \(report.orphans.count) 条失效登记",
                                       message: "这些壁纸在商店里的记录还在，文件已经不在了（\(sample)\(more)）。"
                                        + "清理只删这些记录，不动任何还在的壁纸。",
                                       removed: report.orphans.count)
        }
        let lines = [
            "清掉 \(report.orphans.count) 条失效登记。",
            "数据库 \(report.postersBefore) → \(report.postersAfter) 行，"
                + "integrity_check=\(report.integrityAfter)，剩余 \(report.remaining) 条。",
            "接下来：把 PosterBoard 从应用切换器上滑关掉，再打开「设置 → 墙纸」看能不能进；在这之前不要刷新包。",
        ]
        return KernelRepairOutcome(title: "已清理",
                                   message: lines.joined(separator: "\n"),
                                   removed: report.orphans.count)
    }

    /// and an optional reason when nothing could be enumerated.
    static func loadManagedEntries(
        tunnelReady: Bool,
        identityVersion: String,
        identityBuildVersion: String,
        log: @escaping @Sendable (String) -> Void
    ) async -> (entries: [ManagedEntry], source: String, reason: String?) {
        // The tunnel route failing must not dead-end the page when the
        // local channel can read the same store (Grace, 2026-11-28: a
        // user whose flashes all went through the local channel hit
        // "隧道容器未读到" here merely because his tunnel was
        // connected). A tunnel failure is logged with its reason and
        // the local enumeration gets its turn; the kernel route below
        // keeps its existing behaviour.
        var tunnelFailure: String?
        // The tunnel read is skipped outright on the segments the
        // tunnel channels are closed on — the session layer's segment
        // closures, or both channels' own gates refusing (an iOS
        // 27.2.1 user hit the attempt failing and falling back three
        // times in a row; Grace, 2026-12-01). Attempting it there can
        // only fail, so the page goes straight to the local read and
        // the skip is logged with its reason.
        var tunnelSkipReason: String?
        if let closure = DriftJudge.tunnelSegmentClosure(
            version: identityVersion, build: identityBuildVersion) {
            tunnelSkipReason = closure
        } else if !PosterBoardDirect.isAvailable(
                    deviceVersion: identityVersion, buildVersion: identityBuildVersion),
                  !Airlift.isSupported(
                    deviceVersion: identityVersion, buildVersion: identityBuildVersion) {
            tunnelSkipReason = "设备系统不在隧道通道的可用范围内（iOS 18.0–27.1 正式版及 27.2 beta 1 / 2）。"
        }
        let tunnelAvailable = tunnelReady && !identityVersion.isEmpty && tunnelSkipReason == nil
        if tunnelReady && !identityVersion.isEmpty, let tunnelSkipReason {
            log("[管理页] 隧道读取跳过：\(tunnelSkipReason)；直接走本机读取。")
        }
        if tunnelAvailable {
            switch await tunnelManagedEntries(log: log) {
            case .listed(let entries):
                return (entries, "隧道", nil)
            case .failed(let reason):
                log("[管理页] 隧道读取失败：\(reason)；改走本机读取。")
                tunnelFailure = reason
            }
        }

        let escapes = onDeviceEscapes()
        if !escapes.isEmpty {
            var failure: String?
            for escape in escapes {
            do {
                let (container, items) = try await PosterBoardLocal.enumerateLocalStore(
                    escape: escape, log: log)
                let entries = items.map { item in
                    ManagedEntry(
                        id: "\(item.provider)/\(item.uuid)/\(item.generation)",
                        provider: item.provider,
                        uuid: item.uuid,
                        name: item.name,
                        packageName: item.packageName,
                        generation: item.generation,
                        containerPath: container)
                }
                return (entries, escape.channelName, nil)
            } catch {
                let message = error.localizedDescription
                failure = message.hasPrefix("这次没找到壁纸商店")
                    ? message : "\(escape.channelName)商店打不开：\(message)"
                log("[管理页] \(escape.channelName) 读取失败：\(message)；换下一条本机通道。")
            }
            }
            return ([], "本机", failure)
        }

        let kernelPremise = KernelDirectPremise.evaluate(version: WorseQueryEscape.processVersion)
        if kernelPremise.inBand && kernelPremise.chipCovered {
            guard let store = await kernelStore(log: log) else {
                return ([], "内核", "内核探针未通过，无法列出商店；请查看管理页日志中的具体失败原因。")
            }
            let items = KernelDirectWriter.enumerateStore(storePath: store.storePath, log: log)
            let entries = items.map { item in
                ManagedEntry(
                    id: "\(item.provider)/\(item.uuid)/\(item.generation)",
                    provider: item.provider,
                    uuid: item.uuid,
                    name: item.name,
                    packageName: item.packageName,
                    generation: item.generation,
                    containerPath: store.containerPath,
                    channel: item.channel)
            }
            return (entries, "内核", nil)
        }

        if let tunnelFailure {
            return ([], "隧道", tunnelFailure)
        }
        return ([], "", "需要配对文件、LocalDevVPN 和已连接的设备，或本机通道（本机直刷 / Hotd0g直刷）可用，才能列出商店里的壁纸。")
    }

    /// The tunnel route's outcome for `loadManagedEntries`: the store
    /// listed (possibly empty), or the reason it could not be read.
    private enum TunnelListResult {
        case listed([ManagedEntry])
        case failed(String)
    }

    /// Enumerate the store over the tunnel. A failure comes back as a
    /// reason, never a throw, so the caller can log it and fall
    /// through to the next route instead of dead-ending the page.
    private static func tunnelManagedEntries(
        log: @escaping @Sendable (String) -> Void
    ) async -> TunnelListResult {
        // Step logs ([管理页隧道], Grace, 2026-12-01): a tunnel read
        // that came back empty used to say only "未读到", with the
        // failing step swallowed. Each step now logs what it asked
        // and what came back, so the next log of this shape names
        // the step that returned nothing.
        var container = PosterBoardAirlift.cachedContainer
        if container.isEmpty {
            do {
                container = try await PosterBoardAirlift.resolveContainer(
                    pairingPath: AppPaths.pairingFile.path)
                log("[管理页隧道] 容器现读到：\(container)")
            } catch {
                log("[管理页隧道] 容器读取失败：\(error.localizedDescription)")
                container = ""
            }
        } else {
            log("[管理页隧道] 容器用缓存：\(container)")
        }
        guard !container.isEmpty else {
            return .failed("隧道容器未读到，无法列出商店。")
        }
        if !container.hasSuffix("/") { container += "/" }
        let availableGenerations: Set<Int>
        do {
            availableGenerations = Set(try await Airlift.posterStoreGenerations(
                pairingPath: AppPaths.pairingFile.path,
                containerPath: container))
        } catch {
            log("[管理页隧道] 结构版本读取失败：\(error.localizedDescription)")
            return .failed("隧道商店没读到：\(error.localizedDescription)")
        }
        guard !availableGenerations.isEmpty else {
            log("隧道商店根目录为空，没有可管理的描述符。")
            return .listed([])
        }
        log("隧道商店根目录：实际存在的结构版本 \(availableGenerations.sorted())。")

        var entries: [ManagedEntry] = []
        var seen = Set<String>()
        for generation in [61, 62, 63, 60, 64] where availableGenerations.contains(generation) {
            do {
                let items = try await Airlift.posterStoreList(
                    pairingPath: AppPaths.pairingFile.path,
                    containerPath: container,
                    structureVersion: generation)
                for item in items where PosterBoard.managedProviders.contains(item.extension) {
                    let key = "\(item.extension)/\(item.uuid)/\(generation)"
                    if seen.contains(key) { continue }
                    seen.insert(key)
                    entries.append(ManagedEntry(
                        id: key,
                        provider: item.extension,
                        uuid: item.uuid,
                        name: (item.name?.isEmpty == false) ? (item.name ?? item.uuid) : (item.packageName?.isEmpty == false ? item.packageName! : String(item.uuid.prefix(8))),
                        packageName: item.packageName ?? "",
                        generation: generation,
                        containerPath: container))
                }
                log("[管理页隧道] 结构版本 \(generation)：读到 \(items.count) 条。")
            } catch {
                log("[管理页隧道] 结构版本 \(generation) 的列表读取失败：\(error.localizedDescription)")
                continue
            }
        }
        log("[管理页隧道] 共列出 \(entries.count) 个描述符。")
        return .listed(entries)
    }

    /// Delete one managed entry through whichever route the premises allow.
    static func deleteManagedEntry(
        _ entry: ManagedEntry,
        tunnelReady: Bool,
        identityVersion: String,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> (confirmed: Bool, message: String, channelLabel: String) {
        // #308: same log-slice treatment as the receipt path — the
        // lines this deletion emits ride along into its record. An
        // entry with no receipt has no original pack to name; the
        // exporter declares that missing, as before.
        let collected = DeletionLog(forward: log)
        let log = collected.sink
        let tunnelAvailable = tunnelReady && !identityVersion.isEmpty
        let onDeviceList = onDeviceEscapes()

        if tunnelAvailable {
            let json = try await Airlift.posterStoreDelete(
                pairingPath: AppPaths.pairingFile.path,
                containerPath: entry.containerPath,
                structureVersion: entry.generation,
                descriptorIDs: ["\(entry.provider)/\(entry.uuid)"])
            var commitAudit = false
            var itemOK = false
            if let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                commitAudit = obj["commitAudit"] as? Bool ?? false
                if let results = obj["results"] as? [[String: Any]] {
                    itemOK = results.contains { ($0["uuid"] as? String) == entry.uuid && ($0["ok"] as? Bool ?? false) }
                }
            }
            let confirmed = itemOK && commitAudit
            if confirmed {
                ApplyHistory.record(mode: "删除壁纸 · \(entry.name)",
                                    success: true,
                                    ios: identityVersion,
                                    channel: "隧道",
                                    provider: entry.provider,
                                    verification: "隧道删除后复核：描述符已不在册",
                                    packName: entry.name,
                                    logSliceText: collected.text)
            } else {
                ApplyHistory.record(mode: "删除壁纸 · \(entry.name)",
                                    success: false,
                                    error: "已删除、未确认",
                                    ios: identityVersion,
                                    channel: "隧道",
                                    provider: entry.provider,
                                    verification: "已删除、未确认：提交复核不可用",
                                    packName: entry.name,
                                    logSliceText: collected.text)
            }
            let message = confirmed
                ? "已删除并核验不在册：\(entry.name) 的描述符已从设备商店移除。"
                : "已删除、未确认：商店的提交复核没有完成，下次对账再确认。不要把它当成已确认删除。"
            return (confirmed, message, "隧道")
        }

        if !onDeviceList.isEmpty {
            var deleted = false
            var lastError: Error?
            for escape in onDeviceList {
                do {
                    try await PosterBoardLocal.deleteManagedDescriptor(
                        provider: entry.provider, uuid: entry.uuid,
                        generation: entry.generation, escape: escape, log: log)
                    deleted = true
                    break
                } catch {
                    lastError = error
                    log("管理页删除：\(escape.channelName) 失败（\(error.localizedDescription)），换下一条本机通道")
                }
            }
            if !deleted, let lastError {
                throw lastError
            }
            // #161: no auto-open here any more. The management view prompts
            // first — keyed to how the wallpaper was flashed — and only acts
            // when the user taps.
            ApplyHistory.record(mode: "删除壁纸 · \(entry.name)",
                                success: true,
                                ios: WorseQueryEscape.processVersion,
                                channel: "本机",
                                provider: entry.provider,
                                verification: "本机删除后：目录已不在商店",
                                packName: entry.name,
                                logSliceText: collected.text)
            return (true, "已删除并在本机核验：\(entry.name) 的描述符已不在商店里。", "本机")
        }

        let kernelPremise = KernelDirectPremise.evaluate(version: WorseQueryEscape.processVersion)
        if kernelPremise.inBand && kernelPremise.chipCovered {
            guard let store = await kernelStore(log: log) else {
                throw DriftError("内核探针未通过，无法删除；请查看日志中的具体失败原因。")
            }
            try KernelDirectWriter.deleteDescriptor(
                storePath: store.storePath,
                provider: entry.provider,
                uuid: entry.uuid,
                generation: entry.generation,
                channel: entry.channel,
                log: log
            )
            let normalizedStorePath = store.storePath.hasSuffix("/")
                ? String(store.storePath.dropLast()) : store.storePath
            let path = normalizedStorePath
                + "/\(entry.generation)/Extensions/\(entry.provider)/\(entry.channel)/\(entry.uuid)"
            guard !FileManager.default.fileExists(atPath: path) else {
                throw DriftError("内核删除后仍能看到描述符目录，没有确认删除。")
            }
            ApplyHistory.record(mode: "删除壁纸 · \(entry.name)",
                                success: true,
                                ios: WorseQueryEscape.processVersion,
                                channel: "内核",
                                provider: entry.provider,
                                verification: "内核删除后：目录已不在商店",
                                packName: entry.name,
                                logSliceText: collected.text)
            return (true, "已删除并核验不在册：\(entry.name) 的描述符已从商店移除。", "内核")
        }

        throw DriftError("删不了：隧道、本机和内核三条路现在都走不通。")
    }

    /// Every management deletion lands in the apply history, with the pack,
    /// the channel and what was actually established.
    private static func record(_ receipt: PosterBoardLocalReceipt,
                               success: Bool,
                               verification: String,
                               logSlice: String? = nil) {
        // #186 red line (Grace, 2026-11-11): a record's system version is
        // always a real value — the tunnel-read device version when there
        // is one, this device's own version otherwise. Never empty:
        // "未知系统" must be impossible, the log package depends on it.
        let tunnelVersion = DeviceIdentityMonitor.shared.current.version
        let ios = (receipt.resolvedChannel == .local || receipt.resolvedChannel == .zeroDay
                   || receipt.resolvedChannel == .kernel)
            ? WorseQueryEscape.processVersion
            : (tunnelVersion.isEmpty ? WorseQueryEscape.processVersion : tunnelVersion)
        // #308: the record names the pack file the wallpaper came
        // from, so its export bundle can carry the original pack
        // like a flash record's does (the exporter still declares
        // it missing when the pack has left the library).
        ApplyHistory.record(mode: "删除壁纸 · \(receipt.pack)",
                            success: success,
                            error: success ? "" : verification,
                            ios: ios,
                            channel: receipt.resolvedChannel == .kernel ? "内核" : receipt.channelLabel,
                            provider: receipt.extensionID,
                            verification: verification,
                            packName: receipt.pack,
                            packFiles: [receipt.pack],
                            logSliceText: logSlice)
    }

    private struct StoreDeleteReply: Decodable {
        let deleted: Int
        let failed: Int
        let commitAudit: Bool
        let results: [StoreDeleteItem]

        struct StoreDeleteItem: Decodable {
            let `extension`: String
            let uuid: String
            let ok: Bool
        }
    }
}
