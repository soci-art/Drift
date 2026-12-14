import Foundation
import ZIPFoundation

/// Shared PosterBoard store helpers, plus the tunnel-side container lookup.
///
/// The descriptor discovery below (`findDescriptors`, `countDescriptors`,
/// `randomizeIdentifiers`, `directories`) is what every writer stages packs
/// with — 本机直刷, Hotd0g直刷, 内核直刷 and the restore compile all find
/// descriptors the same way. `resolveContainer` looks PosterBoard's data
/// container up over the pairing tunnel for the management page; the tunnel
/// itself stays for 恢复刷 and wallpaper management.
enum PosterBoardAirlift {
    /// The bundle whose container holds the store.
    static let bundleID = "com.apple.PosterBoard"

    /// Cached container path.
    ///
    /// The UUID changes on every reinstall and on some OS updates, so a stored
    /// path can be a path to nothing. It is therefore a *cache*, refreshed
    /// whenever an inject fails, and never trusted past a failure.
    private static let containerKey = "PosterBoardAirliftContainer"

    static var cachedContainer: String {
        get { UserDefaults.standard.string(forKey: containerKey) ?? "" }
        set {
            UserDefaults.standard.set(newValue, forKey: containerKey)
            // Seed the local channel's cache from a path the tunnel just
            // resolved. Zero extra work, and it turns a first local run from
            // a full pathleak scan into one or two probes.
            guard !newValue.isEmpty, PosterBoardLocal.cachedContainer.isEmpty else { return }
            PosterBoardLocal.cachedContainer = newValue.hasSuffix("/")
                ? String(newValue.dropLast()) : newValue
        }
    }

    /// PosterBoard's data container, looked up over the tunnel.
    @discardableResult
    static func resolveContainer(pairingPath: String) async throws -> String {
        let container = try await Airlift.appContainer(pairingPath: pairingPath, bundleID: bundleID)
        cachedContainer = container
        return container
    }


    // MARK: - Descriptor discovery

    /// How many descriptors a pack will yield, counted from the archive listing.
    ///
    /// The same rule as `findDescriptors`, applied to entry paths instead of to an
    /// extracted tree, so the number the progress bar divides by is the number of
    /// injections that will actually be attempted. Nothing is unpacked: a child
    /// counts only if something lives *under* it, which is what makes it a
    /// directory once extracted.
    ///
    /// An unreadable archive counts as zero rather than throwing: the count is
    /// only a progress denominator, and a wrong one is recoverable in a way a
    /// failed apply is not — the pack still gets unpacked and injected below.
    static func countDescriptors(inArchiveAt url: URL) -> Int {
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            return 0
        }

        // The marker folders `findDescriptors` looks for, in the order it looks
        // for them, paired with whether the extension id comes from the path.
        let markers: [(name: String, fromPath: Bool)] = [
            ("descriptors", true), ("descriptor", true),
            ("ordered-descriptors", true), ("ordered-descriptor", true),
            ("video-descriptors", false), ("video-descriptor", false),
        ]

