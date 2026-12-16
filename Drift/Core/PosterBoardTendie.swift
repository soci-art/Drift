import Foundation
import ZIPFoundation

/// An imported `.tendies` wallpaper pack, as the reference reads it.
///
/// A port of `src/tweaks/posterboard/tendie_file.py`. The file is a ZIP whose
/// entries decide three things the UI and the apply both need:
///
///   * how many descriptors it carries — the reference caps a selection at 10
///     (`PosterboardTweak.verify_tendie`), because PosterBoard's picker gets
///     unusable past that;
///   * whether it carries a `container/` — a full data-store snapshot rather
///     than a descriptor, which is a different delivery path (`recursive_add`'s
///     `container` branch);
///   * whether that container carries the PosterBoard **database** itself, in
///     which case the reference calls it `unsafe_container` and tells the user
///     they may need a full wallpaper reset first.  That is not a scare: a
///     database stitched from a stale snapshot lands on the device with row
///     sets the live store does not have.
///
/// The counting rules are the reference's, including the two case-sensitivity
/// quirks in it — `__MACOSX` is matched on the lowercased name, the database
/// file name on the raw one.  Both are reproduced rather than tidied, because
/// either could be load-bearing for a pack in the wild.
/// Which PosterBoard extension a descriptor pack belongs to.
///
/// A pack that ships a bare `descriptors/<UUID>` tree does not say which
/// extension owns it — the path on the device does, and the pack has no copy of
/// that path. The reference asks the user at import time and remembers the
/// answer (`TendieItem.posterType`, `TendiesModel.swift`), because the injection
/// target is built from it:
/// `…/PRBPosterExtensionDataStore/<version>/Extensions/<extensionBundleId>/descriptors`.
///
/// Getting this wrong does not fail loudly. A descriptor injected under the
/// wrong extension id lands in a folder PosterBoard's provider never reads, so
/// the wallpaper simply does not appear.
enum PosterBoardPosterType: String, CaseIterable, Identifiable, Codable {
    case collections
    case suggestedPhotos
    case mercury
    case container

    var id: String { rawValue }

    /// The reference's `TendiePosterType.extensionBundleId`.
    var extensionBundleID: String {
        switch self {
        case .collections: return "com.apple.WallpaperKit.CollectionsPoster"
        case .suggestedPhotos: return "com.apple.PhotosUIPrivate.PhotosPosterProvider"
        case .mercury: return "com.apple.MercuryPoster"
        case .container: return "com.apple.PosterBoard"
        }
    }

    var label: String {
        switch self {
        case .collections: return String(localized: "Collections")
        case .suggestedPhotos: return String(localized: "Suggested Photos")
        case .mercury: return String(localized: "Mercury")
        case .container: return String(localized: "App Container")
        }
    }

    /// The two-character wording of the 刷完出现在哪里 picker
    /// (Grace, 2026-11-15): five seats sit side by side there —
    /// 自动 plus these four — so each kind gets exactly two characters.
    var shortLabel: String {
        switch self {
        case .collections: return "合集"
        case .suggestedPhotos: return "推荐"
        case .mercury: return "动态"
        case .container: return "容器"
        }
    }

    /// One plain-language line on where a wallpaper of this kind ends up,
    /// shown under the type picker in the pack detail. The segmented labels
    /// are PosterBoard's own provider names — "Mercury" says nothing to
    /// anyone who has not read this file — so each kind also carries its
    /// explanation in ordinary words (Grace, 2026-11-09).
    var blurb: String {
        switch self {
        case .collections: return String(localized: "Appears in the wallpaper gallery's Collections section, alongside Apple's own featured wallpapers. Right for most packs — and the safe pick when unsure.")
        case .suggestedPhotos: return String(localized: "Appears in the gallery section that suggests wallpapers made from your own photo library.")
        case .mercury: return String(localized: "Apple's dynamic wallpapers — the kind with floating layers and depth motion. Older WWDC22-format packs are usually this kind.")
        case .container: return String(localized: "Ships the wallpaper store's whole contents, database included — the kind most likely to scramble your existing wallpapers. Only for packs that actually are containers.")
        }
    }

    var systemImage: String {
        switch self {
        case .collections: return "paintpalette.fill"
        case .suggestedPhotos: return "photo.fill"
        case .mercury: return "sparkles"
        case .container: return "shippingbox.fill"
        }
    }

    /// A `container/` snapshot is its own kind of pack, so it defaults to the
    /// type named after it rather than to Collections.
    static func defaultForContainer(_ isContainer: Bool) -> PosterBoardPosterType {
        isContainer ? .container : .collections
    }
}

