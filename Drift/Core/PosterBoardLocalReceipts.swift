import Foundation

/// Which channel wrote a descriptor. The raw values are the fixed method
/// names, so a receipt reads the same in the list as the home card.
enum PosterBoardReceiptChannel: String, Codable, CaseIterable, Hashable, Sendable {
    case local = "本机直刷"
    case direct = "免注销直刷"
    case airlift = "注销直刷"
    /// #334 (Grace, 2026-11-15): kernel writes join the journal too,
    /// so the management page can list and delete them like the
    /// other channels'. On-device like 本机直刷, NOT a tunnel.
    case kernel = "内核直刷"
    /// Hotd0g直刷: the hotd0g chain's writes. On-device like 本机直刷 — same
    /// store, same paths, same delete route — and recorded separately so the log
    /// and the management page can say which of the two escapes produced a
    /// descriptor.
    ///
    /// The raw value is what lands in the receipt journal on the user's phone, so
    /// the rename to Hotd0g直刷 (2026-12-12) has to keep reading what builds 1–9
    /// wrote: one unreadable row would fail the whole journal decode and the
    /// management page would lose every receipt, old and new.
    case zeroDay = "Hotd0g直刷"

    var isTunnel: Bool { self == .direct || self == .airlift }

    /// The name this case carried before the rename.
    ///
    /// Built from two pieces on purpose: the rename is a find-and-replace of the
    /// display name, and a single literal here would be caught by it — which
    /// would silently delete the only path that reads builds 1–9's rows.
    static let legacyZeroDayRawValue = "0day" + "直刷"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if let value = PosterBoardReceiptChannel(rawValue: raw) {
            self = value
        } else if raw == PosterBoardReceiptChannel.legacyZeroDayRawValue {
            self = .zeroDay
        } else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "unknown receipt channel: \(raw)"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One descriptor Drift wrote, recorded so it can be listed and deleted later
/// without guessing where it went.
///
/// 3106 keeps the same kind of journal; the checklist made it a requirement
/// for the local channel and this round extends it to the two tunnel channels:
/// a receipt is the only proof the management page has that a descriptor is
/// Drift's, so it never lists or deletes anything without one.
struct PosterBoardLocalReceipt: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let date: String
    let pack: String
    let extensionID: String
    /// The store generation (structure version) the folder was written into.
    let generation: Int
    let folderName: String
    let numericID: Int
    /// The absolute `.../descriptors` directory the folder was renamed into.
    let parent: String
    /// Which channel wrote it. Missing in records written by 3.0.0, which
    /// only ever wrote local receipts — those decode as 本机直刷.
    var channel: PosterBoardReceiptChannel? = nil
    /// 原样写兜底（施工单 2026-12-02）落下的记录带这一行说明；普通写入
    /// 与历史记录都是 nil，解码不受影响。
    var note: String? = nil

    var path: String { parent + "/" + folderName }

    /// The channel this receipt belongs to, treating 3.0.0's field-less
    /// records as local.
    var resolvedChannel: PosterBoardReceiptChannel { channel ?? .local }

    var channelLabel: String { resolvedChannel.rawValue }

    var summary: String {
        let identifier = numericID > 0 ? " · #\(numericID)" : ""
        let annotation = note.map { " · \($0)" } ?? ""
        return "\(pack) · \(extensionID) · 代际 \(generation)\(identifier)\(annotation)"
    }
}

/// The receipt journal, stored beside the apply history.
enum PosterBoardLocalReceipts {
    private static let lock = NSLock()

    static func load() -> [PosterBoardLocalReceipt] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    /// Append one placed descriptor. Recording never changes the apply result:
    /// a write that landed stays landed even if the journal cannot be saved.
    ///
    /// `channel` is the escape that wrote it: both on-device channels share
    /// this journal, and the management page reads the channel to decide which
    /// escape to open the store with.
    static func remember(_ placed: PosterBoardLocal.Placed,
                         channel: PosterBoardReceiptChannel = .local) {
        remember(pack: placed.pack,
                 channel: channel,
                 extensionID: placed.extensionID,
                 generation: generation(from: placed.parent),
                 folderName: placed.folderName,
                 numericID: placed.numericID,
                 parent: placed.parent,
                 note: placed.note)
    }

