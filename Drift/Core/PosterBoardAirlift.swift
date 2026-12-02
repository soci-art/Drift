import Foundation
import ZIPFoundation

/// PosterBoard over an AirTraffic tunnel instead of a protective backup.
///
/// The reference for this is AirCard's `TendiesEngine`, and the difference from
/// `PosterBoard.compile` is the whole point of it: nothing is backed up and
/// nothing is restored. A descriptor folder is staged here, and
/// `al_exploit_inject_folder` moves it into PosterBoard's own data container, so
/// there is no manifest domain, no store database, and no reboot.
///
/// What that buys and what it costs, because both matter to the user:
///
///  * **Buys** — no full protective backup (the expensive part of the other mode),
///    and a respring is enough to make the wallpapers appear.
///  * **Costs** — iOS 17.0+, an unlocked device, and a store reset cannot be
///    expressed: this path can add a descriptor, not remove one.
///
/// AirLift is the default; protective backup also supports store resets.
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

    /// Inject the selected packs, and respring so they show up.
    ///
    /// - Parameters:
    ///   - selection: packs and locally generated video descriptors are both
    ///     staged and injected here; reset operations remain unsupported.
    ///   - templates: configured before descriptor discovery, alongside the packs.
    ///   - structureVersion: the store directory version, from
    ///     `PosterBoard.verifiedTunnelStructureVersion` (61 on every system this
    ///     route supports; the tunnel itself cannot read it from the device).
    ///   - deviceVersion: the device's iOS version, for the legacy-conversion gate
    ///     only. Same number, same gate and same conversion as the backup path —
    ///     see the note at the conversion itself.
    static func apply(
        selection: PosterBoardSelection,
        templates: [TemplateFile] = [],
        structureVersion: Int,
        deviceVersion: String,
        pairingPath: String,
        log: @escaping @Sendable (String) -> Void,
        progress: @escaping (Double) -> Void
    ) async throws -> PosterStoreVerification {
        let packs = selection.tendies
        struct Source {
            let name: String
            let url: URL
            let defaultExtension: String
            let plannedDescriptors: Int
            let extract: (URL) async throws -> Void
        }
        var sources = packs.map { pack in
            Source(name: pack.name, url: pack.url,
                   defaultExtension: pack.posterType.extensionBundleID,
                   plannedDescriptors: countDescriptors(inArchiveAt: pack.url)) { stage in
                try await Airlift.extractZip(archivePath: pack.url.path, destDir: stage.path)
                if PosterBoard.shouldConvertLegacy(pack: pack, deviceVersion: deviceVersion, log: log) {
                    PosterBoard.convertLegacyPack(pack.name, at: stage, log: log)
                }
            }
        }
        sources += templates.map { template in
            Source(name: template.title, url: template.url,
                   defaultExtension: PosterBoardPosterType.collections.extensionBundleID,
                   plannedDescriptors: countDescriptors(inArchiveAt: template.url)) { stage in
                try template.extract(to: stage)
                PosterBoard.convertLegacyPack(template.title, at: stage, log: log)
            }
        }
        var generatedVideoDirectory: URL?
        defer {
            if let generatedVideoDirectory {
                try? FileManager.default.removeItem(at: generatedVideoDirectory)
            }
        }
        if selection.plan != nil || selection.preGeneratedVideoDirectory != nil {
            let directory = PosterBoard.workDirectory.appendingPathComponent(
                "airlift-video-\(UUID().uuidString)", isDirectory: true)
            generatedVideoDirectory = directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await PosterBoardVideo.generate(selection: selection, outputDirectory: directory, log: log)
            sources.append(Source(
                name: "视频：\(selection.videoDisplayName ?? "Video")",
                url: directory,
                defaultExtension: PosterBoardPosterType.collections.extensionBundleID,
                plannedDescriptors: 1
            ) { stage in
                for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    try FileManager.default.copyItem(at: child, to: stage.appendingPathComponent(child.lastPathComponent, isDirectory: true))
                }
            })
        }
        guard !sources.isEmpty else { throw DriftError("没有可注入的 PosterBoard 包、模板或视频。") }

        var container = cachedContainer
        if container.isEmpty {
            log("Locating \(bundleID) over the tunnel…")
            container = try await resolveContainer(pairingPath: pairingPath)
        }
        if !container.hasSuffix("/") { container += "/" }
        log("PosterBoard container: \(container)")
        // The version directory is not read back from the device — the FFI has no
        // readdir — so it is the one this port knows, and saying so in the log is
        // what makes a descriptor that does not show up diagnosable afterwards.
        log("Store version directory: \(structureVersion) (checked against the verified map for this OS)")

        // Pre-write read (2.0.0): enumerate the device's store before
        // writing, so the structure version and the target providers are
        // checked against the device's own state rather than assumed.
        let preItems = await PosterStoreCheck.enumerateStore(
            pairingPath: pairingPath, containerPath: container,
            structureVersion: structureVersion,
            targetProviders: Set(sources.map(\.defaultExtension)), log: log)
        let versionSource = PosterStoreCheck.versionSource(
            structureVersion: structureVersion, preItems: preItems)
        log(versionSource)
        let providersSeen = Set((preItems ?? []).map(\.extension))
        // 原样写兜底的防重复刷：写前枚举已经看到的描述符，跳过、不重写。
        let preKeys = Set((preItems ?? []).map { "\($0.extension)/\($0.uuid)" })
        var rawKeys: Set<String> = []

        var injected = 0
        /// What actually landed, as (pack, provider, descriptor id, numeric
        /// identifier) — the post-write enumeration is checked against exactly
        /// this set, and the confirmed subset becomes the management receipts.
        var written: [(pack: String, extensionID: String, uuid: String, numericID: Int,
                       parent: String?, note: String?)] = []

        // Progress is counted per descriptor, not per pack. A pack is a loop over
        // its descriptors, and each of those opens its own tunnel and syncs its
        // own files, so the time is in the inner loop: reporting once per pack
        // left the bar sitting still for the entire run and jumping at the end.
        //
        // The denominator is counted from the archives' own listings rather than
        // after extraction, because the extraction happens one pack at a time and
        // each stage is deleted as soon as that pack is done — by the time the
        // last descriptor is injected, the earlier counts are gone. Reading the
        // zip directory is cheap and needs no unpack.
        let planned = sources.reduce(0) { $0 + $1.plannedDescriptors }
        var done = 0
        let overall = { (completed: Int) -> Double in
            guard planned > 0 else { return 0 }
            return min(100, Double(completed) / Double(planned) * 100)
        }
        progress(overall(done))

        for (index, source) in sources.enumerated() {
            log("[\(index + 1)/\(sources.count)] \(source.name)")
            // The `do` block is what scopes the `defer`. A `defer` written directly
            // in the loop body belongs to the *function*, so every stage would stay
            // on disk until the whole run finished — and a pack that `continue`s
            // would leave its unpack behind for the next launch. A `do` block is a
            // scope, so each pack is cleaned when that pack is done with.
            do {
                let stage = PosterBoard.workDirectory
                    .appendingPathComponent("airlift-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: stage) }

                // Configure templates before descriptor discovery, just as the
                // backup compiler does. Configuration errors must surface.
                try await source.extract(stage)

                let descriptors = findDescriptors(in: stage,
                                                defaultExtension: source.defaultExtension,
                                                log: log)
                if descriptors.isEmpty {
                    // 原样写兜底（施工单 2026-12-02）：枚举为 0 不再终止，
                    // 整棵载荷树按自带结构写进商店当前代，系统自己收录。
                    let plan = try PosterBoardRawWrite.plan(
                        root: stage, packName: source.name,
                        defaultExtension: source.defaultExtension,
                        container: container, generation: structureVersion, log: log)
                    for (position, unit) in plan.units.enumerated() {
                        guard !preKeys.contains(unit.key) else {
                            log("  原样写：\(unit.key) 已经在商店里，跳过（防重复刷）")
                            continue
                        }
                        do {
                            try await Airlift.injectFolder(
                                pairingPath: pairingPath,
                                folderPath: unit.source.path,
                                targetParentDir: unit.parent,
                                destName: unit.name)
                            injected += 1
                            written.append((pack: source.name,
                                            extensionID: unit.extensionID,
                                            uuid: unit.name,
                                            numericID: unit.numericID,
                                            parent: unit.parent,
                                            note: "原样写"))
                            rawKeys.insert(unit.key)
                            done += 1
                            log("  原样写 ✅ \(position + 1)/\(plan.units.count) → \(unit.key)")
                            progress(overall(done))
                        } catch {
                            cachedContainer = ""
                            done += 1
                            progress(overall(done))
                            log("  ❌ 原样写 \(unit.key): \(error.localizedDescription)")
                        }
                    }
                    continue
                }
                log("  \(descriptors.count) descriptor(s)")

                for (position, descriptor) in descriptors.enumerated() {
                    let target = UUID().uuidString.uppercased()
                    let numericID = Int.random(in: 10000...99999)
                    // A descriptor that keeps the pack's own identifier collides with
                    // every other copy of that pack on the device, so the id is
                    // randomized on the way in — the directory name and the plist
                    // values have to be rewritten together or PosterBoard indexes a
                    // wallpaper it cannot find.

                    // Destination from the descriptor's own extension ID,
                    // via the one shared constructor (铁律 1) — 1.3.0 renamed
                    // Collections to a store folder the device does not have.
                    let parent = PosterBoard.descriptorsParentPath(
                        container: container, structureVersion: structureVersion,
                        extensionID: descriptor.extensionID)
                    do {
                        try randomizeIdentifiers(in: descriptor.url, numericID: numericID,
                                                 extensionID: descriptor.extensionID)
                        // Supported iOS versions read Collections from its current
                        // provider. Do not count a legacy-only write as installed.
                        try await Airlift.injectFolder(
                            pairingPath: pairingPath,
                            folderPath: descriptor.url.path,
                            targetParentDir: parent,
                            destName: target
                        )
                        injected += 1
                        written.append((pack: source.name,
                                        extensionID: descriptor.extensionID,
                                        uuid: target,
                                        numericID: numericID,
                                        parent: nil, note: nil))
                        done += 1
                        log("  ✅ \(position + 1)/\(descriptors.count) → \(descriptor.extensionID)")
                        progress(overall(done))
                    } catch {
                        // A stale cached container is the likeliest cause and the one
                        // worth fixing in place rather than making the user retry.
                        cachedContainer = ""
                        // Counted as attempted, not as injected: the bar is about
                        // how much of the queue is behind us, and a failed
                        // descriptor is not going to be retried in this run.
                        done += 1
                        progress(overall(done))
                        log("  ❌ \(descriptor.extensionID): \(error.localizedDescription)")
                    }
                }
            }
        }

        guard injected > 0 else {
            throw DriftError("没有注入任何 PosterBoard 描述文件。设备必须"
                + "保持解锁并让 LocalDevVPN 连通；如果当时已经解锁，那么缓存的容器信息已过期，并已"
                + "为下一次尝试清除。")
        }

        // Post-write read (2.0.0): enumerate the store itself before
        // claiming anything about display.
        let verification = await PosterStoreCheck.verify(
            pairingPath: pairingPath, containerPath: container,
            structureVersion: structureVersion,
            structureVersionSource: versionSource,
            providersSeen: providersSeen,
            expected: Set(written.map { "\($0.extensionID)/\($0.uuid)" }),
            log: log)

        // Only the descriptors the store confirmed become receipts: the
        // management page must not offer to delete something the store never
        // indexed. This channel's receipts are 注销直刷.
        PosterBoardLocalReceipts.remember(
            written.map { PosterBoardLocalReceipts.TunnelWrite(
                pack: $0.pack, extensionID: $0.extensionID,
                folderName: $0.uuid, numericID: $0.numericID,
                parent: $0.parent, note: $0.note) },
            // 原样写条目由本通道自己的暂存校验确认落盘；商店枚举数不到也让
            // 它进回执，否则管理页看不到、删不掉（施工单验收 4）。
            confirmed: verification.confirmed.union(rawKeys),
            container: container,
            structureVersion: structureVersion,
            channel: .airlift)
        PosterBoardRawWrite.logRecheck(rawKeys: rawKeys,
                                      confirmed: verification.confirmed, log: log)

        log("Respring so PosterBoard re-reads the store…")
        // The injections are the queue, so the bar is full before the respring;
        // the line below is what the operator is actually waiting on, and a bar
        // that sits at 100% through it reads as finished. This is a userspace
        // restart, not a reboot — the device does not go down.
        progress(99)
        try await Airlift.respring()
        progress(100)
        log("Injected \(injected) descriptor(s).")
        return verification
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
