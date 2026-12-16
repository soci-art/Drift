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
            let source = normalizedStore
                + "/\(entry.generation)/Extensions/\(entry.provider)/\(entry.channel)/\(entry.uuid)"
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: source, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                skipped.append("\(entry.name)：商店目录里已经找不到这个描述符")
                log("[导出壁纸] 跳过 \(entry.name)：目录不在（\(source)）")
                continue
            }

            do {
                let destination = uniqueDestination(named: entry.name, in: exports)
                let bytes = try buildPack(entry: entry, source: source,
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
            if let enumerator = fm.enumerator(at: URL(fileURLWithPath: source, isDirectory: true),
                                              includingPropertiesForKeys: [.isDirectoryKey]) {
                for case let url as URL in enumerator {
                    let relative = String(url.path.dropFirst(source.count + 1))
                    guard !relative.isEmpty else { continue }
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

            let metadata = Metadata(
                schema: 1,
                name: entry.name,
                provider: entry.provider,
                uuid: entry.uuid,
                generation: entry.generation,
                channel: entry.channel,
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