struct PosterBoardTendie: Identifiable, Hashable {
    let id = UUID()
    /// Where the pack lives in this app's container, so it survives a launch.
    let url: URL
    /// The file name the reference would show (`os.path.basename`).
    let name: String
    let descriptorCount: Int
    let isContainer: Bool
    let isUnsafeContainer: Bool
    /// Import-time warnings (Grace, 2026-12-02): a pack whose canvas
    /// was made for another screen, or whose structure Drift does not
    /// recognise, still imports — the import sites show these lines
    /// in one notice and the user decides whether to flash it.
    let structureWarning: String?
    var sizeWarning: String? = nil
    /// Both warnings, structure first, as sentence fragments the
    /// import sites print after the pack's name.
    var importWarnings: [String] {
        [structureWarning, sizeWarning].compactMap { $0 }
    }
    /// Which extension this pack's descriptors are injected under. User-chosen,
    /// because the pack does not carry it; see `PosterBoardPosterType`.
    var posterType: PosterBoardPosterType
    /// What the pack itself says it is — the automatic answer, read off
    /// the pack in `init` (path words first, then the descriptor
    /// identifier's number range). The picker's 自动 seat means this.
    let detectedPosterType: PosterBoardPosterType
    /// True when the user picked a kind by hand for this pack (the
    /// answer is remembered by file name). False means the picker sits
    /// on 自动 and `posterType` is the detected one.
    var isTypeManual: Bool
    /// The user's answer to the legacy-format prompt: `true` convert, `false`
    /// install as is, `nil` never asked.
    ///
    /// Upstream keeps this on the tendie object (`TendieFile.auto_convert`) and
    /// honours it per extracted pack in `apply_tweak`, which is why each pack is
    /// extracted into its own folder. Here the pack is a file on disk that is
    /// re-read from its archive on every launch, so the answer is kept in
    /// `PosterBoardPreferences.autoConvertAnswers` by file name and read back
    /// here.
    var autoConvert: Bool?

    /// The exact name `TendieFile` looks for inside a `container/` pack.
    static let databaseEntryName = "PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3"

    init(url: URL) throws {
        self.url = url
        self.name = url.lastPathComponent

        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw DriftError("\(url.lastPathComponent) 不是可读的 .tendies 文件："
                + "归档：\(error.localizedDescription)")
        }

        var descriptors = 0
        var container = false
        var unsafeContainer = false
        // The provider this pack is *for*, read off its own paths, and nil when
        // nothing said. The reference does this in the same walk
        // (`TendiesEngine.swift`: a `/container/` path sets `.container`, then a
        // descriptor path overrides it with mercury or photos). Order matters
        // there and it is preserved here: the container rule runs on the way down
        // and the descriptor rule on the way into the payload, so a snapshot
        // ends up as the provider it snapshots rather than as `.container`.
        var detected: PosterBoardPosterType?
        var identifierEntry: Entry?
        var exportMetadataEntry: Entry?
        for entry in archive {
            let path = entry.path
            let lower = path.lowercased()
            if lower.contains("__macosx/") { continue }
            if lower == "drift-export.json" {
                exportMetadataEntry = entry
            }
            if identifierEntry == nil,
               lower.hasSuffix("com.apple.posterkit.provider.descriptor.identifier") {
                identifierEntry = entry
            }
            if lower.contains("container") {
                container = true
                // Raw case, as in the reference: the entry it is looking for is
                // spelled exactly this way inside a container dump.
                if path.contains(Self.databaseEntryName) { unsafeContainer = true }
            }
            if lower.contains("/container/") || lower.hasSuffix("/container") {
                detected = .container
            }
            // `descriptor/` and `descriptors/` are mutually exclusive as
            // substrings (`"descriptor/"` is not in `"descriptors/…"`), and the
            // reference tests them in that order — so the second is only reached
            // by the plural spelling.
            let marker = lower.contains("descriptor/") ? "descriptor/"
                : (lower.contains("descriptors/") ? "descriptors/" : nil)
            guard let marker else { continue }
            if lower.contains("video") || lower.contains("photos") {
                detected = .suggestedPhotos
            } else if lower.contains("mercury") {
                detected = .mercury
            } else if detected != .container {
                detected = .collections
            }
            if let tail = lower.components(separatedBy: marker).dropFirst().first {
                // One level under the marker, and a directory: `UUID/`.
                if tail.filter({ $0 == "/" }).count == 1 && tail.hasSuffix("/") {
                    descriptors += 1
                }
            }
        }

