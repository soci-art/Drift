import Foundation
import SQLite3

/// 内核通道下的商店「体检」：只读地读一遍商店的库，把行数、角色、当前选中
/// 和异常标识摆出来。
///
/// 为什么要有它（2026-11-30 的 iOS 18.5 个案）：那台机的商店目录可读写、
/// 探针连续 36 次 5/5 通过，但管理页扫描恒 0，日志里没有一行失败。
/// `enumerateStore` 的 `try?` 把「读不到」和「空了」压成同一个 0，
/// 而库本身（45 行、integrity ok）说明登记层并没有塌。没有这份体检，
/// 就只能靠猜。
///
/// 本类型只读；行级修复在 `KernelDirectStoreRepair`。
enum KernelDirectStoreInspection {

    struct Counts {
        var posters = 0
        var memberships = 0
        var attributes = 0
    }

    struct Summary {
        let database: String
        let integrity: String
        let journalMode: String
        let counts: Counts
        /// 角色 → 该角色下的登记条数。
        let roles: [(role: String, count: Int)]
        /// 当前选中的壁纸：角色 → posterUUID。
        let selected: [(role: String, uuid: String)]
        /// 不是合法 UUID 的标识（按出现它的表归类）。
        let malformed: [(value: String, tables: [String])]
    }

    /// `<store>/<generation>/PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3`
    static func databasePath(store: String, generation: Int) -> String {
        store + "/\(generation)/PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3"
    }

    /// 只读打开、只做查询。打不开或读不出就返回 nil，并把原因写进日志——
    /// 这一层不许抛，调用方还要继续去转储文件树。
    static func summary(store: String,
                        generation: Int,
                        log: @escaping @Sendable (String) -> Void) -> Summary? {
        let path = databasePath(store: store, generation: generation)
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &opened, flags, nil)
        guard status == SQLITE_OK, let db = opened else {
            let reason = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "无 SQLite 错误详情"
            if let opened { sqlite3_close(opened) }
            log("[商店诊断] 打不开数据库（rc=\(status)）：\(path) — \(reason)")
            return nil
        }
        defer { sqlite3_close(db) }

        let integrity = scalarText(db, "PRAGMA integrity_check") ?? "（读不出）"
        let journal = scalarText(db, "PRAGMA journal_mode") ?? "（读不出）"

        var counts = Counts()
        counts.posters = scalarInt(db, "SELECT COUNT(*) FROM poster") ?? 0
        counts.memberships = scalarInt(db, "SELECT COUNT(*) FROM posterRoleMembership") ?? 0
        counts.attributes = scalarInt(db, "SELECT COUNT(*) FROM posterAttributes") ?? 0

        let roles = groupCounts(db,
                                "SELECT roleId, COUNT(*) FROM posterRoleMembership "
                                + "GROUP BY roleId ORDER BY roleId")
            .map { (role: $0.key, count: $0.count) }

        let selected = pairs(db,
                             "SELECT roleId, posterUUID FROM posterAttributes "
                             + "WHERE attributeIdentifier = 'SELECTED' ORDER BY roleId")
            .map { (role: $0.0, uuid: $0.1) }

        var sources: [String: [String]] = [:]
        for (table, column) in [("poster", "UUID"),
                                ("posterRoleMembership", "posterUUID"),
                                ("posterAttributes", "posterUUID")] {
            for value in textColumn(db, "SELECT DISTINCT \(column) FROM \(table)") {
                guard !isUUID(value) else { continue }
                sources[value, default: []].append(table)
            }
        }
        let malformed = sources.keys.sorted().map {
            (value: $0, tables: sources[$0]?.sorted() ?? [])
        }

        log("[商店诊断] 数据库：\(path)")
        log("[商店诊断] integrity_check=\(integrity)，journal_mode=\(journal)")
        log("[商店诊断] poster=\(counts.posters) 行，posterRoleMembership=\(counts.memberships) 行，"
            + "posterAttributes=\(counts.attributes) 行")
        if roles.isEmpty {
            log("[商店诊断] 角色：读不出任何角色登记")
        } else {
            let line = roles.map { "\($0.role)=\($0.count)" }.joined(separator: "，")
            log("[商店诊断] 角色：\(line)")
        }
        if selected.isEmpty {
            log("[商店诊断] SELECTED：没有任何角色标着当前选中")
        } else {
            for item in selected {
                log("[商店诊断] SELECTED：\(item.role)=\(item.uuid)")
            }
        }
        if malformed.isEmpty {
            log("[商店诊断] 标识：全部是合法 UUID")
        } else {
            log("[商店诊断] 异常标识 \(malformed.count) 个：")
            for item in malformed {
                log("[商店诊断]   标识「\(item.value)」出现在 \(item.tables.joined(separator: "、"))")
            }
        }

