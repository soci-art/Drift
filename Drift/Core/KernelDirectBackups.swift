import Foundation

/// The pre-write copies of PosterBoard's SQLite family that
/// `KernelDirectWriter` makes before touching the live WAL database.
///
/// They are the only rollback for a bad commit, so they are kept — but each
/// one holds the main file plus `-wal` and `-shm` (tens of MB), and the kernel
/// writer used to add one on every run with nothing ever removing them. This
/// type keeps the newest few and gives the settings page a way to clear the
/// rest. It only ever deletes directories under its own root.
enum KernelDirectBackups {
    struct Presence: Sendable, Equatable {
        var copies: Int
        var bytes: Int64
        var isEmpty: Bool { copies == 0 }
    }

    struct ClearResult: Sendable {
        let before: Presence
        let after: Presence
        var freedBytes: Int64 { max(0, before.bytes - after.bytes) }
    }

    /// How many newest copies survive a prune. A run also adds one, so after a
    /// prune the store holds at most `keepCount` old copies plus this run's.
    static let keepCount = 3

    /// `Documents/PosterBoard/KernelDirectDatabaseBackups` — the same path the
    /// writer passed as `backupRoot` before this type existed.
    static var root: URL {
        PosterBoard.workDirectory.deletingLastPathComponent()
            .appendingPathComponent("KernelDirectDatabaseBackups", isDirectory: true)
    }

    static func directories() -> [URL] {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var dated: [(url: URL, date: Date)] = []
        for url in entries {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                continue
            }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            dated.append((url: url, date: date))
        }
        return dated.sorted { $0.date > $1.date }.map { $0.url }
    }

    static func measure() -> Presence {
        let directories = directories()
        var bytes: Int64 = 0
        for directory in directories {
            bytes += size(of: directory)
        }
        return Presence(copies: directories.count, bytes: bytes)
    }

    /// Remove all but the newest `keep` copies. Returns how many were removed.
    /// Failures are ignored on purpose: a backup that cannot be deleted must
    /// never block the write that follows.
    @discardableResult
    static func prune(keep: Int = keepCount) -> Int {
        let directories = directories()
        let limit = max(0, keep)
        guard directories.count > limit else { return 0 }
        var removed = 0
        for directory in directories.dropFirst(limit) {
            do {
                try FileManager.default.removeItem(at: directory)
                removed += 1
            } catch {
                continue
            }
        }
        return removed
    }

    /// Delete every retained copy and report what was there before and after.
    static func clear() throws -> ClearResult {
        let before = measure()
        guard before.copies > 0 else {
            return ClearResult(before: before, after: before)
        }
        let manager = FileManager.default
        for directory in directories() {
            do {
                try manager.removeItem(at: directory)
            } catch {
                throw DriftError("清理内核数据库备份失败：\(error.localizedDescription)")
            }
        }
        return ClearResult(before: before, after: measure())
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func size(of directory: URL) -> Int64 {
        let manager = FileManager.default
        guard let walker = manager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }
}
