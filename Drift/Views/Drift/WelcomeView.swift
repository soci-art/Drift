import Photos
import SwiftUI
import UIKit

/// The welcome card (Grace, 2026-12-14): presented once after install,
/// as a sheet over the home page once the forced-update lock has
/// cleared — drag it down or tap「开始使用」and it dismisses downward,
/// replacing the old four-slide setup guide wholesale. The hero and the bold name stay from the guide's
/// first slide; everything under the name is the About content that used
/// to live behind Settings'「关于此 App」row — author, QQ group, reward
/// code, credit — with「开始使用」pinned to the bottom. Tapping it hands
/// over to the shell, and the update announcement presents after it.
struct WelcomeView: View {
    let onStart: () -> Void

    @State private var showRewardLarge = false
    @State private var showQQCardLarge = false

    var body: some View {
        ZStack {
            DriftBackground()
            ScrollView {
                VStack(spacing: 14) {
                    WelcomeArt()
                    Text("Drift").font(.largeTitle.weight(.bold))
                    Text("版本 \(AppVersion.display)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    authorCard
                    HStack(alignment: .top, spacing: 14) {
                        qqCard
                        rewardCard
                    }
                    creditCard
                    Text("Drift 由 soci-art 制作")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(16)
                .padding(.bottom, 84)
                .driftPageWidth()
            }
            VStack {
                Spacer()
                Button(action: onStart) {
                    Text("开始使用")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .driftPageWidth()
            }
        }
        .sheet(isPresented: $showRewardLarge) {
            CodeImageLargeView(image: Self.rewardImage, title: "赞赏码",
                               logLine: "欢迎页：把赞赏码存到相册",
                               helpText: "存好后打开微信扫一扫，选相册里的这张图就能识别。")
        }
        .sheet(isPresented: $showQQCardLarge) {
            CodeImageLargeView(image: Self.qqCardImage, title: "QQ 群",
                               logLine: "欢迎页：把 QQ 群卡片存到相册",
                               helpText: "存好后打开 QQ 扫一扫，选相册里的这张图就能识别。")
        }
        .onAppear { AppLog.op("打开欢迎页") }
    }

    // MARK: - Author

    private var authorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("作者").fontWeight(.bold)
                Spacer()
                Text("soci-art").foregroundStyle(.secondary)
            }
            Divider()
            Link(destination: URL(string: "https://github.com/soci-art")!) {
                HStack {
                    Text("GitHub 主页").foregroundStyle(.tint)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            Divider()
            Link(destination: URL(string: "https://github.com/soci-art/Drift")!) {
                HStack {
                    Text("Drift 仓库").foregroundStyle(.tint)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    // MARK: - QQ group / reward code, side by side

    private var qqCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("QQ 群").font(.subheadline.weight(.semibold))
            if let image = Self.qqCardImage {
                Button { showQQCardLarge = true } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            Text("扫码加入，一起聊壁纸、报问题。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    private var rewardCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("赞赏").font(.subheadline.weight(.semibold))
            if let image = Self.rewardImage {
                Button { showRewardLarge = true } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            Text("免费使用，欢迎打赏支持。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }

    static let qqCardImage: UIImage? = UIImage(named: "QQGroupCard")
    static let rewardImage: UIImage? = UIImage(named: "RewardCode")

    // MARK: - Credit

    private var creditCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("来源").font(.subheadline.weight(.semibold))
            Text("独立应用，只保留刷壁纸功能。设备连接核心源自 AirCard-iOS（Mak5er 著，MIT 许可证）的隧道核心（回环隧道、配对）；本机直刷通道与界面为 Drift 自有部分（AGPL-3.0）。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .driftCard()
    }
}

/// The welcome hero, carried over from the old guide's first slide: the
/// app's icon orbited by a cable chip and a Wi-Fi chip. Static layers sit
/// outside the timeline; only the orbiting chips tick, at most 30 fps,
/// and they carry no shadow — a shadow on a moving node forces an
/// offscreen render every tick, which is what made this hero stutter on
/// device (Grace, 2026-11-09).
private struct WelcomeArt: View {
    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Color(.separator).opacity(0.35), lineWidth: 1.5)
                .frame(width: 280, height: 280)
            Circle()
                .strokeBorder(Color(.separator).opacity(0.2), lineWidth: 1)
                .frame(width: 208, height: 208)
            TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                WelcomeOrbitChips(stamp: timeline.date)
            }
            NativeLogo(size: 120)
                .shadow(color: .black.opacity(0.18), radius: 14, y: 7)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 320)
    }
}

private struct WelcomeOrbitChips: View {
    let stamp: Date

    var body: some View {
        let angle = Double(stamp.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: 18) / 18) * 360
        ZStack {
            orbiting(icon: "cable.connector", radius: 140, angle: angle)
            orbiting(icon: "wifi", radius: 104, phase: 0.5, angle: angle)
        }
        // The frame spans the full orbit so `drawingGroup()` does not
        // clip the chips away (Grace, 2026-11-09).
        .frame(width: 324, height: 324)
        .drawingGroup()
    }

    private func orbiting(icon: String, radius: CGFloat, phase: Double = 0, angle: Double) -> some View {
        WelcomeChip(icon: icon)
            .rotationEffect(.degrees(-(angle + phase * 360)))
            .offset(x: radius)
            .rotationEffect(.degrees(angle + phase * 360))
    }
}

private struct WelcomeChip: View {
    let icon: String

    var body: some View {
        RoundedRectangle(cornerRadius: 44 * 0.3, style: .continuous)
            .fill(
                LinearGradient(colors: [Color(.secondarySystemBackground),
                                        Color(.tertiarySystemBackground)],
                               startPoint: .top, endPoint: .bottom))
            .overlay(
                RoundedRectangle(cornerRadius: 44 * 0.3, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 1))
            .overlay(
                Image(systemName: icon)
                    .font(.system(size: 44 * 0.42, weight: .medium))
                    .foregroundStyle(Color.accentColor))
            .frame(width: 44, height: 44)
    }
}

/// One code/card image, large, with the one action that makes it usable —
/// saving it to the photo library so the owning app (WeChat / QQ) can
/// recognise it from the album; the phone cannot scan its own screen.
private struct CodeImageLargeView: View {
    let image: UIImage?
    let title: String
    let logLine: String
    let helpText: String

    @Environment(\.dismiss) private var dismiss
    @State private var savedNote: String?
    @State private var showSaved = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                Button {
                    saveToPhotos()
                } label: {
                    Label("存到相册", systemImage: "square.and.arrow.down")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .driftGlassProminentButton()
                Text(helpText)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(20)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .driftActionSheet(isPresented: $showSaved, title: savedNote ?? "",
                              actions: [DriftSheetAction("知道了") {}])
        }
    }

    private func saveToPhotos() {
        guard let image else { return }
        AppLog.op(logLine)
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        } completionHandler: { ok, _ in
            DispatchQueue.main.async {
                savedNote = ok ? "已存到相册" : "没存成，去系统设置里给 Drift 相册权限再试。"
                showSaved = true
            }
        }
    }
}
