import Foundation

/// 「原样写」兜底（施工单 2026-12-02）。
///
/// 四个写入点（本机 `PosterBoardLocal`、隧道 `PosterBoardAirlift`、
/// 免注销 `PosterBoardDirect`、内核 `KernelDirectWriter`）解包后都先用
/// `PosterBoardAirlift.findDescriptors` 找描述文件。五种找法全落空时，
/// 旧行为是抛「没有找到壁纸描述文件」并终止；而原始工具（3105/3106）
/// 从不做发现：解开来的整棵树原样放进商店，系统自己收录。这个类型补的
/// 就是那条路，只负责两件与通道无关的事：
///
///   * **对齐**：把解包树的顶层对齐到目标商店当前代目录下——
///     树里自带 `Extensions/<扩展>/descriptors` 的，扩展与描述符目录名
///     都按包自带的归位；只有裸载荷的，整棵树放进当前代对应扩展
///     （`posterType`，缺省 `detectedPosterType`）的 `descriptors/` 下，
///     目录名取包名。
///   * **日志**：兜底触发、载荷树摘要、落点与归位方式、保留的包自带标识、
///     写前同标识预查警告——每个通道沿用各自前缀打出同样的行。
///
/// 写盘纪律、备份、生效与复查都留在各通道自己的代码里：本类型不写盘。
enum PosterBoardRawWrite {
    /// 一个要写进去的目录：`source` → `<parent>/<name>`。
    struct Unit {
        let source: URL
        /// 绝对目的父目录（商店代际目录下的 `.../Extensions/<扩展>/descriptors`）。
        let parent: String
        /// 落点目录名。原样写**保留包自带**，不随机化。
        let name: String
        let extensionID: String
        /// 包里自带的数字标识；读不到是 0（不补写、不随机化）。
        let numericID: Int

        var key: String { "\(extensionID)/\(name)" }
        var path: String { parent + "/" + name }
    }

    struct Plan {
        let units: [Unit]
        /// 落点方式，写进日志用。
        let alignment: String
        let keptIdentifiers: [String]
        let fileCount: Int
        let byteCount: Int
    }

    /// 复查口径的如实说法：原样写没有数据库行，商店枚举也可能数不到。
    static let recheckInvisibleLine = "原样写条目复查不可见：商店的枚举/数据库口径数不到它，"
        + "文件已按原样写在盘上，按系统自行收录处理；这不是写入失败"

    /// 与 `findDescriptors` 认识的描述符目录名一致（含它第三种找法的
    /// 两个 video- 名字，缺了它们时那种树会被误当裸载荷）。
    private static let descriptorMarkers = [
        "descriptors", "descriptor", "ordered-descriptors", "ordered-descriptor",
        "video-descriptors", "video-descriptor",
    ]

    /// 算出一棵解包树的原样写计划，并把验收要的日志行全部打出。
    ///
    /// - Parameters:
    ///   - root: 解包暂存区的根。
    ///   - packName: 包名，用于日志和裸载荷的落点目录名。
    ///   - defaultExtension: 裸载荷归位用的扩展（包里选定的出现位置）。
    ///   - container: PosterBoard 的容器路径，只用来做同标识预查。
    ///   - generation: 目标商店代际（结构版本）。
    static func plan(root: URL,
                     packName: String,
                     defaultExtension: String,
                     container: String,
                     generation: Int,
                     log: @Sendable (String) -> Void) throws -> Plan {
        let stats = treeStats(root.path)
        let top = topLevelNames(root)
        log("原样写兜底：\(packName) 描述符枚举为 0，转入原样写")
        log("原样写兜底：载荷树摘要：\(stats.files) 个文件 / \(stats.bytes) 字节；"
            + "顶层目录：\(top.isEmpty ? "（无）" : top.joined(separator: "、"))")

        var units: [Unit] = []
        var alignment = ""

        // 1. 树里自带 `Extensions/<扩展>/descriptors` 结构：按该结构归位。
        for anchor in extensionAnchors(in: root) {
            let extensionRoot = anchor.appendingPathComponent("Extensions")
            for extensionID in PosterBoardAirlift.directories(extensionRoot).map(\.lastPathComponent) {
                for marker in descriptorMarkers {
                    let descriptorDir = extensionRoot
                        .appendingPathComponent(extensionID)
                        .appendingPathComponent(marker)
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: descriptorDir.path,
                                                         isDirectory: &isDirectory),
                          isDirectory.boolValue else { continue }
                    let entries = PosterBoardAirlift.directories(descriptorDir)
                    guard !entries.isEmpty else { continue }
                    let parent = PosterBoard.descriptorsParentPath(
                        container: container, structureVersion: generation,
                        extensionID: extensionID)
                    for entry in entries {
                        units.append(Unit(source: entry, parent: parent,
                                          name: entry.lastPathComponent,
                                          extensionID: extensionID,
                                          numericID: identifier(in: entry) ?? 0))
                    }
                }
            }
            if !units.isEmpty {
                alignment = "自带结构（树里的 Extensions/<扩展>/\(descriptorMarkers[0])，"
                    + "扩展与目录名按包自带归位）"
                break
            }
        }

