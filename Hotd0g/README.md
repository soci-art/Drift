# Hotd0g

The VoiceShortcuts sandbox escape that backs Drift's **Hotd0g直刷** channel, cut
down from the public proof of concept:

- Project: [hotd0g](https://github.com/lostfnm/hotd0g)
- Author: Simon Münch (lostfnm)
- Licence: GNU General Public License v3.0 (compatible with this app's
  AGPL-3.0; the copy in the repository root `LICENSE` applies to the app, and
  this directory is GPL-3.0 as upstream)

## Why it is a separate package

Same two reasons `WorseQuery` and `KernelDirect` are: it is Objective-C, and its
licence is not the app's. Keeping it in its own directory makes the origin and
the licence boundary obvious, and lets the app link it as one target.

## What is kept

The two measured details the escape is made of:

1. **The handshake.** `com.apple.siri.VoiceShortcuts.xpc` exports
   `-resolveBookmarkData:completion:` from `VCVoiceShortcutManagerAccessWrapper`
   without the `accessSpecifier.allowFileBookmarksAccess` check every sibling
   method performs. The reply block has **three** arguments (wrapper, bookmark,
   error); getting the arity wrong makes the daemon's reply fail to decode and
   the caller sees a misleading 4097 / INTERRUPTED instead of an error.
2. **The bookmark rebuild.** A bookmark is a TOC of records. Record `0x2070`
   holds the FileProvider identifier `fp:/<blob>/<provider>/<domain>/<item>`,
   and `siriactionsd` resolves it on a path that never verifies `<blob>`. So a
   real blob (borrowed from a bookmark this app can build itself) plus a
   swapped provider and item still resolves. `RebuildWithKey` re-serializes the
   bookmark with that one record replaced (type `0x0101`).

On top of those, one use of them: forging the identifier for
`com.apple.mobileslideshow.PhotosFileProvider` with an item that climbs out of
the provider's own tree — four `..` land on `/private/var/mobile/Containers`,
five on `/private/var/mobile` — which yields a scope for a path this process
cannot `lstat`.

## What is not kept

The PoC's browser, file reader, inode sweep, provider/domain probes, reply-shape
diagnostics and SwiftUI screens. Drift needs one capability —
"give me an extension for this path" — plus the read-only facts that decide
whether the capability still exists.

## API

See `Sources/Hotd0g/include/hotd0g.h`. In short: `hd_probe`, `hd_grant`,
`hd_release`, `hd_stat`, `hd_path_for_inode` (an `fsgetpath` wrapper),
`hd_carrier_identifier`, and `hd_set_logger` to route the bridge's lines into
the app log.

Handles returned by `hd_grant` are live `sandbox_extension_consume` results and
must be released. The Swift wrapper (`Drift/Core/ZeroDayEscape.swift`) owns that
rule, the version gate and the runtime probe; this package does not decide
policy.

## Maintenance

If upstream moves, re-copy the wire details (the record key, the record type,
the reply arity, the traversal depths) by hand rather than editing them here.
Each is a measured value, not a preference — a "cleanup" of one of them turns
the escape into a different, unverified exploit.
