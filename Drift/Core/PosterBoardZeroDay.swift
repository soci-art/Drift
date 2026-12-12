import Foundation

/// Hotd0g直刷: write the store from inside the app through the hotd0g chain.
///
/// ## Where it sits
///
/// 本机直刷 needs `worse_query` (a signed App Group) and only covers the bands
/// upstream verified. Hotd0g直刷 needs neither: the chain gets a sandbox
/// extension for any path under `/private/var/mobile` by making
/// `siriactionsd` resolve a forged bookmark, so the same write lands on iOS
/// 15.0 through 27.3 without a pairing record, a tunnel, a kernel chain or a
/// usable group.
///
/// ## What it reuses
///
/// Everything after "I hold a container handle": `PosterBoardLocal` owns the
/// generation scan, the transactional install, the identifier rewrite, the
/// receipt and the read-back, and it takes the escape as a parameter. This
/// type is the channel's policy — the version gate, the runtime probe, the
/// journal — not a second writer. That is deliberate: two copies of the write
/// would drift, and a drifted write is how a pack ends up in a generation the
/// system never reads.
///
/// ## What it cannot do
///
/// It does not restart PosterBoard (the chain writes files; it does not signal
/// processes), so the activation step is the same as 本机直刷's: close
/// PosterBoard from the app switcher and the system re-reads the store. Reset
/// and container packs remain refused for the same reason they are refused
/// there.
enum PosterBoardZeroDay {
    /// The user-facing name. Fixed, like the other five methods' names.
    static let title = ZeroDayStoreEscape().channelName

    /// Run one Hotd0g直刷 apply.
    ///
    /// The probe runs first and on purpose: a run that is about to write must
    /// not discover mid-way that the chain is gone, because the store is then
    /// half-written. A failed probe throws with the bridge's own stage, and
    /// nothing is written.
    static func apply(
        selection: PosterBoardSelection,
        templates: [TemplateFile] = [],
        deviceVersion: String,
        log: @escaping @Sendable (String) -> Void,
        progress: @escaping (Double) -> Void
    ) async throws -> PosterBoardLocalOutcome {
        guard ZeroDayEscape.isSupportedOnThisDevice else {
            throw ZeroDayEscape.Failure.unsupportedSystem(ZeroDayEscape.processVersion)
        }

        let started = Date()
        let selectionLabel = selection.tendies.isEmpty
            ? selection.describe
            : selection.tendies.map(\.name).joined(separator: "、")
        ChannelJournal.shared.beginRun(
            channel: title,
            selection: selectionLabel,
            extra: ["probe": ZeroDayEscape.lastReport?.summary ?? "未探测",
                    "signing": ZeroDayEscape.signing().summary])

        progress(1)
        // Two probes, 300 ms apart. The daemon is started on demand, and a
        // single 4097 while launchd brings it up is expected — the second probe
        // lands on a live service. Only two failures stand the run down.
        var report = await probeOffMainThread(log: log)
        if !report.ok {
            log("Hotd0g直刷：第一次探测没通过（\(report.stage)），300 ms 后重试")
            try? await Task.sleep(nanoseconds: 300_000_000)
            report = await probeOffMainThread(log: log)
        }
        guard report.ok else {
            ChannelJournal.shared.endRun(channel: title, outcome: "probe-failed",
                                         detail: "\(report.stage)：\(report.detail)",
                                         milliseconds: Date().timeIntervalSince(started) * 1000)
            throw ZeroDayEscape.Failure.probeFailed(report)
        }
        log("Hotd0g直刷：探测通过（令牌 \(report.tokenClass)，容器 \(report.entries) 项）")
        progress(3)

        do {
            let outcome = try await PosterBoardLocal.apply(
                selection: selection,
                templates: templates,
                deviceVersion: deviceVersion,
                escape: ZeroDayStoreEscape(),
                log: log,
                progress: progress)
            ChannelJournal.shared.endRun(
                channel: title,
                outcome: "ok",
                detail: "\(outcome.verification.summary)；\(outcome.effect.headline)",
                milliseconds: Date().timeIntervalSince(started) * 1000)
            return outcome
        } catch {
            // A failed run is a signal the chain may have moved, so the cached
            // verdict is dropped: the next apply probes again from scratch
            // instead of trusting an answer from before the failure. (A refused
            // *grant* already replaces the cache with a failing report; this is
            // the wider case — the write failed for its own reasons and the
            // probe's verdict may be stale by the next run.)
            ZeroDayEscape.invalidate()
            ChannelJournal.shared.endRun(channel: title, outcome: "failed",
                                         detail: error.localizedDescription,
                                         milliseconds: Date().timeIntervalSince(started) * 1000)
            throw error
        }
    }

    /// The probe blocks on an XPC round trip (bounded at 6 s by the bridge),
    /// so it never runs on the main thread — a cold launch that probes while
    /// the cover is still coming up would freeze the animation.
    private static func probeOffMainThread(log: @escaping @Sendable (String) -> Void)
        async -> ZeroDayEscape.Report {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let report = ZeroDayEscape.probe(force: true) { line in log(line) }
                continuation.resume(returning: report)
            }
        }
    }
}