        // 2. 只有裸载荷：整棵树放进当前代对应扩展的 descriptors 下。
        if units.isEmpty {
            let payload = barePayload(in: root)
            let parent = PosterBoard.descriptorsParentPath(
                container: container, structureVersion: generation,
                extensionID: defaultExtension)
            let name = PosterBoard.sanitised(packName)
            units.append(Unit(source: payload, parent: parent, name: name,
                              extensionID: defaultExtension,
                              numericID: identifier(in: payload) ?? 0))
            alignment = "裸载荷归位（\(defaultExtension) 的 descriptors/\(name)）"
        }

        // 3. 标识：保留包自带、不随机化；写前先查商店里有没有同标识的条目。
        let identifiers = units.compactMap { $0.numericID > 0 ? String($0.numericID) : nil }
        if identifiers.isEmpty {
            log("原样写兜底：包里没有自带标识文件"
                + "（com.apple.posterkit.provider.descriptor.identifier），原样写不补写、不随机化")
        } else {
            log("原样写兜底：保留包自带标识 \(identifiers.joined(separator: "、"))（不随机化）")
        }
        for collision in collisions(of: units, container: container, generation: generation) {
            log("原样写兜底：⚠️ 商店里已有同标识的条目（\(collision)），仍按原样写")
        }

