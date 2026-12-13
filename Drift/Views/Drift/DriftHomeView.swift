import SwiftUI
import UniformTypeIdentifiers

/// The wallpaper page: connection state, the delivery-mode judgement,
/// imported packs with previews, the apply run, and the activation card.
struct DriftHomeView: View {
    @EnvironmentObject private var session: DriftSession
    @ObservedObject private var updateChecker = AppUpdateChecker.shared
    @EnvironmentObject private var identityMonitor: DeviceIdentityMonitor
    @ObservedObject private var tunnelMonitor = TunnelMonitor.shared
    @Binding var selection: PosterBoardSelection

    /// The mode menu's pick, held in `@AppStorage` so a tap publishes a
    /// change the judgement card re-renders from immediately. The same key
    /// backs `DriftJudge.manualPick`, which stays for non-view readers.
    @AppStorage(DriftJudge.manualKey) private var manualPickRaw: String?
    @State private var imports: [PosterBoardTendie] = PosterBoardImports.load()
    @State private var importingPairing = false
    @State private var statusLine: String?
    @State private var confirmRespring = false
    /// The restore flash's pre-start confirmation (Grace,
    /// 2026-11-22): shown at the flash tap whenever the judged
    /// mode is the restore route, before anything is pulled.
    @State private var confirmRestoreFlash = false
    /// #337 (Grace, 2026-11-16): the signature notice's entry
    /// window state — see `openEntryWindow()`.
    @State private var signatureNotice = false
    @State private var signatureNoticeDone = false
    @State private var entryWindowOpen = false
    @State private var entryWindowGeneration = 0
    @State private var didFirstAppear = false
    /// Hotd0g直刷's probe runs when the row is picked, so the row can say
    /// 探测中 while it does. The verdict itself lives in `ZeroDayEscape`.
    @State private var zeroDayProbing = false
    /// Bumped when a probe finishes anywhere (launch, selection, run) so this
    /// view re-evaluates the judgement and the row shows the new verdict.
    @State private var zeroDayProbeRevision = 0
    @Environment(\.scenePhase) private var scenePhase

    private var identity: DeviceIdentity { identityMonitor.current }
    /// The user's method pick (2.0.0: a method, never a channel).
    private var manualPick: DriftMethodPick {
        // The stored pick stands as-is: the kernel row is always shown
        // and selectable; the judge reports compatibility directly.
        DriftMethodPick.fromStored(manualPickRaw)
    }
    /// The local channel's premise: the app's own system only. It never
    /// looks at the device read, pairing or the tunnel.
    private var localVersion: String { WorseQueryEscape.processVersion }
    private var localBuild: String { WorseQueryEscape.processBuildVersion }
    private var localReady: Bool {
        WorseQueryEscape.isAvailable(deviceVersion: localVersion, buildVersion: localBuild)
    }
    private var tunnelReady: Bool { tunnelMonitor.status == .ready }
    /// This page's apply scope (Grace, 2026-11-21): the wallpaper page's
    /// flash carries the checked packs and nothing else — a video left
    /// selected on the video page is NOT this run's business, exactly as
    /// the video page's own apply already carries the video alone. The
    /// two pages share one selection value (and one method pick — the
    /// judgement below still reads the same `manualPick` the video page
    /// reads), so the scoping happens here, at the apply funnel, by
    /// clearing the other page's half out of the copy a run is judged
    /// and executed on. The field evidence: a `.tendies` file sitting in
    /// the video slot (restored into the shared selection at launch)
    /// rode two restore dry runs on 2026-11-21 and killed both at the
    /// compile's video step, nine minutes into each pull, before the
    /// packs the run was actually for were ever reached.
    private var packsSelection: PosterBoardSelection {
        var scoped = selection
        scoped.video = nil
        scoped.thumbnail = nil
        return scoped
    }
    private var judgement: DriftModeJudgement {
        DriftJudge.judge(identity: identity, selection: packsSelection, pick: manualPick,
                         tunnelReady: tunnelReady)
    }
    /// The auto row always reports where 自动选择 itself would land,
    /// judged as auto even while another method is manually picked —
    /// the manual judgement's mode is the manual pick, and showing it
    /// on the auto row read as a green arrow to an unavailable
    /// channel (Grace, 2026-12-13).
    private var autoJudgement: DriftModeJudgement {
        DriftJudge.judge(identity: identity, selection: packsSelection, pick: .auto,
                         tunnelReady: tunnelReady)
    }
    /// The method rows to draw: every pick, always — 内核直刷
    /// included. Its availability is determined by system and model
    /// compatibility.
    private var visiblePicks: [DriftMethodPick] {
        DriftMethodPick.allCases
    }
    private var selectedDescriptors: Int { selection.tendies.reduce(0) { $0 + $1.descriptorCount } }
    private var overLimit: Bool { selectedDescriptors > PosterBoardImports.descriptorLimit }
    private var canApply: Bool {
        // Kernel Direct writes selected descriptor packs directly into
        // PosterBoard's container; it requires no pairing or tunnel.
        // The button is available only when the system and model qualify.
        if manualPick == .kernel {
            // #343: no `selection.video == nil` condition — the run
            // clips the video out (see runApply), so a leftover on
            // the video page must not disable this page's button.
            return kernelPremiseReady && !selection.tendies.isEmpty && !overLimit
                && !selection.fullReset
                && selection.resetModes.isEmpty && !session.running
        }
        // The in-process route is the one path that does not need a pairing
        // record; every other mode still does.
        return (session.paired || judgement.mode.isOnDevice)
            && !selection.tendies.isEmpty && !overLimit && !session.running
    }
    /// The kernel channel's system-version and model compatibility.
    private var kernelReady: Bool {
        kernelPremiseReady
    }