        // Grace, 2026-12-02: no descriptors and no container no
        // longer refuses the pack — it imports with a warning and
        // the user decides. (A file that is not a readable archive
        // at all still throws above: there is nothing to import.)
        self.structureWarning = (descriptors == 0 && !container)
            ? "的结构和 Drift 认的不一样：里面没找到描述文件，可能刷不进去。"
            : nil
        // The pack's own say-so, when it carries one (Grace, 2026-11-15:
        // judge by the descriptor identifier, not only by path words —
        // a bare Mercury pack's paths are bare numbers and carry no
        // "mercury" at all, which is how those packs were misread as
        // Collections). The identifier file holds the provider's
        // numeric id, and the ranges are provider families: 74xx is
        // WallpaperKit's Collections line, 3xxx / 9xxx are Mercury's
        // WWDC lines. The number outranks the path-word guess but
        // keeps the parity those rules have with a container reading:
        // Mercury may override it, Collections may not. A non-numeric
        // identifier says nothing and the path reading stands.
        if let identifierEntry {
            var data = Data()
            _ = try? archive.extract(identifierEntry) { data.append($0) }
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let number = Int(text) {
                switch number {
                // Grace (2026-11-16): the Collections band is the
                // 74xx line only — the wider 7000...7999 reading
                // this shipped with could call a non-74 7xxx pack a
                // collection pack by mistake.
                case 7400...7499:
                    if detected != .container { detected = .collections }
                case 3000...3999, 9000...9999:
                    detected = .mercury
                default:
                    break
                }
            }
        }

        // Drift's own wallpaper export carries the provider explicitly, so a
        // re-imported Photos / Mercury descriptor does not fall back to
        // Collections just because its UUID folder says nothing about its type.
        if let exportMetadataEntry {
            var data = Data()
            _ = try? archive.extract(exportMetadataEntry) { data.append($0) }
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let provider = object["provider"] as? String {
                switch provider {
                case "com.apple.WallpaperKit.CollectionsPoster",
                     "com.apple.Posters.CollectionsPosterApp":
                    detected = .collections
                case "com.apple.PhotosUIPrivate.PhotosPosterProvider":
                    detected = .suggestedPhotos
                case "com.apple.MercuryPoster":
                    detected = .mercury
                default:
                    break
                }
            }
        }

        self.descriptorCount = descriptors
        self.isContainer = container
        self.isUnsafeContainer = unsafeContainer
        let manualType = PosterBoardPreferences.posterTypes[url.lastPathComponent]
        self.detectedPosterType = detected ?? .defaultForContainer(container)
        self.isTypeManual = manualType != nil
        self.posterType = manualType ?? self.detectedPosterType
        self.autoConvert = PosterBoardPreferences.autoConvertAnswers[url.lastPathComponent]
    }

    /// Remember the legacy-format answer for this pack, and return it with the
    /// answer set. Written immediately, like `settingPosterType`.
    func settingAutoConvert(_ convert: Bool) -> PosterBoardTendie {
        var copy = self
        copy.autoConvert = convert
        var answers = PosterBoardPreferences.autoConvertAnswers
        answers[url.lastPathComponent] = convert
        PosterBoardPreferences.autoConvertAnswers = answers
        return copy
    }

    /// The families of the pre-iOS 27 packages inside this pack, read straight out
    /// of the archive.
    ///
    /// Empty means nothing legacy is in there, or the pack cannot be opened.  The
    /// pack was already opened successfully in `init`, so a throw here is a real
    /// I/O failure — which is why `legacyConvertPrompt` swallows it and asks
    /// nothing: an archive that cannot be read cannot be converted either, so
    /// there is no question worth putting to the user, and the apply then fails on
    /// the same read and says so.
    func legacyFamilies() throws -> [String] {
        try PosterBoardConverter.legacyFamilies(ofPack: url)
    }

    /// What to ask the user about this pack, or nil when there is nothing to ask.
    ///
    /// `PosterboardTweak._ask_legacy_convert`'s gates in its own order: the
    /// setting, the device (iOS 27 is where the format changed), then whether the
    /// archive holds a pre-27 package at all. The one addition is
    /// `autoConvert != nil`, which is what "already answered" means — upstream
    /// gets that for free because the flag only exists while the object that was
    /// asked about is still in memory.
    func legacyConvertPrompt(deviceVersion: String) -> LegacyConvertPrompt? {
        guard PosterBoardPreferences.autoConvertLegacy, autoConvert == nil else { return nil }
        guard let atLeast27 = PosterBoard.compareVersion(deviceVersion, "27"), atLeast27 >= 0
        else { return nil }
        guard let families = try? legacyFamilies(), !families.isEmpty else { return nil }
        return LegacyConvertPrompt(pack: self, families: families)
    }

    /// Remember a poster type for this pack, and return the pack with it set.
    ///
    /// The pack is re-read from its archive on every launch, so the answer cannot
    /// live in the pack — it goes to the one store that outlives a launch, keyed
    /// by file name. Losing it is not catastrophic: the type falls back to
    /// Collections. A wallpaper that silently stops appearing is, so it is written
    /// the moment it changes rather than at Apply time.
    func settingPosterType(_ type: PosterBoardPosterType) -> PosterBoardTendie {
        var copy = self
        copy.posterType = type
        copy.isTypeManual = true
        var types = PosterBoardPreferences.posterTypes
        types[url.lastPathComponent] = type
        PosterBoardPreferences.posterTypes = types
        return copy
    }

    /// Back to 自动: forget the hand pick for this pack, and return it
    /// with the detected kind in force again. Written immediately,
    /// like `settingPosterType`.
    func settingAutoType() -> PosterBoardTendie {
        var copy = self
        copy.posterType = detectedPosterType
        copy.isTypeManual = false
        var types = PosterBoardPreferences.posterTypes
        types[url.lastPathComponent] = nil
        PosterBoardPreferences.posterTypes = types
        return copy
    }

    /// A one-line description of the pack, used in the apply log.
    var summary: String {
        if isContainer {
            return isUnsafeContainer
                ? "容器包，带着数据库——刷前先重置全部壁纸"
                : "容器快照"
        }
        return "\(descriptorCount) 个描述符"
    }

    /// Unpack into `destination`, exactly as `TendieFile.extract` does.
    ///
    /// Every entry is written under `destination` and a path that would escape
    /// it is refused: the reference hands the archive straight to
    /// `zipfile.extractall`, which is safe only because CPython sanitises entry
    /// names — reproducing that with `URL(fileURLWithPath:)` needs the check
    /// spelled out.
    func extract(to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = destination.standardizedFileURL.path

        let archive = try Archive(url: url, accessMode: .read)
        for entry in archive {
            let relative = entry.path
            guard !relative.hasPrefix("/"),
                  !relative.split(separator: "/").contains("..") else {
                throw DriftError("\(name)：归档里有一个条目会逃出以下目录："
                    + "extraction directory (\(relative)).")
            }
            let target = URL(fileURLWithPath: root + "/" + relative)
            guard target.standardizedFileURL.path.hasPrefix(root) else {
                throw DriftError("\(name)：拒绝把 \(relative) 写到以下位置之外："
                    + "extraction directory.")
            }
            // A directory entry can legitimately be repeated or already exist
            // (some zips carry both `a/` and `a/b`), and the reference's
            // `extractall` merges them.
            if entry.type == .directory, fm.fileExists(atPath: target.path) { continue }
            // ZIP entries can carry read-only POSIX modes. ZIPFoundation
            // applies them to the extracted directory after creating it; on
            // a pack whose `descriptors/` entry is 0555/0444 the next child
            // then fails with "no permission to save … in descriptors". The
            // archive is untrusted input: make the stage writable again
            // before extracting the next entry.
            let parent = target.deletingLastPathComponent()
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            _ = try archive.extract(entry, to: target)
            switch entry.type {
            case .directory:
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            case .file:
                try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
            case .symlink:
                break
            }
        }
    }
}

