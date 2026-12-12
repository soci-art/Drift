import Foundation

/// How a PosterBoard selection reaches the device.
///
/// Since 3.0.0 there are three independent write channels, plus the sealed
/// restore route. They are not three implementations of one thing: each has
/// its own write path and its own way of making the wallpaper visible, and a
/// failure in one never borrows another.
///
///  - `.zeroDay` — Hotd0g直刷. Writes through the hotd0g sandbox escape inside
///    this app: no pairing record, no tunnel, no kernel chain and no usable App
///    Group. It covers iOS 15.0 – 27.3, which is wider than `worse_query`'s
///    range, and it is the only on-device route on the bands where the signing
///    or the system version seals `worse_query`. The write itself is the same
///    one `.worseQuery` performs (`PosterBoardLocal`), with the escape passed
///    in; the activation step is the same too. What it adds is a runtime probe:
///    a 0day disappears with a system update, so the channel asks the chain to
///    prove itself before every run instead of trusting a version number.
///  - `.worseQuery` — 本机直刷. Writes through `worse_query` inside this app:
///    no pairing record and no tunnel. It needs a usable App Group and a
///    system in its own range. After the write it does nothing automatic; the
///    user closes PosterBoard from the app switcher and the system re-reads
///    the store.
///  - `.direct` — 免注销直刷. One AirTraffic/Books transaction over the pairing
///    tunnel, with the reload preferences merged into that transaction, then
///    only PosterBoard is restarted. If the restart is not confirmed the user
///    gets the written notice and a manual respring button — never an
///    automatic fall-through to the other tunnel channel.
///  - `.airlift` — 注销直刷. The upstream AirCard write: descriptors injected
///    one by one over the pairing tunnel, then a normal respring.
///  - `.backup` — 恢复刷. Pulls the device's real backup, prepares and audits a
///    PosterBoard-only delta, then writes it back only after the checks pass.
///    This release supports the iOS 27 segment and does not support store reset.
///
/// The user picks a *method* (auto or one of the three channels). Auto runs
/// the channels in 本机直刷 → 免注销直刷 → 注销直刷 order; a manual pick is
/// used as-is and is unavailable — not substituted — when its premise fails.
enum PosterBoardApplyMode: String, CaseIterable, Identifiable, Hashable {
    case backup
    case direct
    case airlift
    case worseQuery
    case zeroDay

    var id: String { rawValue }

    /// The full user-facing name. These names are fixed.
    var title: String {
        switch self {
        case .backup:
            return "恢复刷"
        case .direct: return "免注销直刷"
        case .airlift: return "注销直刷"
        case .worseQuery: return "本机直刷"
        case .zeroDay: return "Hotd0g直刷"
        }
    }

    /// Whether the channel writes from inside this app without a pairing
    /// record or a tunnel. Both on-device channels share that property (and the
    /// same writer), which is why the UI asks this instead of comparing against
    /// one case: a device with no pairing file must still be able to flash.
    var isOnDevice: Bool { self == .worseQuery || self == .zeroDay }

    /// The short label the judgement card and the history use.
    var shortTitle: String { title }

    var symbol: String {
        switch self {
        case .backup: return "externaldrive.fill"
        case .direct: return "arrow.down.circle.fill"
        case .airlift: return "arrow.clockwise.circle.fill"
        case .worseQuery: return "bolt.fill"
        case .zeroDay: return "ant.fill"
        }
    }

    /// What the apply will and will not do, in the user's terms.
    var summary: String {
        switch self {
        case .backup:
            return "从设备拉取真实备份，只处理本次选中的 PosterBoard 壁纸增量；拉取对账、恢复包检查和指纹校验通过后才写回。仅支持通过前置检查的 iOS 27 设备，需要配对、隧道和 LocalDevVPN；暂不支持重置壁纸商店。"
        case .direct:
            return "通过配对隧道直写 PosterBoard 的容器，再只重启 PosterBoard 守护进程——不注销、不重启。支持 iOS 18.0–27.1 正式版及 27.2 beta 1 / 2；需要配对、隧道、LocalDevVPN，且设备保持解锁。刷新未确认时只提示，可手动注销。"
        case .airlift:
            return "通过配对隧道逐张写入 PosterBoard 的容器——写完统一注销生效。支持 iOS 18.0–27.1 正式版及 27.2 beta 1 / 2；需要配对、隧道、LocalDevVPN，且设备保持解锁。"
        case .worseQuery:
            return "在本机直接写进 PosterBoard 的容器——不用配对文件、不用隧道。刷完提示你上滑结束 PosterBoard，系统重新拉起时生效；需要 iOS 26.0–26.7.2、27.0–27.2、27.2.1，或 iOS 27.3 beta 1（构建 24C5037i）。其中 iOS 26.0–26.6.1 不用证书、不用组，免费 ID 签也能用；其余系统要证书签名（带能用的 App Group）。"
        case .zeroDay:
            return "在这台手机上借 VoiceShortcuts 的沙盒越权直接写进 PosterBoard 的容器——不用配对文件、不用隧道、不用内核链，也不需要 App Group。刷完同样上滑结束 PosterBoard 生效。支持 iOS 15.0–27.3；打开 App 会自动探测一次，选中与写入前还会再探，探测不过就不写。签名要求：bundle id 必须等于证书里的 App ID（否则连接会被系统直接拒绝）。这条通道依赖一个已公开的 0day，系统更新后可能失效。"
        }
    }

    /// Whether a reset can be honoured in this mode.
    var supportsReset: Bool { false }
}
