import Foundation
import SQLite3

/// What the store actually looks like, as a structured snapshot.
///
/// ## Why this exists
///
/// Every channel can prove what it *sent*. None of them could prove what the
/// store *became*: a run that fails as "刷完没显示" has three very different
/// causes and the logs used to look identical for all three — the descriptor
/// directory never landed, it landed but was never enrolled in the store
/// database, or it was enrolled and PosterBoard simply did not re-read. This
/// snapshot separates them:
///
///  * the generation directories and every descriptor folder under them
///    (name, identifier sidecar, `Info.plist` key set, file and byte counts,
///    modification time);
///  * the store database's own state — `PRAGMA user_version`, page count and
///    the row count of each table — read through a read-only connection so a
///    live PosterBoard keeps its locks;
///  * PosterBoard's unprotected preferences, as keys plus scalar values;
///  * the recent SpringBoard / PosterBoard crash reports, so "it died while
///    ingesting this descriptor" stops being invisible.
///
/// ## Boundaries
///
/// Read-only, whitelist-only, always bounded: the store root and the two
/// system directories named above, a descriptor cap, a file cap per directory
/// and no file contents beyond a plist and the sqlite summary. Nothing here is
/// uploaded on its own — it rides in the log package the user builds.
enum StoreDiagnostics {
    /// How many descriptor folders one snapshot describes.
    static let descriptorCap = 400
    /// How many crash reports one snapshot lists.
    static let crashCap = 12
    /// How many table row counts one snapshot reads.
    static let tableCap = 32

    // MARK: - Snapshot

    struct Snapshot: Codable {
        var capturedAt: String
        var channel: String
        var container: String
        var storeRoot: String
        var generations: [Generation]
        var preferences: Preferences?
        var crashReports: [CrashReport]
        var notes: [String]

        /// One line for the run log (see `StoreDiagnostics.summary(_:)`).
        var summary: String { StoreDiagnostics.summary(self) }
    }

    struct Generation: Codable {
        var version: Int
        var providers: [Provider]
        var database: Database?
    }

    struct Provider: Codable {
        var extensionID: String
        var descriptorCount: Int
        var descriptors: [Descriptor]
    }

    struct Descriptor: Codable {
        var folder: String
        var identifier: Int?
        var infoKeys: [String]
        var wallpaper: String?
        var fileCount: Int
        var bytes: Int
        var modified: String?
    }

    struct Database: Codable {
        var name: String
        var opened: Bool
        var userVersion: Int?
        var pageCount: Int?
        var tables: [String: Int]
        var error: String?
    }

    struct Preferences: Codable {
        var path: String
        var keys: [String]
        var values: [String: String]
    }

    struct CrashReport: Codable {
        var name: String
        var bytes: Int
        var modified: String?
        var inode: UInt64?
        /// Filled in through `fsgetpath` when the report's own directory could
        /// be named but a file inside it could not.
        var resolvedPath: String?
    }

    // MARK: - Capture

    /// Capture, write and journal one snapshot. Never throws: a diagnostics
    /// pass that fails must not change the outcome of the run it describes.
    @discardableResult
    static func captureAndRecord(escape: any StoreEscape, container: String,
                                 channel: String,
                                 log: @escaping @Sendable (String) -> Void) -> Snapshot? {
        guard !container.isEmpty else {
            log("商店快照：没有容器路径，跳过。")
            return nil
        }
        let started = Date()
        guard let snapshot = capture(escape: escape, container: container,
                                     channel: channel, log: log) else {
            log("商店快照：采集失败，日志里不会带这一份。")
            return nil
        }
        let milliseconds = Date().timeIntervalSince(started) * 1000
        if let url = write(snapshot) {
            log("商店快照：已写入 \(url.lastPathComponent)")
        }
        log("商店快照：\(snapshot.summary)")
        ChannelJournal.shared.record(channel: channel, step: "store.snapshot",
                                     path: container,
                                     detail: snapshot.summary,
                                     milliseconds: milliseconds)
        return snapshot
    }

    /// Read the store under `container`. Call off the main thread: this walks
    /// directories and opens the store database.
    static func capture(escape: any StoreEscape, container: String, channel: String,
                        log: @escaping @Sendable (String) -> Void) -> Snapshot? {
        var notes: [String] = []
        let manager = FileManager.default
        let root = container + PosterBoard.storeRoot

        let generations: [Generation]
        do {
            let read = try escape.withAccess(to: container, createDirectory: false) {
                readGenerations(root: root, manager: manager)
            }
            generations = read.generations
            notes.append(contentsOf: read.notes)
        } catch {
            notes.append("容器读不到：\(error.localizedDescription)")
            log("商店快照：容器读不到（\(error.localizedDescription)）")
            return nil
        }

        let preferences = readPreferences(escape: escape, notes: &notes)
        let crashes = readCrashReports(escape: escape, notes: &notes)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let snapshot = Snapshot(capturedAt: formatter.string(from: Date()),
                                channel: channel,
                                container: container,
                                storeRoot: root,
                                generations: generations,
                                preferences: preferences,
                                crashReports: crashes,
                                notes: notes)
        return snapshot
    }