    /// Supported-or-not, device only: both the iOS 17 / 18 version band
    /// and the model's presence in the offset table must match.
    private var kernelPremiseReady: Bool {
        KernelDirectPremise.evaluate(version: localVersion).ready
    }

    /// The generations the kernel method belongs to (iOS 17 / 18),
    /// whether or not this system sits inside its band (#338).
    private var isKernelGeneration: Bool {
        let major = Int(localVersion.split(separator: ".").first ?? "") ?? 0
        return major == 17 || major == 18
    }

    /// #337's three conditions at once: the local channel is
    /// blocked by the signature alone (system in range, no usable
    /// storage area in the signature) and neither tunnel channel
    /// is available either — the user has no working route, and
    /// the signature is the one thing standing in the way.
    private var signatureNoticeApplies: Bool {
        InstallEnvironment.blockedBySignatureOnly(version: localVersion, build: localBuild)
            && !judgement.options.contains {
                ($0.mode == .direct || $0.mode == .airlift) && $0.available
            }
    }

    /// The header card's lead verdict follows the selected method in
    /// real time (Grace, 2026-12-12): pick a method below and the card
    /// says that method's name and live verdict instead of a fixed
    /// local/kernel one. Auto shows the channel the judge landed on.
    /// Availability mirrors `methodRow` exactly, so the card and the
    /// row can never disagree.
    private var headerStatus: (pick: DriftMethodPick, pill: String,
                               available: Bool, subtitle: String) {
        let judged = judgement
        let system = SystemVersionName.display(version: localVersion, build: localBuild)
        let pick: DriftMethodPick
        if manualPick == .auto {
            if judged.isBlocked {
                return (.auto, "没有可用的刷入方式", false,
                        judged.blockedReason ?? judged.reason)
            }
            pick = judged.useKernel ? .kernel
                : DriftMethodPick.allCases.first { $0.channel == judged.mode } ?? .auto
        } else {
            pick = manualPick
        }
        switch pick {
        case .kernel:
            let eval = KernelDirectPremise.evaluate(version: localVersion)
            return eval.ready
                ? (.kernel, "内核直刷可用", true,
                   "内核直刷可用（本机 \(system)）：选择壁纸包后直接写入 PosterBoard 容器。")
                : (.kernel, "内核直刷不支持", false, eval.reason)
        case .restore:
            return judged.restoreAvailable
                ? (.restore, "恢复刷可用", true,
                   "恢复刷可用：通过恢复方式刷入壁纸，需要配对、隧道和 LocalDevVPN。")
                : (.restore, "恢复刷不可用", false, judged.restoreReason)
        case .zeroDay:
            if zeroDayProbing || ZeroDayEscape.isProbing {
                return (.zeroDay, "Hotd0g直刷探测中", false,
                        "正在探测 Hotd0g直刷通道…")
            }
            let option = judged.options.first { $0.mode == .zeroDay }
            if option?.available ?? false {
                return (.zeroDay, "Hotd0g直刷可用", true,
                        "Hotd0g直刷可用（本机 \(system)）：现在就能刷，不用配对，也不用开隧道，不需要 App Group。")
            }
            return (.zeroDay, "Hotd0g直刷不可用", false, option?.reason ?? "")
        case .local:
            return localReady
                ? (.local, "本机直刷可用", true,
                   "本机直刷可用（本机 \(system)）：现在就能刷，不用配对，也不用开隧道。")
                : (.local, "本机直刷不可用", false,
                   InstallEnvironment.localReason(version: localVersion, build: localBuild))
        case .noRespring, .respring:
            let option = judged.options.first { $0.mode == pick.channel }
            if option?.available ?? false {
                return (pick, "\(pick.label)可用", true,
                        pick == .noRespring
                            ? "免注销直刷可用：隧道已连通，刷完即生效，无需注销。"
                            : "注销直刷可用：隧道已连通，刷完注销后生效。")
            }
            return (pick, "\(pick.label)不可用", false, option?.reason ?? "")
        case .auto:
            return (.auto, "自动选择", false, judged.reason)
        }
    }

