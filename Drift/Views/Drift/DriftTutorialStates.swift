import Foundation

/// The bridge between the live mode judgement and the tutorial's four
/// spoken states (#231). The tutorial views are pure display; this is
/// the one place that reads the judge, the tunnel device identity and
/// the raw version gates to decide what each channel's pill and banner
/// say. Kept apart from the views so they can render unchanged in the
/// simulator preview target with canned states.
enum DriftTutorialStates {
    /// Every channel's standing right now.
    static func current(identity: DeviceIdentity,
                        tunnelReady: Bool) -> [TutorialChannel: TutorialChannelState] {
        let judged = DriftJudge.judge(identity: identity,
                                      selection: PosterBoardSelection(),
                                      pick: .auto, tunnelReady: tunnelReady)
        var states: [TutorialChannel: TutorialChannelState] = [:]
        for channel in TutorialChannel.allCases where channel != .kernel && channel != .restore {
            states[channel] = state(of: channel, judged: judged, identity: identity)
        }
        states[.kernel] = kernelState()
        states[.restore] = restoreState(judged: judged, identity: identity)
        return states
    }

    /// The restore channel's standing, read off the judgement's own
    /// restore answer (the premises already folded the gate, the
    /// tunnel trio and the iOS 27 segment by build number): ready
    /// when it can run now; system-blocked when a read system is
    /// outside the segment; setup otherwise (tunnel, pairing or the
    /// build number still missing).
    private static func restoreState(judged: DriftModeJudgement,
                                     identity: DeviceIdentity) -> TutorialChannelState {
        if judged.restoreAvailable { return .ready }
        if !identity.version.isEmpty,
           !DriftJudge.isRestoreSegment(version: identity.version) {
            return .systemBlocked
        }
        return .needsSetup
    }

    /// The kernel channel has no mode in the judgement; its state
    /// comes directly from the system-band and model-table check.
    private static func kernelState() -> TutorialChannelState {
        let evaluation = KernelDirectPremise.evaluate(
            version: WorseQueryEscape.processVersion)
        return evaluation.ready ? .ready : .systemBlocked
    }

    /// The channel's mode in the judgement; the kernel channel has
    /// none — its state comes from `kernelState()` instead.
    private static func mode(of channel: TutorialChannel) -> PosterBoardApplyMode? {
        switch channel {
        case .local: return .worseQuery
        case .zeroDay: return .zeroDay
        case .kernel, .restore: return nil
        }
    }

    private static func state(of channel: TutorialChannel,
                              judged: DriftModeJudgement,
                              identity: DeviceIdentity) -> TutorialChannelState {
        guard let mode = mode(of: channel),
              let option = judged.options.first(where: { $0.mode == mode }) else {
            return .systemBlocked
        }
        if option.available { return .ready }
        if channel == .local {
            return option.sealed ? .groupBlocked : .systemBlocked
        }
        return .needsSetup
    }
}
