import Foundation

/// In-app update check against this repo's GitHub releases
/// (collection #170/#171, Grace's design):
///
/// - The app checks on its own: silently at launch, and any time from
///   设置 → 检查更新. Only a found update is surfaced; a failed check
///   stays quiet unless the user asked.
/// - ONE download button. The app picks the route that works, in
///   three tiers (collection #310, Grace, 2026-11-13): her own
///   accelerator domain first, a public domestic accelerator second,
///   direct GitHub as the final fallback — for both the check and
///   the download. (Up to #225's single-accelerator order the tiers
///   were two; up to 3.0.9 direct went first.) The user never
///   chooses a line.
/// - The accelerator prefix is a single constant, re-verified by hand
///   at every release and baked into that build (this build's was
///   verified working on 2026-11-12). Old builds keep their prefix;
///   when it dies, the direct route still carries them, and the next
///   build they install carries a fresh prefix.
/// - The downloaded file is the same unsigned IPA the release ships;
///   the page hands it to the system share sheet so the user saves it
///   to Files or sends it to their signing app. Nothing is installed
///   by Drift itself.
@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()

    struct ReleaseInfo {
        let version: String
        /// The release's build number, read out of the asset name
        /// (`Drift-<version>-<build>-unsigned.ipa`, collection #224).
        /// nil for releases published before the name carried one.
        let build: Int?
        let notes: String
        /// The release's publish date, "2026年11月13日", when the API
        /// route provided it (the page route cannot) — the
        /// announcement shows it when it reuses this fetch (#315).
        let dateLine: String?
        let assetName: String
        let assetSize: Int
        let directURL: URL

        /// "3.5.1(2)" when the build is known, else "3.5.1"
        /// (Grace, 2026-12-05: half-width parentheses, no 「构建」).
        var displayVersion: String {
            if let build { return "\(version)(\(build))" }
            return version
        }
    }

    enum DownloadPhase {
        case idle
        /// fraction is nil when neither the response nor the release
        /// metadata can say how big the file is; the byte counts are
        /// always real, so the page can still show live progress
        /// (collection #226 — through the accelerator the response
        /// often carries no Content-Length, and a bare percentage
        /// sat at 0% for the whole download).
        case working(fraction: Double?, downloadedBytes: Int64, totalBytes: Int64)
        case done(URL)
        case failed(String)
    }

    @Published var latest: ReleaseInfo?
    @Published var checking = false
    @Published var checkError: String?
    @Published var downloadPhase: DownloadPhase = .idle
    @Published var routeNote = ""

    private var didAutoCheck = false

    static let releasesAPI = "https://api.github.com/repos/soci-art/Drift/releases/latest"
    static let latestPage = "https://github.com/soci-art/Drift/releases/latest"
    /// The nightly line's pre-release, taken from the releases
    /// list: the /latest endpoint above never returns a pre-release,
    /// which is exactly why the two lines can share it no longer
    /// (Grace, 2026-11-16 — each line checks on its own line now).
    /// Since the manual workflow landed (Grace, 2026-11-19) a
    /// nightly release's tag is its bare version (`3.3.6`), not the
    /// fixed `nightly` tag the old rolling release used, so there
    /// is no single tag left to fetch by: the check reads the list
    /// and takes the newest pre-release carrying the drift-nightly
    /// stamp — a rule the legacy `nightly`-tagged release, whose
    /// body carries the same stamp, also matches.
    static let nightlyListAPI = "https://api.github.com/repos/soci-art/Drift/releases?per_page=20"
    /// Domestic accelerator prefix — verified working 2026-11-11.
    /// RE-VERIFY AND REPLACE AT EVERY RELEASE (Grace's rule).
    static let mirrorPrefix = "https://gh.86419753.xyz/"
    /// Second tier (#310): a public domestic accelerator, tried when
    /// her own domain does not answer, before falling back to direct.
    static let secondMirrorPrefix = "https://gh-proxy.com/"

    // The bundle reads themselves live in AppVersion (#315).
    var currentVersion: String { AppVersion.marketing }
    var currentBuild: Int { AppVersion.buildNumber }

    /// What the update page shows as 本机版本: the same
    /// `AppVersion.display` as everywhere else — version with the
    /// build in half-width parentheses, "3.5.1(1)" (Grace,
    /// 2026-12-05; supersedes the #328 version-only exception).
    var currentDisplay: String { AppVersion.display }

    var updateAvailable: Bool {
        guard let latest else { return false }
        let order = PosterBoard.compareVersion(latest.version, currentVersion) ?? 0
        if order != 0 { return order > 0 }
        // Collection #224 (Grace, 2026-11-12): same version — a release
        // whose asset was replaced in place is still an update when its
        // build is newer than this install's.
        guard let latestBuild = latest.build else { return false }
        return latestBuild > currentBuild
    }

    func autoCheck() async {
        guard !didAutoCheck else { return }
        didAutoCheck = true
        await refresh()
    }

    func refresh() async {
        checking = true
        defer { checking = false }
        do {
            latest = try await Self.fetchLatest()
            checkError = nil
        } catch {
            checkError = "没查到更新信息：网络不通，或者发行页暂时不可用。"
        }
    }

    // MARK: - Check

    private static func fetchLatest() async throws -> ReleaseInfo {
        // The two lines check separately (Grace, 2026-11-16): a
        // nightly build only ever looks at the nightly pre-release,
        // so a formal release can never be offered to it (and a
        // nightly swap finally reaches its own users); a release
        // build keeps the historical route below unchanged.
        if AppVersion.channel == .alpha { return try await fetchAlpha() }
        if AppVersion.channel == .nightly { return try await fetchNightly() }
        // Three tiers (#310): her accelerator, the public domestic
        // accelerator, then direct — the API first, and the release
        // page as the last route (its redirect target carries the
        // tag, and the asset list page carries the real asset name,
        // so a ReleaseInfo can still be built, without notes or
        // size). Accelerator first since #225; up to 3.0.9 direct
        // went first.
        if let info = try? await fetchViaAPI(base: mirrorPrefix) { return info }
        if let info = try? await fetchViaAPI(base: secondMirrorPrefix) { return info }
        if let info = try? await fetchViaAPI(base: "") { return info }
        return try await fetchViaPage()
    }

    private static func fetchViaAPI(base: String) async throws -> ReleaseInfo {
        guard let url = URL(string: base + releasesAPI) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let tag = object?["tag_name"] as? String else { throw URLError(.cannotParseResponse) }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let notes = object?["body"] as? String ?? ""
        let dateLine = (object?["published_at"] as? String).flatMap(AppAnnouncement.dateLine(fromISO:))
        let assets = object?["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: {
            ($0["name"] as? String)?.hasPrefix("Drift-") == true
                && ($0["name"] as? String)?.hasSuffix("-unsigned.ipa") == true
        }), let name = asset["name"] as? String,
           let download = asset["browser_download_url"] as? String,
           let assetURL = URL(string: download) else {
            throw URLError(.cannotParseResponse)
        }
        return ReleaseInfo(version: version,
                           build: Self.buildNumber(fromAssetName: name, version: version),
                           notes: notes, dateLine: dateLine, assetName: name,
                           assetSize: asset["size"] as? Int ?? 0, directURL: assetURL)
    }

    // MARK: - Nightly line

    /// The machine-readable stamp the workflow writes into the
    /// nightly release body on every swap:
    /// `<!-- drift-nightly: 3.3.0 83 -->` (version, then build). The
    /// nightly asset name is fixed (Drift-unsigned.ipa) and carries
    /// neither number, so this stamp is the only place a nightly
    /// check can learn what the current nightly actually is.
    nonisolated static func nightlyStamp(in body: String) -> (version: String, build: Int)? {
        guard let start = body.range(of: "<!-- drift-nightly:"),
              let end = body.range(of: "-->", range: start.upperBound..<body.endIndex)
        else { return nil }
        let parts = body[start.upperBound..<end.lowerBound]
            .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        guard parts.count == 2, let build = Int(parts[1]) else { return nil }
        return (String(parts[0]), build)
    }

    /// The nightly body with the stamp removed — what a human
    /// reader (the announcement) should see.
    nonisolated static func strippingNightlyStamp(_ body: String) -> String {
        guard let start = body.range(of: "<!-- drift-nightly:"),
              let end = body.range(of: "-->", range: start.upperBound..<body.endIndex)
        else { return body }
        return (String(body[..<start.lowerBound]) + String(body[end.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Alpha line's stamp, same shape as the nightly one:
    /// `<!-- drift-alpha: 3.3.6 1 -->` (version, then build), written
    /// by the Alpha workflow into the "Alpha" pre-release's body.
    /// The two stamps are deliberately distinct: a nightly check
    /// never parses an Alpha body (its matcher also demands the
    /// "Nightly" name / "nightly" tag), and an Alpha check never
    /// parses a nightly body, so the lines cannot see each other.
    nonisolated static func alphaStamp(in body: String) -> (version: String, build: Int)? {
        guard let start = body.range(of: "<!-- drift-alpha:"),
              let end = body.range(of: "-->", range: start.upperBound..<body.endIndex)
        else { return nil }
        let parts = body[start.upperBound..<end.lowerBound]
            .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        guard parts.count == 2, let build = Int(parts[1]) else { return nil }
        return (String(parts[0]), build)
    }

    /// The Alpha body with the stamp removed — what a human reader
    /// (the announcement) should see.
    nonisolated static func strippingAlphaStamp(_ body: String) -> String {
        guard let start = body.range(of: "<!-- drift-alpha:"),
              let end = body.range(of: "-->", range: start.upperBound..<body.endIndex)
        else { return body }
        return (String(body[..<start.lowerBound]) + String(body[end.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fetchNightly() async throws -> ReleaseInfo {
        // The same three API tiers as the release line. There is no
        // page fallback here: the version lives in the body stamp,
        // which only the API returns.
        if let info = try? await fetchNightlyViaAPI(base: mirrorPrefix) { return info }
        if let info = try? await fetchNightlyViaAPI(base: secondMirrorPrefix) { return info }
        return try await fetchNightlyViaAPI(base: "")
    }

    private static func fetchNightlyViaAPI(base: String) async throws -> ReleaseInfo {
        guard let url = URL(string: base + nightlyListAPI) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        // The list comes back newest first. A nightly release is a
        // pre-release titled "Nightly" (the legacy rolling release's
        // tag is "nightly" instead) whose body carries the stamp;
        // formal releases are never pre-releases, so the first
        // match is this line's current build.
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let object = list.first(where: { candidate in
                  guard candidate["prerelease"] as? Bool == true,
                        (candidate["name"] as? String) == "Nightly"
                            || (candidate["tag_name"] as? String) == "nightly"
                  else { return false }
                  return nightlyStamp(in: candidate["body"] as? String ?? "") != nil
              }),
              let stamp = nightlyStamp(in: object["body"] as? String ?? "")
        else { throw URLError(.cannotParseResponse) }
        let rawBody = object["body"] as? String ?? ""
        let assets = object["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { ($0["name"] as? String) == "Drift-unsigned.ipa" })
                ?? assets.first(where: { ($0["name"] as? String)?.hasSuffix(".ipa") == true }),
              let name = asset["name"] as? String,
              let download = asset["browser_download_url"] as? String,
              let assetURL = URL(string: download) else {
            throw URLError(.cannotParseResponse)
        }
        // The asset's updated_at is when this build actually
        // landed — a same-version replacement recreates the whole
        // release, so this stays the honest date either way.
        let dateLine = (asset["updated_at"] as? String)
            .flatMap(AppAnnouncement.dateLine(fromISO:))
        return ReleaseInfo(version: stamp.version,
                           build: stamp.build,
                           notes: strippingNightlyStamp(rawBody),
                           dateLine: dateLine, assetName: name,
                           assetSize: asset["size"] as? Int ?? 0, directURL: assetURL)
    }

    // MARK: - Alpha line

    private static func fetchAlpha() async throws -> ReleaseInfo {
        // The same three API tiers as the nightly line, and the same
        // reasoning: the version lives in the body stamp, which only
        // the API returns.
        if let info = try? await fetchAlphaViaAPI(base: mirrorPrefix) { return info }
        if let info = try? await fetchAlphaViaAPI(base: secondMirrorPrefix) { return info }
        return try await fetchAlphaViaAPI(base: "")
    }

    private static func fetchAlphaViaAPI(base: String) async throws -> ReleaseInfo {
        guard let url = URL(string: base + nightlyListAPI) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        // The Alpha release is a pre-release titled "Alpha" under the
        // fixed "alpha" tag whose body carries the drift-alpha stamp.
        // Nothing else can match: formal releases are never
        // pre-releases, and the nightly carries its own name, tag and
        // stamp.
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let object = list.first(where: { candidate in
                  guard candidate["prerelease"] as? Bool == true,
                        (candidate["name"] as? String) == "Alpha"
                            || (candidate["tag_name"] as? String) == "alpha"
                  else { return false }
                  return alphaStamp(in: candidate["body"] as? String ?? "") != nil
              }),
              let stamp = alphaStamp(in: object["body"] as? String ?? "")
        else { throw URLError(.cannotParseResponse) }
        let rawBody = object["body"] as? String ?? ""
        let assets = object["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { ($0["name"] as? String) == "Drift-unsigned.ipa" })
                ?? assets.first(where: { ($0["name"] as? String)?.hasSuffix(".ipa") == true }),
              let name = asset["name"] as? String,
              let download = asset["browser_download_url"] as? String,
              let assetURL = URL(string: download) else {
            throw URLError(.cannotParseResponse)
        }
        let dateLine = (asset["updated_at"] as? String)
            .flatMap(AppAnnouncement.dateLine(fromISO:))
        return ReleaseInfo(version: stamp.version,
                           build: stamp.build,
                           notes: strippingAlphaStamp(rawBody),
                           dateLine: dateLine, assetName: name,
                           assetSize: asset["size"] as? Int ?? 0, directURL: assetURL)
    }

    /// The build segment of `Drift-<version>-<build>-unsigned.ipa`;
    /// nil for the older `Drift-<version>-unsigned.ipa` shape.
    static func buildNumber(fromAssetName name: String, version: String) -> Int? {
        let prefix = "Drift-\(version)-"
        guard name.hasPrefix(prefix), name.hasSuffix("-unsigned.ipa") else { return nil }
        let middle = name.dropFirst(prefix.count).dropLast("-unsigned.ipa".count)
        return Int(middle)
    }

    private static func fetchViaPage() async throws -> ReleaseInfo {
        // The page route walks the same three tiers (#310).
        if let info = try? await fetchViaPage(base: mirrorPrefix) { return info }
        if let info = try? await fetchViaPage(base: secondMirrorPrefix) { return info }
        return try await fetchViaPage(base: "")
    }

    private static func fetchViaPage(base: String) async throws -> ReleaseInfo {
        guard let url = URL(string: base + latestPage) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let final = response.url?.absoluteString,
              let tagRange = final.range(of: "/releases/tag/v") else {
            throw URLError(.cannotParseResponse)
        }
        let version = String(final[tagRange.upperBound...])
        guard !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }) else {
            throw URLError(.cannotParseResponse)
        }
        // The asset name carries the build (#224), so it is no longer
        // deterministic: read the release's asset list page and take
        // the real name out of it.
        let name = try await fetchAssetName(version: version)
        guard let assetURL = URL(string: "https://github.com/soci-art/Drift/releases/download/v\(version)/\(name)") else {
            throw URLError(.badURL)
        }
        return ReleaseInfo(version: version,
                           build: buildNumber(fromAssetName: name, version: version),
                           notes: "", dateLine: nil, assetName: name,
                           assetSize: 0, directURL: assetURL)
    }

    private static func fetchAssetName(version: String) async throws -> String {
        // Same three tiers (#310), like the other routes.
        if let name = try? await fetchAssetName(base: mirrorPrefix, version: version) { return name }
        if let name = try? await fetchAssetName(base: secondMirrorPrefix, version: version) { return name }
        return try await fetchAssetName(base: "", version: version)
    }

    private static func fetchAssetName(base: String, version: String) async throws -> String {
        let page = "https://github.com/soci-art/Drift/releases/expanded_assets/v\(version)"
        guard let url = URL(string: base + page) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let html = String(data: data, encoding: .utf8),
              let start = html.range(of: "Drift-\(version)"),
              let end = html.range(of: "-unsigned.ipa", range: start.lowerBound..<html.endIndex)
        else { throw URLError(.cannotParseResponse) }
        return String(html[start.lowerBound..<end.upperBound])
    }

    // MARK: - Download

    func startDownload() {
        guard let latest, updateAvailable else { return }
        if case .working = downloadPhase { return }
        downloadPhase = .working(fraction: latest.assetSize > 0 ? 0 : nil,
                                 downloadedBytes: 0,
                                 totalBytes: Int64(latest.assetSize))
        routeNote = ""
        Task { await download(latest) }
    }

    private func download(_ info: ReleaseInfo) async {
        // The same three tiers as the check (#310): her accelerator,
        // the public domestic accelerator, then direct. Each failure
        // moves to the next tier; the note under the button says
        // which switch is happening.
        let tiers: [(base: String, note: String)] = [
            (Self.mirrorPrefix, ""),
            (Self.secondMirrorPrefix, "第一条加速线不通，正在换第二条…"),
            ("", "加速线都不通，正在换直连重试…"),
        ]
        for tier in tiers {
            if !tier.note.isEmpty { routeNote = tier.note }
            do {
                guard let url = URL(string: tier.base + info.directURL.absoluteString) else {
                    throw URLError(.badURL)
                }
                let file = try await downloadOnce(from: url, info: info)
                downloadPhase = .done(file)
                return
            } catch {
                continue
            }
        }
        downloadPhase = .failed("下载失败：几条线都没走通。检查网络后再试一次。")
    }

    /// #313: the downloaded IPA lives in the cache the Settings
    /// clear-cache removes, so after a clear the page can be left
    /// holding a 「保存或分享安装包」 button for a file that no
    /// longer exists (Grace hit exactly this: 清完缓存回来点分享，
    /// 签名工具报文件不存在）. The page re-validates whenever it
    /// appears; a vanished file drops the phase back to idle so the
    /// download button comes back instead.
    func validateDownloadedFile() {
        if case .done(let url) = downloadPhase,
           !FileManager.default.fileExists(atPath: url.path) {
            downloadPhase = .idle
            routeNote = ""
        }
    }

    private func downloadOnce(from url: URL, info: ReleaseInfo) async throws -> URL {
        // The release metadata's size stands in for the total when the
        // response carries no Content-Length (#226) — through the
        // accelerator it usually doesn't, and without a total the
        // progress never moved.
        // Coalesced (cleanup round, 2026-11-13): the delegate fires
        // per chunk; the page reads at most ten updates a second.
        let progress = ProgressCoalescer<DownloadSample>(interval: 0.1) { [weak self] sample in
            guard let self, case .working = self.downloadPhase else { return }
            let fraction = sample.total > 0
                ? min(Double(sample.downloaded) / Double(sample.total), 1)
                : nil
            self.downloadPhase = .working(fraction: fraction,
                                          downloadedBytes: sample.downloaded,
                                          totalBytes: sample.total)
        }
        let bridge = DownloadBridge(fallbackTotal: Int64(info.assetSize)) { downloaded, total in
            Task { @MainActor in
                progress.offer(DownloadSample(downloaded: downloaded, total: total))
            }
        }
        let session = URLSession(configuration: .default, delegate: bridge, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        // #311: an explicit download task resumed through the
        // bridge's continuation, not the async `download(for:)`
        // convenience — with the convenience API the progress
        // callbacks were not reliably delivered on device (Grace:
        // the whole download ran with no progress bar at all, on
        // multiple versions), while the classic task's delegate
        // callbacks are the same channel that finishes the download.
        let (tempURL, response) = try await bridge.download(with: session, request: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        if info.assetSize > 0,
           let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path),
           let size = attrs[.size] as? Int, size != info.assetSize {
            throw URLError(.cannotDecodeContentData)
        }
        let downloads = URL.documents.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let destination = downloads.appendingPathComponent(info.assetName)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }
}

/// Bridges a classic URLSession download task into async/await:
/// the delegate's progress callbacks feed a closure, and the
/// finish/error callbacks resume the continuation (#311 — see
/// downloadOnce for why the task form replaced `download(for:)`).
/// Reports raw byte counts rather than a fraction (#226): when the
/// response has no expected length — the accelerator's usual shape —
/// the caller's fallback total (the release metadata's asset size)
/// stands in, and with neither, the page shows bytes alone.
/// One download-progress reading, the coalescer's unit.
private struct DownloadSample: Equatable {
    let downloaded: Int64
    let total: Int64
}

private final class DownloadBridge: NSObject, URLSessionDownloadDelegate {
    let fallbackTotal: Int64
    let onProgress: (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var finishedLocation: URL?
    private var finishedResponse: URLResponse?

    init(fallbackTotal: Int64, onProgress: @escaping (Int64, Int64) -> Void) {
        self.fallbackTotal = fallbackTotal
        self.onProgress = onProgress
    }

    /// Starts the task and suspends until the delegate finishes it.
    /// The temp file is copied out inside didFinishDownloadingTo —
    /// the system deletes it when that callback returns.
    func download(with session: URLSession, request: URLRequest) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // The temp file dies with this callback: copy it aside and
        // let didCompleteWithError hand the copy to the caller.
        let stash = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-download-\(UUID().uuidString).ipa")
        do {
            try FileManager.default.copyItem(at: location, to: stash)
            finishedLocation = stash
            finishedResponse = downloadTask.response
        } catch {
            finishedLocation = nil
            finishedResponse = nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else if let finishedLocation, let finishedResponse {
            continuation.resume(returning: (finishedLocation, finishedResponse))
        } else {
            continuation.resume(throwing: URLError(.cannotDecodeContentData))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : fallbackTotal
        onProgress(totalBytesWritten, total)
    }
}
