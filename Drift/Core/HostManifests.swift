import Foundation
import SQLite3
import Minimuxer

/// `SQLITE_TRANSIENT` is a C macro, so the module never sees it. It is `-1`:
/// tell sqlite to copy the bytes rather than keep the pointer, which matters
/// because the Swift string temporaries die the moment the bind returns.
///
/// The cast target is the typedef, so the constant already has the optional
/// function-pointer type the bind functions declare.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The three host-side backup metadata files.
///
/// pymobiledevice3 pre-creates these BEFORE the backup: the device's first DL
/// message is a DownloadFiles request for `<udid>/Status.plist`, and the backup
/// aborts instantly if it is missing.  A restore refuses a backup without them
/// too, so both flows call `ensure` before touching anything else.
enum HostManifests {
    /// The `BackupKeyBag` blob for `Manifest.plist`, byte for byte what the
    /// reference hardcodes (`src/restore/backup.py:244`).
    ///
    /// It is libimobiledevice's backup keybag: `VERS`/`TYPE`/`UUID`/`HMCK`
    /// followed by 16 `SALT`+`ITER`+`UUID`+`CLAS`+`WRAP`+`KTYP`+`WPKY` entries,
    /// 1336 bytes once decoded. It carries no device identity — the UUIDs are
    /// keybag-entry identifiers, not the UDID — so the same blob serves every
    /// device, and the reference hardcodes it for the same reason.
    ///
    /// Its job is to wrap the per-file data-protection keys the device expects a
    /// `DataProtection: true` manifest to account for. Omit it and the device
    /// pulls all the payloads, then refuses the restore with
    /// `MBErrorDomain/205 — No keybag in manifest`.
    private static let backupKeyBag = Data(base64Encoded: Self.backupKeyBagBase64)!
    private static let backupKeyBagBase64 =
        """
        VkVSUwAAAAQAAAAFVFlQRQAAAAQAAAABVVVJRAAAABDud41d1b9NBICR1BH9JfVtSE1DSwAAACgAAAAAAAAAAAAAAAAAAAAA\
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAV1JBUAAAAAQAAAAAU0FMVAAAABRY5Ne2bthGQ5rf4O3gikep1e6tZUlURVIAAAAE\
        AAAnEFVVSUQAAAAQB7R8awiGR9aba1UuVahGPENMQVMAAAAEAAAAAVdSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAo\
        N3kQAJloFg+ukEUY+v5P+dhc/Welw/oucsyS40UBh67ZHef5ZMk9UVVVSUQAAAAQgd0cg0hSTgaxR3PVUbcEkUNMQVMAAAAE\
        AAAAAldSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAoMiQTXx0SJlyrGJzdKZQ+SfL124w+2Tf/3d1R2i9yNj9zZCHN\
        JhnorVVVSUQAAAAQf7JFQiBOS12JDD7qwKNTSkNMQVMAAAAEAAAAA1dSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAo\
        SEelorROJA46ZUdwDHhMKiRguQyqHukotrxhjIfqiZ5ESBXX9txi51VVSUQAAAAQfF0G/837QLq01xH9+66vx0NMQVMAAAAE\
        AAAABFdSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAol0BvFhd5bu4Hr75XqzNf4g0fMqZAie6OxI+x/pgm6Y95XW17\
        N+ZIDVVVSUQAAAAQimkT2dp1QeadMu1KhJKNTUNMQVMAAAAEAAAABVdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        2N2DZarQ6GPoWRgTiy/tdjKArOqTaH0tPSG9KLbIjGTOcLodhx23xFVVSUQAAAAQQV37JVZHQFiKpoNiGmT6+ENMQVMAAAAE\
        AAAABldSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAofe2QSvDC2cV7Etk4fSBbgqDx5ne/z1VHwmJ6NdVrTyWi80Sy\
        869DM1VVSUQAAAAQFzkdH+VgSOmTj3yEcfWmMUNMQVMAAAAEAAAAB1dSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        7kLYPQ/DnHBERGpaz37eyntIX/XzovsS0mpHW3SoHvrb9RBgOB+WblVVSUQAAAAQEBpgKOz9Tni8F9kmSXd0sENMQVMAAAAE\
        AAAACFdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo5mxVoyNFgPMzphYhm1VG8Fhsin/xX+r6mCd9gByF5SxeolAI\
        T/ICF1VVSUQAAAAQrfKB2uPSQtWh82yx6w4BoUNMQVMAAAAEAAAACVdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        5iayZBwcRa1c1MMx7vh6lOYux3oDI/bdxFCW1WHCQR/Ub1MOv+QaYFVVSUQAAAAQiLXvK3qvQza/mea5inss/0NMQVMAAAAE\
        AAAACldSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAoD2wHX7KriEe1E31z7SQ7/+AVymcpARMYnQgegtZD0Mq2U55u\
        xwNr2FVVSUQAAAAQ/Q9feZxLS++qSe/a4emRRENMQVMAAAAEAAAAC1dSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        cYda2jyYzzSKggRPw/qgh6QPESlkZedgDUKpTr4ZZ8FDgd7YoALY1g==
        """