    /// The one-line summary a run's log carries.
    static func summary(_ snapshot: Snapshot) -> String {
        let descriptors = snapshot.generations.reduce(0) { total, generation in
            total + generation.providers.reduce(0) { $0 + $1.descriptorCount }
        }
        let versions = snapshot.generations.map { String($0.version) }.joined(separator: "/")
        let database = snapshot.generations.compactMap(\.database).first
        let rows = database.map { $0.tables.values.reduce(0, +) } ?? 0
        let userVersion = database?.userVersion.map { String($0) } ?? "未读到"
        return "代际 \(versions.isEmpty ? "无" : versions) · 描述符 \(descriptors) 个"
            + " · 数据库 user_version \(userVersion)"
            + " / 行 \(rows) · 崩溃报告 \(snapshot.crashReports.count) 份"
    }

    // MARK: - Store tree

    private static func readGenerations(root: String, manager: FileManager)
        -> (generations: [Generation], notes: [String]) {
        let names = (try? manager.contentsOfDirectory(atPath: root)) ?? []
        let versions = names.compactMap { Int($0) }.filter { $0 > 0 }.sorted(by: >)
        var notes: [String] = []
        if versions.isEmpty {
            notes.append("商店根目录没有代际子目录（\(root)）")
        }
        let generations = versions.map { version in
            let generationRoot = root + "/\(version)"
            return Generation(version: version,
                              providers: readProviders(generationRoot: generationRoot,
                                                       manager: manager),
                              database: readDatabase(generationRoot: generationRoot, manager: manager))
        }
        return (generations, notes)
    }

