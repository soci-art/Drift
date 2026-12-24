import Foundation
import ZIPFoundation

/// Export wallpapers currently installed in PosterBoard as `.tendies` files.
///
/// The management page already knows how to reach the store through whichever
/// route is usable (本机直刷 / Hotd0g直刷 / 内核直刷). Export reuses that same
/// located store and copies one descriptor at a time into the standard pack
/// shape: `descriptors/<uuid>/…`, plus a small `drift-export.json` sidecar that
/// lets Drift restore the original provider on import.
enum PosterBoardWallpaperExport {
    struct Result {
        let files: [URL]
        let skipped: [String]
        let totalBytes: Int64
    }

    private struct Metadata: Codable {
        let schema: Int
        let name: String
        let provider: String
        let uuid: String
        let generation: Int
        let channel: String
        let exportedAt: String
    }

    static func export(_ entries: [PosterBoardManagement.ManagedEntry],
                       log: @escaping @Sendable (String) -> Void) async throws -> Result {
        guard !entries.isEmpty else {
            throw DriftError("先选择要导出的壁纸。")
        }
        guard let store = await PosterBoardManagement.locatedStore(log: log) else {
            throw DriftError("当前没有可用通道打开壁纸商店。")
        }
        defer { store.release() }

        let fm = FileManager.default
        // Build into a throwaway export folder. The UI hands these URLs to
        // the system share sheet; the user decides whether to share them or
        // choose a destination with “存储到文件”.
        let exports = fm.temporaryDirectory
            .appendingPathComponent("DriftWallpaperExport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        let normalizedStore = store.storePath.hasSuffix("/")
            ? String(store.storePath.dropLast())
            : store.storePath

        var files: [URL] = []
        var skipped: [String] = []
        var totalBytes: Int64 = 0

        for entry in entries {
            var sourceChannel = entry.channel
            var source = normalizedStore
                + "/\(entry.generation)/Extensions/\(entry.provider)/\(entry.channel)/\(entry.uuid)"
            var isDirectory: ObjCBool = false
            if entry.channel == "configurations" {
                let gallery = normalizedStore
                    + "/\(entry.generation)/Extensions/\(entry.provider)/descriptors/\(entry.uuid)"
                if fm.fileExists(atPath: gallery, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    source = gallery
                    sourceChannel = "descriptors"
                    log("[导出壁纸] \(entry.name)：优先使用画廊描述符，不用 configurations 运行态副本")
                }
            }
            guard fm.fileExists(atPath: source, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                skipped.append("\(entry.name)：商店目录里已经找不到这个描述符")
                log("[导出壁纸] 跳过 \(entry.name)：目录不在（\(source)）")
                continue
            }

            do {
                let destination = uniqueDestination(named: entry.name, in: exports)
                let bytes = try buildPack(entry: entry, source: source,
                                          sourceChannel: sourceChannel,
                                          destination: destination, log: log)
                files.append(destination)
                totalBytes += bytes
                log("[导出壁纸] ✅ \(entry.name) → \(destination.lastPathComponent)（\(bytes) 字节）")
            } catch {
                skipped.append("\(entry.name)：\(error.localizedDescription)")
                log("[导出壁纸] ❌ \(entry.name)：\(error.localizedDescription)")
            }
        }

        guard !files.isEmpty else {
            throw DriftError("没有导出任何壁纸：\n" + skipped.joined(separator: "\n"))
        }
        return Result(files: files, skipped: skipped, totalBytes: totalBytes)
    }

    private static func buildPack(entry: PosterBoardManagement.ManagedEntry,
                                  source: String,
                                  sourceChannel: String,
                                  destination: URL,
                                  log: @escaping @Sendable (String) -> Void) throws -> Int64 {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
            .appendingPathComponent("DriftWallpaperExport-\(UUID().uuidString).tendies")
        try? fm.removeItem(at: temp)
        do {
            let archive = try Archive(url: temp, accessMode: .create)
            let rootName = "descriptors/\(entry.uuid)/"
            try archive.addEntry(with: rootName, type: .directory,
                                 uncompressedSize: Int64(0)) { _, _ in Data() }

            var directories: [(relative: String, url: URL)] = []
            var files: [(relative: String, url: URL)] = []
            let versions = (try? fm.contentsOfDirectory(atPath: source + "/versions")) ?? []
            let contents0 = ((try? fm.contentsOfDirectory(
                atPath: source + "/versions/0/contents")) ?? [])
            let remapV0 = !versions.contains("1")
                && contents0.contains(where: { $0.hasSuffix(".wallpaper") })
            if let enumerator = fm.enumerator(at: URL(fileURLWithPath: source, isDirectory: true),
                                              includingPropertiesForKeys: [.isDirectoryKey]) {
                for case let url as URL in enumerator {
                    var relative = String(url.path.dropFirst(source.count + 1))
                    guard !relative.isEmpty else { continue }
                    let lower = relative.lowercased()
                    let leaf = url.lastPathComponent
                    if lower.contains("__macosx/") || leaf == ".DS_Store"
                        || leaf.hasPrefix("._") || lower.hasSuffix(".atx") {
                        continue
                    }
                    if remapV0 {
                        if relative == "versions/0" {
                            relative = "versions/1"
                        } else if relative.hasPrefix("versions/0/") {
                            relative = "versions/1/" + String(relative.dropFirst("versions/0/".count))
                        }
                    }
                    let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                    if isDirectory {
                        directories.append((relative, url))
                    } else {
                        files.append((relative, url))
                    }
                }
            }

            for dir in directories.sorted(by: { $0.relative < $1.relative }) {
                try archive.addEntry(with: rootName + dir.relative + "/", type: .directory,
                                     uncompressedSize: Int64(0)) { _, _ in Data() }
            }
            for file in files.sorted(by: { $0.relative < $1.relative }) {
                try archive.addEntry(with: rootName + file.relative, fileURL: file.url)
            }

            if !fm.fileExists(atPath: source + "/com.apple.posterkit.role.identifier") {
                let role = Data("PRPosterRoleLockScreen".utf8)
                try archive.addEntry(with: rootName + "com.apple.posterkit.role.identifier",
                                     type: .file, uncompressedSize: Int64(role.count)) { position, size in
                    role.subdata(in: Int(position)..<(Int(position) + size))
                }
            }
            if !fm.fileExists(atPath: source + "/com.apple.posterkit.provider.descriptor.identifier"),
               let identifier = descriptorIdentifier(in: source) {
                let data = Data(identifier.utf8)
                try archive.addEntry(with: rootName + "com.apple.posterkit.provider.descriptor.identifier",
                                     type: .file, uncompressedSize: Int64(data.count)) { position, size in
                    data.subdata(in: Int(position)..<(Int(position) + size))
                }
            }

            let metadata = Metadata(
                schema: 1,
                name: entry.name,
                provider: entry.provider,
                uuid: entry.uuid,
                generation: entry.generation,
                channel: sourceChannel,
                exportedAt: ISO8601DateFormatter().string(from: Date())
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try archive.addEntry(with: "drift-export.json", type: .file,
                                 uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }

            try? fm.removeItem(at: destination)
            try fm.moveItem(at: temp, to: destination)
            let bytes = ((try? fm.attributesOfItem(atPath: destination.path))?[.size]
                as? NSNumber)?.int64Value ?? 0
            log("[导出壁纸] 打包 \(entry.provider)/\(entry.channel)/\(entry.uuid)："
                + "\(files.count) 个文件，\(bytes) 字节")
            return bytes
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private static func descriptorIdentifier(in source: String) -> String? {
        let fm = FileManager.default
        let versionsPath = source + "/versions"
        let versions = ((try? fm.contentsOfDirectory(atPath: versionsPath)) ?? []).sorted()
        for version in versions {
            let contents = versionsPath + "/" + version + "/contents"
            let entries = (try? fm.contentsOfDirectory(atPath: contents)) ?? []
            for name in entries where name.hasSuffix(".wallpaper") {
                let plist = contents + "/" + name + "/Wallpaper.plist"
                if let data = fm.contents(atPath: plist),
                   let object = try? PropertyListSerialization.propertyList(
                       from: data, options: [], format: nil) as? [String: Any],
                   let raw = object["identifier"] {
                    if let number = raw as? NSNumber { return number.stringValue }
                    if let text = raw as? String, !text.isEmpty { return text }
                }
            }
            let userInfo = contents + "/com.apple.posterkit.provider.contents.userInfo"
            if let data = fm.contents(atPath: userInfo),
               let object = try? PropertyListSerialization.propertyList(
                   from: data, options: [], format: nil) as? [String: Any],
               let raw = object["wallpaperRepresentingIdentifier"] {
                if let number = raw as? NSNumber { return number.stringValue }
                if let text = raw as? String, !text.isEmpty { return text }
            }
        }
        return nil
    }

    private static func uniqueDestination(named name: String, in directory: URL) -> URL {
        let cleaned = safeFileName(name)
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        let file = AfcFileExplorer.uniqueName("\(cleaned).tendies", against: existing)
        return directory.appendingPathComponent(file)
    }

    /// Keep Chinese and other readable characters; only strip what a file
    /// name cannot carry on iOS/Files.
    private static func safeFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:\n\r\t")
        let pieces = name.components(separatedBy: invalid).filter { !$0.isEmpty }
        var base = pieces.joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "壁纸" }
        if base.count > 80 { base = String(base.prefix(80)) }
        return base
    }
}
