import SwiftUI

/// Manage the wallpapers currently in the PosterBoard store.
///
/// The list comes from the store itself, not from this app's receipts: every
/// in-scope descriptor (Collections / Mercury / Photos) is listed, no matter
/// which app wrote it. Deletion is routed by the premises available at delete
/// time, not by who wrote the descriptor.
struct PosterBoardManagerView: View {
    @EnvironmentObject private var session: DriftSession
    @EnvironmentObject private var identityMonitor: DeviceIdentityMonitor

    @State private var entries: [PosterBoardManagement.ManagedEntry] = []
    /// The receipt journal, for the #307 pack-name chip and the
    /// #306 by-channel deletion routing.
    @State private var receipts: [PosterBoardLocalReceipt] = []
    @State private var sourceLabel: String = ""
    @State private var loadError: String?
    @State private var loading = false
    /// 只读诊断进行中（2026-11-30 个案）：和读取分开，避免按钮互相挡。
    @State private var diagnosing = false
    @State private var repairing = false
    @State private var confirmRepair = false
    @State private var repairCount = 0
    @State private var cleaning = false
    @State private var confirmClean = false
    @State private var cleanCount = 0
    /// 商店自洽状态（登记/目录/失效/未登记），内核通道下显示在列表下面。
    @State private var healthLine: String?
    @State private var selected: Set<String> = []
    @State private var deleting = false
    @State private var exporting = false
    @State private var exportShare: ExportShare?
    @State private var pendingExportNotice: ManagerNotice?
    @State private var confirmDelete = false
    @State private var notice: ManagerNotice?
    @State private var showActivationPrompt = false
    @State private var activationKind: ActivationKind = .respring
    /// The last batch deleted at least one entry through the kernel
    /// channel (Grace, 2026-11-15): those take effect by closing
    /// PosterBoard, never by an automatic respring — a respring is
    /// the user's own manual step on Home if closing did not take.
    @State private var kernelBatch = false
    @State private var activationMessage = ""

    private var identity: DeviceIdentity { identityMonitor.current }

    private var localAvailable: Bool {
        WorseQueryEscape.isAvailable(
            deviceVersion: WorseQueryEscape.processVersion,
            buildVersion: WorseQueryEscape.processBuildVersion)
    }

    /// The kernel route, judged exactly as the store listing judges
    /// it: premise ready. This gate was missing when the kernel source
    /// was added to the page (#334) — on a 17/18
    /// device the label fell through to 不可用 and the delete button
    /// stayed disabled no matter what was selected (user report,
    /// 2026-11-15).
    private var kernelAvailable: Bool {
        KernelDirectPremise.evaluate(
            version: WorseQueryEscape.processVersion).ready
    }

    /// The Hotd0g route, judged exactly as the store listing judges
    /// it: in range on this device. This gate was missing when
    /// Hotd0g was added (2026-12-12) — on a device where it is the
    /// only route (iOS 27.3, no pairing), the label fell through to
    /// 不可用 and the delete button stayed disabled even though the
    /// page had just scanned the store through Hotd0g (user log,
    /// 2026-12-14). Same shape as the kernel gate above (#334).
    private var zeroDayAvailable: Bool {
        ZeroDayEscape.isSupportedOnThisDevice
    }

    private var routeLabel: String {
        if localAvailable { return "本机" }
        // Hotd0g is its own route, so it gets its own name: on a device where it
        // is the only one (27.3, no pairing) the chip used to say 本机, naming a
        // channel that was not the one doing the work.
        if zeroDayAvailable { return "Hotd0g" }
        if kernelAvailable { return "内核" }
        return "不可用"
    }

    /// On iOS 27.3 beta 2 and later this page is unavailable outright
    /// (Grace, 2026-11-21): the channels it reads through are fixed,
    /// only the restore route still writes, and the restore route
    /// carries no management surface. The one way left to delete a
    /// wallpaper there is switching the system language, which resets
    /// the whole store — the message says exactly that.
    ///
    /// Hotd0g直刷 (2026-12-12) reads and deletes the store on these
    /// systems too, so since then the block only stands where
    /// Hotd0g is out of range as well.
    private var restoreOnlyBlock: String? {
        guard PosterBoardManagement.restoreOnlySystem(
            version: identity.version, build: identity.buildVersion),
            !ZeroDayEscape.isSupportedOnThisDevice
        else { return nil }
        return "这台设备是 \(SystemVersionName.display(version: identity.version, build: identity.buildVersion))："
            + "能读壁纸商店的通道都已被系统修复，只剩恢复刷能刷入，而恢复刷不带管理功能，所以本机壁纸管理不可用。"
            + "如需删除壁纸，请切换系统语言——切换语言会重置整个壁纸库，所有壁纸（包括原有的）都会被清除。"
    }

