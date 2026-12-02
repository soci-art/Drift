import Foundation
import SQLite3

/// `SQLITE_TRANSIENT` 是 C 宏，模块里看不到；`HostManifests` 用的是同一个值。
private let SQLITE_TRANSIENT_REPAIR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 商店库的行级修复：只处理「结构性非法」的登记——UUID 位置上不是 UUID 的行。
///
/// 这类行不是任何一次刷入的正常产物。2026-11-30 的 iOS 18.5 个案里，
/// `poster` / `posterRoleMembership` / `posterAttributes` 三张表都挂着
/// 同一个 `the pink tape was pretty good`，任何按 UUID 解析它的消费者
/// 都会在那里失败。它的描述符目录从来不存在（不是 Drift 的包），
/// 角色关系与属性行也只能跟着它一起走，所以删除是唯一不牵强的处理。
///
/// 纪律（和 `PosterBoardStore` 的登记路径一致）：
/// - 只认 WAL，库不是 WAL 就拒绝；
/// - 改之前必须 `integrity_check == ok`；
/// - 全部改动在一个 `BEGIN IMMEDIATE` 事务里，失败 `ROLLBACK`；
/// - 一份库里非法标识超过 `maxRepair` 个就整体拒绝——那已经不是「一条坏行」，
///   而是商店被写坏了，应该走备份/重建，不该在这里下刀。
enum KernelDirectStoreRepair {

    struct Report {
        let removed: [String]
        let postersBefore: Int
        let postersAfter: Int
        let integrityAfter: String
    }

    /// 一次最多清几条。超过就整体拒绝，让人先看清楚商店到底怎么了。
    static let maxRepair = 5

    /// 找出库里所有非法标识，按表归类（只读，和体检用的是同一套判断）。
    static func malformedIdentifiers(_ db: OpaquePointer) -> [String: [String]] {
        var sources: [String: [String]] = [:]
        for (table, column) in [("poster", "UUID"),
                                ("posterRoleMembership", "posterUUID"),
                                ("posterAttributes", "posterUUID")] {
            let sql = "SELECT DISTINCT \(column) FROM \(table)"
            for value in KernelDirectStoreInspection.textColumn(db, sql) {
                guard !KernelDirectStoreInspection.isUUID(value) else { continue }
                sources[value, default: []].append(table)
            }
        }
        return sources
    }

    /// `dryRun` 只报数、不落盘；真正删除时逐条按值绑定，不做字符串拼接。
    static func removeMalformedRegistrations(
        store: String,
        generation: Int,
        dryRun: Bool,
        log: @escaping @Sendable (String) -> Void
    ) -> Report? {
        let path = KernelDirectStoreInspection.databasePath(store: store, generation: generation)
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &opened, flags, nil)
        guard status == SQLITE_OK, let db = opened else {
            let reason = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "无 SQLite 错误详情"
            if let opened { sqlite3_close(opened) }
            log("[商店修复] 打不开数据库（rc=\(status)）：\(path) — \(reason)")
            return nil
        }
        defer { sqlite3_close(db) }

        _ = sqlite3_busy_timeout(db, 10_000)

        let journal = (KernelDirectStoreInspection.scalarText(db, "PRAGMA journal_mode") ?? "").lowercased()
        guard journal == "wal" else {
            log("[商店修复] 设备数据库不是 WAL 模式（journal_mode=\(journal.isEmpty ? "未知" : journal)），拒绝改写。")
            return nil
        }
        let beforeIntegrity = KernelDirectStoreInspection.scalarText(db, "PRAGMA integrity_check") ?? "（读不出）"
        guard beforeIntegrity == "ok" else {
            log("[商店修复] 写入前 integrity_check 未通过：\(beforeIntegrity)，拒绝改写。")
            return nil
        }

        let sources = malformedIdentifiers(db)
        let targets = sources.keys.sorted()
        guard !targets.isEmpty else {
            log("[商店修复] 没有非法标识，不需要修复。")
            return nil
        }
        guard targets.count <= maxRepair else {
            log("[商店修复] 非法标识 \(targets.count) 个，超过单次上限 \(maxRepair) 个；"
                + "这已经不是一条坏行，先导出库再决定要不要重建商店。")
            return nil
        }
        for value in targets {
            let tables = (sources[value] ?? []).sorted().joined(separator: "、")
            log("[商店修复] 待清：标识「\(value)」，出现在 \(tables)")
        }

        let postersBefore = KernelDirectStoreInspection.scalarInt(db, "SELECT COUNT(*) FROM poster") ?? 0
        if dryRun {
            log("[商店修复] 演练模式：什么都没改，poster 仍是 \(postersBefore) 行。")
            return Report(removed: targets,
                          postersBefore: postersBefore,
                          postersAfter: postersBefore,
                          integrityAfter: beforeIntegrity)
        }

