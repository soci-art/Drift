import Foundation
import Minimuxer

/// 用 house_arrest 的 AFC 直接读设备上 PosterBoard 的容器，绕开 mobilebackup2。
///
/// 为什么值得一试（2026-12-07 定的探针）：恢复刷唯一必须"从设备拿"的东西是
/// 那个 store 数据库（`PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3`）和它
/// 的同代 `-wal`。为此走整机备份的代价是设备按整机规划上传量——这台 256 GB、
/// 已用约 205 GiB 的机器上规划出来是 265.7 GB，比卷本身还大，`BackupAgent2`
/// 在传第一个字节之前就以 `MBErrorDomain/105` 拒掉。空间不是原因，路径是。
///
/// AFC 这条路拿同样的文件只需要几 MB，且不发任何备份请求。它的成败取决于
/// 一件事：`com.apple.PosterBoard` 是系统 daemon，house_arrest 是否肯对它
/// vend 容器。不肯就是一句明确的错，代价一次连接；肯就直接从根上废掉 105。
///
/// 本文件当前只做**探针**与**数据库读取**两件事，不改任何现有流程：
/// `PosterBoardBackup.fetch` 在 `preserveExisting == false` 时才会真正接管，
/// 而恢复刷走的是 `preserveExisting == true`（它需要整棵容器树来对齐写回），
/// 所以现在的行为一行都不变，日志里会多出这条路径到底通不通的答案。
enum PosterBoardAfc {
    /// house_arrest 的路径都以容器根为 "/"，和 mobilebackup2 的 device name
    /// 不是一个写法：这里没有 `AppDomain-…` 前缀，也没有 `/.b/<n>/` 那一段。
    static let applicationSupport = "Library/Application Support"

    struct Database {
        let main: URL
        let wal: URL?
        let structureVersion: Int
        /// 描述符目录里看到的文件数，只用于日志：它是"这条路确实是活容器"
        /// 与"这条路拿到的是个空壳"之间的区别。
        let descriptorFiles: Int
    }

    /// 探针：问 house_arrest 要 `com.apple.PosterBoard` 的容器，列出 store 目录。
    ///
    /// 每一步都单独记日志，因为失败点本身就是结论：连不上是 house_arrest 不肯
    /// vend 系统 daemon，能连上但列不出 store 是路径写错，能列出却读不了是
    /// 数据保护挡在读上。三种失败三种后续，不能糊成一句"失败"。
    ///
    /// - Returns: 找到的那一代 store 目录名（例如 "61"），没找到是 `nil`。
    @discardableResult
    static func probe(log: @escaping @Sendable (String) -> Void) async -> String? {
        let gateway = Minimuxer.shared().gateway
        do {
            let root = try await gateway.afcListDirectory(bundleId: PosterBoard.bundleID, path: "/")
            log("PosterBoard AFC 探针：容器可达，根下 \(root.count) 项")
        } catch {
            log("PosterBoard AFC 探针：house_arrest 不给 \(PosterBoard.bundleID) 的容器 — \(error)。"
                + "这条路走不通，恢复刷仍走备份通道。")
            return nil
        }
        do {
            let support = try await gateway.afcListDirectory(
                bundleId: PosterBoard.bundleID, path: applicationSupport)
            guard support.contains(PosterBoard.storeDirectoryName) else {
                log("PosterBoard AFC 探针：\(applicationSupport) 下没有 "
                    + "\(PosterBoard.storeDirectoryName)（有 \(support.count) 项），路径假设不成立。")
                return nil
            }
        } catch {
            log("PosterBoard AFC 探针：列不出 \(applicationSupport) — \(error)。")
            return nil
        }
        let stores = (try? await gateway.afcListDirectory(
            bundleId: PosterBoard.bundleID,
            path: "\(applicationSupport)/\(PosterBoard.storeDirectoryName)")) ?? []
        let versions = stores.compactMap { Int($0) }.sorted(by: >)
        guard let newest = versions.first else {
            log("PosterBoard AFC 探针：store 目录下没有数字代际（有 \(stores.count) 项）。")
            return nil
        }
        log("PosterBoard AFC 探针：可达，最新代际 \(newest)"
            + (versions.count > 1 ? "（共 \(versions.count) 代）" : "")
            + "。这条路可用，它不需要整机备份，也就没有 105。")
        return String(newest)
    }

    /// 直接把某一代 store 的数据库与同代 `-wal` 读到本地。
    ///
    /// 不读 `-shm`：SQLite 必须对着这份 WAL 重建它，拷过来只会是一份错的索引
    /// （`PosterBoardBackup.consolidate` 的既有规则，这里沿用）。
    static func fetchDatabase(into workDirectory: URL,
                              log: @escaping @Sendable (String) -> Void) async throws -> Database {
        let gateway = Minimuxer.shared().gateway
        let stores = try await gateway.afcListDirectory(
            bundleId: PosterBoard.bundleID,
            path: "\(applicationSupport)/\(PosterBoard.storeDirectoryName)")
        let versions = stores.compactMap { Int($0) }.sorted(by: >)
        guard let version = versions.first else {
            throw DriftRestoreError("PosterBoard 容器的 store 目录下没有任何数字代际，"
                + "拿不到数据库。目录内容：\(stores.prefix(8).joined(separator: ", "))。")
        }
        let storePath = "\(applicationSupport)/\(PosterBoard.storeDirectoryName)/\(version)"
        let databasePath = "\(storePath)/\(PosterBoard.databaseFileName)"
        let fm = FileManager.default
        try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let main = workDirectory.appendingPathComponent(PosterBoard.databaseFileName)
        let mainData = try await gateway.afcReadFile(bundleId: PosterBoard.bundleID, path: databasePath)
        guard mainData.count > 1024, Array(mainData.prefix(15)) == Array("SQLite format 3".utf8) else {
            throw DriftRestoreError("从容器读到的 \(PosterBoard.databaseFileName) 不是 SQLite 文件"
                + "（\(mainData.count) 字节），数据保护可能挡在读上。")
        }
        try mainData.write(to: main)
        var wal: URL? = nil
        do {
            let data = try await gateway.afcReadFile(
                bundleId: PosterBoard.bundleID, path: databasePath + "-wal")
            if !data.isEmpty {
                let url = URL(fileURLWithPath: main.path + "-wal")
                try data.write(to: url)
                wal = url
            }
        } catch {
            // 没有 WAL 是正常状态（已 checkpoint 的库就是这样），不是失败。
            log("PosterBoard AFC：没有同代 -wal（\(error)），按已 checkpoint 处理。")
        }
        let descriptors = (try? await gateway.afcListDirectory(
            bundleId: PosterBoard.bundleID, path: storePath)) ?? []
        log("PosterBoard AFC：读到第 \(version) 代数据库 \(mainData.count) 字节"
            + (wal == nil ? "" : "，带 WAL")
            + "，同代目录 \(descriptors.count) 项")
        return Database(main: main, wal: wal, structureVersion: version,
                        descriptorFiles: descriptors.count)
    }
}
