import Foundation

/// The one thing a on-device channel needs from a sandbox escape: turn a path
/// into a live extension, and let it go again.
///
/// Two writers implement it — `worse_query` (本机直刷) and the hotd0g chain
/// (Hotd0g直刷) — and `PosterBoardLocal` takes one instead of calling a concrete
/// escape. That is the whole reason this protocol exists: the container
/// discovery, the transactional write, the identifier rewrite and the receipt
/// are identical for both channels, and only "how do I get a handle" differs.
///
/// The handle is only valid until it is released, and the extension is
/// process-wide once consumed, so callers work through `withAccess` rather than
/// holding a handle across a `throw`.
protocol StoreEscape: Sendable {
    /// The user-facing channel name, for log lines and receipts.
    var channelName: String { get }

    /// Whether the channel can find the store by enumerating the containers
    /// root, which is what makes the pathleak scan unnecessary.
    var locatesByEnumeration: Bool { get }

    /// The receipt channel a descriptor written through this escape belongs
    /// to. The management page lists and deletes by this, so a mislabelled
    /// receipt would be looked for on the wrong channel.
    var receiptChannel: PosterBoardReceiptChannel { get }

    func consume(path: String, createDirectory: Bool) throws -> Int64
    func release(_ handle: Int64)
}

extension StoreEscape {
    /// Run `body` with an extension for `path`, releasing it afterwards even
    /// when the body throws.
    func withAccess<T>(to path: String, createDirectory: Bool = false,
                       _ body: () throws -> T) throws -> T {
        let handle = try consume(path: path, createDirectory: createDirectory)
        defer { release(handle) }
        return try body()
    }
}

/// 本机直刷's escape: `worse_query` / `bad_query` inside this app.
///
/// Kept as a thin value so the existing call sites read the same as the new
/// channel's: the actual work, the App Group discovery and the error wording
/// stay in `WorseQueryEscape`.
struct WorseQueryStoreEscape: StoreEscape {
    var channelName: String { "本机直刷" }
    var locatesByEnumeration: Bool { false }
    var receiptChannel: PosterBoardReceiptChannel { .local }

    func consume(path: String, createDirectory: Bool) throws -> Int64 {
        try WorseQueryEscape.consume(path: path, createDirectory: createDirectory)
    }

    func release(_ handle: Int64) {
        WorseQueryEscape.release(handle)
    }
}

/// Hotd0g直刷's escape: the hotd0g chain (see `ZeroDayEscape`).
struct ZeroDayStoreEscape: StoreEscape {
    var channelName: String { "Hotd0g直刷" }
    var receiptChannel: PosterBoardReceiptChannel { .zeroDay }
    /// The chain hands out a whole-root extension, so the containers root can
    /// be listed directly — no inode sweep, no LaunchServices query.
    var locatesByEnumeration: Bool { true }

    func consume(path: String, createDirectory: Bool) throws -> Int64 {
        try ZeroDayEscape.consume(path: path, createDirectory: createDirectory)
    }

    func release(_ handle: Int64) {
        ZeroDayEscape.release(handle)
    }
}