        let begin = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard begin == SQLITE_OK else {
            log("[商店修复] BEGIN IMMEDIATE 失败（rc=\(begin)）：\(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        var transactionOpen = true
        do {
            for value in targets {
                for table in ["posterAttributes", "posterRoleMembership", "poster"] {
                    let column = (table == "poster") ? "UUID" : "posterUUID"
                    let removed = try deleteRows(db, table: table, column: column, value: value)
                    log("[商店修复] \(table)：删 \(removed) 行（标识「\(value)」）")
                }
            }
            let commit = sqlite3_exec(db, "COMMIT", nil, nil, nil)
            guard commit == SQLITE_OK else {
                throw DriftError("COMMIT 失败（rc=\(commit)）：\(String(cString: sqlite3_errmsg(db)))")
            }
            transactionOpen = false
        } catch {
            if transactionOpen {
                let rollback = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                if rollback != SQLITE_OK {
                    log("[商店修复] ROLLBACK 也失败（rc=\(rollback)）：\(String(cString: sqlite3_errmsg(db)))")
                }
            }
            log("[商店修复] 失败已回滚：\(error.localizedDescription)")
            return nil
        }

        let postersAfter = KernelDirectStoreInspection.scalarInt(db, "SELECT COUNT(*) FROM poster") ?? 0
        let afterIntegrity = KernelDirectStoreInspection.scalarText(db, "PRAGMA integrity_check") ?? "（读不出）"
        log("[商店修复] 完成：poster \(postersBefore) → \(postersAfter) 行，integrity_check=\(afterIntegrity)")
        if afterIntegrity != "ok" {
            log("[商店修复] 提交后 integrity_check 不是 ok，请立刻导出库并停止刷写。")
        }
        let remaining = malformedIdentifiers(db).keys.sorted()
        log("[商店修复] 复查：还剩 \(remaining.count) 个非法标识"
            + (remaining.isEmpty ? "。" : "：\(remaining.joined(separator: "、"))。"))
        return Report(removed: targets,
                      postersBefore: postersBefore,
                      postersAfter: postersAfter,
                      integrityAfter: afterIntegrity)
    }

    // MARK: - 失效登记（有行无目录）

    struct OrphanReport {
        let orphans: [String]
        let postersBefore: Int
        let postersAfter: Int
        let integrityAfter: String
        let remaining: Int
    }

    /// 一次最多清多少条。19 条这种量级是正常的（系统删了文件、行留着），
    /// 但不能无限：真出现几百条，说明商店已经被写坏了，该走备份/重建。
    static let maxOrphanRepair = 200

    /// 磁盘上真实存在的 UUID——`configurations` 与 `descriptors` 两条通道都算。
    ///
    /// 读不到任何一个 provider 目录时返回空集合；调用方**必须**因此拒绝执行，
    /// 否则「所有行都是失效登记」，会一次把商店登记清空。
    static func liveUUIDs(store: String,
                          generation: Int,
                          onlyProviders: Set<String>? = nil) -> Set<String> {
        let root = store + "/\(generation)/Extensions"
        let manager = FileManager.default
        var live = Set<String>()
        let providers = (try? manager.contentsOfDirectory(atPath: root)) ?? []
        for provider in providers {
            if let onlyProviders, !onlyProviders.contains(provider) { continue }
            for channel in ["configurations", "descriptors"] {
                let dir = root + "/" + provider + "/" + channel
                let names = (try? manager.contentsOfDirectory(atPath: dir)) ?? []
                for name in names {
                    var isDirectory: ObjCBool = false
                    guard manager.fileExists(atPath: dir + "/" + name, isDirectory: &isDirectory),
                          isDirectory.boolValue else { continue }
                    live.insert(name.lowercased())
                }
            }
        }
        return live
    }

    /// 清掉「记录还在、文件已经不在」的登记。
    ///
    /// 2026-11-30 的 iOS 18.5 个案：库里 46 行、磁盘只剩 27 个目录，
    /// CollectionsPoster 22 行只剩 4 个目录；系统按行找目录，撞到缺失的
    /// 就整体失败，于是设置壁纸界面进不去、桌面变黑。这些行指向的文件
    /// 本来就不存在，删行不丢任何数据。
    ///
    /// `dryRun` 只报数、不落盘；真删时同样只认 WAL、写前 `integrity_check == ok`、
    /// 一个 `BEGIN IMMEDIATE` 事务、失败整体 `ROLLBACK`、提交后复查剩余条数。
    static func removeOrphanRegistrations(
        store: String,
        generation: Int,
        dryRun: Bool,
        log: @escaping @Sendable (String) -> Void
    ) -> OrphanReport? {
        let live = liveUUIDs(store: store, generation: generation)
        guard !live.isEmpty else {
            log("[商店修复] 失效登记：商店里一个壁纸目录都没读到，拒绝清理"
                + "（那样会把所有登记都当成失效的）。")
            return nil
        }

        let path = KernelDirectStoreInspection.databasePath(store: store, generation: generation)
        var opened: OpaquePointer?
        let access = dryRun ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let status = sqlite3_open_v2(path, &opened, access | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let db = opened else {
            let reason = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "无 SQLite 错误详情"
            if let opened { sqlite3_close(opened) }
            log("[商店修复] 失效登记：打不开数据库（rc=\(status)）：\(path) — \(reason)")
            return nil
        }
        defer { sqlite3_close(db) }
        _ = sqlite3_busy_timeout(db, 10_000)

        let journal = (KernelDirectStoreInspection.scalarText(db, "PRAGMA journal_mode") ?? "").lowercased()
        guard journal == "wal" else {
            log("[商店修复] 失效登记：设备数据库不是 WAL 模式（journal_mode=\(journal.isEmpty ? "未知" : journal)），拒绝改写。")
            return nil
        }
        let beforeIntegrity = KernelDirectStoreInspection.scalarText(db, "PRAGMA integrity_check") ?? "（读不出）"
        guard beforeIntegrity == "ok" else {
            log("[商店修复] 失效登记：写入前 integrity_check 未通过：\(beforeIntegrity)，拒绝改写。")
            return nil
        }

        let orphans = orphanUUIDs(db, live: live)
        guard !orphans.isEmpty else {
            log("[商店修复] 失效登记：没有失效登记，每一行都有对应的目录。")
            return nil
        }
        guard orphans.count <= maxOrphanRepair else {
            log("[商店修复] 失效登记：\(orphans.count) 条，超过单次上限 \(maxOrphanRepair) 条；"
                + "这已经不是「文件被系统删了」这么简单，先导出库再决定要不要重建商店。")
            return nil
        }

        let postersBefore = KernelDirectStoreInspection.scalarInt(db, "SELECT COUNT(*) FROM poster") ?? 0
        log("[商店修复] 失效登记：\(orphans.count) 条（\(dryRun ? "演练，未改动" : "准备清理")），"
            + "商店里实有目录 \(live.count) 个，poster 共 \(postersBefore) 行")
        for uuid in orphans {
            log("[商店修复] 失效：\(uuid)")
        }
        if dryRun {
            return OrphanReport(orphans: orphans,
                                postersBefore: postersBefore,
                                postersAfter: postersBefore,
                                integrityAfter: beforeIntegrity,
                                remaining: orphans.count)
        }

        let begin = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard begin == SQLITE_OK else {
            log("[商店修复] 失效登记：BEGIN IMMEDIATE 失败（rc=\(begin)）：\(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        var transactionOpen = true
        do {
            for uuid in orphans {
                for table in ["posterAttributes", "posterRoleMembership", "poster"] {
                    let column = (table == "poster") ? "UUID" : "posterUUID"
                    let removed = try deleteRows(db, table: table, column: column, value: uuid)
                    if removed > 0 {
                        log("[商店修复] 失效：\(table) 删 \(removed) 行（\(uuid)）")
                    }
                }
            }
            let commit = sqlite3_exec(db, "COMMIT", nil, nil, nil)
            guard commit == SQLITE_OK else {
                throw DriftError("COMMIT 失败（rc=\(commit)）：\(String(cString: sqlite3_errmsg(db)))")
            }
            transactionOpen = false
        } catch {
            if transactionOpen {
                let rollback = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                if rollback != SQLITE_OK {
                    log("[商店修复] 失效登记：ROLLBACK 也失败（rc=\(rollback)）：\(String(cString: sqlite3_errmsg(db)))")
                }
            }
            log("[商店修复] 失效登记：失败已回滚：\(error.localizedDescription)")
            return nil
        }

        let postersAfter = KernelDirectStoreInspection.scalarInt(db, "SELECT COUNT(*) FROM poster") ?? 0
        let afterIntegrity = KernelDirectStoreInspection.scalarText(db, "PRAGMA integrity_check") ?? "（读不出）"
        let remaining = orphanUUIDs(db, live: live).count
        log("[商店修复] 失效登记：完成，poster \(postersBefore) → \(postersAfter) 行，"
            + "integrity_check=\(afterIntegrity)，剩余失效 \(remaining) 条")
        if afterIntegrity != "ok" {
            log("[商店修复] 失效登记：提交后 integrity_check 不是 ok，请立刻导出库并停止刷写。")
        }
        return OrphanReport(orphans: orphans,
                            postersBefore: postersBefore,
                            postersAfter: postersAfter,
                            integrityAfter: afterIntegrity,
                            remaining: remaining)
    }

    /// 库里没有对应目录的 UUID（大小写不敏感）。
    private static func orphanUUIDs(_ db: OpaquePointer, live: Set<String>) -> [String] {
        let rows = KernelDirectStoreInspection.pairs(db, "SELECT UUID, providerId FROM poster")
        return rows.map { $0.0 }
            .filter { !live.contains($0.lowercased()) }
            .sorted()
    }

    /// 按值删除，值走参数绑定（库里出现过带空格的自然语言，字符串拼 SQL 必炸）。
    private static func deleteRows(_ db: OpaquePointer,
                                   table: String,
                                   column: String,
                                   value: String) throws -> Int {
        let sql = "DELETE FROM \(table) WHERE \(column) = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw DriftError("准备删除语句失败：\(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, value, -1, SQLITE_TRANSIENT_REPAIR)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DriftError("删除 \(table) 失败：\(String(cString: sqlite3_errmsg(db)))")
        }
        return Int(sqlite3_changes(db))
    }
}