/// A pack waiting on the Convert / Install-as-is answer.
///
/// The reference's `prompt_legacy_convert` returns a `bool` straight into
/// `TendieFile.auto_convert`; there is nothing to keep on screen afterwards.  A
/// SwiftUI alert is presented from the view, so the pending question is a value
/// the view holds, and the pack it is about travels with it.
struct LegacyConvertPrompt: Identifiable {
    let pack: PosterBoardTendie
    /// The pre-iOS 27 families found inside, as the dialog spells them:
    /// `", ".join(sorted(set(families)))`. Normalised here rather than in the
    /// views, because the run log prints the same list.
    let families: [String]

    /// Two packages of the same family produce one entry, the way the reference's
    /// `set()` does.
    init(pack: PosterBoardTendie, families: [String]) {
        self.pack = pack
        self.families = Array(Set(families)).sorted()
    }

    var id: String { pack.url.lastPathComponent }

    /// The dialog's `setText`: "<b>pack</b> uses the legacy A, B format."
    var title: String {
        String(localized: "\(pack.name) uses the legacy \(families.joined(separator: ", ")) format.")
    }

    /// The dialog's informative text. Feedback #22 rewrote it: the old
    /// "depth effect" wording understated the stakes — an unconverted
    /// legacy pack on iOS 27 does not look flat, it never appears at all.
    static var message: String {
        String(localized: "iOS 27's wallpaper library cannot read this legacy (WWDC22) layout at all: installed as-is, the wallpaper would never appear — no error, just nothing. Converting rewrites the pack into the modern layout iOS 27 reads. Pick “Install as is” to push the original files untouched instead.")
    }

    /// `Convert (may break the wallpaper)` — the reference's accepted-role button,
    /// and its default.
    static var convertTitle: String { String(localized: "Convert (may break the wallpaper)") }
    /// `Install as is` — the reference's rejected-role button.
    static var asIsTitle: String { String(localized: "Install as is") }
}


/// A cheap identity for a file on disk: size + modification time.
///
/// The pack caches (the import list, the legacy-family scan) key on this
/// instead of re-opening archives. A stat is microseconds; opening a
/// 70 MB zip and walking its entries is not, and the walk was being paid
/// again on every screen appearance and every selection tap. Any write
/// to the file — a repair swapping its contents, a re-import — moves
/// the mtime and so misses the cache on its own.
enum PackFileFingerprint {
    static func of(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return "\(size)|\(mtime)"
    }
}

