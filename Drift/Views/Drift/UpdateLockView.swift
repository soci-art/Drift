import SwiftUI

/// The forced-update lock screen (Grace, 2026-11-30): what a
/// nightly build shows instead of the app whenever `UpdateGate`
/// has not confirmed it is the latest build on its line. Two ways
/// forward: re-check, or the update page — the one page the lock
/// lets through, presented here as a sheet over the lock (the
/// same `AppUpdateView` the Settings tab pushes).
struct UpdateLockView: View {
    @ObservedObject private var gate = UpdateGate.shared
    @ObservedObject private var checker = AppUpdateChecker.shared
    @State private var showUpdatePage = false

    var body: some View {
        ZStack {
            DriftBackground()
            VStack(spacing: 16) {
                switch gate.state {
                case .checking:
                    ProgressView()
                        .controlSize(.large)
                    Text("正在确认版本…")
                        .font(.headline)
                    Text("预发行版每次打开都要先联网确认是最新版。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                case .lockedUpdateAvailable:
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("有新版，先更新")
                        .font(.title3.weight(.semibold))
                    Text("预发行版有新版 Drift \(checker.latest?.displayVersion ?? "")，更新到最新版再用。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    buttons
                case .lockedCheckFailed:
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("还没确认版本")
                        .font(.title3.weight(.semibold))
                    Text("没查到版本信息。预发行版要先联网确认是最新版才能用，检查网络后再试一次。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    buttons
                case .open, .inactive:
                    EmptyView()
                }
            }
            .padding(.horizontal, 36)
        }
        .sheet(isPresented: $showUpdatePage) {
            NavigationStack { AppUpdateView() }
        }
    }

    private var buttons: some View {
        VStack(spacing: 12) {
            Button {
                showUpdatePage = true
            } label: {
                Text("前往更新")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button {
                Task { await gate.evaluate() }
            } label: {
                Text("重新检查")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(checker.checking)
        }
        .padding(.top, 8)
    }
}