        return Summary(database: path,
                       integrity: integrity,
                       journalMode: journal,
                       counts: counts,
                       roles: roles,
                       selected: selected,
                       malformed: malformed)
    }

    /// 严格 UUID 判定：库里出现过一句自然语言写在 UUID 位上（2026-11-30 个案里
    /// 是 `the pink tape was pretty good`），任何按 UUID 解析它的消费者都会失败。
    static func isUUID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 32 else { return false }
        return UUID(uuidString: trimmed) != nil
    }

    /// 把当前库家族（sqlite＋wal＋shm）原样复制进 App 容器，供
    /// 「打包分享记录」带走——记录包从 2026-11-30 起会带上
    /// `Documents/PosterBoard/KernelDirectDatabaseBackups` 下的每一份。
    ///
    /// 只读设备：源文件只被 `copyItem` 读，不写、不改、不锁设备上的库。
    /// 命名用 `after-` 前缀，和内核直刷自动留的 `before-` 区分开——它记的是
    /// 「诊断这一刻」的商店，不是某次刷入之前的样子。
    @discardableResult
    static func copyDatabaseFamily(store: String,
                                   generation: Int,
                                   log: @escaping @Sendable (String) -> Void) -> String? {
        let source = databasePath(store: store, generation: generation)
        let manager = FileManager.default
        guard manager.fileExists(atPath: source) else {
            log("[商店诊断] 库不存在，跳过导出：\(source)")
            return nil
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let folder = KernelDirectBackups.root
            .appendingPathComponent("after-\(stamp)-\(UUID().uuidString)", isDirectory: true)
        let baseName = (source as NSString).lastPathComponent
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            var copied: [String] = []
            for suffix in ["", "-wal", "-shm"] {
                let from = source + suffix
                guard manager.fileExists(atPath: from) else { continue }
                let to = folder.path + "/" + baseName + suffix
                try manager.copyItem(atPath: from, toPath: to)
                let size = ((try? manager.attributesOfItem(atPath: to))?[.size] as? NSNumber)?.intValue ?? 0
                copied.append("\(baseName)\(suffix)=\(size) 字节")
            }
            log("[商店诊断] 当前库已复制：\(folder.path)（\(copied.joined(separator: "，"))）")
            return folder.path
        } catch {
            log("[商店诊断] 当前库复制失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 对账（库 ↔ 磁盘）

    struct Reconcile {
        /// 库里登记的壁纸条数。
        let rows: Int
        /// 磁盘上真实存在的壁纸目录数（两条通道合计）。
        let files: Int
        /// 有记录、没目录（这次个案里的 19 条）。
        let rowsWithoutFiles: Int
        /// 有目录、没记录（系统会自己补，但数量异常说明写入没登记）。
        let filesWithoutRows: Int
    }

    /// 一行字说明商店当前是否自洽。只读，不写任何东西。
    ///
    /// 有了它，用户不必等到"设置壁纸进不去"才发现商店坏了——管理页打开时
    /// 就能看到 `登记 / 目录 / 失效 / 未登记` 四个数。
    static func reconcile(store: String,
                          generation: Int,
                          log: @escaping @Sendable (String) -> Void) -> Reconcile? {
        guard let rows = registeredUUIDs(store: store, generation: generation) else { return nil }
        // 「行」对任何 provider 都算存在；「未登记」只统计 Drift 管的 provider——
        // 系统自己的 Clock / WatchFaces 目录不在 `poster` 表里，把它们算进来
        // 会得到「未登记 89」这种噪音（2026-12-02 的 iPhone17,1 日志）。
        let allLive = KernelDirectStoreRepair.liveUUIDs(store: store, generation: generation)
        let managedLive = KernelDirectStoreRepair.liveUUIDs(store: store,
                                                           generation: generation,
                                                           onlyProviders: PosterBoard.managedProviders)
        let rowSet = Set(rows.map { $0.lowercased() })
        let rowsWithoutFiles = rowSet.subtracting(allLive).count
        let filesWithoutRows = managedLive.subtracting(rowSet).count
        let result = Reconcile(rows: rowSet.count,
                               files: managedLive.count,
                               rowsWithoutFiles: rowsWithoutFiles,
                               filesWithoutRows: filesWithoutRows)
        log("[商店对账] 登记 \(result.rows) · 目录 \(result.files)（managed；全部 \(allLive.count)） · "
            + "失效登记 \(result.rowsWithoutFiles) · 未登记 \(result.filesWithoutRows)")
        if result.rowsWithoutFiles > 0 {
            log("[商店对账] 有 \(result.rowsWithoutFiles) 条记录找不到目录，"
                + "系统打开壁纸选择器时可能整体失败；可在管理页执行「清理失效登记」。")
        }
        return result
    }

    /// 只读取出 `poster` 表里的全部 UUID；打不开返回 nil（区别于「表是空的」）。
    static func registeredUUIDs(store: String, generation: Int) -> [String]? {
        let path = databasePath(store: store, generation: generation)
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let db = opened else {
            if let opened { sqlite3_close(opened) }
            return nil
        }
        defer { sqlite3_close(db) }
        return textColumn(db, "SELECT UUID FROM poster")
    }

    // MARK: - SQLite helpers

    static func scalarText(_ db: OpaquePointer, _ sql: String) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    static func scalarInt(_ db: OpaquePointer, _ sql: String) -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    static func textColumn(_ db: OpaquePointer, _ sql: String) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                values.append(String(cString: text))
            }
        }
        return values
    }

    static func pairs(_ db: OpaquePointer, _ sql: String) -> [(String, String)] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [(String, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let first = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let second = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            rows.append((first, second))
        }
        return rows
    }

    /// `SELECT key, COUNT(*) … GROUP BY key`：第二列按整数读，不走文本转换。
    static func groupCounts(_ db: OpaquePointer, _ sql: String) -> [(key: String, count: Int)] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [(key: String, count: Int)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let key = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            rows.append((key, Int(sqlite3_column_int64(statement, 1))))
        }
        return rows
    }
}