/// The imported packs, as files in this app's container.
///
/// The reference keeps its tendie list in memory (`tweaks[TweakID.PosterBoard]`)
/// and loses it on exit.  A pack is tens of megabytes that the user picked by
/// hand through the document picker, so here the **directory is the list**: a
/// pack is imported once, stays on disk, and the page shows what it finds.  That
/// is a deliberate divergence, and the only one in this area — nothing about
/// what reaches the device changes.
enum PosterBoardImports {
    static var directory: URL {
        URL.documents.appendingPathComponent("PosterBoard/Imports", conformingTo: .data)
    }

    /// A name that is not taken yet, so a second import of the same pack does
    /// not overwrite the first.
    static func uniqueDestination(for name: String) -> URL {
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        return directory.appendingPathComponent(AfcFileExplorer.uniqueName(name, against: existing),
                                                conformingTo: .data)
    }

    /// Import one picked file and return every pack that joined the
    /// list because of it.
    ///
    /// Copies rather than references: the picker's URL is security-scoped
    /// and its access ends with the callback, so a pack kept by reference
    /// would be unreadable on the next apply.
    ///
    /// Collection #269 (Grace, 2026-11-13): users kept arriving with the
    /// right wallpaper wearing the wrong name, or one layer of zip too
    /// many. The rules now:
    ///   * the stored name always ends in `.tendies`, whatever the pick
    ///     was called — the content is validated, not the suffix;
    ///   * a zip that IS a pack (its contents are the wallpaper) imports
    ///     like any pack; a zip that is a BAG (`.tendies` files inside,
    ///     possibly in a folder) imports each pack it carries;
    ///   * rar / 7z cannot be opened here at all and are refused with
    ///     words that say what to do instead — never a silent failure;
    ///   * a pack with structural problems is repaired right here, the
    ///     way tapping 「壁纸修复」 would — nobody has to know there was
    ///     anything to fix.
    static func importPicked(from source: URL) throws -> [PosterBoardTendie] {
        try importPicked(from: source, progress: nil)
    }