    /// Write `Status.plist` / `Manifest.plist` / `Info.plist` if any is missing.
    ///
    /// The device uploads `Manifest.db` in the stream, but never these three —
    /// they are a host responsibility.  Contents are filled in as far as the
    /// host can know them; the injector adds the target app afterwards.
    /// `isFullBackup` is the other half of this, and the two callers genuinely
    /// disagree:
    ///
    /// - The injector synthesises a backup for a *restore*, so it is sparse: the
    ///   manifest lists exactly the payloads being injected and the device
    ///   reconciles against that list. That is what `IsFullBackup: false` means.
    /// - The protective pull wants the opposite. The device streams, and the
    ///   host filter drops what it does not want, so the manifest must not
    ///   constrain the stream to a list -- there is no list yet. A sparse marker
    ///   here asks the device to send "whatever the manifest says", which is
    ///   nothing, which is the very symptom the pull was built to avoid.
    ///
    /// So this is a parameter rather than a constant. Getting it wrong is
    /// silent: the transfer completes, having moved nothing.
    ///
    /// - Parameter applications: App records to list under `Applications`, which
    ///   is what makes the device upload those apps' containers at all.  `nil`
    ///   leaves the empty dictionary the protective backup wants (no app
    ///   container is uploaded); a non-nil value always rewrites `Info.plist`,
    ///   so a second call with a different app list cannot be served the first
    ///   one's file.
    static func ensure(deviceDir: URL,
                       udid: String,
                       ios27: Bool = true,
                       isFullBackup: Bool = false,
                       applications: [String: [String: Any]]? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: deviceDir, withIntermediateDirectories: true)

        // The version split is the reference's: `Backup.manifest_ios27`
        // (`backup.py:113`), set from the product version at
        // `restore.py:1065-1074`. iOS 26 speaks the legacy MBDB format and
        // declares Status 2.4 / Manifest 9.1+20.0; iOS 27+ uses the sqlite
        // Manifest.db and 3.3 / 10.0+24.0.
        //
        // `IsFullBackup` is the sparse marker and matters most here: this backup
        // is built from nothing, so declaring it full would tell the device to
        // reconcile against content that was never sent.
        let statusURL = deviceDir.appendingPathComponent("Status.plist")
        if !fm.fileExists(atPath: statusURL.path) || isFullBackup {
            let status: [String: Any] = [
                "BackupState": "new",
                "Date": Date(),
                "IsFullBackup": isFullBackup,
                "Version": ios27 ? "3.3" : "2.4",
                "SnapshotState": "finished",
                "UUID": UUID().uuidString.uppercased(),
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: status,
                                                              format: .binary, options: 0) {
                try? data.write(to: statusURL)
            }
        }

        // Manifest.plist — the keybag below is not optional.  AppDomain payloads
        // also have to be registered here: without a matching Applications entry,
        // mobilebackup2 rejects the file row with MBErrorDomain/205
        // "Unknown domain name in file record".
        let manifestURL = deviceDir.appendingPathComponent("Manifest.plist")
        if !fm.fileExists(atPath: manifestURL.path) || applications != nil {
            var manifest: [String: Any]
            if fm.fileExists(atPath: manifestURL.path),
               let data = try? Data(contentsOf: manifestURL),
               let existing = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil) as? [String: Any] {
                manifest = existing
            } else {
                manifest = [
                    "DataProtection": true,
                    "BackupKeyBag": Self.backupKeyBag,
                    "Lockdown": [:],
                    "SystemDomainsVersion": ios27 ? "24.0" : "20.0",
                    "Version": ios27 ? "10.0" : "9.1",
                    "Applications": [:],
                ]
            }