    private static func readProviders(generationRoot: String, manager: FileManager) -> [Provider] {
        let extensionsRoot = generationRoot + "/Extensions"
        let providers = ((try? manager.contentsOfDirectory(atPath: extensionsRoot)) ?? []).sorted()
        return providers.map { provider in
            let descriptorsRoot = extensionsRoot + "/\(provider)/descriptors"
            let folders = ((try? manager.contentsOfDirectory(atPath: descriptorsRoot)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted()
            let described = folders.prefix(descriptorCap).map { folder in
                readDescriptor(at: descriptorsRoot + "/" + folder, folder: folder,
                               manager: manager)
            }
            return Provider(extensionID: provider,
                            descriptorCount: folders.count,
                            descriptors: Array(described))
        }
    }

    private static func readDescriptor(at path: String, folder: String,
                                       manager: FileManager) -> Descriptor {
        var identifier: Int?
        let identifierSidecar = path + "/identifier"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: identifierSidecar)),
           let text = String(data: data, encoding: .utf8) {
            identifier = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var infoKeys: [String] = []
        let infoPath = path + "/Info.plist"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: infoPath)),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [],
                                                                   format: nil),
           let dictionary = plist as? [String: Any] {
            infoKeys = dictionary.keys.sorted()
        }

        var fileCount = 0
        var bytes = 0
        var wallpaper: String?
        let versionsRoot = path + "/versions"
        for version in ((try? manager.contentsOfDirectory(atPath: versionsRoot)) ?? []).sorted() {
            let contentsRoot = versionsRoot + "/\(version)/contents"
            let contents = (try? manager.contentsOfDirectory(atPath: contentsRoot)) ?? []
            for entry in contents {
                fileCount += 1
                let entryPath = contentsRoot + "/" + entry
                let size = ((try? manager.attributesOfItem(atPath: entryPath))?[.size] as? NSNumber)?
                    .intValue ?? 0
                bytes += size
                if entry.hasSuffix(".wallpaper"), wallpaper == nil {
                    wallpaper = String(entry.dropLast(".wallpaper".count))
                }
            }
        }

        let modified = timestamp((try? manager.attributesOfItem(atPath: path))?
            [.modificationDate] as? Date)

        return Descriptor(folder: folder, identifier: identifier, infoKeys: infoKeys,
                          wallpaper: wallpaper, fileCount: fileCount, bytes: bytes,
                          modified: modified)
    }

    // MARK: - Store database

    private static func readDatabase(generationRoot: String, manager: FileManager) -> Database? {
        let path = generationRoot + "/" + PosterBoard.databaseFileName
        guard manager.fileExists(atPath: path) else { return nil }
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &connection, flags, nil) == SQLITE_OK,
              let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "打不开"
            if let connection { sqlite3_close(connection) }
            return Database(name: PosterBoard.databaseFileName, opened: false,
                            userVersion: nil, pageCount: nil, tables: [:], error: message)
        }
        defer { sqlite3_close(connection) }
        // A live PosterBoard holds write locks; a diagnostic read waits briefly
        // instead of reporting a false failure.
        sqlite3_busy_timeout(connection, 400)

        let userVersion = scalarInt(connection, sql: "PRAGMA user_version")
        let pageCount = scalarInt(connection, sql: "PRAGMA page_count")

        var tables: [String: Int] = [:]
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(connection,
                              "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
                              -1, &statement, nil) == SQLITE_OK, let statement {
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW, tables.count < tableCap {
                guard let raw = sqlite3_column_text(statement, 0) else { continue }
                let name = String(cString: raw)
                tables[name] = countRows(connection, table: name)
            }
        } else {
            sqlite3_finalize(statement)
        }

        return Database(name: PosterBoard.databaseFileName, opened: true,
                        userVersion: userVersion, pageCount: pageCount,
                        tables: tables, error: nil)
    }

    private static func scalarInt(_ connection: OpaquePointer, sql: String) -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private static func countRows(_ connection: OpaquePointer, table: String) -> Int {
        // Identifiers come from sqlite_master itself, and are quoted the way
        // SQLite quotes them — a table named `Z"x` still works.
        let quoted = "\"" + table.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "SELECT COUNT(*) FROM \(quoted)", -1,
                                 &statement, nil) == SQLITE_OK, let statement else { return -1 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    // MARK: - Preferences

    /// PosterBoard's unprotected defaults: which store versions it acknowledged
    /// and which descriptor is selected. Small, dense and the only place the
    /// system states what it thinks it ingested.
    private static func readPreferences(escape: any StoreEscape,
                                        notes: inout [String]) -> Preferences? {
        let path = "/private/var/mobile/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"
        do {
            return try escape.withAccess(to: path, createDirectory: false) {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                      let plist = try? PropertyListSerialization.propertyList(
                        from: data, options: [], format: nil),
                      let dictionary = plist as? [String: Any] else {
                    notes.append("PosterBoard 的 Preferences 读到了但解析失败")
                    return nil
                }
                var values: [String: String] = [:]
                for (key, value) in dictionary {
                    switch value {
                    case let number as NSNumber:
                        values[key] = number.stringValue
                    case let string as String:
                        values[key] = String(string.prefix(120))
                    case let array as [Any]:
                        values[key] = "数组 \(array.count) 项"
                    case let dictionary as [String: Any]:
                        values[key] = "字典 \(dictionary.count) 项"
                    default:
                        values[key] = String(describing: type(of: value))
                    }
                }
                return Preferences(path: path, keys: dictionary.keys.sorted(), values: values)
            }
        } catch {
            notes.append("PosterBoard 的 Preferences 这次读不到：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Crash reports

    /// Recent SpringBoard / PosterBoard crashes. One `.ips` names the exact
    /// frame that died while ingesting a descriptor; without it every "刷完
    /// 黑屏" report is a guess.
    private static func readCrashReports(escape: any StoreEscape,
                                         notes: inout [String]) -> [CrashReport] {
        let root = "/private/var/mobile/Library/Logs/DiagnosticReports"
        let manager = FileManager.default
        let interesting = ["SpringBoard", "PosterBoard", "pboard", "WallpaperKit", "wallpaper"]
        do {
            return try escape.withAccess(to: root, createDirectory: false) {
                let names = (try? manager.contentsOfDirectory(atPath: root)) ?? []
                let matching = names.filter { name in
                    name.hasSuffix(".ips") && interesting.contains { name.contains($0) }
                }
                let sorted = matching.sorted { left, right in
                    let leftDate = ((try? manager.attributesOfItem(atPath: root + "/" + left))?
                        [.modificationDate] as? Date) ?? .distantPast
                    let rightDate = ((try? manager.attributesOfItem(atPath: root + "/" + right))?
                        [.modificationDate] as? Date) ?? .distantPast
                    return leftDate > rightDate
                }
                return sorted.prefix(crashCap).map { name in
                    let path = root + "/" + name
                    let attributes = try? manager.attributesOfItem(atPath: path)
                    let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
                    let modified = timestamp(attributes?[.modificationDate] as? Date)
                    let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
                    return CrashReport(name: name, bytes: size, modified: modified,
                                       inode: inode,
                                       resolvedPath: inode.flatMap { inode in
                                           ZeroDayEscape.path(forInode: inode, volume: root)
                                       })
                }
            }
        } catch {
            notes.append("崩溃报告目录这次读不到：\(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Output

    /// A local timestamp for a snapshot field. A fresh formatter per call: the
    /// snapshot is taken on a background queue and `DateFormatter` is not
    /// thread-safe, so a shared one would be a race for cosmetics only.
    private static func timestamp(_ date: Date?) -> String? {
        guard let date else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func json(_ snapshot: Snapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(snapshot)
    }

    /// Write the snapshot beside the logs so the package builder can pick it up
    /// as a file, and so a user can hand it over on its own.
    static func write(_ snapshot: Snapshot) -> URL? {
        guard let data = json(snapshot) else { return nil }
        do {
            try data.write(to: AppPaths.storeDiagnostics, options: .atomic)
            return AppPaths.storeDiagnostics
        } catch {
            return nil
        }
    }

    /// The file the last capture wrote, when it exists.
    static var latest: URL? {
        FileManager.default.fileExists(atPath: AppPaths.storeDiagnostics.path)
            ? AppPaths.storeDiagnostics : nil
    }
}
