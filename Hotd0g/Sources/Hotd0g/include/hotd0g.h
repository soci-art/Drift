//
//  hotd0g.h
//  Hotd0g
//
//  Derived from hotd0g (https://github.com/lostfnm/hotd0g) by Simon Münch
//  (lostfnm), GPL-3.0. The bookmark forging and the XPC handshake are the
//  original PoC's; the surface below is cut down to the one capability Drift
//  needs and the read-only facts that decide whether it still exists.
//

/*
     hotd0g - A sandbox escape for iOS 15.0 - 27.3 (RC).
     Copyright (C) 2026 Simon Münch (lostfnm)

     This program is free software: you can redistribute it and/or modify
     it under the terms of the GNU General Public License as published by
     the Free Software Foundation, either version 3 of the License, or
     (at your option) any later version.

     This program is distributed in the hope that it will be useful,
     but WITHOUT ANY WARRANTY; without even the implied warranty of
     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
     GNU General Public License for more details.

     You should have received a copy of the GNU General Public License
     along with this program.  If not, see <https://www.gnu.org/licenses/>.
*/

#ifndef hotd0g_h
#define hotd0g_h

#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// Route the bridge's own lines into the app log. Optional; without it the
/// bridge stays silent apart from the dictionaries it returns.
void hd_set_logger(void (^ _Nullable logger)(NSString *line));

/// Connect to `com.apple.siri.VoiceShortcuts.xpc` and run one control call.
///
/// A reply to the control call is the only proof the harness works: without it
/// every later `resolveBookmarkData:` result means nothing. The result is
/// cached for the process, so calling this twice costs one round trip.
///
/// Keys: `ok`, `reused`, `protocolReal`, `control`, `shortcutCount`, `error`,
/// `ms`.
NSDictionary<NSString *, id> *hd_probe(void);

/// Drop the connection and everything built on it, so the next call rebuilds a
/// new one. Called by the bridge itself when a handshake fails or a handler
/// fires; exposed for the app's own "retry the channel" path.
void hd_disconnect(void);

/// Can this process reach the mach service at all, per service name?
///
/// Reports launchd's own verdict through `bootstrap_look_up`: `registered` means
/// the name exists and this process may look it up, `unknown` means no such
/// service, `not-privileged` means the sandbox refused the lookup. The numeric
/// code rides along.
/// Keys: `ok`, `services` (array of `name`, `state`, `code`).
NSDictionary<NSString *, id> *hd_reachability(void);

/// How this process was signed: bundle id, `application-identifier`, team,
/// the Siri entitlement, and whether the embedded profile carries it.
///
/// Diagnostic only — but the one thing worth reading here is `matchesBundle`: a
/// re-signed build whose bundle id does not belong to its App ID is the first
/// suspect when a system service refuses the connection.
/// Keys: `bundleIdentifier`, `applicationIdentifier`, `teamIdentifier`,
/// `siriEntitlement`, `profilePresent`, `profileHasSiri`, `matchesBundle`,
/// `summary`.
NSDictionary<NSString *, id> *hd_signing(void);

/// Consume a sandbox extension for `path` (read-write) and return its handle.
///
/// Two routes, picked by the path:
///
///  * under `/private/var/mobile` — forge a `PhotosFileProvider` bookmark whose
///    item climbs out of the provider's own tree (`../../../../…`), which makes
///    the daemon hand back a wrapper for the real path. This is the route that
///    works for paths the app cannot `lstat` and therefore cannot bookmark.
///  * anywhere else — bookmark the path itself. Requires `lstat` to succeed.
///
/// The returned handle is a live `sandbox_extension_consume` result and must be
/// released with `hd_release`. Keys: `ok`, `stage`, `path`, `route`,
/// `resolvedPath`, `urlMatches`, `tokenClass`, `tokenBytes`, `handle`,
/// `writable`, `entries`, `before`, `after`, `ms`, `error`.
NSDictionary<NSString *, id> *hd_grant(NSString *path);

/// Release a handle `hd_grant` returned. Safe on a non-positive handle.
NSDictionary<NSString *, id> *hd_release(int64_t handle);

/// Read-only facts about a path, without any extension: `exists`, `isDir`,
/// `size`, `mode`, `uid`, `gid`, `mtime`, `inode`, `readable`, `writable`,
/// `listable`, `entries`, `errnoValue`.
NSDictionary<NSString *, id> *hd_stat(NSString *path);

/// The real path of `inode` on the volume containing `volume`, or `nil`.
///
/// `fsgetpath` turns an inode back into a path. Read-only and best effort: both
/// the escape and the store write descriptors under names the app cannot
/// enumerate, and a log line that says `fid=1234567` is worth nothing without
/// this.
NSString * _Nullable hd_path_for_inode(NSString *volume, uint64_t inode);

/// The `fp:/<blob>/<provider>/<domain>/<item>` identifier the bridge uses as
/// its carrier bookmark, or `nil` when no readable path produced one. For the
/// app log only: it names which blob the forging borrows.
NSString * _Nullable hd_carrier_identifier(void);

NS_ASSUME_NONNULL_END

#endif /* hotd0g_h */