    /// #337 (Grace, 2026-11-16): every entry into the app opens a
    /// short window in which the signature notice may present
    /// once. The window gives the verdicts (device read, tunnel
    /// state) a moment to settle before anything is concluded
    /// from them, and it closes soon after entry, so a tunnel
    /// dropping mid-session never pops the notice later.
    private func openEntryWindow() {
        signatureNoticeDone = false
        entryWindowOpen = true
        entryWindowGeneration += 1
        let generation = entryWindowGeneration
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if generation == entryWindowGeneration {
                presentSignatureNoticeIfNeeded()
            }
            try? await Task.sleep(nanoseconds: 8_500_000_000)
            if generation == entryWindowGeneration {
                entryWindowOpen = false
            }
        }
    }

    private func presentSignatureNoticeIfNeeded() {
        guard entryWindowOpen, !signatureNoticeDone, !signatureNotice,
              !session.running, !session.flashCover,
              signatureNoticeApplies else { return }
        signatureNoticeDone = true
        signatureNotice = true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                DriftBackground()
                ScrollView {
                    VStack(spacing: 14) {
                        // #340 (Grace, 2026-11-16): a nightly package says
                        // so beside the app name. The name stays in the
                        // large title's place at the same size — this row
                        // is drawn where the system large title sits, with
                        // an orange 「预发行版」 to its right; the name
                        // itself never moves. Release builds keep the
                        // system large title and never show this row.
                        if AppVersion.channel != .release {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("Drift")
                                    .font(.largeTitle)
                                    .fontWeight(.bold)
                                Text("预发行版")
                                    .font(.headline)
                                    .foregroundStyle(.orange)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        // No implicit animation on these two cards
                        // (Grace, 2026-12-12 field video): switching
                        // method cross-faded the header pill and its
                        // sentence, old and new text overlapping for a
                        // frame — a visible flicker at the card's top
                        // left. Content swaps instantly instead.
                        headerCard
                            .transaction { $0.animation = nil }
                        tutorialEntryCard
                        if updateChecker.updateAvailable, let latest = updateChecker.latest {
                            updateHintCard(latest)
                        }
                        judgeCard
                            .transaction { $0.animation = nil }
                        actionFrame
                        activationCard
                        // Collection #289 (Grace, 2026-11-13): no log
                        // card on this page any more — the log is still
                        // recorded in full (#272) and still lives in
                        // Settings; it just isn't displayed here.
                    }
                    .padding(16)
                    .driftPageWidth()
                    // The pick lives in @AppStorage: writing it
                    // publishes back through UserDefaults on a later
                    // runloop turn, outside any transaction the tap
                    // set — so the switch animated anyway (builds 11
                    // and 12 field videos). Disabling animation for
                    // these two values at the page level is what
                    // actually holds (Grace, 2026-12-12).
                    .animation(nil, value: manualPickRaw)
                    .animation(nil, value: zeroDayProbeRevision)
                    .animation(nil, value: zeroDayProbing)
                    .transaction { $0.animation = nil }
                }
            }
            .navigationTitle(AppVersion.channel == .release ? "Drift" : "")
            .navigationBarTitleDisplayMode(AppVersion.channel == .release ? .large : .inline)
            // Collection #223 (Grace, 2026-11-12): no toolbar pairing
            // shortcut — it duplicated the status card's full-width
            // 「导入配对文件」button directly below it.
            // UIKit pickers, not SwiftUI `fileImporter` — see
            // `DocumentPicker` for the tap-swallowing failure that moved
            // these. A pick or a cancel always lands back here. (The
            // wallpaper-pack picker lives on the pack list page now,
            // #266 — this page keeps only the pairing one.)
            .sheet(isPresented: $importingPairing) {
                DocumentPicker(contentTypes: PairingRecord.types) { urls in
                    importingPairing = false
                    handlePairingPick(urls)
                } onCancel: {
                    importingPairing = false
                }
            }
            .driftActionSheet(isPresented: $signatureNotice,
                              title: "本机直刷不可用",
                              message: InstallEnvironment.noUsableGroupReason,
                              actions: [DriftSheetAction("知道了") {}])
            .onAppear {
                AppLog.op("打开壁纸页")
                if !didFirstAppear {
                    didFirstAppear = true
                    openEntryWindow()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { openEntryWindow() }
            }
            .onChange(of: signatureNoticeApplies) { _, _ in
                presentSignatureNoticeIfNeeded()
            }
        }
        // A probe can finish without this view asking for it — the launch probe,
        // or the one a run does — so the row follows the notification instead of
        // holding the verdict from the last time it was drawn.
        .onReceive(NotificationCenter.default.publisher(
            for: ZeroDayEscape.probeDidFinishNotification)) { _ in
            zeroDayProbeRevision &+= 1
        }
    }

    // MARK: - Cards

    /// The tutorial entry (collection #230, Grace 2026-11-12): in the gap
    /// between the status card and the method card, nowhere else — the
    /// setup wizard is unchanged and Settings carries no tutorial entry
    /// (#239).
    private var tutorialEntryCard: some View {
        NavigationLink {
            DriftTutorialView(states: DriftTutorialStates.current(
                identity: identity, tunnelReady: tunnelReady))
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "book.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.accentColor,
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                // Grace (2026-11-12, on 3.0.11): no small print under
                // the tutorial entry — the title alone.
                Text("使用教程").font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold)).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .driftCard()
        }
        .buttonStyle(.plain)
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The premises are listed per route, not as one global gate: the
            // in-process route only needs the app's own version and a granted
            // App Group, so pairing and the tunnel must not sit in front of it.
            DriftFlowLayout {
                // The lead pill follows the selected method (Grace,
                // 2026-12-12); on iOS 17 / 18 the kernel verdict also
                // rides along when another method leads.
                let status = headerStatus
                DriftPill(text: status.pill,
                          tint: status.available ? .green : .orange)
                if status.pick != .kernel, isKernelGeneration, !kernelReady {
                    DriftPill(text: "内核直刷不可用", tint: .orange)
                }
                DriftPill(text: "本机 \(SystemVersionName.display(version: localVersion, build: localBuild))")
            }
            Text(headerStatus.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(.identity)
                // Reserve the height (Grace, 2026-12-12): before the
                // header followed the pick it never changed on a
                // switch and nothing moved; now the sentence length
                // varies per method and the card resizing is what
                // reads as animation. Fixed two lines, no resize.
                .lineLimit(2, reservesSpace: true)
            if headerStatus.pick != .local, !localReady, !kernelReady {
                Text(InstallEnvironment.localReason(version: localVersion,
                                                    build: localBuild))
                    .font(.caption).foregroundStyle(.secondary)
            }
            DriftFlowLayout { tunnelPills }
            if !session.paired {
                Button { importingPairing = true } label: {
                    Label("导入配对文件（只走两条隧道通道时才需要）", systemImage: "link.badge.plus")
                }
                .driftGlassButton()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    @ViewBuilder
    private var tunnelPills: some View {
        DriftPill(text: "走隧道通道需要", tint: .secondary)
        DriftPill(text: session.paired ? "已配对" : "未配对",
                  tint: session.paired ? .green : .orange)
        DriftPill(text: tunnelMonitor.status == .ready ? "隧道已连通"
                  : tunnelMonitor.status == .interfaceUp ? "隧道等待对端"
                  : "隧道未连接",
                  tint: tunnelMonitor.status == .ready ? .green : .orange)
        if identity.version.isEmpty {
            DriftPill(text: "隧道设备信息未读到", tint: .orange)
        } else {
            DriftPill(text: "设备 \(SystemVersionName.display(version: identity.version, build: identity.buildVersion))")
        }
    }

    private var judgeCard: some View {
        let judged = judgement
        return VStack(alignment: .leading, spacing: 10) {
            Text("刷入方式").font(.subheadline.weight(.semibold))
            VStack(spacing: 0) {
                ForEach(visiblePicks) { pick in
                    methodRow(pick, judged)
                    if pick != visiblePicks.last {
                        Divider().padding(.leading, 34)
                    }
                }
            }
            Text(judged.reason)
                .font(.subheadline).foregroundStyle(.secondary)
            if !judged.expectedEffect.isEmpty && !judged.isBlocked {
                Label("预计生效：\(judged.expectedEffect)", systemImage: "sparkles")
                    .font(.caption).foregroundStyle(.secondary)
            } else if judged.isBlocked, let blocked = judged.blockedReason {
                Text(blocked).font(.caption).foregroundStyle(.orange)
            }
            // (The sealed restore row that collection #329 kept here
            // is long gone: 恢复刷 sits in the method list below as a
            // regular method since it opened on 2026-11-22.)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    /// Probe Hotd0g直刷 because it was just picked.
    ///
    /// The probe blocks on XPC round trips, so it runs off the main thread; the
    /// row shows 探测中 until it returns and then the measured verdict, because
    /// `ZeroDayEscape.lastReport` changed under it.
    private func startZeroDayProbe() {
        guard ZeroDayEscape.isSupportedOnThisDevice, !zeroDayProbing else { return }
        zeroDayProbing = true
        Task {
            await ZeroDayEscape.probeOnSelection { line in AppLog.write(line) }
            zeroDayProbing = false
        }
    }

    /// One of the method rows: a radio, the fixed name and its one-line
    /// description, and the channel's live status on the right.
    private func methodRow(_ pick: DriftMethodPick, _ judged: DriftModeJudgement) -> some View {
        let selected = manualPick == pick
        let option = pick.channel.flatMap { channel in
            judged.options.first { $0.mode == channel }
        }
        // The kernel pick has no channel row in the judgement; its
        // availability is its own premise, judged on this device.
        let kernelEval = pick == .kernel
            ? KernelDirectPremise.evaluate(version: localVersion) : nil
        // The kernel row's 可用 is determined only by system and model.
        let available = pick == .auto ? !autoJudgement.isBlocked
            : (kernelEval?.ready ?? (option?.available ?? false))
        // Sealed (collection #142): the version is in range but this
        // install's signing grants no usable App Group — the row stays
        // visible like the sealed restore entry, but it cannot be picked;
        // tapping it only explains why.
        let sealed = pick != .auto && (option?.sealed ?? false)
        // Hotd0g直刷 is the one channel whose verdict is measured rather than
        // inferred: until the user picks it (or a run probes) there is nothing
        // to report, and saying 可用 would be a guess. It reads 选中后探测, then
        // 探测中 while the probe runs, then the measured answer.
        let zeroDayUntested = pick == .zeroDay && ZeroDayEscape.lastReport == nil
            && !ZeroDayEscape.isProbing
        let zeroDayBusy = pick == .zeroDay && (zeroDayProbing || ZeroDayEscape.isProbing)
        let status: String
        if pick == .auto {
            status = autoJudgement.isBlocked ? "不可用"
                : (autoJudgement.useKernel ? "→ 内核直刷" : "→ \(autoJudgement.mode.shortTitle)")
        } else if sealed {
            status = "不可选"
        } else if pick == .kernel {
            status = available ? "可用" : "不支持"
        } else if pick == .restore {
            // The restore pick's status follows the same judged
            // premise as its colour below (restoreAvailable): the
            // route opened as a regular feature on 2026-11-22, so a
            // device whose premises are ready honestly reads 可用 —
            // the sealed-era hardcoded 不可用 read green-不可用 on
            // exactly those devices (Grace's field report, 2026-11-22).
            status = judged.restoreAvailable ? "可用" : "不可用"
        } else if zeroDayBusy {
            status = "探测中…"
        } else if zeroDayUntested {
            status = "选中后探测"
        } else {
            status = available ? "可用" : "不可用"
        }
        // The status text and its colour must come from the same
        // judgement (Grace, build 4 field report 2026-11-21: the
        // restore row read 可用 in the secondary grey). The restore
        // pick has no row in `judged.options`, so the generic
        // `available` is permanently false for it; its colour follows
        // `judged.restoreAvailable`, the same value its text follows.
        let statusAvailable = pick == .restore ? judged.restoreAvailable
            : (zeroDayBusy || zeroDayUntested ? false : available)
        return Button {
            if sealed {
                session.noticeTitle = "本机直刷不可选"
                session.noticeText = option?.reason
                return
            }
            // No animation transaction on the pick change (Grace,
            // 2026-12-12): the default cross-fade ghosted the header
            // card's text on every switch, and a .transaction(nil)
            // on the cards alone did not stop it (build 11 field
            // video) — the change itself must not animate.
            withTransaction(Transaction(animation: nil)) {
                manualPickRaw = pick == .auto ? nil : pick.rawValue
            }
            statusLine = nil
            if pick == .zeroDay {
                // The channel's premise is a probe, and this is the moment the
                // user asks about it — not launch, where a dead chain would cost
                // XPC waits on every cold start.
                startZeroDayProbe()
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: sealed ? "lock.fill"
                        : (selected ? "largecircle.fill.circle" : "circle"))
                    .font(.title3)
                    .foregroundStyle(selected && !sealed ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(pick.label).font(.subheadline.weight(.medium))
                        // Restore carries an 实验 tag (Grace,
                        // 2026-11-23): it works, but it is the young
                        // route — the tag says so at a glance, in the
                        // same small-pill shape the other tags use.
                        // Hotd0g直刷 carries the same tag (Grace,
                        // 2026-12-12): a public hotd0g, gone with a
                        // system update.
                        if pick == .restore || pick == .zeroDay {
                            Text("实验")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.orange.opacity(0.15),
                                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(pick.subtitle)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if pick != .auto, let option, !option.available {
                        Text(option.reason)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // The restore pick has no option row, so the
                    // block above never fires for it; its why rides
                    // on the judgement itself and shows in the same
                    // place, in the same words (Grace, 2026-11-23:
                    // 恢复刷下面也要有这一行).
                    if pick == .restore, !judged.restoreAvailable,
                       !judged.restoreReason.isEmpty {
                        Text(judged.restoreReason)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let kernelEval, !kernelEval.ready {
                        Text(kernelEval.reason)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                Text(status)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(statusAvailable ? Color.green : Color.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Collection #266 (Grace, 2026-11-13): the whole packs section is
    /// one long blue bar, like the flash button — blue, white, centred,
    /// no count, no chevron (her explicit word on both). Tapping it
    /// opens the pack list page, where the packs now live (#268).
    private var packsBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink {
                PackListView(imports: $imports, selection: $selection)
            } label: {
                homeBarLabel(icon: "photo.on.rectangle.angled", title: "壁纸包")
            }
            .buttonStyle(.plain)
            if imports.isEmpty {
                Text("还没有导入壁纸包。点上面的「壁纸包」进去导入。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !selection.tendies.isEmpty {
                Text("已选 \(selection.tendies.count) 个包，共 \(selectedDescriptors) 张（一次最多 \(PosterBoardImports.descriptorLimit) 张）")
                    .font(.caption)
                    .foregroundStyle(overLimit ? .red : .secondary)
            }
        }
    }

    /// Collection #280 (Grace, 2026-11-13): the store manager's entry
    /// moved here from Settings — same blue bar as the packs bar,
    /// directly under the flash button, and the page itself is renamed
    /// 本机壁纸管理.
    private var managerBar: some View {
        NavigationLink {
            PosterBoardManagerView()
        } label: {
            homeBarLabel(icon: "square.stack.3d.up", title: "本机壁纸管理")
        }
        .buttonStyle(.plain)
    }

    /// The shared shape of Home's long bars (#266/#280): the
    /// usable-state blue, white centred content, no chevron. A flat
    /// fill again since the glass-unification round (2026-11-13) —
    /// the tinted liquid glass of #286 is gone.
    ///
    /// Collection #326 (Grace, 2026-11-14): all four of Home's bars
    /// — these two navigation bars and the two action buttons below
    /// (`homeBarButton`) — share this one fixed height, so the set
    /// reads as one size. The buttons used to be
    /// `NativePrimaryButton`, whose shared style pads less, and the
    /// refresh card insets more than the action frame, so no two of
    /// the four matched.
    private func homeBarLabel(icon: String, title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
        }
        .font(.headline)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .frame(height: 50)
        .driftGlassCapsule(tint: .accentColor)
    }

    /// One of Home's long bars as a button (#326): the same 50pt
    /// bar `homeBarLabel` draws, with the running spinner and the
    /// disabled dimming the shared primary button used to give it.
    private func homeBarButton(icon: String, title: String,
                               running: Bool = false, disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if running {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
            }
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .driftGlassCapsule(tint: .accentColor)
            .opacity(disabled || running ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled || running)
    }

    /// Collection #286 (Grace, 2026-11-13): the packs bar, the flash
    /// section and the manager bar live inside ONE frame, all three
    /// the same width. Before, the two bars ran full-bleed while the
    /// flash section sat inside its own card, so the three read as
    /// mismatched lengths (her screenshot: both blue bars poking out
    /// past the card's edges). Inside one padded frame the equal
    /// width is structural. The frame's surface is the cards' own
    /// material and the bars inside are flat fills since the
    /// glass-unification round (#302, render ②, 2026-11-13).
    private var actionFrame: some View {
        VStack(spacing: 12) {
            packsBar
            applySection
            managerBar
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .driftGlassSlab()
    }

    /// The flash controls, without a card of their own since #286 —
    /// the action frame is the surface now.
    private var applySection: some View {
        VStack(spacing: 10) {
            homeBarButton(icon: "paintbrush.pointed",
                          title: session.running ? "刷入中…" : "刷入",
                          running: session.running,
                          disabled: !canApply) {
                runApply()
            }
            if session.running {
                Button("取消") { session.cancelRun() }
                    .driftGlassButton()
            }
            if let statusLine {
                Text(statusLine).font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A written wallpaper that is not visible yet is not a failed run:
            // the user decides whether to respring. Drift never does it itself.
            if session.lastEffect?.needsManualRespring == true {
                Button {
                    Task {
                        let triggered = await MainActor.run { NeoSpring.trigger() }
                        statusLine = triggered
                            ? "已触发注销；PosterBoard 重新启动后会读到新壁纸。"
                            : "现在没有可用的窗口触发注销，请手动从系统里注销一次。"
                    }
                } label: {
                    Label("手动注销", systemImage: "arrow.clockwise.circle")
                }
                .driftGlassButton()
            }
            if manualPick == .kernel || judgement.useKernel {
                NativeNote("内核直刷写完会打开 PosterBoard，上滑关掉它就能生效，也可以用下面的「注销」。")
            } else if judgement.mode.isOnDevice {
                NativeNote(judgement.mode == .zeroDay
                    ? "Hotd0g直刷不用配对文件、不用开隧道，也不挑签名。刷完打开 PosterBoard，再从应用切换器上滑关掉，它重开后壁纸就生效。"
                    : "本机直刷不用配对文件、不用开隧道。刷完打开 PosterBoard，再从应用切换器上滑关掉，它重开后壁纸就生效。")
            } else if !session.paired {
                NativeNote("隧道通道要先导入配对文件，本机直刷不用。iOS 26.0–26.6.1 不挑签名、不用组；其他版本需要带能用的组。")
            } else if selection.tendies.isEmpty && !imports.isEmpty {
                NativeNote("在上面的列表里点圆圈勾选要刷的包。")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Refresh & Apply: the two ways to make a written wallpaper take
    /// effect when it has not appeared yet. The light one is gated on the
    /// local channel's premise (the same `localReady` the header card
    /// shows); the heavy one is the manual respring, confirmed first and
    /// unavailable while a run is going.
    private var activationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("刷新与生效").font(.subheadline.weight(.semibold))
            Text("刷完壁纸还没生效时用这里。")
                .font(.subheadline).foregroundStyle(.secondary)
            // The same width as the three bars in the action frame
            // above (#326): this card insets its content by 16 where
            // the frame insets 12, so the bar pulls out by the
            // difference and all four line up.
            homeBarButton(icon: "arrow.triangle.2.circlepath",
                          title: "结束 PosterBoard",
                          disabled: !(localReady || ((manualPick == .kernel || judgement.useKernel) && kernelReady))) {
                openPosterBoard()
            }
            .padding(.horizontal, -4)
            if !localReady && !((manualPick == .kernel || judgement.useKernel) && kernelReady) {
                Text(InstallEnvironment.localReason(version: localVersion,
                                                    build: localBuild))
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Collection #327 (Grace, 2026-11-14): no capsule —
            // just the icon and the word, centred, and only that
            // cluster takes taps (the centring spacers sit outside
            // the button). The confirmation sheet is unchanged.
            HStack {
                Spacer()
                Button {
                    confirmRespring = true
                } label: {
                    Label("注销", systemImage: "arrow.clockwise.circle")
                        .font(.headline)
                }
                .buttonStyle(.plain)
                .disabled(session.running)
                Spacer()
            }
            .driftActionSheet(isPresented: $confirmRespring, title: "确认注销？",
                              message: "将立即注销，界面会重启一遍，壁纸在重启后生效。",
                              actions: [
                                DriftSheetAction("立即注销", destructive: true) { respringNow() },
                              ])
            .driftActionSheet(isPresented: $confirmRestoreFlash,
                              title: DriftRestoreGate.confirmationTitle,
                              message: DriftRestoreGate.confirmationMessage,
                              actions: [
                                DriftSheetAction("确定刷入", destructive: true) { performApply() },
                              ])
            if session.running {
                Text("正在刷入，刷完再注销。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if manualPick == .kernel || judgement.useKernel {
                NativeNote("内核直刷写完后，上滑关掉 PosterBoard 或用注销生效。")
            } else {
                NativeNote("隧道通道（免注销 / 注销直刷）刷完会自动处理生效，不用在这里操作。")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    // MARK: - Actions

    // Pack selection, deletion, import and the legacy-conversion answer
    // moved to the pack list page with the list itself (#266/#268) —
    // see PackListView. Home keeps the flash run and the pairing pick.

    /// The launch auto-check's only Home footprint: a slim line, no
    /// popup, no action of its own — the download lives in 设置 → 检查更新.
    private func updateHintCard(_ latest: AppUpdateChecker.ReleaseInfo) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
            Text("有新版 Drift \(latest.displayVersion)，到「设置 → 检查更新」下载。")
                .font(.subheadline)
            Spacer()
        }
        .padding(12)
        .driftCard()
    }

    private func runApply() {
        AppLog.op("点刷入：\(selection.tendies.map(\.name).joined(separator: "、"))（方式：\(manualPick.label)）")
        // The cover goes up on the tap itself (Grace, 2026-11-11): the
        // identity refresh, the re-judgement and the channel's own search
        // all happen underneath it, for every channel.
        session.flashCover = true
        // Feedback #30: a blocked judgement starts nothing — the tap
        // only explains. (The session funnel refuses restore runs too,
        // but a blocked selection must never even be shaped into one.)
        if judgement.isBlocked {
            session.flashCover = false
            session.errorText = judgement.blockedReason
            return
        }
        // A restore flash asks first (Grace, 2026-11-22): the
        // confirmation pops at the tap, before anything is pulled,
        // and only its 「确定刷入」 continues into the run below.
        // The one-flow inside the run is untouched — this gate sits
        // before the run, not between its dry run and write-back.
        if judgement.mode == .backup {
            session.flashCover = false
            confirmRestoreFlash = true
            return
        }
        performApply()
    }

    /// The flash run itself, entered either straight from the tap
    /// (every other route) or from the restore confirmation's
    /// 「确定刷入」.
    private func performApply() {
        session.flashCover = true
        var runSelection = packsSelection
        runSelection.resetModes = []
        runSelection.fullReset = false
        // #343 (Grace, 2026-11-21): a run launched from this page
        // carries only the checked packs — whatever the video page
        // picked stays out of it, exactly as the video page's own
        // run already leaves the packs out. The two pages share one
        // selection state (and one judge), but not one payload: in
        // the field a leftover file in the video slot (a .tendies,
        // of all things) rode into a pack run and the compile step
        // tried to decode it as a video, burning two restore
        // dry-runs at about nine minutes each.
        runSelection.video = nil
        runSelection.thumbnail = nil
        // Kernel Direct has its own on-device write flow. It verifies the
        // real PosterBoard container first, then writes the selected packs;
        // no channel mode, pairing record or tunnel is involved. Dispatch
        // follows the judgement alone, never the raw stored pick: an
        // unsupported kernel pick is blocked before it reaches this point.
        if judgement.useKernel {
            Task {
                defer { session.flashCover = false }
                // Re-judge on the state as it is now, like every other
                // channel's run below: the card's answer is not the run's
                // answer if the device's compatibility premises changed.
                let fresh = DriftJudge.judge(identity: identity, selection: runSelection,
                                             pick: manualPick, tunnelReady: tunnelReady)
                if fresh.isBlocked {
                    session.errorText = fresh.blockedReason
                    return
                }
                guard fresh.useKernel else {
                    session.errorText = "刷入方式的判定刚刚变了，这次没有刷入。请再点一次「刷入」。"
                    return
                }
                let outcome = await session.runKernelApply(identity: identity,
                                                            selection: runSelection)
                if outcome.ok {
                    statusLine = outcome.message
                } else {
                    statusLine = nil
                    session.errorText = outcome.message
                }
            }
            return
        }
        Task {
            defer { session.flashCover = false }
            // Collection #228: judge once on the state already on
            // screen. A run that resolves to the local channel goes
            // straight in: the local channel judges the app's own
            // system, so the tunnel identity read cannot change its
            // answer — and when the tunnel is down that read retries
            // for up to ~15 s, which was pure delay at the head of
            // every local flash (the flash itself takes ~0.2 s).
            var checked = DriftJudge.judge(identity: identity, selection: runSelection,
                                           pick: manualPick, tunnelReady: tunnelReady)
            if checked.isBlocked || !checked.mode.isOnDevice {
                // Anything else still re-checks before touching
                // anything: refresh the device identity when a tunnel
                // is configured, then re-run the judgement on the
                // state as it is now. The card's answer is not the
                // run's answer if the device was updated or the tunnel
                // dropped in between.
                if session.paired { await session.refreshIdentity() }
                checked = DriftJudge.judge(identity: identity, selection: runSelection,
                                           pick: manualPick, tunnelReady: tunnelReady)
            }
            if checked.isBlocked {
                session.errorText = checked.blockedReason
                return
            }
            let outcome = await session.run(selection: runSelection, mode: checked.mode,
                                            pick: manualPick, identity: identity)
            if outcome.ok {
                statusLine = outcome.message
            } else {
                statusLine = nil
                if outcome.message.hasPrefix("这次没找到壁纸商店") {
                    session.presentError(outcome.message, retry: { self.runApply() })
                } else {
                    session.errorText = outcome.message
                }
            }
        }
    }

    /// The activation card's light option: bring PosterBoard forward so
    /// the user can end it from the app switcher. The app launches it;
    /// ending it is the user's swipe — the copy says exactly that.
    private func openPosterBoard() {
        Task {
            let launch = await PosterBoardLaunch.bringToFront()
            statusLine = launch.opened
                ? "已打开 PosterBoard 以刷新集合，请在应用切换器里上滑结束它，然后检查锁定屏幕壁纸选择器。"
                : "没能自动打开 PosterBoard。请手动打开它，再从应用切换器里上滑结束，然后检查锁定屏幕壁纸选择器。"
        }
    }

    /// The activation card's heavy option: the same manual respring the
    /// post-run button offers, behind the card's confirmation.
    private func respringNow() {
        Task {
            let triggered = await MainActor.run { NeoSpring.trigger() }
            statusLine = triggered
                ? "已触发注销；PosterBoard 重新启动后会读到新壁纸。"
                : "现在没有可用的窗口触发注销，请手动从系统里注销一次。"
        }
    }


    private func handlePairingPick(_ urls: [URL]) {
        guard let url = urls.first else {
            session.errorText = "没有选到文件，请再导入一次。"
            return
        }
        do {
            try session.importPairing(from: url)
            statusLine = "配对文件已导入，正在连接设备。"
        } catch {
            session.errorText = error.localizedDescription
        }
    }
}