    /// The same import, reporting real progress (Grace,
    /// 2026-11-23): the fraction follows bytes actually copied
    /// or extracted plus the repair stages — never a timer, never
    /// a guess. `progress` fires on the caller's thread.
    static func importPicked(from source: URL,
                             progress: ((Double) -> Void)?) throws -> [PosterBoardTendie] {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        if let format = archiveFormat(of: source) ?? archiveFormat(ofFile: source) {
            throw DriftError("这个文件是 \(format) 压缩包，Drift 打不开这种格式。"
                + "请先把它解压开，再导入里面的 .tendies 文件；或者直接导入 .tendies，不要隔着这一层压缩。")
        }

        let started = Date()
        // File-based throughout (cleanup round, 2026-11-13): the pick
        // used to be read whole into memory — and a bag's every inner
        // pack held at once — before anything was stored. A 70 MB
        // pack (or a bag of them) now moves disk-to-disk; the only
        // full read left is the base64 fallback below, which is
        // text by definition and cannot be streamed.
        let byteCount = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size]
            as? NSNumber)?.int64Value ?? 0
        AppLog.op("导入：收到 \(source.lastPathComponent)（\(byteCount) 字节）")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let first = attemptImport(from: source, sourceName: source.lastPathComponent,
                                  since: started, progress: progress)
        if let packs = first.packs { return packs }

        // A pack circulating as base64 text: decode it to a scratch
        // file and try once more against the plain ZIP.
        if let decoded = base64UnwrappedFile(from: source) {
            defer { try? FileManager.default.removeItem(at: decoded) }
            let second = attemptImport(from: decoded, sourceName: source.lastPathComponent,
                                       since: started, progress: progress)
            if let packs = second.packs { return packs }
            throw second.packError ?? first.packError ?? DriftError("这个文件不是能用的壁纸包。")
        }

        // Neither a pack nor a bag of packs: the validator's own words.
        throw first.packError ?? DriftError("这个文件不是能用的壁纸包。")
    }

    /// One import attempt against a file on disk: as a pack first
    /// (whatever it was called), then as a bag of packs. On failure
    /// returns the pack attempt's error, which is the message the
    /// validator would have given the user.
    private static func attemptImport(from file: URL, sourceName: String,
                                      since started: Date,
                                      progress: ((Double) -> Void)?) -> (packs: [PosterBoardTendie]?, packError: Error?) {
        let packName = normalizedName(for: sourceName)
        do {
            let tendie = try storePackCopying(from: file, named: packName,
                                              progress: progress.map { report in
                                                  { report(0.75 * $0) }
                                              })
            let result = finishImport(tendie, progress: progress.map { report in
                { report(0.75 + 0.25 * $0) }
            })
            AppLog.timing("导入 \(packName)", since: started)
            return (result, nil)
        } catch {
            let packError = error
            let bagged = importBag(from: file, progress: progress)
            if !bagged.isEmpty {
                AppLog.op("导入：从 \(sourceName) 里取出 \(bagged.count) 个壁纸包")
                AppLog.timing("导入压缩包 \(sourceName)", since: started)
                return (bagged, nil)
            }
            return (nil, packError)
        }
    }

    /// Every pack inside a bag archive, imported one at a time: each
    /// entry is extracted to a scratch file and stored from there, so
    /// a bag of large packs never holds more than one on disk outside
    /// the library itself — and none of them in memory. An entry that
    /// cannot be stored at all is skipped; size and structure
    /// mismatches no longer skip — they ride back on the pack as
    /// warnings (Grace, 2026-12-02).
    private static func importBag(from file: URL,
                                  progress: ((Double) -> Void)?)
        -> [PosterBoardTendie] {
        guard let archive = try? Archive(url: file, accessMode: .read)
        else { return [] }
        let fm = FileManager.default
        var result: [PosterBoardTendie] = []
        let entries = archive.filter {
            $0.type == .file && $0.path.lowercased().hasSuffix(".tendies")
        }
        let totalBytes = entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        var doneBytes: UInt64 = 0
        for entry in entries {
            let entryName = (entry.path as NSString).lastPathComponent
            let scratch = fm.temporaryDirectory
                .appendingPathComponent("drift-inner-\(UUID().uuidString).tendies")
            defer { try? fm.removeItem(at: scratch) }
            let entryBase = doneBytes
            doneBytes += entry.uncompressedSize
            guard (try? archive.extract(entry, to: scratch)) != nil,
                  isZIPFile(scratch) else { continue }
            if let progress, totalBytes > 0 {
                let halfway = entryBase + entry.uncompressedSize / 2
                progress(Double(halfway) / Double(totalBytes))
            }
            do {
                let tendie = try storePackCopying(from: scratch,
                                                  named: normalizedName(for: entryName))
                result.append(contentsOf: finishImport(tendie))
            } catch {
                AppLog.warn("导入：压缩包里的 \(entryName) 不是能用的壁纸包，跳过")
            }
            if let progress, totalBytes > 0 {
                progress(min(1, Double(doneBytes) / Double(totalBytes)))
            }
        }
        return result
    }

    /// Whether a file starts with the ZIP signature ("PK").
    private static func isZIPFile(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 2)) ?? nil
        return head?.starts(with: [0x50, 0x4B]) ?? false
    }

    /// rar / 7z by file name — the two formats this app cannot open.
    private static func archiveFormat(of source: URL) -> String? {
        switch source.pathExtension.lowercased() {
        case "rar": return "RAR"
        case "7z": return "7Z"
        default: return nil
        }
    }

    /// The same check by magic bytes, for archives wearing a wrong
    /// name — reads only the file's first bytes, never the whole file.
    private static func archiveFormat(ofFile file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = (try? handle.read(upToCount: 6)) ?? nil else { return nil }
        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7Z" }
        if head.starts(with: [0x52, 0x61, 0x72, 0x21]) { return "RAR" }
        return nil
    }

    /// The stored name: the pick's own name with its suffix corrected
    /// to `.tendies` (#269). Content is validated separately — this is
    /// only about what the pack is called in the list.
    private static func normalizedName(for fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return (base.isEmpty ? "壁纸包" : base) + ".tendies"
    }

    /// The warning for a stored pack whose canvas was made for
    /// another screen size, or nil when it fits. This was a refusal
    /// from 2026-11-28 to 2026-12-02 (Grace: on an iPad an iPhone
    /// pack can never match the lock screen); Grace, 2026-12-02:
    /// it imports anyway and the warning is the user's to weigh —
    /// other tools flash such packs without asking.
    ///
    /// The pack's canvases are every size it declares: each
    /// descriptor's `logicalScreenClass` and each layer document's
    /// own declared size. A pack carrying a variant for this device
    /// passes — any one canvas within the flash gate's tolerance of
    /// the running screen is enough. On a phone, any phone-sized
    /// canvas passes as well (Grace, 2026-11-29: iPhone models
    /// differ by a size step and their packs interchange). A readable
    /// pack that declares nothing is measured by the size the
    /// converter itself assumes for it (390×844); a file that is not
    /// an archive at all is left to the validator's own error.
    private static func wrongScreenSizeWarning(file: URL, name: String) -> String? {
        guard let archive = try? Archive(url: file, accessMode: .read) else { return nil }
        var canvases: [(width: Int, height: Int)] = []
        for entry in archive where entry.path.hasSuffix("Wallpaper.plist") {
            guard let data = entryData(entry, in: archive),
                  let object = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil),
                  let dict = object as? [String: Any],
                  let parsed = PosterBoardConverter.parseLogicalScreenClass(
                    dict["logicalScreenClass"] as? String)
            else { continue }
            canvases.append((parsed.width, parsed.height))
        }
        for entry in archive where entry.path.hasSuffix(".ca/index.xml") {
            guard let data = entryData(entry, in: archive),
                  let text = String(data: data, encoding: .utf8),
                  let size = documentSize(inIndexXML: text),
                  !canvases.contains(where: { $0 == size })
            else { continue }
            canvases.append(size)
        }
        let candidates = canvases.isEmpty ? [(width: 390, height: 844)] : canvases
        let current = PosterBoardVideo.deviceScreenPoints()
        let toleranceW = max(8, current.width / 10)
        let toleranceH = max(8, current.height / 10)
        if candidates.contains(where: {
            abs($0.width - current.width) <= toleranceW
                && abs($0.height - current.height) <= toleranceH
        }) { return nil }
        // Phone packs pass on any phone (Grace, 2026-11-29): iPhone
        // canvases differ by a model step (a 390×844 pack against
        // a 440×956 phone), and a cover-style pack survives that.
        // The strict match stays for iPad, where a phone canvas
        // was the original field failure, and for pad canvases
        // arriving on a phone. A canvas counts as a phone canvas
        // when its short side stays under 600 points — every
        // iPhone is at most 440 wide, every iPad at least 744.
        if PosterBoardVideo.deviceScreenMetrics().idiom == "iphone",
           candidates.contains(where: { min($0.width, $0.height) < 600 }) {
            return nil
        }
        let first = candidates[0]
        let message = "是按 \(first.width)×\(first.height) 的屏幕做的，"
            + "这台机器是 \(current.width)×\(current.height)，尺寸对不上，"
            + "刷上去锁屏画面可能变形。"
        AppLog.warn("导入提醒：「\(name)」\(message)")
        return message
    }

    /// One archive entry's bytes. Only ever called on plist and
    /// index files — small by construction.
    private static func entryData(_ entry: Entry, in archive: Archive) -> Data? {
        var data = Data()
        do {
            _ = try archive.extract(entry) { data.append($0) }
        } catch {
            return nil
        }
        return data
    }

    private static let documentWidthRE = try! NSRegularExpression(
        pattern: #"<key>documentWidth</key>\s*<real>([\d.]+)</real>"#)
    private static let documentHeightRE = try! NSRegularExpression(
        pattern: #"<key>documentHeight</key>\s*<real>([\d.]+)</real>"#)

    /// The document size an index.xml declares, the same two keys
    /// `PosterBoardVideo.productDocumentSizes` reads from a stored
    /// video product.
    private static func documentSize(inIndexXML text: String)
        -> (width: Int, height: Int)? {
        let range = NSRange(text.startIndex..., in: text)
        guard let w = documentWidthRE.firstMatch(in: text, range: range),
              let h = documentHeightRE.firstMatch(in: text, range: range),
              let wr = Range(w.range(at: 1), in: text),
              let hr = Range(h.range(at: 1), in: text),
              let width = Double(text[wr]), let height = Double(text[hr])
        else { return nil }
        return (Int(width.rounded()), Int(height.rounded()))
    }

    /// Copy one pack file in under `name` and validate it. A failed
    /// validation removes the file again — nothing half-imported is
    /// left behind for the next launch to trip over.
    private static func storePackCopying(from file: URL, named name: String,
                                         progress: ((Double) -> Void)? = nil) throws -> PosterBoardTendie {
        let destination = uniqueDestination(for: name)
        do {
            if let progress {
                try copyChunked(from: file, to: destination, progress: progress)
            } else {
                try FileManager.default.copyItem(at: file, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw DriftError("无法把 \(name) 拷贝进应用：" + error.localizedDescription)
        }
        do {
            var tendie = try PosterBoardTendie(url: destination)
            tendie.sizeWarning = wrongScreenSizeWarning(file: destination, name: name)
            return tendie
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Copy in 1 MiB chunks, reporting the fraction of real
    /// bytes moved — the import progress bar's measuring tape.
    private static func copyChunked(from source: URL, to destination: URL,
                                    progress: (Double) -> Void) throws {
        let total = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size]
            as? NSNumber)?.int64Value ?? 0
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destination)
        var copied: Int64 = 0
        while true {
            let chunk = reader.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            writer.write(chunk)
            copied += Int64(chunk.count)
            if total > 0 { progress(min(1, Double(copied) / Double(total))) }
        }
        try writer.close()
        progress(1)
    }

    /// The steps every stored pack goes through before it joins the
    /// list, returning the pack plus anything the steps produced.
    private static func finishImport(_ tendie: PosterBoardTendie,
                                     progress: ((Double) -> Void)? = nil) -> [PosterBoardTendie] {
        // #259 (Grace, 2026-11-12): a shared placeholder descriptor id
        // is swapped for a fresh one right here, at import — the pack
        // that joins the list is already clean. Best-effort: any
        // failure keeps the pack exactly as imported.
        PackIdentity.normalizeStoredPack(at: tendie.url, siblings: load().map(\.url))
        var clean = (try? PosterBoardTendie(url: tendie.url)) ?? tendie
        let version = DeviceIdentityMonitor.shared.current.version.isEmpty
            ? WorseQueryEscape.processVersion
            : DeviceIdentityMonitor.shared.current.version
        // iOS 17 only: fill missing per-descriptor instance plists at import.
        // Existing pack files are preserved; failures leave the original pack.
        if let completed = PackInstanceConfigs.completeIfNeeded(clean, deviceVersion: version) {
            clean = completed
        }
        var result = [clean]
        // #269: structural problems are repaired at import too, the
        // same repair the detail flow offered by hand. Best-effort —
        // a failed repair keeps the pack and the log says so; the
        // caller still checks for blocking issues afterwards.
        let importIssues = PackRepair.inspect(clean)
        if !importIssues.isEmpty {
            if let repaired = try? PackRepair.repair(clean, issues: importIssues,
                                                     deviceVersion: version,
                                                     progress: progress ?? { _ in }) {
                // #291 (Grace, 2026-11-13): an import-time repair is
                // invisible in the list — the repaired pack REPLACES
                // the imported one under its own file name, so the
                // list holds exactly one pack, wearing the original
                // name with no「已修复」mark. Only a repair the user
                // runs by hand (detail page / list actions) still
                // produces a separate `(patched)` pack. The swap is
                // best-effort like the repair itself: if the file
                // cannot be moved over, the repaired pack joins the
                // list the old way and the original stays.
                let fm = FileManager.default
                if repaired.url != clean.url,
                   (try? fm.removeItem(at: clean.url)) != nil,
                   (try? fm.moveItem(at: repaired.url, to: clean.url)) != nil,
                   let swapped = try? PosterBoardTendie(url: clean.url) {
                    AppLog.op("导入：\(clean.name) 查到结构问题，已自动修复并替换原包（列表只留修好的这一份）")
                    result = [swapped]
                } else {
                    AppLog.op("导入：\(clean.name) 查到结构问题，已自动修复出 \(repaired.name)")
                    result.append(repaired)
                }
            } else {
                AppLog.warn("导入：\(clean.name) 查到结构问题，这次自动修复没成功")
            }
        }
        // The size warning was measured on the pack as imported; the
        // re-reads above (repair, swap) rebuild the object from disk
        // and would drop it — carry it onto whatever joins the list.
        result = result.map { pack in
            var pack = pack
            pack.sizeWarning = tendie.sizeWarning
            return pack
        }
        return result
    }

    /// A base64-wrapped pack, decoded into a scratch file.
    ///
    /// Some packs circulate as base64 *text* wearing a `.tendies` name — the
    /// whole ZIP is in there, encoded (verified on Grace's real packs,
    /// 2026-11-09: the text decodes to a well-formed pack, while the archive
    /// reader alone reports a missing end-of-central-directory and refuses
    /// it). What is stored is always the plain ZIP, so every later reader —
    /// unpack, previews, apply — sees the one true form.
    ///
    /// A decode is accepted only when it lands on a ZIP header, and
    /// plain ZIPs never reach this function (the first attempt already
    /// took them) — so a nil here means "not base64 either" and the
    /// first attempt's error stands, exactly as before.
    private static func base64UnwrappedFile(from source: URL) -> URL? {
        guard let data = try? Data(contentsOf: source),
              !data.starts(with: [0x50, 0x4B]),
              let decoded = Data(base64Encoded: data, options: .ignoreUnknownCharacters),
              decoded.starts(with: [0x50, 0x4B]) else { return nil }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-b64-\(UUID().uuidString).tendies")
        guard (try? decoded.write(to: scratch)) != nil else { return nil }
        return scratch
    }

    /// Every imported pack, newest last, in file-name order.
    ///
    /// Cached (cleanup round, 2026-11-13): the directory fingerprint —
    /// names, sizes, mtimes — is re-stat'ed on every call, which is
    /// cheap, and the expensive part (opening every archive) only
    /// reruns when the fingerprint moved. Callers used to pay a full
    /// rescan per call: the Home page's initial state, every import's
    /// finish step, the deep-repair lookup that wants one pack by name.
    private static var loadCache: (fingerprint: String, packs: [PosterBoardTendie])?
    private static let loadCacheLock = NSLock()

    static func load() -> [PosterBoardTendie] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        let fingerprint = names
            .map { "\($0)=\(PackFileFingerprint.of(directory.appendingPathComponent($0)))" }
            .joined(separator: ";")
        loadCacheLock.lock()
        if let cache = loadCache, cache.fingerprint == fingerprint {
            loadCacheLock.unlock()
            return cache.packs
        }
        loadCacheLock.unlock()
        let packs = names.compactMap { try? PosterBoardTendie(url: directory.appendingPathComponent($0)) }
        loadCacheLock.lock()
        loadCache = (fingerprint, packs)
        loadCacheLock.unlock()
        return packs
    }

    static func remove(_ tendie: PosterBoardTendie) {
        try? FileManager.default.removeItem(at: tendie.url)
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The reference's cap (`PosterboardTweak.verify_tendie`).
    static let descriptorLimit = 10
}