        var paths: [String] = []
        for entry in archive {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard !parts.contains("__MACOSX") else { continue }
            guard let marker = markers.first(where: { parts.contains($0.name) }),
                  let index = parts.firstIndex(of: marker.name),
                  index + 2 < parts.count,
                  !parts[index + 1].hasPrefix(".")
            else { continue }
            // A store snapshot carries the extension id above the marker; a bare
            // pack does not, and the marker sits at the root instead of nested.
            // Either way one descriptor is the *immediate child* of the marker,
            // so the child name is the whole key — keying on the rest of the path
            // would count every file in the subtree instead.
            paths.append(parts[index + 1])
        }
        return Set(paths).count
    }

    struct Descriptor {
        let extensionID: String
        let url: URL
    }

    /// The visible, non-hidden subdirectories of `url`, or nothing if it cannot
    /// be read.
    ///
    /// A file-scope helper rather than a nested one, because the store walk and
    /// the finder both need it and a nested function is only in scope inside the
    /// declaration it is written in.
    static func directories(_ url: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        return entries.filter { entry in
            (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                && !entry.lastPathComponent.hasPrefix(".")
                && entry.lastPathComponent != "__MACOSX"
        }
    }

    /// Every store directory in an unpacked pack, in walk order.
    ///
    /// Found by walking rather than by guessing the layout, because the
    /// reference's guess — `root/container`, then `root` — is wrong twice over
    /// for a real snapshot, and both misses are silent. It has been seen spelled
    /// `container/`, `Container/`, and wrapped in a folder named after the pack,
    /// so `iPhone 18 Pro - All Colors.tendies` unpacks to
    /// `<pack>/Container/Library/Application Support/PRBPosterExtensionDataStore/61/…`
    /// and neither of the two guessed paths exists. A fixed path also cannot see
    /// a store two levels down, so a fix that only tried `root/Container` would
    /// pass the next pack and fail the one after it.
    ///
    /// Bounded and pruned, so this stays cheap: the walk stops descending at a
    /// descriptor tree — nothing inside `descriptors/` is a store, and that is
    /// where a snapshot keeps its hundreds of folders — and at the store itself.
    private static func storeDirectories(in root: URL) -> [URL] {
        let payloadTrees: Set<String> = [
            "descriptors", "descriptor", "ordered-descriptors", "ordered-descriptor",
            "video-descriptors", "video-descriptor",
        ]
        var found: [URL] = []
        // 6 covers the deepest layout seen (pack folder, `Container`, `Library`,
        // `Application Support`) with room to spare, and the pruning is what
        // makes the depth safe rather than the walk itself.
        func walk(_ directory: URL, depth: Int) {
            guard depth > 0 else { return }
            for child in directories(directory) {
                let name = child.lastPathComponent
                if name == PosterBoard.storeDirectoryName {
                    found.append(child)
                    continue
                }
                guard !payloadTrees.contains(name) else { continue }
                walk(child, depth: depth - 1)
            }
        }
        walk(root, depth: 6)
        return found
    }

    /// Every descriptor folder in an unpacked pack, with the extension that owns it.
    ///
    /// A port of the reference's `findDescriptorsWithExtensions`
    /// (`ios-app/TendiesEngine.swift:570`), and the cascade order is load-bearing:
    /// each step returns as soon as it found anything, so a `container/` snapshot
    /// is read through the store's own layout first and a bare pack falls through
    /// to the shapes below.
    ///
    /// This was previously a single rule — a directory named `descriptors`
    /// anywhere under `Extensions/` — which is only step 1 of the reference, and
    /// which matched *nothing* in practice: every pack in the wild is a bare
    /// `descriptors/<UUID>` tree with no `Extensions/` component anywhere in it.
    /// The result was "no descriptor folders found in this pack" for all of them.
    static func findDescriptors(in root: URL,
                                defaultExtension: String,
                                log: (String) -> Void) -> [Descriptor] {
        let manager = FileManager.default

        // 1. A full store snapshot: the extension id is in the path. Every version
        //    directory is read, not just the one we would write to — a snapshot
        //    carries the version it was taken from, which is not necessarily
        //    `fallbackStructureVersion`.
        var found: [Descriptor] = []
        for store in storeDirectories(in: root) {
            let listed = directories(store)
            // A store with no version directory at all cannot be read this way;
            // the write path still has a version, so look there instead.
            let versionFolders = listed.isEmpty
                ? [store.appendingPathComponent(String(PosterBoard.fallbackStructureVersion))]
                : listed
            for versionFolder in versionFolders {
                for extFolder in directories(versionFolder.appendingPathComponent("Extensions")) {
                    let descDir = extFolder.appendingPathComponent("descriptors")
                    guard manager.fileExists(atPath: descDir.path) else { continue }
                    found += directories(descDir).map {
                        Descriptor(extensionID: extFolder.lastPathComponent, url: $0)
                    }
                }
            }
            if !found.isEmpty { break }
        }
        if !found.isEmpty {
            log("  found \(found.count) descriptor folder(s) in the store snapshot")
            return found
        }

        // 2. A bare pack: the descriptor tree is the root's, and the extension is
        //    whatever the user said the pack is for.
        for folderName in ["descriptors", "descriptor", "ordered-descriptors", "ordered-descriptor"] {
            let descDir = root.appendingPathComponent(folderName)
            guard manager.fileExists(atPath: descDir.path) else { continue }
            let entries = directories(descDir)
            guard !entries.isEmpty else { continue }
            log("  found \(entries.count) descriptor folder(s) under \(folderName)/")
            return entries.map { Descriptor(extensionID: defaultExtension, url: $0) }
        }

        // 3. Video descriptors, which only ever belong to the photos provider.
        for folderName in ["video-descriptors", "video-descriptor"] {
            let descDir = root.appendingPathComponent(folderName)
            guard manager.fileExists(atPath: descDir.path) else { continue }
            let entries = directories(descDir)
            guard !entries.isEmpty else { continue }
            log("  found \(entries.count) video descriptor folder(s) under \(folderName)/")
            return entries.map {
                Descriptor(extensionID: "com.apple.PhotosUIPrivate.PhotosPosterProvider", url: $0)
            }
        }

        // 4. The root *is* the descriptor.
        if manager.fileExists(atPath: root.appendingPathComponent("versions").path)
            || manager.fileExists(atPath: root.appendingPathComponent("Wallpaper.plist").path)
            || manager.fileExists(atPath: root.appendingPathComponent(
                "com.apple.posterkit.provider.descriptor.identifier").path) {
            log("  the pack root is the descriptor")
            return [Descriptor(extensionID: defaultExtension, url: root)]
        }

        // 5. Last resort: any immediate subfolder that is a UUID or has a
        //    `versions/` of its own.
        for sub in directories(root) {
            let hasVersions = manager.fileExists(atPath: sub.appendingPathComponent("versions").path)
            guard hasVersions || UUID(uuidString: sub.lastPathComponent) != nil else { continue }
            found.append(Descriptor(extensionID: defaultExtension, url: sub))
        }
        if !found.isEmpty {
            log("  found \(found.count) descriptor folder(s) by shape")
        }
        return found
    }

    /// Keep the same three identity fields in sync as the backup compiler.
    /// Mercury's identifiers are provider lookup keys, so its entire descriptor
    /// is preserved. Other providers need a sidecar even when the pack omitted it.
    static func randomizeIdentifiers(in folder: URL, numericID: Int,
                                     extensionID: String) throws {
        guard extensionID != "com.apple.MercuryPoster" else { return }
        try Data(String(numericID).utf8).write(to: folder.appendingPathComponent(
            "com.apple.posterkit.provider.descriptor.identifier"))
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            throw DriftError("无法读取描述文件：\(folder.lastPathComponent)")
        }

        while let url = walker.nextObject() as? URL {
            let name = url.lastPathComponent
            if name == "__MACOSX" || name == ".DS_Store" || name.hasPrefix("._") {
                walker.skipDescendants()
                continue
            }
            switch name {
            case "com.apple.posterkit.provider.contents.userInfo":
                let updated = try PosterBoardPlist.set(contentsOf: url,
                    key: "wallpaperRepresentingIdentifier", value: String(numericID),
                    recursive: false)
                try updated.write(to: url)
            default:
                if name.hasSuffix("Wallpaper.plist") {
                    let updated = try PosterBoardPlist.set(contentsOf: url,
                        key: "identifier", value: numericID, recursive: false)
                    try PosterBoardPlist.alignedForFamily(updated).write(to: url)
                }
            }
        }
    }
}