        log("原样写兜底：落点 代际 \(generation)，归位方式 \(alignment)；"
            + "共 \(units.count) 个目录："
            + units.map { "\($0.extensionID)/\($0.name)" }.joined(separator: "、"))
        return Plan(units: units, alignment: alignment, keptIdentifiers: identifiers,
                    fileCount: stats.files, byteCount: stats.bytes)
    }

    /// 恢复路（施工单二.1）：把对齐后的整棵树逐文件编成备份增量。
    ///
    /// 恢复刷没有「写盘」，编进增量就是它的写入：路径用商店相对路径，
    /// 文件按原样带上，标识保留包自带，不随机化、不补写。`container` 传空，
    /// 落点就是 `storeRoot` 开头的相对路径。
    static func restorePayloads(workingDirectory: URL,
                                structureVersion: Int,
                                extensionsByFolder: [String: String],
                                defaultExtension: String,
                                folders: Set<String>,
                                log: @Sendable (String) -> Void) throws -> [TweakPayload] {
        let manager = FileManager.default
        var payloads: [TweakPayload] = []
        for pack in PosterBoardAirlift.directories(workingDirectory) {
            let folder = pack.lastPathComponent
            guard folders.contains(folder) else { continue }
            let extensionID = extensionsByFolder[folder] ?? defaultExtension
            let plan = try plan(root: pack, packName: folder,
                                defaultExtension: extensionID,
                                container: "", generation: structureVersion, log: log)
            for unit in plan.units {
                guard let walker = manager.enumerator(
                    at: unit.source, includingPropertiesForKeys: nil) else { continue }
                var files = 0
                while let url = walker.nextObject() as? URL {
                    var isDirectory: ObjCBool = false
                    guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                          !isDirectory.boolValue else { continue }
                    let relative = unit.path + "/"
                        + String(url.path.dropFirst(unit.source.path.count + 1))
                    payloads.append(TweakPayload(domain: PosterBoard.domain,
                                                 relativePath: relative, source: url))
                    files += 1
                }
                log("原样写兜底：编进增量 \(unit.key) 的 \(files) 个文件 → \(unit.path)")
            }
        }
        return payloads
    }

    /// 写后对账用的一行：哪些原样写条目没有被通道自己的复查口径数到。
    static func logRecheck(rawKeys: Set<String>, confirmed: Set<String>,
                           log: @Sendable (String) -> Void) {
        let invisible = rawKeys.subtracting(confirmed).sorted()
        guard !invisible.isEmpty else {
            log("原样写条目复查：\(rawKeys.count) 个条目在商店枚举里都能看到")
            return
        }
        log("\(recheckInvisibleLine)：\(invisible.joined(separator: "、"))")
    }

    // MARK: - Tree shapes

    /// 树里带 `Extensions/` 的目录，浅的优先。根目录自己也算候选：
    /// 树根直接放 `Extensions/` 的包没有外壳目录，只看子目录会把它
    /// 漏掉、当成裸载荷整棵塞错位置。
    private static func extensionAnchors(in root: URL) -> [URL] {
        var found: [(URL, Int)] = []
        if FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Extensions").path) {
            found.append((root, -1))
        }
        func walk(_ directory: URL, depth: Int) {
            guard depth > 0 else { return }
            for child in PosterBoardAirlift.directories(directory) {
                let name = child.lastPathComponent
                if name == "descriptors" || name == "descriptor"
                    || name == "ordered-descriptors" || name == "ordered-descriptor"
                    || name == "configurations" {
                    continue
                }
                if name == "Extensions" { continue }
                if FileManager.default.fileExists(
                    atPath: child.appendingPathComponent("Extensions").path) {
                    found.append((child, 6 - depth))
                }
                walk(child, depth: depth - 1)
            }
        }
        walk(root, depth: 6)
        return found.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// 裸载荷：剥掉只有一层目录的外壳，剩下的就是要原样写的树。
    ///
    /// 交付的 `.tendies` 常见形状是「一个包名目录里装着整个载荷」，多包一层
    /// 会让系统把一个不相干的目录名当成描述符名；遇到这种空壳就往下走，
    /// 最多三层，遇到文件或分叉立刻停下。
    private static func barePayload(in root: URL) -> URL {
        var current = root
        for _ in 0..<3 {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: current, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            let visible = children.filter {
                $0.lastPathComponent != "__MACOSX" && !$0.lastPathComponent.hasPrefix("._")
            }
            guard visible.count == 1,
                  let only = visible.first,
                  (try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { return current }
            current = only
        }
        return current
    }

    private static func topLevelNames(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0 != "__MACOSX" && $0 != ".DS_Store" && !$0.hasPrefix("._") }
            .sorted()
    }

    // MARK: - Identity

    private static let identifierFileName = "com.apple.posterkit.provider.descriptor.identifier"

    /// 一个描述符目录自带的数字标识。
    private static func identifier(in folder: URL) -> Int? {
        let direct = folder.appendingPathComponent(identifierFileName)
        if let text = try? String(contentsOf: direct, encoding: .utf8),
           let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return value
        }
        // 有些包把它放在 versions/<n>/ 里。枚举顺序不固定，多份时先
        // 按路径排序再取第一个能读到的，免得日志与预查警告报错号。
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil) else { return nil }
        var candidates: [URL] = []
        while let url = walker.nextObject() as? URL {
            if url.lastPathComponent == identifierFileName { candidates.append(url) }
        }
        for url in candidates.sorted(by: { $0.path < $1.path }) {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return value
            }
        }
        return nil
    }

    /// 目标商店里已经带着同一标识的条目路径（只用于写前警告）。
    private static func collisions(of units: [Unit], container: String,
                                   generation: Int) -> [String] {
        let wanted = Set(units.compactMap { $0.numericID > 0 ? String($0.numericID) : nil })
        // 恢复路没有可查的商店副本（container 为空）：跳过预查，不编造结果。
        guard !wanted.isEmpty, !container.isEmpty else { return [] }
        let manager = FileManager.default
        let extensionsRoot = (container.hasSuffix("/") ? container : container + "/")
            + "Library/Application Support/\(PosterBoard.storeDirectoryName)"
            + "/\(generation)/Extensions"
        var found: [String] = []
        for provider in PosterBoardAirlift.directories(URL(fileURLWithPath: extensionsRoot)) {
            let descriptors = provider.appendingPathComponent("descriptors")
            for entry in PosterBoardAirlift.directories(descriptors) {
                guard let value = identifier(in: entry), wanted.contains(String(value)) else { continue }
                found.append("\(provider.lastPathComponent)/\(entry.lastPathComponent) (#\(value))")
            }
        }
        return found
    }

    // MARK: - Stats

    private static func treeStats(_ root: String) -> (files: Int, bytes: Int) {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root, isDirectory: &isDirectory) else { return (0, 0) }
        if !isDirectory.boolValue {
            let size = (try? manager.attributesOfItem(atPath: root))?[.size] as? Int ?? 0
            return (1, size)
        }
        var files = 0
        var bytes = 0
        let walker = manager.enumerator(atPath: root)
        while let relative = walker?.nextObject() as? String {
            let full = root + "/" + relative
            var childIsDirectory: ObjCBool = false
            guard manager.fileExists(atPath: full, isDirectory: &childIsDirectory),
                  !childIsDirectory.boolValue else { continue }
            files += 1
            bytes += ((try? manager.attributesOfItem(atPath: full))?[.size] as? Int) ?? 0
        }
        return (files, bytes)
    }
}
