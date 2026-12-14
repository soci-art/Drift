import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Drift's root: the four-tab shell, with the welcome card presented
/// once over it after install. Also the front door for files sent into the app — a
/// pairing record or a `.tendies` pack arriving through Files' "Open in"
/// or a share sheet lands here (the document types are declared in the
/// app's Info.plist) and is routed to import.
struct DriftRootView: View {
    @StateObject private var session = DriftSession.shared
    @StateObject private var updateGate = UpdateGate.shared
    @StateObject private var identityMonitor = DeviceIdentityMonitor.shared
    @ObservedObject private var tunnelMonitor = TunnelMonitor.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var inboxNote: String?
    @State private var launchFlowDone = false
    @State private var permissionPassDone = false
    @State private var showAnnouncement = false
    @State private var showWelcome = false
    /// The welcome card shows once after install (Grace, 2026-12-14).
    /// Installs that finished the old setup guide count as shown.
    @AppStorage("WelcomeShown") private var welcomeShown = false
    @AppStorage("FirstRunCompleted") private var guideCompleted = false

    var body: some View {
        DriftShell()
        .environmentObject(session)
        .environmentObject(identityMonitor)
        .task {
            // The deferred half of launch (#227): native installs and
            // the tunnel verdict run here, after the first frame —
            // see DriftLaunchTasks. Before bootstrap(), so vendor
            // logging is on when the tunnel core starts.
            DriftLaunchTasks.runAfterFirstFrame()
            // Item 3: spend the cold-location bill now, while the user is
            // importing packs. The method is a no-op
            // when the in-process route is unavailable; a cached path is
            // verified rather than assumed to be valid.
            PosterBoardLocal.startPrewarmIfNeeded()
            // Seed the kernel probe's container cache from safe, non-kernel sources.
            PosterBoardLocal.startKernelPrewarmIfNeeded()
            session.bootstrap()
            drainShareInbox()
            startLiveDetection()
            runPermissionPass()
            // The forced-update gate's launch pass (Grace,
            // 2026-11-30): the build stays covered until this
            // confirms it is the latest on its own line.
            await updateGate.evaluate()
            presentWelcomeOrAnnouncement()
        }
        .sheet(isPresented: $showWelcome, onDismiss: {
            welcomeShown = true
            runLaunchFlow()
        }) {
            WelcomeView { showWelcome = false }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: updateGate.state) { _, state in
            if state == .open { presentWelcomeOrAnnouncement() }
        }
        .sheet(isPresented: $showAnnouncement, onDismiss: { AppAnnouncement.markSeen() }) {
            AppAnnouncementView { showAnnouncement = false }
                .presentationDetents([.large])
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                startLiveDetection()
                drainShareInbox()
                // The gate re-checks on every return to the
                // foreground (Grace, 2026-11-30): a build that was
                // left running while a newer one landed on its line
                // locks instead of carrying on.
                Task { await updateGate.evaluate() }
                // Coming back to the app: re-read the device rather than
                // trusting the snapshot (it may have rebooted or been
                // swapped under a live tunnel).
                Task { await session.refreshIdentity() }
            } else if phase == .background {
                TunnelMonitor.shared.stop()
                DeviceIdentityMonitor.shared.stop()
                session.stopPairingWatch()
            }
        }
        .onChange(of: tunnelMonitor.status) { _, status in
            // The tunnel arriving after a failed start is the core's cue to
            // retry, instead of the session sitting dead until relaunch.
            if status == .ready {
                session.ensureCoreStarted()
            }
        }
        .onOpenURL { url in handleIncoming(url) }
        .alert("导入", isPresented: Binding(
            get: { inboxNote != nil },
            set: { if !$0 { inboxNote = nil } }
        )) {
            Button("好") { inboxNote = nil }
        } message: {
            Text(inboxNote ?? "")
        }
        .alert("出错了", isPresented: Binding(
            get: { session.errorText != nil },
            set: { if !$0 { session.dismissError() } }
        )) {
            if let retry = session.errorRetryAction {
                Button("再试一次") {
                    session.dismissError()
                    retry()
                }
            }
            Button("知道了") { session.dismissError() }
        } message: {
            Text(session.errorText ?? "")
        }
        .alert(session.noticeTitle, isPresented: Binding(
            get: { session.noticeText != nil },
            set: { if !$0 { session.noticeText = nil } }
        )) {
            Button("知道了") { session.noticeText = nil }
        } message: {
            Text(session.noticeText ?? "")
        }
        // The restore line's completion (Grace, 2026-11-21): after a
        // successful one-flow write-back the app offers the restart
        // instead of just naming it — 确定 asks the device to restart
        // through the diagnostics relay, 取消 leaves it to a manual
        // restart. Both apply pages funnel into this one alert.
        .alert("刷入成功，需要重启生效，是否重启？", isPresented: Binding(
            get: { session.restoreRestartOffer },
            set: { if !$0 { session.restoreRestartOffer = false } }
        )) {
            Button("确定") { Task { await session.restartDeviceAfterRestore() } }
            Button("取消", role: .cancel) { session.restoreRestartOffer = false }
        }
        // Collection #150/#151 (Grace, 2026-11-11): while a flash run is
        // going, cover the whole app with a blocking card — nothing can be
        // tapped until the run finishes. The 2026-11-12 round adds the
        // same cover for restarting PosterBoard, the post-delete respring
        // and pack repair (#201/#210/#212), and a progress bar under the
        // words — phase-driven, with no text under the bar (#202).
        .overlay {
            if session.flashCover || session.cover != nil {
                ZStack {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text(session.flashCover ? "正在刷入" : (session.cover?.title ?? ""))
                            .font(.headline)
                        // The one exception to the bare flash cover
                        // below (build 4, 2026-11-21, Grace): a restore
                        // dry run's pull can hold this cover for
                        // minutes, so it shows a real progress bar —
                        // the pull stream's own percent, fed through
                        // `coverProgress` as the engine reports it. It
                        // holds still on the stream's slow stretches
                        // rather than creeping: real, not smoothed.
                        // `coverProgress` is a 0…1 fraction everywhere
                        // in the app (the session's wiring divides the
                        // engine's percent by 100); this branch once
                        // read it as 0…100, which pinned the bar at
                        // ~1 % and the caption at 0 % for the whole
                        // run — the field report "the bar never moves"
                        // (fixed 2026-11-21, Grace). Read it as the
                        // fraction it is.
                        if session.flashCover, session.coverShowsProgress,
                           let progress = session.coverProgress {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(width: 220)
                            Text("\(Int(progress * 100))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            // Grace (2026-11-22): where the bar shows,
                            // the caution shows with it — this is the
                            // long restore run, and a lock or a trip to
                            // the home screen suspends the app and
                            // kills it. Quick flashes keep the bare
                            // cover her 2026-11-15 rule set.
                            Text("请勿锁屏或退出 App")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        // Grace (2026-11-15): while a flash runs, the
                        // cover shows 「正在刷入」 and nothing else —
                        // no caution line, no stage text, no progress
                        // bar, for every channel. Only the outcome
                        // carries information (the error alert, the
                        // success line). The other covers (repair,
                        // respring) keep their lines below.
                        if !session.flashCover {
                            Text("请勿熄屏或退出 App")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let stage = session.flashStage {
                                Text(stage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let progress = session.coverProgress {
                                ProgressView(value: progress)
                                    .progressViewStyle(.linear)
                                    .frame(width: 220)
                            }
                        }
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 28)
                    .background {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(DriftTheme.legacyUI
                                  ? AnyShapeStyle(Color(.secondarySystemBackground))
                                  : AnyShapeStyle(.regularMaterial))
                    }
                }
                .transition(.opacity)
            }
        }
        // The forced-update lock (Grace, 2026-11-30): above
        // everything else in the root, flash cover included — a
        // build with no confirmed-latest verdict on its line shows
        // the lock screen and nothing else.
        .overlay {
            if updateGate.coversApp {
                UpdateLockView()
                    .transition(.opacity)
            }
        }
        // The announcement sheet presents above overlays; if the
        // gate locks while it is up, take it down — the lock admits
        // no page but the update page.
        .onChange(of: updateGate.state) { _, state in
            if state == .lockedUpdateAvailable || state == .lockedCheckFailed {
                showAnnouncement = false
                showWelcome = false
            }
        }
        // Keep the screen awake while a run cover is up (Grace,
        // 2026-11-22): the restore pull holds this cover for minutes,
        // and an auto-lock would suspend the app mid-run and kill the
        // connection. The timer goes back the moment the cover drops —
        // finish, failure and cancel all drop it, so the screen is
        // never left un-lockable.
        .onChange(of: session.flashCover || session.cover != nil) { _, covered in
            UIApplication.shared.isIdleTimerDisabled = covered
        }
    }

    /// Live detection (Grace, 2026-11-09: tunnel and pairing record alike
    /// must be watched, not sampled once): the tunnel monitor, the identity
    /// poll — whose loop existed from the start with nothing ever calling
    /// `start()` on it — and the session's pairing-record watch. All three
    /// starts are idempotent, so calling this on every foreground is safe.
    private func startLiveDetection() {
        TunnelMonitor.shared.start()
        DeviceIdentityMonitor.shared.start()
        session.startPairingWatch()
    }

    /// The permission pass (#181) runs at first launch. The silent
    /// update check rides along: its real network request is also what
    /// asks for wireless-data permission.
    private func runPermissionPass() {
        guard !permissionPassDone else { return }
        permissionPassDone = true
        Task {
            await AppPermissions.requestUndecidedOnce()
            await AppUpdateChecker.shared.autoCheck()
        }
    }

    /// Cold-launch order (Grace, 2026-12-14): forced-update lock
    /// first; once it clears, the welcome card (first install only);
    /// after it is dismissed downward, the update announcement.
    private func presentWelcomeOrAnnouncement() {
        guard !updateGate.coversApp, !showWelcome else { return }
        if !welcomeShown && !guideCompleted {
            showWelcome = true
        } else {
            runLaunchFlow()
        }
    }

    /// The announcement half of the launch flow (#178): after the
    /// welcome page's「开始使用」(Grace, 2026-12-14), on the first
    /// launch after updating.
    private func runLaunchFlow() {
        guard !launchFlowDone else { return }
        launchFlowDone = true
        guard AppAnnouncement.shouldShow else {
            // #264: the cached notes match what the user has seen, but
            // the release notes may have been EDITED since — the seen
            // key is content-based now, so check quietly and present
            // when the fetched body is a different announcement.
            Task {
                guard await AppAnnouncement.fetchNotes() != nil,
                      AppAnnouncement.shouldShow else { return }
                showAnnouncement = true
            }
            return
        }
        // Collection #222: the announcement shows the release notes,
        // which live on GitHub — present only once there is something
        // to show (the cache, or a fetch that just landed). With
        // neither, this launch presents nothing and the next one
        // retries; `markSeen` stays sheet-driven, so nothing is lost.
        if AppAnnouncement.cachedNotes() != nil {
            showAnnouncement = true
        } else {
            Task {
                if await AppAnnouncement.fetchNotes() != nil {
                    showAnnouncement = true
                }
            }
        }
    }

    private func handleIncoming(_ url: URL) {
        if PairingRecord.hasKnownExtension(url.pathExtension) {
            do {
                try session.importPairing(from: url)
                inboxNote = "配对文件已导入，正在连接设备。"
            } catch {
                session.errorText = error.localizedDescription
            }
            return
        }
        if url.pathExtension.lowercased() == "tendies" || url.pathExtension.lowercased() == "zip" {
            Task { await importPackFile(url) }
            return
        }
        session.errorText = "不认识这个文件：\(url.lastPathComponent)。Drift 只接收配对文件、.tendies 壁纸包和装着壁纸包的 zip。"
    }

    /// The `.tendies`/`.zip` import itself — #269: the pipeline
    /// normalises the name, unpacks a bag zip and auto-repairs, which
    /// can take a moment, so it runs off the main actor and reports
    /// when it lands. Shared by `handleIncoming` and the share-inbox
    /// drain below: one pipeline, one set of result notes.
    private func importPackFile(_ url: URL) async {
        do {
            let packs = try await Task.detached {
                try PosterBoardImports.importPicked(from: url)
            }.value
            if let first = packs.first {
                inboxNote = packs.count > 1
                    ? "已导入 \(packs.count) 个壁纸包。到「壁纸」页点「壁纸包」勾选后刷入。"
                    : "壁纸包「\(first.url.lastPathComponent)」已导入（\(first.descriptorCount) 张）。到「壁纸」页点「壁纸包」勾选后刷入。"
            }
            let problems = packs.filter {
                !PackRepair.isRepaired($0) && !PackDeepRepair.isDeepRepaired($0)
                    && !PackRepair.blockingIssues(of: $0).isEmpty
            }
            if !problems.isEmpty {
                session.noticeTitle = "有壁纸包需要修一下"
                session.noticeText = problems.map { "「\($0.name)」" }.joined(separator: "、")
                    + "的结构有点问题，导入时自动修了一次没修好，现在刷可能会找不到壁纸。"
            }
            // Grace, 2026-12-02: size and structure mismatches import
            // with warnings now — shown once here, appended to the
            // repair notice when both fire.
            let warnings = packs.flatMap { pack in
                pack.importWarnings.map { "「\(pack.name)」" + $0 }
            }
            if !warnings.isEmpty {
                let warningText = warnings.joined(separator: "\n")
                if problems.isEmpty {
                    session.noticeTitle = "导入提醒"
                    session.noticeText = warningText
                } else {
                    session.noticeText = (session.noticeText ?? "") + "\n" + warningText
                }
            }
        } catch {
            session.errorText = error.localizedDescription
        }
    }

    /// Whatever the share extension dropped into the App Group inbox:
    /// import each file through the same pipeline as an "Open in"
    /// arrival, then remove the inbox copy either way — a file that
    /// failed would otherwise fail again on every launch, and its
    /// error has already been shown once.
    private func drainShareInbox() {
        let files = ShareInbox.pendingFiles()
        guard !files.isEmpty else { return }
        Task {
            for url in files {
                await importPackFile(url)
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