            if let applications {
                // Restore registration is the compact shape proven by this
                // project's earlier app-container PoC.  FactoryInfo uses the
                // full installation_proxy record; Manifest.plist only needs the
                // app identity/path fields that make AppDomain-<bundle id>
                // resolvable by mobilebackup2.
                var registered: [String: Any] = [:]
                for (bundleID, entry) in applications {
                    var app: [String: Any] = [
                        "CFBundleIdentifier": entry["CFBundleIdentifier"] as? String ?? bundleID,
                    ]
                    for key in ["CFBundleVersion", "Path", "ContainerContentClass"] {
                        if let value = entry[key] { app[key] = value }
                    }
                    registered[bundleID] = app
                }
                manifest["Applications"] = registered
            }

            try PropertyListSerialization.data(fromPropertyList: manifest,
                                               format: .xml, options: 0)
                .write(to: manifestURL)
        }

        // Info.plist — device identity, and the `Applications` map that decides
        // which app containers the device uploads. The reference's
        // `init_mobile_backup_factory_info` writes the same dictionary here and
        // sends it as the message's `FactoryInfo`; both are set by the caller.
        let infoURL = deviceDir.appendingPathComponent("Info.plist")
        if !fm.fileExists(atPath: infoURL.path) || applications != nil {
            var info: [String: Any] = [
                "Unique Identifier": udid.uppercased(),
                "Target Type": "Device",
                "Target Identifier": udid,
                "Build Version": "",
                "Product Version": "",
                "Product Type": "",
                "Serial Number": "",
                "Applications": [:],
            ]
            if let applications, !applications.isEmpty {
                info["Applications"] = applications
                info["Installed Applications"] = applications.keys.sorted()
            }
            if let data = try? PropertyListSerialization.data(fromPropertyList: info,
                                                              format: .xml, options: 0) {
                try? data.write(to: infoURL)
            }
        }
    }

    /// The sqlite `Manifest.db`, which iOS 27 asks the *host* for.
    ///
    /// The three plists above are the whole host-side story on iOS 26, and this
    /// was written as though that held for 27 too. It does not: on 27 the
    /// device's second DL message is a DownloadFiles request for
    /// `<udid>/Manifest.db`, and a host that cannot serve it fails the request
    /// (`not found (-6)` in the Rust log) and abandons the transfer before a
    /// single payload is offered. That is the whole "kept 0 of 0, 3 seconds"
    /// protective failure -- there was nothing to filter because nothing was
    /// ever sent.
    ///
    /// Schema and properties are libimobiledevice's, and the table starts empty
    /// on purpose: that is the "nothing backed up previously" answer, so the
    /// device plans the full set rather than a delta against a backup that does
    /// not exist.
    ///
    /// 但那是**首次全量**才该有的回答。在设备自身做整机备份时，"全量"等于
    /// 整机计划上传量——这台 256 GB、已用约 205 GiB 的机器上算出来 265.7 GB，
    /// 比卷本身还大，`BackupAgent2` 在传第一个字节之前就以
    /// `MBErrorDomain/105` 拒掉（判据是 planned + 128 MiB ≤ 主机上报的空闲量）。
    /// 所以表里已经有行时，这里一行都不动：那些行是
    /// `importIncrementalIfPresent` 导入的真清单，设备据此只规划差异。
    static func writeSQLiteManifest(deviceDir: URL, ios27: Bool) throws {
        guard ios27 else { return }
        let url = deviceDir.appendingPathComponent("Manifest.db")
        // 增量：这里已经有一份**真 manifest**（用户导入的整机备份，或上一次
        // 拉取留下并保住的），重建一张空表等于把设备打回全量：空表是
        // "nothing backed up previously" 的回答，设备据此规划整机
        // （iPhone 上 265.7 GB > 卷容量 → MBErrorDomain/105，见 AppPaths 里
        // posterBoardIncrementalDir 的说明）。所以有行就不动它。
        if let rows = Self.manifestRowCount(url), rows > 0 {
            return
        }
        try? FileManager.default.removeItem(at: url)

        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            let why = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(db)
            throw NSError(domain: "HostManifests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Manifest.db: \(why)"])
        }
        defer { sqlite3_close(db) }

        // SQLite wants the pages written before the handle goes away, and a
        // half-built manifest is worse than none: the device would read it and
        // believe it.
        guard sqlite3_exec(db, """
            PRAGMA journal_mode=DELETE;
            CREATE TABLE ManifestEntry (
                domain TEXT,
                relative_path TEXT,
                flags INTEGER,
                file BLOB
            );
            CREATE TABLE Properties (key TEXT PRIMARY KEY, value BLOB);
            """, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "HostManifests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "Manifest.db schema: \(String(cString: sqlite3_errmsg(db)))"])
        }

        let properties: [(String, String)] = [
            ("Version", "3.3"),
            ("Date", String(Int(Date().timeIntervalSince1970))),
            ("SystemDomainsVersion", "24.0"),
            ("WasPasscodeSet", "false"),
        ]
        // The C function returns a status and hands the statement back through
        // an out-parameter; there is no convenience overlay that returns it.
        var insert: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "INSERT INTO Properties (key, value) VALUES (?, ?)",
                                          -1, &insert, nil)
        guard prepared == SQLITE_OK, let insert else {
            throw NSError(domain: "HostManifests", code: 3,
                          userInfo: [NSLocalizedDescriptionKey:
                            "Manifest.db properties: \(String(cString: sqlite3_errmsg(db)))"])
        }
        for (key, value) in properties {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            sqlite3_bind_text(insert, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insert, 2, value, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(insert) == SQLITE_DONE else {
                throw NSError(domain: "HostManifests", code: 4,
                              userInfo: [NSLocalizedDescriptionKey:
                                "Manifest.db property \(key): \(String(cString: sqlite3_errmsg(db)))"])
            }
        }

        var err: UnsafeMutablePointer<CChar>?
        sqlite3_exec(db, "VACUUM;", nil, nil, &err)
        sqlite3_free(err)
    }

    /// How many file rows a `Manifest.db` already carries, or `nil` when it is
    /// missing, unreadable, or not the sqlite shape this app writes.
    ///
    /// Used as the one test for "this backup is an increment, not a first full
    /// run": `Files` is the only table that carries the device's own inventory,
    /// and a table that exists but is empty is exactly the state
    /// `writeSQLiteManifest` produces on purpose.
    static func manifestRowCount(_ url: URL) -> Int? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM Files", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// True when `deviceDir` already holds a manifest with file rows — what a
    /// previous run leaves behind, and what makes this run an increment.
    static func hasIncrementalMetadata(deviceDir: URL) -> Bool {
        (manifestRowCount(deviceDir.appendingPathComponent("Manifest.db")) ?? 0) > 0
    }

    /// Seed `deviceDir`'s three metadata files from the whole-device backup the
    /// user dropped at `AppPaths.posterBoardIncrementalDir(udid:)`.
    ///
    /// This is the route that removes the space problem entirely instead of
    /// talking the device past its own gate: with the real `Manifest.db` present,
    /// `BackupAgent2` plans only the files that changed since that backup, and the
    /// existing 35 GB is enough for the plan plus its 128 MiB headroom.
    ///
    /// `Manifest.plist` is copied too even though `ensure` will rewrite its
    /// `Applications` entry — the rewritten one is built *from* the existing file,
    /// so keeping it is what preserves the backup's keybag and version markers.
    /// An encrypted backup's `Manifest.db` is AES-wrapped and this call cannot read
    /// it; it is refused by name rather than copied into a run that would fail
    /// deep inside the exchange.
    ///
    /// - Returns: `true` when the metadata was seeded and the run may go as an
    ///   increment; `false` when there was nothing to import.
    static func importIncrementalIfPresent(deviceDir: URL,
                                           udid: String,
                                           log: @Sendable (String) -> Void) throws -> Bool {
        let fm = FileManager.default
        let source = AppPaths.posterBoardIncrementalDir(udid: udid)
        let sourceManifest = source.appendingPathComponent("Manifest.db")
        guard fm.fileExists(atPath: sourceManifest.path) else { return false }
        if let encrypted = isEncrypted(source.appendingPathComponent("Manifest.plist")), encrypted {
            throw DriftRestoreError("导入的备份是加密的（Manifest.plist 里 IsEncrypted=true），"
                + "它的 Manifest.db 是 AES 包着的，读不出文件清单，本次没有使用。"
                + "请在电脑上做一次「不加密」的整机备份，再把 Manifest.db、Manifest.plist、"
                + "Status.plist 三个文件放进 Drift 的同名目录后重试。")
        }
        guard let rows = manifestRowCount(sourceManifest), rows > 0 else {
            log("PosterBoard: 导入的 Manifest.db 里没有文件行（\(sourceManifest.path)），"
                + "等同于空清单，本次不使用它。")
            return false
        }
        try fm.createDirectory(at: deviceDir, withIntermediateDirectories: true)
        for name in ["Manifest.db", "Manifest.plist", "Status.plist"] {
            let from = source.appendingPathComponent(name)
            guard fm.fileExists(atPath: from.path) else { continue }
            let to = deviceDir.appendingPathComponent(name)
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.copyItem(at: from, to: to)
        }
        // 清单是设备自己那份，但 Status.plist 必须是「增量」标记：full 标记会
        // 让设备忽略这份清单重新规划整机，导入就白做了。
        try writeStatus(deviceDir: deviceDir, ios27: true, isFullBackup: false)
        // 关键一步：把 PosterBoard 域的行移出清单。清单是「host 已经有什么」，
        // 行还在＝设备认为这个域已经备份过、不会重传，我们就拿不到数据库；
        // 行删掉＝它是清单里唯一缺的域，设备只规划它。
        // 其余域的行全部留着，那才是"整机计划量 265.7 GB"变成
        // "一个容器的大小"的原因。
        let evicted = evictDomain(PosterBoard.domain,
                                  from: deviceDir.appendingPathComponent("Manifest.db"))
        log("PosterBoard: 已导入上一次整机备份的元数据（Manifest.db \(rows) 行），"
            + "其中 PosterBoard 域 \(evicted) 行已移出清单等待重传；"
            + "本次按增量备份规划，设备只传这个域。")
        return true
    }

    /// Delete every `Files` row of one domain, so the next backup plans that
    /// domain for transfer again.
    ///
    /// The device treats `Manifest.db` as an inventory of what the host already
    /// holds: a row present means "do not send it". Deleting a domain's rows is
    /// therefore how a scoped pull is expressed in this protocol — there is no
    /// request field for "back up only this app", and the `Applications` entry in
    /// `FactoryInfo` only decides whose container is *offered*, not what the
    /// device plans to upload.
    ///
    /// - Returns: how many rows were removed (0 when the domain was absent).
    @discardableResult
    static func evictDomain(_ domain: String, from manifest: URL) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(manifest.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else {
            sqlite3_close(db)
            return 0
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM Files WHERE domain = ?", -1, &statement, nil) == SQLITE_OK,
              let statement else { return 0 }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, domain, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else { return 0 }
        return Int(sqlite3_changes(db))
    }

    private static func isEncrypted(_ manifestPlist: URL) -> Bool? {
        guard let data = try? Data(contentsOf: manifestPlist),
              let object = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
              let plist = object as? [String: Any] else { return nil }
        return plist["IsEncrypted"] as? Bool
    }

    private static func writeStatus(deviceDir: URL, ios27: Bool, isFullBackup: Bool) throws {
        let status: [String: Any] = [
            "BackupState": "new",
            "Date": Date(),
            "IsFullBackup": isFullBackup,
            "Version": ios27 ? "3.3" : "2.4",
            "SnapshotState": "finished",
            "UUID": UUID().uuidString.uppercased(),
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: status,
                                                             format: .binary, options: 0) else { return }
        try data.write(to: deviceDir.appendingPathComponent("Status.plist"))
    }

    /// Wipe `<backupRoot>/<udid>/` and re-seed the host-side manifests.
    static func reset(backupRoot: URL, udid: String) throws {
        let deviceDir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
        let fm = FileManager.default
        if fm.fileExists(atPath: deviceDir.path) {
            do {
                try fm.removeItem(at: deviceDir)
            } catch {
                throw DriftRestoreError("无法清理上一次的恢复包目录，已停止准备，避免复用旧备份文件：\(error.localizedDescription)")
            }
        }
        try ensure(deviceDir: deviceDir, udid: udid)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: deviceDir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw DriftRestoreError("恢复包目录未能正确创建。")
        }
    }
}