    var body: some View {
        List {
            // Collection #276 (Grace, 2026-11-13): no explainer section
            // at the top any more — the page opens straight onto the
            // list. (The deletion route is still computed exactly as
            // before; it just isn't announced in a paragraph.)
            if let restoreOnlyBlock {
                Section {
                    Text(restoreOnlyBlock)
                        .foregroundStyle(.secondary)
                }
            } else if loading {
                Section { ProgressView() }
            } else if entries.isEmpty && loadError == nil {
                Section {
                    Text("商店里没有可管理的描述符。")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(entries) { entry in
                    row(entry)
                }
            }

            if let healthLine {
                Section {
                    Text(healthLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if restoreOnlyBlock == nil {
            Section {
                Button {
                    Task { await load() }
                } label: {
                    Label(loading ? "正在读取…" : "重新读取", systemImage: "arrow.clockwise")
                }
                .disabled(loading)
                Button {
                    Task { await runDiagnostic() }
                } label: {
                    Label(diagnosing ? "正在诊断…" : "诊断商店（只读）", systemImage: "stethoscope")
                }
                .disabled(diagnosing || loading)
                if PosterBoardManagement.storeToolsAvailable {
                    Button {
                        Task { await runRepair(dryRun: true) }
                    } label: {
                        Label(repairing ? "正在检查登记…" : "修复异常登记", systemImage: "bandage")
                    }
                    .disabled(repairing || loading)
                    Button {
                        Task { await runClean(dryRun: true) }
                    } label: {
                        Label(cleaning ? "正在检查失效登记…" : "清理失效登记",
                              systemImage: "rectangle.stack.badge.minus")
                    }
                    .disabled(cleaning || loading)
                }
                Button {
                    Task { await exportSelected() }
                } label: {
                    Label(exporting ? "正在导出…" : "导出选中的 \(selected.count) 项",
                          systemImage: "square.and.arrow.up")
                }
                .disabled(selected.isEmpty || exporting || deleting || routeLabel == "不可用")
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label(deleting ? "正在删除…" : "删除选中的 \(selected.count) 项",
                          systemImage: "trash")
                }
                .disabled(selected.isEmpty || deleting || exporting || routeLabel == "不可用")
                Text("允许勾选多条，但确认时会逐条列出。没有「全选清空」入口。删了当前正在使用的壁纸时，生效后系统会换回默认壁纸。导出后会弹出系统分享菜单，可分享出去，也可选「存储到文件」保存成 .tendies。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            }
        }
        // #280 (Grace, 2026-11-13): renamed — the page is 本机壁纸管理
        // now, and its entry lives on Home under the flash button.
        .navigationTitle("本机壁纸管理")
        .navigationBarTitleDisplayMode(.inline)
        // #304: the one flat page background, like every page.
        .scrollContentBackground(.hidden)
        .background { DriftBackground() }
        .task {
            AppLog.op("打开本机壁纸管理")
            await load()
        }
        .driftActionSheet(isPresented: $confirmDelete, title: "确认删除这些壁纸？",
                          message: selectedEntries.map { entry in
                            "· \(entry.name)（\(entry.provider) / \(entry.uuid)）"
                                + (receipt(for: entry).map { " · 来自导入的包：\($0.pack)" } ?? "")
                          }.joined(separator: "\n")
                            + "\n如果删的正是当前正在使用的壁纸，生效后系统会换回默认壁纸。",
                          actions: [
                            DriftSheetAction("删除", destructive: true) {
                                Task { await deleteSelected() }
                            },
                          ])
        .driftActionSheet(isPresented: $confirmRepair, title: "清理这些非法登记？",
                          message: "将删除 \(repairCount) 个非 UUID 标识在 poster / posterRoleMembership / "
                            + "posterAttributes 里的行。只动这些标识，正常壁纸一行不碰；"
                            + "删除在同一个事务里，失败会整体回滚。",
                          actions: [
                            DriftSheetAction("清理", destructive: true) {
                                Task { await runRepair(dryRun: false) }
                            },
                          ])
        .driftActionSheet(isPresented: $confirmClean, title: "清理这些失效登记？",
                          message: "将删除 \(cleanCount) 条「记录还在、文件已经不在」的壁纸登记，"
                            + "跨 poster / posterRoleMembership / posterAttributes 三张表。"
                            + "这些壁纸的文件本来就不存在，不会丢任何还在的壁纸；删除在同一事务里，失败整体回滚。",
                          actions: [
                            DriftSheetAction("清理", destructive: true) {
                                Task { await runClean(dryRun: false) }
                            },
                          ])
        .alert(item: $notice) { item in
            Alert(title: Text(item.title), message: Text(item.message),
                  dismissButton: .default(Text("知道了")))
        }
        .sheet(item: $exportShare, onDismiss: {
            if let pending = pendingExportNotice {
                notice = pending
                pendingExportNotice = nil
            }
        }) { item in
            FileShareSheet(urls: item.urls)
        }
        // #262 (Grace, 2026-11-12): same bottom-sheet UI as the
        // Settings deletion chain's「删除完成」ask — one look for the
        // same question everywhere. Wording and choices unchanged.
        .driftActionSheet(isPresented: $showActivationPrompt, title: "删除完成",
                          message: activationMessage + "\n\n" + activationKind.needText
                            + (kernelBatch && activationKind == .endPosterBoard
                                ? "\n如果上滑关掉后还没生效，可以去主页手动注销一次。"
                                : ""),
                          actions: [
                            DriftSheetAction(activationKind.actionTitle) {
                                runActivation()
                            },
                          ])
    }

    /// Execute the prompted activation immediately on tap (#161).
    private func runActivation() {
        switch activationKind {
        case .endPosterBoard:
            // The verified bring-to-front, same as the post-write flows
            // (Grace, 2026-12-03): the old fire-and-forget `open()` stopped
            // at the first launch path that merely accepted the request —
            // on her device SpringBoardServices accepts every time and
            // never switches, so the prompt claimed 已打开 while nothing
            // had moved.
            Task {
                let launch = await PosterBoardLaunch.bringToFront()
                notice = ManagerNotice(
                    title: launch.opened ? "已打开 PosterBoard" : "请手动打开",
                    message: launch.opened
                        ? "请在应用切换器里上滑结束 PosterBoard，然后检查锁定屏幕壁纸选择器，删掉的壁纸就没了。"
                        : "请打开锁定屏幕壁纸选择器来刷新 PosterBoard；如果删掉的壁纸还在，请在应用切换器里上滑结束 PosterBoard 后再看。",
                    offersRefresh: false)
            }
        case .respring:
            let triggered = session.respringUnderCover()
            notice = ManagerNotice(
                title: triggered ? "已触发注销" : "注销没触发成",
                message: triggered
                    ? "PosterBoard 重新启动后会读到删除结果。"
                    : "现在没有可用的窗口触发注销，请手动从系统里注销一次。",
                offersRefresh: false)
        }
    }

    private var selectedEntries: [PosterBoardManagement.ManagedEntry] {
        entries.filter { selected.contains($0.id) }
    }

    private func toggleSelection(_ entry: PosterBoardManagement.ManagedEntry) {
        if selected.contains(entry.id) { selected.remove(entry.id) }
        else { selected.insert(entry.id) }
    }

    @ViewBuilder
    private func row(_ entry: PosterBoardManagement.ManagedEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: selected.contains(entry.id)
                  ? "checkmark.square.fill" : "square")
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).font(.subheadline.weight(.medium))
                Text(entry.provider).font(.caption2).foregroundStyle(.secondary)
                Text("文件夹：\(entry.uuid)").font(.caption2).foregroundStyle(.secondary)
                if !entry.packageName.isEmpty {
                    Text("包名：\(entry.packageName)").font(.caption2).foregroundStyle(.secondary)
                }
                if let appearedAt = appearedTime(for: entry) {
                    Text("出现时间：\(Self.appearedDateFormatter.string(from: appearedAt))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                packChip(for: entry)
            }
            Spacer()
            // #288 (Grace, 2026-11-13): no category label here — the
            // page makes no judgement about who wrote a wallpaper.
            // The #275 labels that briefly sat at this edge are gone.
        }
        .padding(.vertical, 2)
        // Grace, 2026-11-17: the whole row selects, not just the
        // little checkbox at the front — a tap anywhere on the row
        // toggles it.
        .contentShape(Rectangle())
        .onTapGesture { toggleSelection(entry) }
    }

    private static let appearedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// Drift's receipt is the most exact time; entries written by other apps
    /// fall back to the descriptor directory's creation/modification date.
    private func appearedTime(for entry: PosterBoardManagement.ManagedEntry) -> Date? {
        if let receipt = receipt(for: entry) {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: receipt.date) { return date }
        }
        return entry.appearedAt
    }

    /// The receipt that proves Drift flashed this entry, if any
    /// (#307): matched on provider / folder / generation, the same
    /// key the activation prompt below has always used; the newest
    /// receipt wins when a descriptor was flashed more than once.
    /// This is not the #275/#288 judgement call — no origin is
    /// inferred from package names; an entry either matches the
    /// app's own write journal or it does not.
    private func receipt(for entry: PosterBoardManagement.ManagedEntry) -> PosterBoardLocalReceipt? {
        let key = "\(entry.provider)/\(entry.uuid)/\(entry.generation)"
        return receipts.last {
            "\($0.extensionID)/\($0.folderName)/\($0.generation)" == key
        }
    }

    /// The #307 chip: the file name of the pack this wallpaper was
    /// imported from, shown only on entries the journal proves are
    /// Drift's own.
    @ViewBuilder
    private func packChip(for entry: PosterBoardManagement.ManagedEntry) -> some View {
        if let receipt = receipt(for: entry) {
            Text("来自导入的包：\(receipt.pack)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.blue.opacity(0.12), in: Capsule())
                .padding(.top, 1)
        }
    }

    private func load() async {
        // Blocked outright on restore-only systems: no enumeration
        // is even attempted (the page shows the reason instead).
        if restoreOnlyBlock != nil {
            entries = []
            loadError = nil
            return
        }
        loading = true
        defer { loading = false }
        let result = await PosterBoardManagement.loadManagedEntries { line in
            DriftEngine.shared.log(line)
        }
        entries = result.entries
        receipts = PosterBoardLocalReceipts.load()
        sourceLabel = result.source
        healthLine = nil
        if result.source == "内核" {
            healthLine = await PosterBoardManagement.kernelHealth { line in
                DriftEngine.shared.log(line)
            }
        }
        loadError = result.reason
        if let reason = result.reason {
            if reason.hasPrefix("这次没找到壁纸商店") {
                session.presentError(reason, retry: { Task { await self.load() } })
            } else {
                session.errorText = reason
            }
        }
        selected = selected.intersection(Set(entries.map(\.id)))
    }

    /// 只读取证：商店树 + 布局 + 库内计数。不写文件、不改行。
    private func runDiagnostic() async {
        guard !diagnosing else { return }
        diagnosing = true
        defer { diagnosing = false }
        let outcome = await PosterBoardManagement.diagnoseKernelStore { line in
            DriftEngine.shared.log(line)
        }
        notice = ManagerNotice(title: outcome.title,
                               message: outcome.message,
                               offersRefresh: false)
    }

    /// 「修复异常登记」：先演练一次报数，确认后才真删。
    private func runRepair(dryRun: Bool) async {
        guard !repairing else { return }
        repairing = true
        defer { repairing = false }
        let outcome = await PosterBoardManagement.repairKernelStore(dryRun: dryRun) { line in
            DriftEngine.shared.log(line)
        }
        if dryRun, outcome.removed > 0 {
            repairCount = outcome.removed
            confirmRepair = true
            return
        }
        notice = ManagerNotice(title: outcome.title,
                               message: outcome.message,
                               offersRefresh: false)
    }

    /// 「清理失效登记」：记录还在、文件已经不在的那些；先演练报数，确认后才真删。
    private func runClean(dryRun: Bool) async {
        guard !cleaning else { return }
        cleaning = true
        defer { cleaning = false }
        let outcome = await PosterBoardManagement.cleanKernelOrphans(dryRun: dryRun) { line in
            DriftEngine.shared.log(line)
        }
        if dryRun, outcome.removed > 0 {
            cleanCount = outcome.removed
            confirmClean = true
            return
        }
        notice = ManagerNotice(title: outcome.title,
                               message: outcome.message,
                               offersRefresh: false)
    }

    /// Export the selected store entries as re-importable `.tendies` files.
    private func exportSelected() async {
        guard !selected.isEmpty, !exporting, !deleting else { return }
        exporting = true
        defer { exporting = false }
        let targets = selectedEntries
        do {
            let result = try await PosterBoardWallpaperExport.export(targets) { line in
                DriftEngine.shared.log(line)
            }
            if !result.skipped.isEmpty {
                pendingExportNotice = ManagerNotice(
                    title: "部分壁纸未导出",
                    message: result.skipped.joined(separator: "\n"),
                    offersRefresh: false)
            }
            exportShare = ExportShare(urls: result.files)
        } catch {
            notice = ManagerNotice(title: "导出没成功",
                                   message: error.localizedDescription,
                                   offersRefresh: false)
        }
    }

    private func deleteSelected() async {
        guard !selected.isEmpty, !deleting else { return }
        deleting = true
        defer { deleting = false }
        let targets = selectedEntries
        var messages: [String] = []
        var succeeded: [PosterBoardManagement.ManagedEntry] = []
        var kernelDeletedIDs: Set<PosterBoardManagement.ManagedEntry.ID> = []
        for entry in targets {
            do {
                if let receipt = receipt(for: entry) {
                    // The receipt supplies the pack name and journal entry;
                    // deletion itself tries every available channel rather
                    // than staying pinned to the channel that flashed it.
                    let outcome = try await PosterBoardManagement.delete(
                        receipt, channel: entry.channel) { line in
                        DriftEngine.shared.log(line)
                    }
                    if outcome.channel == .kernel {
                        kernelDeletedIDs.insert(entry.id)
                    }
                    messages.append(outcome.message)
                } else {
                    let outcome = try await PosterBoardManagement.deleteManagedEntry(
                        entry) { line in
                        DriftEngine.shared.log(line)
                    }
                    if outcome.channelLabel == "内核" {
                        kernelDeletedIDs.insert(entry.id)
                    }
                    messages.append(outcome.message)
                }
                succeeded.append(entry)
            } catch {
                session.errorText = error.localizedDescription
            }
        }
        selected.removeAll()
        await load()
        if !succeeded.isEmpty {
            // #161: prompt by how the deleted wallpapers were FLASHED (from
            // their receipts), not by the route the deletion took. Unknown
            // origin → respring (Grace's ruling); a mixed batch takes the
            // strongest action present.
            let freshReceipts = PosterBoardLocalReceipts.load()
            func flashedChannel(of entry: PosterBoardManagement.ManagedEntry)
                -> PosterBoardReceiptChannel? {
                let key = "\(entry.provider)/\(entry.uuid)/\(entry.generation)"
                return freshReceipts.last {
                    "\($0.extensionID)/\($0.folderName)/\($0.generation)" == key
                }?.resolvedChannel
            }
            let channels = succeeded.map { flashedChannel(of: $0) }
            if channels.contains(nil) {
                // At least one wallpaper was flashed by ANOTHER app:
                // there is no channel to key on, so choose by the
                // methods usable right now (Grace, 2026-11-11) — the
                // local channel usable → end PosterBoard; otherwise
                // respring. One exception (Grace, 2026-11-15): an
                // entry THIS deletion removed through the kernel
                // channel takes effect by closing PosterBoard, never
                // by an automatic respring.
                let nilDeletedViaKernel = succeeded.contains {
                    flashedChannel(of: $0) == nil
                        && kernelDeletedIDs.contains($0.id)
                }
                if nilDeletedViaKernel {
                    activationKind = .endPosterBoard
                } else {
                    activationKind = PosterBoardManagement.onDeviceEscape() != nil
                        ? .endPosterBoard : .respring
                }
            } else {
                activationKind = .endPosterBoard
            }
            // Remember the batch went through the kernel, for the
            // completion sheet's pointer at Home's manual respring
            // (Grace, 2026-11-15).
            kernelBatch = !kernelDeletedIDs.isEmpty
            activationMessage = messages.joined(separator: "\n\n")
            showActivationPrompt = true
        }
    }
}

/// How a finished deletion takes effect, and the one tap that does it
/// (#161). Shared by the management page and Settings' record deletion.
enum ActivationKind {
    case endPosterBoard, respring
    var needText: String {
        switch self {
        case .endPosterBoard: return "要让删除生效，请打开 PosterBoard，再从应用切换器把它上滑关掉。"
        case .respring: return "要让删除生效，需要注销一次。"
        }
    }
    var actionTitle: String {
        switch self {
        case .endPosterBoard: return "打开 PosterBoard"
        case .respring: return "立即注销"
        }
    }
}

private struct ExportShare: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct ManagerNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let offersRefresh: Bool
}
