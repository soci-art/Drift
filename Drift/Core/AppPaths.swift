import Foundation

/// Every on-device path this app owns, in one place.
///
/// These used to be spelled out inline at nine call sites —
/// `FileManager.default.urls(for: .documentDirectory, …)` appeared in the
/// engine, the diagnostics writer, the two log sinks and the view — which made
/// "which file is actually being read?" a grep exercise and left two spellings
/// of the same directory (`URL.documents` and the inline form) side by side.
enum AppPaths {
    /// `<Documents>/drift.log` — the app-side log sink.
    static let appLog = URL.documents.appendingPathComponent("drift.log")

    /// `<Documents>/minimuxer.log` — the Rust `tracing` sink installed by
    /// `enableRustFileLogging()`.
    static let rustLog = URL.documents.appendingPathComponent("minimuxer.log")

    /// `<Documents>/minimuxer.log.1` — the previous generation of the Rust sink.
    ///
    /// The sink rotates itself on a byte cap (`ffi/src/logging.rs`), because a
    /// DEBUG file sink is otherwise unbounded: one two-hour backup wrote 18.7 GB
    /// into `minimuxer.log`, on the same volume the device measures before it
    /// agrees to upload anything. This name only exists so the boot-time
    /// hygiene pass can drop a stale generation too.
    static let rustLogArchive = URL.documents.appendingPathComponent("minimuxer.log.1")

    /// `<Documents>/diagnostics.txt` — the last dumped diagnostics block, so it
    /// can be shared as a FILE instead of hand-selecting text in the log list.
    static let diagnostics = URL.documents.appendingPathComponent("diagnostics.txt")

    /// `<Documents>/channel-journal.jsonl` — one JSON line per step of a
    /// channel run (see `ChannelJournal`). Machine-readable on purpose: the
    /// prose log stays the thing a person reads, this is the thing a reader
    /// greps by step, path, errno and duration.
    static let channelJournal = URL.documents.appendingPathComponent("channel-journal.jsonl")

    /// `<Documents>/store-diagnostics.json` — the last PosterBoard store
    /// snapshot captured by a run: generations, descriptors, the store
    /// database's own version and row counts, and the preferences file's keys.
    /// Written by `StoreDiagnostics`, carried in the log package.
    static let storeDiagnostics = URL.documents.appendingPathComponent("store-diagnostics.json")

    /// `<Documents>/pairingfile.plist` — the imported pairing file.
    /// minimuxer reads it from Documents too, so this is the canonical location.
    ///
    /// The `.plist` name is deliberate (Grace, 2026-11-09): pairing records are
    /// plist files, the tools that produce them (iLoader and friends) deliver
    /// them as `.plist`, and the app's own copies — imports and the wireless
    /// self-pairing record alike — now carry the same extension the user
    /// already recognises, instead of the lockdown-era `.mobiledevicepairing`.
    static let pairingFile = URL.documents.appendingPathComponent("pairingfile.plist")

    /// `<Documents>/pairingfile.mobiledevicepairing` — where the canonical
    /// record lived before the rename above. Read as a fallback during
    /// re-import so an install that paired under the old name keeps its
    /// record; the content is migrated to `pairingFile` on first sight.
    static let legacyPairingFile = URL.documents.appendingPathComponent("pairingfile.mobiledevicepairing")

    /// `<Documents>/<udid>/` — the full protective backup pulled from the device.
    /// The AFC media store, inside the container.
    ///
    /// Its own store and its own manifest rather than the backup's
    /// `MediaDomain` rows: a protective prune keeps only the payloads it pulled
    /// itself, so anything parked here would be dropped on the next apply.
    static let mediaStore = URL.documents.appendingPathComponent("Media", conformingTo: .data)

    static func fullBackupRoot(udid: String) -> URL {
        URL.documents.appendingPathComponent(udid, conformingTo: .data)
    }

    /// `<Documents>/Baseline/<udid>/` — the retained pull the next run diffs
    /// against.
    ///
    /// `Manifest.db` here is the pristine, device-produced manifest kept aside
    /// **before** the prune mutates the working copy in place, and `baseline.json`
    /// is the record that authorises seeding it (`BackupBaseline`). Its own root
    /// rather than the working tree's, because the two copies have different jobs:
    /// the pruned one is what a restore needs, the pristine one is what the device
    /// needs, and keeping them apart is what makes reuse possible without
    /// weakening the prune.
    static func baselineDir(udid: String) -> URL {
        URL.documents.appendingPathComponent("Baseline", conformingTo: .data)
            .appendingPathComponent(udid, conformingTo: .data)
    }

    /// `<Documents>/PosterBoard/Incremental/<udid>/` — where the backup metadata
    /// of a **previous whole-device backup** is dropped so a PosterBoard fetch
    /// can run as an increment instead of a full backup.
    ///
    /// Why this exists at all: the device plans a backup from what the host's
    /// `Manifest.db` says it already holds. An empty table means "nothing was
    /// ever backed up", so the device plans the whole device — on a 256 GB iPhone
    /// holding ~205 GiB, that plan (265.7 GB) is larger than the volume the backup
    /// is written to, and `BackupAgent2` refuses with `MBErrorDomain/105` before
    /// a single byte moves. No amount of freeing space fixes that, because the
    /// two numbers are the same volume. Given the real manifest, the device plans
    /// only the difference and the same 35 GB is plenty.
    ///
    /// Read-only input: `PosterBoardBackup` copies the three files into its own
    /// scratch tree, so what the user dropped here survives a failed run.
    static func posterBoardIncrementalDir(udid: String) -> URL {
        URL.documents.appendingPathComponent("PosterBoard/Incremental", conformingTo: .data)
            .appendingPathComponent(udid, conformingTo: .data)
    }

    /// `<Documents>/PosterBoardFetch/` — the scratch root of a PosterBoard
    /// database fetch.
    ///
    /// Its own root rather than the protective backup's, which is re-created on
    /// every apply: a PosterBoard apply runs both exchanges, and the second one
    /// must not wipe the first one's backup out from under the injection that is
    /// about to read it.
    static let posterBoardFetchRoot = URL.documents
        .appendingPathComponent("PosterBoardFetch", conformingTo: .data)

    /// `<Documents>/Templates/Work/` — where a `.batter` template's tree is
    /// unpacked before its options rewrite it and the result becomes payloads.
    ///
    /// Separate from `PosterBoard.workDirectory` because a PosterBoard-domain
    /// template is unpacked **into** that one (so the wallpaper walk finds it),
    /// and mixing the two would have a template's own files picked up as a pack.
    static let templatesWorkDirectory = URL.documents
        .appendingPathComponent("Templates/Work", conformingTo: .data)

    /// `<Documents>/TemplateChoices/` — where a `replace` option's picked file is
    /// kept until the apply reads it.
    ///
    /// Its own directory because the files are transient by nature: a template's
    /// chosen image belongs to one template and one apply, and keeping the ones
    /// a user tried and abandoned would leave hundreds of megabytes behind with
    /// nothing pointing at them. TemplateChoices reclaims older sessions when
    /// a new file is picked, keeping current-session inputs intact for Apply.
    static let templateChoices = URL.documents
        .appendingPathComponent("TemplateChoices", conformingTo: .data)

    /// `<backupRoot>/<udid>/` — the per-device directory inside a backup root.
    static func deviceDir(backupRoot: URL, udid: String) -> URL {
        backupRoot.appendingPathComponent(udid)
    }
}