    /// The descriptors a tunnel run actually wrote. Only the confirmed ones
    /// get a receipt: an unconfirmed write must not become deletable evidence
    /// of a wallpaper the store may never have indexed.
    struct TunnelWrite {
        let pack: String
        let extensionID: String
        let folderName: String
        let numericID: Int
        /// 原样写兜底的目标目录；nil 走 `descriptorsParentPath` 的老路。
        /// `var` 不是随手写的：带默认值的 `let` 不进成员初始化器，
        /// 调用处传 parent/note 会被判多余参数（2026-12-02 构建实证）。
        var parent: String? = nil
        var note: String? = nil
    }

    static func remember(_ writes: [TunnelWrite],
                         confirmed: Set<String>,
                         container: String,
                         structureVersion: Int,
                         channel: PosterBoardReceiptChannel) {
        guard channel.isTunnel else { return }
        for write in writes
        where confirmed.contains("\(write.extensionID)/\(write.folderName)") {
            remember(pack: write.pack,
                     channel: channel,
                     extensionID: write.extensionID,
                     generation: structureVersion,
                     folderName: write.folderName,
                     numericID: write.numericID,
                     parent: write.parent ?? PosterBoard.descriptorsParentPath(
                        container: container,
                        structureVersion: structureVersion,
                        extensionID: write.extensionID),
                     note: write.note)
        }
    }

    /// The descriptors one kernel run wrote (#334). Same rule as the
    /// tunnel journal: only the post-write-verified ones get a
    /// receipt.
    struct KernelWrite {
        let pack: String
        let extensionID: String
        let folderName: String
        let numericID: Int
        let parent: String
        /// `var` 同 TunnelWrite：带默认值的 `let` 不进成员初始化器。
        var note: String? = nil
    }

    static func remember(_ writes: [KernelWrite], confirmed: Set<String>) {
        for write in writes
        where confirmed.contains("\(write.extensionID)/\(write.folderName)") {
            remember(pack: write.pack,
                     channel: .kernel,
                     extensionID: write.extensionID,
                     generation: generation(from: write.parent),
                     folderName: write.folderName,
                     numericID: write.numericID,
                     parent: write.parent,
                     note: write.note)
        }
    }

    private static func remember(pack: String,
                                 channel: PosterBoardReceiptChannel,
                                 extensionID: String,
                                 generation: Int,
                                 folderName: String,
                                 numericID: Int,
                                 parent: String,
                                 note: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        var records = loadLocked()
        records.append(PosterBoardLocalReceipt(
            id: UUID().uuidString,
            date: ISO8601DateFormatter().string(from: Date()),
            pack: pack,
            extensionID: extensionID,
            generation: generation,
            folderName: folderName,
            numericID: numericID,
            parent: parent,
            channel: channel,
            note: note))
        saveLocked(records)
    }

    /// Drop one record after its descriptor was deleted and verified absent.
    static func forget(id: String) {
        lock.lock()
        defer { lock.unlock() }
        saveLocked(loadLocked().filter { $0.id != id })
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// The generation number in `.../PRBPosterExtensionDataStore/<n>/Extensions/...`.
    private static func generation(from parent: String) -> Int {
        let parts = parent.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(of: PosterBoard.storeDirectoryName),
              index + 1 < parts.count else { return 0 }
        return Int(parts[index + 1]) ?? 0
    }

    private static func loadLocked() -> [PosterBoardLocalReceipt] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([PosterBoardLocalReceipt].self, from: data)) ?? []
    }

    private static func saveLocked(_ records: [PosterBoardLocalReceipt]) {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: fileURL, options: .atomic)
        } catch {
            // Never throw: the write already succeeded, the journal is auxiliary.
        }
    }

    static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drift", isDirectory: true)
            .appendingPathComponent("LocalReceipts.json")
    }
}
